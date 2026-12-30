// Two accounts of one Mac on two real brokers, and real sign-outs (accounts_smoke.py): docs/client.md
// "Several accounts". The app's own models, spaces and sessions run in this process, on folders of a
// temporary home, a settings suite of their own and keys in memory. Never uses the user's app,
// keychain or account, and asks for no notification or owner check.
import CryptoKit
import Foundation
@testable import TaoS

/// The person on the other side of an account: its server's admin, who invites it and so is its contact.
@MainActor
final class Admin {
    let name: String
    let account: TaoAccount
    let url: String
    let client: TaoServerClient
    let scope = TaoAppScope.hermetic()
    var deviceID: String { "\(name)-device" }
    /// The texts this admin has read, with who wrote them.
    private(set) var read: [String] = []

    init(name: String, account: TaoAccount, url: String) {
        (self.name, self.account, self.url) = (name, account, url)
        client = TaoServerClient(serverURL: url, scope: scope)
    }

    func start() async throws {
        var registration = URLRequest(url: URL(string: url + "/v1/accounts")!)
        registration.httpMethod = "POST"
        registration.httpBody = try JSON.data(account.registration(displayName: name))
        registration.setValue("application/json", forHTTPHeaderField: "content-type")
        registration.setValue(ProcessInfo.processInfo.environment["FIXTURE_ADMIN_TOKEN"], forHTTPHeaderField: "x-tao-admin-token")
        let (answer, response) = try await URLSession.shared.data(for: registration)
        check((response as? HTTPURLResponse)?.statusCode ?? 0 < 300, String(decoding: answer, as: UTF8.self))
        let _: DeviceResponsePayload = try await client.signedJSON(
            method: "POST", path: "/v1/devices", payload: DeviceRegistrationRequest(deviceID: deviceID, label: name), account: account, deviceID: deviceID)
        let capabilities = try await client.serverInfo().capabilities ?? []
        check(capabilities.contains(TaoSignOut.capability), "the broker lists no \(TaoSignOut.capability)")
    }

    private struct Invitation: Decodable { var code: String }
    private struct InvitationRequest: Encodable { var circle = "member" }

    func invite() async throws -> String {
        let made: Invitation = try await client.signedJSON(
            method: "POST", path: "/v1/server-admin/invites", payload: InvitationRequest(), account: account, deviceID: deviceID)
        return made.code
    }

    private struct Text: Codable {
        var version = "v1"
        var kind = "tao-silence-message"
        var text: String
        var client_message_id: String? = nil
    }

    func send(_ text: String, to other: TaoAccount) async throws {
        let envelope = try account.messageEnvelope(
            senderDeviceID: deviceID, recipientAccountID: other.accountID, recipientEncryptionPublicKey: other.encryptionPublicKey,
            plaintext: JSON.data(Text(text: text, client_message_id: UUID().uuidString.lowercased())), clock: scope.clock)
        let _: SendMessageResponsePayload = try await client.signedJSON(
            method: "POST", path: "/v1/messages", payload: envelope, account: account, deviceID: deviceID)
    }

    func poll() async throws {
        let inbox: InboxResponsePayload = try await client.signedRequest(
            method: "GET", path: "/v1/inbox/\(deviceID)", body: Data(), account: account, deviceID: deviceID)
        for message in inbox.messages {
            guard let plaintext = try? account.decrypt(envelope: message.envelope),
                  let text = try? JSONDecoder().decode(Text.self, from: plaintext), text.kind == "tao-silence-message" else { continue }
            let line = "\(message.envelope.senderAccountID) \(text.text)"
            if !read.contains(line) { read.append(line) }
        }
    }

    func devices(of other: TaoAccount, as device: String) async throws -> [String] {
        let list: TaoDevicesPayload = try await client.signedRequest(method: "GET", path: "/v1/devices", body: Data(), account: other, deviceID: device)
        return list.devices.map(\.deviceID).sorted()
    }
}

@MainActor
final class Mac {
    let root: URL
    let keys = TaoMemoryKeyStore()
    let places: TaoAccountPlaces
    private(set) var host: TaoAccountsHost
    private var sessions: [ObjectIdentifier: Task<Void, Never>] = [:]
    private(set) static var ownerChecks = 0

