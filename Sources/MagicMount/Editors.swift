import AppKit
import SwiftUI

/// Title, form and buttons of a sheet, like the dialogs in the Windows App settings.
private struct EditorSheet<Content: View>: View {
    let title: LocalizedStringKey
    let isNew: Bool
    let canSave: Bool
    let removalTitle: String
    let onSave: () -> Bool
    let onRemove: () -> Void
    @ViewBuilder let content: Content
    @Environment(\.dismiss) private var dismiss
    @State private var confirmsRemoval = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(title)
                .font(.title3.bold())
                .padding([.horizontal, .top], 20)
            Form { content }
                .formStyle(.grouped)
            HStack {
                if !isNew {
                    Button("Remove\u{2026}", role: .destructive) { confirmsRemoval = true }
                }
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(isNew ? LocalizedStringKey("Add") : "Save") {
                    if onSave() { dismiss() }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!canSave)
            }
            .padding([.horizontal, .bottom], 20)
        }
        .confirmationDialog(removalTitle, isPresented: $confirmsRemoval) {
            Button("Remove", role: .destructive) {
                onRemove()
                dismiss()
            }
        }
    }
}

/// User name and password. Used in both editors.
struct CredentialFields: View {
    @Binding var credential: Credential
    @Binding var password: String
    let hasSavedPassword: Bool

