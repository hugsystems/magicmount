import Foundation
import Observation
import UserNotifications

@Observable @MainActor
final class TicketManager {
    struct State {
        var ticket: KerberosTicket?
        var renewAt = Date.distantPast
        var retryAt = Date.distantPast
        var failure: Kerberos.Failure?
        var busy = false
        var failures = 0

        mutating func observe(_ current: KerberosTicket?, now: Date) {
            if let current {
                if ticket == nil || abs(current.expires.timeIntervalSince(ticket!.expires)) > 5 {
                    renewAt = current.renewalDate(now: now)
                }
            } else { renewAt = .distantPast }
            ticket = current
        }

        func due(at now: Date) -> Bool {
            !busy && now >= renewAt && now >= retryAt && (failure == nil || failure?.unreachable == true)
        }
    }

    private(set) var states: [UUID: State] = [:]
    private var cancellations: [UUID: Locked<Bool>] = [:]
    private var jobs: [UUID: UUID] = [:]

    private let defaults: UserDefaults
    private var requested = Set<UUID>()

    init(defaults: UserDefaults) { self.defaults = defaults }

    private func key(_ id: UUID) -> String { "kerberos.rejected." + id.uuidString }

    func isBlocked(_ id: UUID) -> Bool { defaults.bool(forKey: key(id)) }

    func record(_ failure: Kerberos.Failure?, for id: UUID) {
        if failure == nil { defaults.removeObject(forKey: key(id)) }
        else if failure?.unreachable == false { defaults.set(true, forKey: key(id)) }
    }

    func forget(_ id: UUID, reset: Bool = false) {
        if reset { record(nil, for: id) }
        requested.remove(id)
        states[id] = nil
        cancellations.removeValue(forKey: id)?.value = true
        jobs[id] = nil
    }

    func check(_ user: Credential, store: ShareStore, manual: Bool = false) {
        let id = user.id
        guard user.isActiveDirectory else { return }
        if jobs[id] != nil {
            if manual, states[id]?.busy != true { requested.insert(id) }
            return
        }
        let job = UUID()
        let cancelled = Locked(false)
        cancellations[id] = cancelled
        let system = store.ticketSystem
        jobs[id] = job
        if manual { states[id, default: State()].busy = true }
        Task { [weak store] in
            defer { if jobs[id] == job { jobs[id] = nil } }
            let current = await Blocking.run { Kerberos.ticket(for: user, in: system.tickets()) }
            guard jobs[id] == job, let store, store.credentials.contains(user) else { return }
            var state = states[id] ?? State()
            state.observe(current, now: .now)
            let explicit = requested.remove(id) != nil || manual
            if isBlocked(id), state.failure == nil {
                state.failure = Kerberos.failure(from: "preauthentication failed")
            }
            states[id] = state
            guard explicit || (!isBlocked(id) && user.renewsTicket && state.due(at: .now)) else {
                if current != nil { store.reconcileMounts(for: user); store.resumeWaiting(user) }
                else { store.ticketUnavailable(user, reason: state.failure?.message) }
                return
            }
            states[id]?.busy = true
            if explicit, Bundle.main.bundleIdentifier == SingleInstance.bundleIdentifier {
                _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
            }
            guard jobs[id] == job, store.credentials.contains(user) else { return }
            let password = await Blocking.run { system.password(for: id) }
            guard jobs[id] == job, store.credentials.contains(user) else { return }
            let result = await Blocking.run {
                system.signIn(user, password: password ?? "", cancelled: cancelled)
            }
            guard jobs[id] == job, store.credentials.contains(user) else { return }
            let failure: Kerberos.Failure?
            var resolved = user
            switch result {
            case .success(let name):
                resolved.bind(name)
                failure = nil
            case .failure(let error): failure = error
            }
            let account = resolved
            let ticket = await Blocking.run { Kerberos.ticket(for: account, in: system.tickets()) }
            guard jobs[id] == job, store.credentials.contains(user) else { return }
            if failure == nil, ticket != nil { store.confirm(account) }
            state.busy = false
            state.observe(ticket, now: .now)
            record(failure ?? (ticket == nil ? Kerberos.failure(from: "missing ticket") : nil), for: id)
            if let error = failure ?? (ticket == nil ? Kerberos.failure(from: "missing ticket") : nil) {
                Log.error("Kerberos: \(error.message)")
                let notify = state.failure != error
                state.failure = error
                state.failures += 1
                state.retryAt = Date.now.addingTimeInterval(min(900, 60 * pow(2, Double(min(4, state.failures - 1)))))
                states[id] = state
                if ticket != nil { store.resumeWaiting(user) }
                else { store.ticketUnavailable(user, reason: error.message) }
                if notify, Bundle.main.bundleIdentifier == SingleInstance.bundleIdentifier {
                    await notifyFailure(error, id: id)
                }
            } else {
                state.failure = nil
                state.failures = 0
                state.retryAt = .distantPast
                states[id] = state
                store.resumeWaiting(user)
            }
        }
    }

    private func notifyFailure(_ failure: Kerberos.Failure, id: UUID) async {
        let center = UNUserNotificationCenter.current()
        guard (try? await center.requestAuthorization(options: [.alert, .sound])) == true,
              states[id]?.failure == failure else { return }
        let content = UNMutableNotificationContent()
        content.title = String(localized: "Kerberos ticket unavailable")
        content.body = failure.message
        content.sound = .default
        try? await center.add(UNNotificationRequest(identifier: id.uuidString, content: content, trigger: nil))
    }
}