    init(root: URL) {
        self.root = root
        let defaults = UserDefaults(suiteName: "taos-accounts-smoke-\(UUID().uuidString)")!
        places = TaoAccountPlaces(applicationSupport: root.appendingPathComponent("TaoS", isDirectory: true), appGroup: nil,
                                  defaults: defaults, sharedDefaults: defaults, keys: keys, isHermetic: false)
        host = Self.launch(places)
    }

    private static func launch(_ places: TaoAccountPlaces) -> TaoAccountsHost {
        let host = TaoAccountsHost(places: places) { scope in
            let model = TaoClientModel(scope: scope)
            model.debugNeverAskForNotifications()
            model.ownerCheck.authenticator = { action in
                if action == .signOut { ownerChecks += 1 }
                return .confirmed
            }
            return model
        }
        TaoAccountsHost.current = host
        host.start()
        return host
    }

    /// What `TaoAccountSessions` does in the window.
    func run() {
        for model in host.running where model.account != nil && sessions[ObjectIdentifier(model)] == nil {
            sessions[ObjectIdentifier(model)] = Task { await model.startClientSession() }
        }
    }

    func relaunch() async {
        for session in sessions.values { session.cancel() }
        for model in host.models { model.persistSnapshot(synchronously: true) }
        try? await Task.sleep(for: .seconds(1))
        sessions = [:]
        host = Self.launch(places)
        run()
    }

    /// Everything on the disk and in the key store that is this slot's.
    func holds(_ slot: String) -> [String] {
        let files = (FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)?.compactMap { ($0 as? URL)?.path } ?? [])
            .filter { $0.contains(slot) }
        let stored = [TaoKeychainItem.identity, .localStore, .pushContext].filter { keys.slots(of: $0)?.contains(slot) == true }.map(\.service)
        return files + stored
    }

    var registered: [String] {
        guard case .registry(let known) = places.registry().read() else { return [] }
        return known.spaces.map(\.accountID).sorted()
    }
}

@MainActor
func until(_ what: String, within seconds: Int = 30, _ condition: () async throws -> Bool) async throws {
    for _ in 0..<(seconds * 10) {
        if try await condition() { return }
        try await Task.sleep(for: .milliseconds(100))
    }
    check(false, what)
}

func check(_ condition: Bool, _ what: String) {
    guard !condition else { return }
    print("FAILED: \(what)")
    exit(1)
}

@main @MainActor struct AccountsSmoke {
    struct Keys: Codable { var home: RawKeyExport; var work: RawKeyExport }

    static func texts(_ model: TaoClientModel) -> [String] { model.messagesByContact.values.flatMap { $0 }.filter { !$0.isOutgoing }.map(\.text) }

    static func join(_ model: TaoClientModel, _ admin: Admin, as name: String) async throws -> TaoAccount {
        model.displayName = name
        model.deviceLabel = "Smoke Mac"
        let refusal = await model.acceptInvite(code: "taos://invite?server=\(admin.url)&code=\(try await admin.invite())", linkServer: nil)
        check(refusal == nil && model.account != nil, "\(name) did not join: \(refusal ?? "no account")")
        return model.account!
    }

    /// The model's own Sign Out: the first tap, then the warning's button.
    static func warned(_ model: TaoClientModel) async -> Bool? {
        await model.beginSignOut()
        guard case .warning(let isOnlyDevice) = model.scope.signOut.step else {
            check(false, "no warning before the sign-out: \(model.scope.signOut.step)")
            return nil
        }
        return isOnlyDevice
    }