    var body: some View {
        TextField("User Name", text: $credential.user,
                  prompt: Text(verbatim: credential.isActiveDirectory ? "name@ad.example.com" : "name, DOMAIN\\name"))
        SecureField("Password", text: $password, prompt: hasSavedPassword ? Text("Saved") : Text("Required"))
        Toggle("Active Directory", isOn: $credential.isActiveDirectory)
        if credential.isActiveDirectory {
            Picker("Kerberos", selection: $credential.useDomain) {
                Text("AD Domain").tag(true)
                Text("Domain Controller").tag(false)
            }
            .pickerStyle(.segmented)
            .onChange(of: credential.useDomain) { credential.domainController = "" }
            TextField(credential.useDomain ? LocalizedStringKey("AD Domain") : LocalizedStringKey("Domain Controller"),
                      text: $credential.domainController, prompt: Text("Automatic"))
            if credential.useDomain {
                Text("Enter the AD domain, e.g. ad.example.com. macOS finds a controller via DNS.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Toggle("Renew Ticket Automatically", isOn: $credential.renewsTicket)
            if !credential.trimmedUser.contains("@") {
                Text("Use your full sign-in name, such as name@ad.example.com.")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
    }
}

/// Only an explicit search creates a request. Its preview stays separate from the
/// draft so a different account never inherits shares selected by discovery.
struct EditorSearch {
    struct Input: Equatable {
        var address: String
        var credential: Credential?
        var guest: Bool
        var password: String?
    }

    static func warnsAboutHost(_ server: Server, credential: Credential?) -> Bool {
        guard credential?.isActiveDirectory == true, let address = server.parsedAddress else { return false }
        let labels = address.host.split(separator: ".")
        return address.isIPv6 || labels.count < 2 || labels.allSatisfy { UInt8($0) != nil }
    }

    struct Request: Equatable {
        let id = UUID()
        let input: Input
    }

    private(set) var request: Request?
    var preview: Server?
    private(set) var error: String?

    @discardableResult
    mutating func begin(_ input: Input) -> Request {
        let next = Request(input: input)
        request = next
        error = nil
        return next
    }

    mutating func invalidate() {
        self = EditorSearch()
    }

    mutating func finish(_ completed: Request, server: Server, result: Result<[String], ConnectError>) {
        guard request == completed else { return }
        request = nil
        switch result {
        case .success(let names):
            var draft = preview ?? server
            draft.merge(found: names)
            preview = draft
        case .failure(let failure):
            error = failure.message
        }
    }
}

struct ServerEditor: View {
    @Environment(ShareStore.self) private var store
    @State private var server: Server
    @State private var search = EditorSearch()
    @State private var extraShare = ""
    /// A user created right here, saved together with the server.
    @State private var newUser: Credential?
    @State private var newPassword = ""
    private let isNew: Bool

    /// Tags of the "Guest" and "New User…" entries in the picker.
    private static let guestTag = UUID()
    private static let newUserTag = UUID()

    init(server: Server) {
        _server = State(initialValue: server)
        isNew = server.address.isEmpty
    }

    private var credential: Credential? {
        newUser ?? store.credentials.first { $0.id == server.credentialID }
    }

    private var searchInput: EditorSearch.Input {
        .init(address: server.address, credential: credential, guest: server.signsInAsGuest,
              password: newUser == nil ? nil : newPassword)
    }

    private var shareDraft: Binding<Server> {
        Binding { search.preview ?? server } set: { draft in
            if search.preview != nil { search.preview = draft } else { server = draft }
        }
    }

    private var shareNames: [String] {
        ShareMatrix.names(of: shareDraft.wrappedValue)
    }

    private var canSave: Bool {
        server.parsedAddress != nil && (newUser.map { store.credential(named: $0.trimmedUser) == nil } ?? !store.duplicate(server))
            && (newUser?.isComplete(password: newPassword, hasSavedPassword: false) ?? true)
    }

    var body: some View {
        EditorSheet(title: isNew ? "Add Server" : "Edit Server", isNew: isNew, canSave: canSave,
                    removalTitle: String(localized: "Remove \u{201C}\(store.profileName(server))\u{201D}?"),
                    onSave: save, onRemove: { store.remove(server) }) {
            Section {
                TextField("Server", text: $server.address, prompt: Text("Host name or IP address"))
                Picker("Sign In", selection: userSelection) {
                    Text(verbatim: "macOS").tag(Credential.ID?.none)
                    Text("Guest").tag(Credential.ID?.some(Self.guestTag))
                    Divider()
                    ForEach(store.credentials) { credential in
                        Text(credential.user).tag(Credential.ID?.some(credential.id))
                    }
                    Divider()
                    Text("New User\u{2026}").tag(Credential.ID?.some(Self.newUserTag))
                }
                if newUser != nil {
                    CredentialFields(credential: Binding { newUser ?? Credential() } set: { newUser = $0 },
                                     password: $newPassword, hasSavedPassword: false)
                }
                if EditorSearch.warnsAboutHost(server, credential: credential) {
                    Label("For Active Directory, use the full server name, such as files.example.com.",
                          systemImage: "exclamationmark.triangle")
                        .font(.callout).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                }
            }

            Section {
                if let searchError = search.error {
                    Text(searchError).foregroundStyle(.secondary)
                } else if shareNames.isEmpty, search.request == nil {
                    Text("No Shares").foregroundStyle(.secondary)
                }
                if !shareNames.isEmpty {
                    ShareMatrix.Titles()
                    ShareMatrix.ServerRow(server: shareDraft, names: shareNames)
                }
                ForEach(shareNames, id: \.self) { name in
                    ShareMatrix.Row(server: shareDraft, name: name)
                }
                HStack {
                    TextField("Add Share", text: $extraShare, prompt: Text("Add share by name"))
                        .labelsHidden()
                        .onSubmit(addExtraShare)
                    Button("Add", action: addExtraShare)
                        .disabled(extraShare.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            } header: {
                HStack {
                    Text("Shares")
                    Spacer()
                    // While searching, a small spinner takes the button's place.
                    if search.request != nil {
                        ProgressView()
                            .controlSize(.mini)
                            .accessibilityLabel(Text("Looking for Shares\u{2026}"))
                    } else {
                        Button("Search for Shares") { search.begin(searchInput) }
                            .buttonStyle(.link)
                            .disabled(!canSave)
                    }
                }
            }
        }
        .frame(width: 460)
        .frame(maxHeight: SheetSize.maxHeight)
        .onAppear(perform: chooseDefaultUser)
        .onChange(of: searchInput) { search.invalidate() }
        .onDisappear { search.invalidate() }
        .task(id: search.request?.id) { [request = search.request] in
            guard let request, !Task.isCancelled, search.request == request, request.input == searchInput else { return }
            let input = request.input
            let result = await store.findShares(on: server, credential: input.credential, password: input.password)
            guard !Task.isCancelled, input == searchInput else { return }
            search.finish(request, server: server, result: result)
        }
    }

    private var userSelection: Binding<Credential.ID?> {
        Binding {
            if newUser != nil { return Self.newUserTag }
            return server.signsInAsGuest ? Self.guestTag : server.credentialID
        } set: { id in
            server.usesGuest = id == Self.guestTag
            if id == Self.newUserTag {
                newUser = Credential()
                newPassword = ""
                server.credentialID = nil
            } else {
                newUser = nil
                newPassword = ""
                server.credentialID = id == Self.guestTag ? nil : id
            }
        }
    }

    /// A new server signs in with a user: the only one there is, with several the one
    /// the most recently added server uses, and without any a new one.
    private func chooseDefaultUser() {
        guard isNew, server.credentialID == nil, !server.usesGuest, newUser == nil else { return }
        let lastUsed = store.servers.last(where: { $0.credentialID != nil })?.credentialID
        if let id = lastUsed ?? store.credentials.last?.id {
            server.credentialID = id
        } else {
            newUser = Credential()
            newPassword = ""
        }
    }

    private func addExtraShare() {
        let name = extraShare.trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: "/\\")))
        guard !name.isEmpty else { return }
        add(name, to: &server)
        if var preview = search.preview {
            add(name, to: &preview)
            search.preview = preview
        }
        extraShare = ""
    }

    private func add(_ name: String, to server: inout Server) {
        if !Server.list(server.chosen, contains: name) { server.setChosen(true, share: name) }
        if !Server.list(server.known, contains: name) { server.known.append(name) }
    }

    private func save() -> Bool {
        var server = search.preview ?? self.server
        if let newUser {
            guard store.save(newUser, password: newPassword) else {
                KeychainAlert.show(user: newUser.user)
                return false
            }
            server.credentialID = newUser.id
            server.usesGuest = false
        }
        store.save(server)
        return true
    }
}

struct CredentialEditor: View {
    @Environment(ShareStore.self) private var store
    @State private var credential: Credential
    @State private var password = ""
    private let isNew: Bool
    private let hasSavedPassword: Bool

    init(credential: Credential) {
        _credential = State(initialValue: credential)
        isNew = credential.user.isEmpty
        hasSavedPassword = Keychain.hasPassword(for: credential.id)
    }

    var body: some View {
        EditorSheet(title: isNew ? "Add User" : "Edit User", isNew: isNew,
                    canSave: credential.isComplete(password: password, hasSavedPassword: hasSavedPassword),
                    removalTitle: String(localized: "Remove \u{201C}\(credential.user)\u{201D}?"),
                    onSave: {
                        guard store.save(credential, password: password) else {
                            KeychainAlert.show(user: credential.user)
                            return false
                        }
                        return true
                    },
                    onRemove: { store.remove(credential) }) {
            Section {
                CredentialFields(credential: $credential, password: $password, hasSavedPassword: hasSavedPassword)
            }
            if credential.isActiveDirectory {
                Section("Kerberos") {
                    if store.credentials.contains(credential), password.isEmpty {
                        let state = store.tickets.states[credential.id]
                        HStack {
                            TicketLabel(credential: credential, state: state)
                            Spacer()
                            if state?.busy == true { ProgressView().controlSize(.small) }
                            Button(state?.ticket == nil ? LocalizedStringKey("Get Ticket") : "Renew Now") {
                                store.tickets.check(credential, store: store, manual: true)
                            }
                            .disabled(state?.busy == true)
                        }
                    } else {
                        Text("Magic Mount requests a ticket when you save this user.")
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .frame(width: 440)
        .frame(maxHeight: SheetSize.maxHeight)
    }
}

/// The keychain didn't take a password. The old one, if any, is still there.
@MainActor
enum KeychainAlert {
    static func show(user: String) {
        let alert = NSAlert()
        alert.messageText = String(localized: "The password for \(user) couldn't be saved.")
        alert.informativeText = String(localized: "Your keychain didn't accept it. Nothing was changed.")
        alert.runModal()
    }
}

/// Sheets grow with their content and only scroll when the screen is too small.
enum SheetSize {
    @MainActor static var maxHeight: CGFloat {
        max(360, (NSScreen.main?.visibleFrame.height ?? 800) - 140)
    }
}

extension TicketManager.State {
    func differentPrincipal(for credential: Credential, now: Date) -> String? {
        guard let ticket, ticket.expires > now, !ticket.principal.isEmpty,
              ticket.principal.caseInsensitiveCompare(credential.trimmedUser) != .orderedSame else { return nil }
        return ticket.principal
    }
}

struct TicketLabel: View {
    let credential: Credential
    let state: TicketManager.State?

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            if let failure = state?.failure {
                Label(failure.message, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
            let now = Date.now
            if let ticket = state?.ticket, ticket.expires > now {
                if let principal = state?.differentPrincipal(for: credential, now: now) {
                    Text("Signed in as \(principal)")
                }
                Label("Valid until \(ticket.expires.formatted(date: .abbreviated, time: .shortened))", systemImage: "key")
            } else if state?.busy == true {
                Text("Requesting ticket…")
            } else if state?.failure == nil {
                Text("No valid ticket")
            }
        }
        .font(.callout).foregroundStyle(.secondary)
    }
}
