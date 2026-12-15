import AppKit
import CryptoKit

// The fixture links the production updater but never starts Magic Mount's services.
@main
@MainActor
final class SparkleTest: NSObject, NSApplicationDelegate {
    static func main() throws {
        if CommandLine.arguments.dropFirst().first == "--key" {
            let key = Curve25519.Signing.PrivateKey()
            try key.rawRepresentation.base64EncodedData().write(to: URL(fileURLWithPath: CommandLine.arguments[2]))
            print(key.publicKey.rawRepresentation.base64EncodedString())
            return
        }

        let app = NSApplication.shared
        let delegate = SparkleTest()
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        withExtendedLifetime(delegate) { app.run() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let bundle = Bundle.main
        let build = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        if build == "2" {
            let marker = bundle.bundleURL.deletingLastPathComponent().appendingPathComponent("relaunched")
            try! Data("2".utf8).write(to: marker, options: .atomic)
            NSApp.terminate(nil)
            return
        }
        precondition(build == "1" && Updater.shared.isAvailable)
        DispatchQueue.main.async { Updater.shared.checkForUpdates() }
    }
}