    static func main() async throws {
        setvbuf(stdout, nil, _IOLBF, 0)
        let arguments = CommandLine.arguments
        if arguments[1] == "keys" {
            let (home, work) = (TaoAccount.generate(), TaoAccount.generate())
            try JSONEncoder().encode(Keys(home: home.rawExport(), work: work.rawExport())).write(to: URL(fileURLWithPath: arguments[2]))
            print(home.accountID, work.accountID)
            return
        }
        let keys = try JSONDecoder().decode(Keys.self, from: Data(contentsOf: URL(fileURLWithPath: arguments[2])))
        for url in arguments[3...4] { check(URL(string: url)?.host == "127.0.0.1", "the smoke may only contact its own brokers") }
        let given = ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"] ?? ""
        check(!given.isEmpty && URL(fileURLWithPath: NSHomeDirectory()).resolvingSymlinksInPath() == URL(fileURLWithPath: given).resolvingSymlinksInPath(),
              "not in the temporary home: \(NSHomeDirectory()), \(given)")
        let anna = Admin(name: "anna", account: try .importRaw(keys.home), url: arguments[3])
        let boris = Admin(name: "boris", account: try .importRaw(keys.work), url: arguments[4])
        for admin in [anna, boris] { try await admin.start() }

        let mac = Mac(root: URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("accounts"))
        // Two accounts, each registered by an invitation of its own server.
        let home = mac.host.shown
        let homeAccount = try await join(home, anna, as: "Home")
        mac.run()
        try await until("Home syncs") { home.supportsSignOut && home.contacts.contains { $0.accountID == anna.account.accountID } }
        var work = try await addWork(mac, boris, "Work")
        var workAccount = work.account!, workSlot = work.scope.slot
        check(mac.host.models.count == 2 && mac.host.active === work, "the added account is not shown")
        check(mac.registered == [homeAccount.accountID, workAccount.accountID].sorted(), "the registry: \(mac.registered)")
        check(home.serverURL != work.serverURL && home.deviceID != work.deviceID, "the accounts share a server or a device id")
        print("two accounts joined two servers by invitation")

        // Both receive, whichever is shown, and each answers from itself.
        try await anna.send("to home", to: homeAccount)
        try await boris.send("to work", to: workAccount)
        try await until("both accounts receive") { texts(home).contains("to home") && texts(work).contains("to work") }
        check(!texts(home).contains("to work") && !texts(work).contains("to home"), "a message is in the other account")
        for (model, admin) in [(home, anna), (work, boris)] {
            let contact = model.contacts.first { $0.accountID == admin.account.accountID }!
            _ = model.sendPlainMessage("from \(model.displayName)", to: contact)
        }
        try await until("both admins read the answers") {
            try await anna.poll()
            try await boris.poll()
            return anna.read.contains("\(homeAccount.accountID) from Home") && boris.read.contains("\(workAccount.accountID) from Work")
        }
        check(anna.read.count == 1 && boris.read.count == 1, "\(anna.read) \(boris.read)")
        print("both receive and answer, each from its own account")

        // An ordinary device signs out: another device of the account stays.
        let second = "work-second-device", signedOut = work.deviceID
        let _: DeviceResponsePayload = try await boris.client.signedJSON(
            method: "POST", path: "/v1/devices", payload: DeviceRegistrationRequest(deviceID: second, label: "Second"), account: workAccount, deviceID: second)
        check(!mac.holds(workSlot).isEmpty, "the check looks at nothing")
        let ordinary = await warned(work)
        check(ordinary == false, "an ordinary device got the hard warning")
        await work.confirmSignOut(isOnlyDevice: false)
        check(work.account == nil && work.scope.isRetired, "Work is still here: \(work.scope.signOut.step)")
        try await theOtherStays(mac, home, homeAccount, anna, without: workSlot, "after an ordinary sign-out")
        check(mac.host.notice?.contains("Work") == true, "the notice names nobody: \(mac.host.notice ?? "-")")
        let left = try await boris.devices(of: workAccount, as: second)
        check(left == [second], "the server still has \(left)")
        do {
            _ = try await boris.devices(of: workAccount, as: signedOut)
            check(false, "the signed-out device is still served")
        } catch TaoClientError.deviceSignedOut {}
        try await boris.send("after the sign-out", to: workAccount)
        let inbox: InboxResponsePayload = try await boris.client.signedRequest(
            method: "GET", path: "/v1/inbox/\(second)", body: Data(), account: workAccount, deviceID: second)
        check(inbox.messages.contains { (try? workAccount.decrypt(envelope: $0.envelope)).map { String(decoding: $0, as: UTF8.self).contains("after the sign-out") } == true },
              "the account's other device receives nothing")
        print("an ordinary device signed out: its server forgot it, the account goes on elsewhere, Home is untouched")

        // The only device: the server asks (409 last_device) when the warning was the mild one.
        work = try await addWork(mac, boris, "Work again")
        (workAccount, workSlot) = (work.account!, work.scope.slot)
        await work.confirmSignOut(isOnlyDevice: false)
        check(work.scope.signOut.step == .warning(isOnlyDevice: true) && work.account != nil, "no 409: \(work.scope.signOut.step)")
        let kept = try await boris.devices(of: boris.account, as: boris.deviceID)
        check(kept == [boris.deviceID], "the server's own devices changed: \(kept)")
        check(!mac.holds(workSlot).isEmpty && !TaoSignOut.wasSent(work.scope.defaults), "a refused sign-out left a mark")
        work.scope.signOut.step = .idle
        let only = await warned(work)
        check(only == true, "the only device got the mild warning")
        await work.confirmSignOut(isOnlyDevice: true)
        check(work.account == nil && work.scope.isRetired, "Work is still here: \(work.scope.signOut.step)")
        try await theOtherStays(mac, home, homeAccount, anna, without: workSlot, "after the only device's sign-out")
        // The account stays on its server, without a device.
        try await boris.send("to nobody", to: workAccount)
        print("an only device signed out: refused without the hard warning, then gone; Home is untouched")

        // The next launch finds one account, which goes on.
        await mac.relaunch()
        let again = mac.host.shown
        check(mac.host.models.count == 1 && again.account?.accountID == homeAccount.accountID, "the next launch opens another account")
        try await anna.send("after a launch", to: homeAccount)
        try await until("Home receives after a launch") { texts(again).contains("after a launch") }
        check(texts(again).contains("to home"), "Home lost its history")
        print("the next launch opens Home with its history")

        // The last account of the Mac.
        try await until("Home knows its server") { again.supportsSignOut }
        let last = await warned(again)
        check(last == true, "Home is an only device")
        await again.confirmSignOut(isOnlyDevice: true)
        check(mac.host.models.count == 1 && mac.host.shown.account == nil && mac.registered.isEmpty, "Home is still here")
        check(identities(of: mac).isEmpty, "keys are left: \(identities(of: mac))")
        print("the last account signed out: the first run follows")
        check(Mac.ownerChecks == 3, "the owner was asked \(Mac.ownerChecks) times")
        print("Accounts smoke passed")
    }

    static func identities(of mac: Mac) -> Set<String> { mac.keys.slots(of: .identity) ?? [] }

    static func addWork(_ mac: Mac, _ boris: Admin, _ name: String) async throws -> TaoClientModel {
        mac.host.addAccount()
        let work = mac.host.shown
        check(work.account == nil && work.scope.slot != TaoAccountSlot.primary, "Add Account opened no space")
        _ = try await join(work, boris, as: name)
        mac.run()
        try await until("\(name) is one of the accounts") { mac.host.models.contains { $0 === work } }
        try await until("\(name) syncs") { work.supportsSignOut && work.contacts.contains { $0.accountID == boris.account.accountID } }
        return work
    }

    /// Nothing of `slot` is left here, and the other account goes on in the same session.
    static func theOtherStays(_ mac: Mac, _ home: TaoClientModel, _ account: TaoAccount, _ anna: Admin, without slot: String, _ when: String) async throws {
        check(mac.host.models.count == 1 && mac.host.shown === home, "another account is shown \(when)")
        check(mac.registered == [account.accountID], "the registry \(when): \(mac.registered)")
        check(mac.holds(slot).isEmpty, "left \(when): \(mac.holds(slot))")
        check(identities(of: mac) == [TaoAccountSlot.primary], "the keys \(when): \(identities(of: mac))")
        try await anna.send("home \(when)", to: account)
        try await until("Home receives \(when)") { texts(home).contains("home \(when)") }
        check(texts(home).contains("to home"), "Home lost its history \(when)")
        _ = home.sendPlainMessage("still here \(when)", to: home.contacts.first { $0.accountID == anna.account.accountID }!)
        try await until("anna reads Home \(when)") {
            try await anna.poll()
            return anna.read.contains("\(account.accountID) still here \(when)")
        }
    }
}
