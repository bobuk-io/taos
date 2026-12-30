// The Apple clients' shared group code against a disposable loopback broker (docs/group-chats.md
// §6, phase 2a): the admin signs a group the broker takes, a member reads the groups and checks
// every document and statement (`TaoGroupSync`), seals copies by the checked document and sends
// them, uploads a group file once, the other member receives and checks a copy, leaves, and the
// admin's clean-up revision goes. Never uses a user's model or keychain.
import CryptoKit
import Foundation
@testable import TaoS

private struct Keys: Codable {
    var admin: RawKeyExport
    var adminID: String
}

@main struct GroupTransportSmoke {
    static func main() async throws {
        let mode = CommandLine.arguments[1]
        let keysURL = URL(fileURLWithPath: CommandLine.arguments[2])
        if mode == "keys" {
            let admin = TaoAccount.generate()
            try JSONEncoder().encode(Keys(admin: admin.rawExport(), adminID: admin.accountID)).write(to: keysURL)
            print(admin.accountID)
            return
        }
        let url = CommandLine.arguments[3]
        precondition(URL(string: url)?.host == "127.0.0.1", "The smoke may only contact its own loopback broker")
        let scope = TaoAppScope.hermetic()
        let client = TaoServerClient(serverURL: url, scope: scope)
        let keys = try JSONDecoder().decode(Keys.self, from: Data(contentsOf: keysURL))
        let admin = try TaoAccount.importRaw(keys.admin)
        let me = TaoAccount.generate(), anna = TaoAccount.generate()
        let devices = [admin.accountID: "admin-device", me.accountID: "me-device", anna.accountID: "anna-device"]
        for (account, name) in [(admin, "Admin"), (me, "Me"), (anna, "Anna")] {
            try await register(account, name: name, at: url)
            let _: DeviceResponsePayload = try await client.signedJSON(
                method: "POST", path: "/v1/devices",
                payload: DeviceRegistrationRequest(deviceID: devices[account.accountID]!, label: name),
                account: account, deviceID: devices[account.accountID]!)
        }
        func get<T: Decodable>(_ path: String, as account: TaoAccount) async throws -> T {
            try await client.signedRequest(method: "GET", path: path, body: Data(), account: account,
                                           deviceID: devices[account.accountID]!)
        }
        func send<T: Decodable, U: Encodable>(_ method: String, _ path: String, _ payload: U, as account: TaoAccount) async throws -> T {
            try await client.signedJSON(method: method, path: path, payload: payload, account: account,
                                        deviceID: devices[account.accountID]!)
        }
        let info = try await client.serverInfo()
        precondition(info.capabilities?.contains(TaoGroups.capability) == true, "the broker lists no groups")

        // 1. The admin signs revision 1 and the broker takes it.
        let signed = try admin.signGroupDocument(TaoGroupAdmin.newGroup(
            title: " Family ", members: [me.accountID, anna.accountID, admin.accountID], bot: nil, admin: admin.accountID, now: scope.clock.sentAtNow()))
        let created: TaoGroupViewPayload = try await send("PUT", "/v1/groups/\(signed.groupID)",
                                                          TaoGroupPutPayload(document: signed, readd: []), as: admin)
        let groupID = created.groupID
        precondition(created.document == signed && created.member, "the broker changed the document")
        print("admin: revision 1 accepted for \(groupID)")

        // 2. A member reads the groups and checks every document.
        func sync(_ state: TaoGroupsState, pins: TaoAccountPinStore, as account: TaoAccount) async throws -> TaoGroupSyncResult {
            let list: TaoGroupsListPayload = try await get("/v1/groups", as: account)
            let io = TaoGroupSyncIO(
                keyChains: scope.keyChains,
                revisions: { id in try await get("/v1/groups/\(id)/revisions", as: account) },
                knownSigningKey: { pins[$0]?.signingPublicKey },
                lookupSigningKey: { id in
                    let payload: AccountPublicPayload? = try? await get("/v1/accounts/\(id)", as: account)
                    return payload?.signingPublicKey
                }
            )
            return await TaoGroupSync.apply(list, to: state, pins: pins, ownAccountID: account.accountID, contactIDs: [], io: io)
        }
        var mine = try await sync(TaoGroupsState(), pins: TaoAccountPinStore(), as: me)
        precondition(mine.log.isEmpty, "the sync logged \(mine.log)")
        let record = try require(mine.state.record(groupID), "the group was not applied")
        precondition(record.title == "Family" && record.member && mine.state.serverAdminAccountID == admin.accountID)
        precondition(Set(record.membership().members) == [me.accountID, anna.accountID, admin.accountID])
        print("me: GET /v1/groups checked, the server admin pinned")

        // 3. A group file, uploaded once through the raw route; a copy for every member of the document.
        let file = Data("a group file, sealed once".utf8)
        let reference = try await client.uploadEncryptedFile(file, recipient: groupID, account: me,
                                                             deviceID: devices[me.accountID]!, raw: true)
        let blob = try JSONSerialization.jsonObject(with: JSONEncoder().encode(reference))
        let plaintext = TaoGroupSend.plaintext(try JSONSerialization.data(withJSONObject: [
            "version": "v1", "kind": "tao-silence-message", "chat": groupID, "client_message_id": UUID().uuidString,
            "text": "Hello, family",
            "attachments": [["kind": "file", "filename": "note.txt", "mime_type": "text/plain", "data": "", "blob": blob]],
        ]), addressedTo: [anna.accountID])
        let plan = TaoGroupSend.plan(record, ownAccountID: me.accountID, sealForBot: false, accepted: []) { mine.pins[$0].map {
            TaoPinnedKeys(signingPublicKey: $0.signingPublicKey, encryptionPublicKey: $0.encryptionPublicKey, isHeld: $0.pending != nil)
        } ?? ($0 == me.accountID ? TaoPinnedKeys(signingPublicKey: me.signingPublicKey, encryptionPublicKey: me.encryptionPublicKey, isHeld: false) : nil) }
        precondition(plan.unknown.isEmpty && plan.held.isEmpty && plan.seal.count == 3, "plan \(plan)")
        let copies = try me.chatCopies(plaintext: plaintext, deviceID: devices[me.accountID]!, chatID: groupID, members: plan.seal, clock: scope.clock)
        let response: TaoWeSendResponsePayload = try await send(
            "POST", "/v1/groups/\(groupID)/messages", TaoWeSendRequestPayload(copies: copies), as: me)
        precondition(response.accepted.count == 3 && response.rejected.isEmpty && response.missingAccountIDs.isEmpty,
                     "the send was answered \(response)")
        print("me: three copies accepted, the file once")

        // 4. Anna receives: both markers name the group, the signature holds, the author was a member.
        let inbox: InboxResponsePayload = try await get("/v1/inbox/\(devices[anna.accountID]!)", as: anna)
        let copy = try require(inbox.messages.map(\.envelope).first { $0.senderAccountID == me.accountID }, "no copy for Anna")
        precondition(TaoEnvelopeVerification.check(copy, signingPublicKey: me.signingPublicKey, chains: scope.keyChains) == .verified)
        let opened = try anna.decrypt(envelope: copy)
        precondition(TaoChatRoute.of(envelopeChatID: copy.chatID, payloadChat: TaoPlaintextProbe(opened).chat) == .group(groupID))
        precondition(record.isMember(me.accountID, atServerSequence: copy.serverSequence), "the author was no member")
        precondition(TaoGroupSend.addressedTo(in: opened) == [anna.accountID])
        precondition((inbox.groupsRevision ?? 0) > 0, "the inbox carries no groups_revision")
        let received = try await client.fetchEncryptedFileData(reference, account: anna, deviceID: devices[anna.accountID]!)
        precondition(received.data == file, "Anna could not read the group file")
        print("anna: the copy routes to the group and checks; the group file opens")

        // docs/protocol.md "Muted chats" and "Push tags": the requests the client makes, on this broker.
        if info.capabilities?.contains(TaoChatMuteCenter.capability) == true {
            let hour = TaoMuteChoice.hour.request(after: scope.clock.now())
            let first: TaoChatMuteAnswer = try await send("PUT", "/v1/chats/\(anna.accountID)/mute", hour, as: me)
            precondition(first.revision == 1 && first.mute?.untilMs == hour.untilMs && first.mute?.isSetByAdmin == false)
            let second: TaoChatMuteAnswer = try await send(
                "PUT", "/v1/chats/\(groupID)/mute", TaoMuteChoice.forever.request(after: scope.clock.now()), as: me)
            precondition(second.revision == 2 && second.mute?.forever == true)
            let list: TaoChatMuteList = try await get("/v1/mutes", as: me)
            precondition(list.revision == 2 && Set(list.mutes.map(\.chatID)) == [anna.accountID, groupID])
            let mine: InboxResponsePayload = try await get("/v1/inbox/\(devices[me.accountID]!)", as: me)
            precondition(mine.mutesRevision == 2, "the inbox does not name the revision")
            let gone: TaoChatMuteAnswer = try await client.signedRequest(
                method: "DELETE", path: "/v1/chats/\(groupID)/mute", body: Data(), account: me, deviceID: devices[me.accountID]!)
            precondition(gone.revision == 3 && gone.mute == nil)
            print("me: muted a chat for an hour and the group for good; the list, the inbox revision and the unmute agree")
        }

        // 5. Anna leaves; the member sees the statement, the admin's clean-up revision goes.
        let annaRecord = try await sync(TaoGroupsState(), pins: TaoAccountPinStore(), as: anna)
        let annaRevision = try require(annaRecord.state.record(groupID), "Anna has no group").latest.revision
        let statement = try anna.signGroupLeave(groupID: groupID, revision: annaRevision, issuedAt: scope.clock.sentAtNow())
        let _: TaoGroupViewPayload = try await send("POST", "/v1/groups/\(groupID)/leave",
                                                     TaoGroupLeaveRequestPayload(statement: statement), as: anna)
        let annaAfter = try await sync(annaRecord.state, pins: annaRecord.pins, as: anna)
        precondition(annaAfter.leftNow == [groupID] && annaAfter.state.left.contains(groupID), "Anna's own leave was not seen")
        mine = try await sync(mine.state, pins: mine.pins, as: me)
        let afterLeave = try require(mine.state.record(groupID), "the group went")
        precondition(!afterLeave.membership().members.contains(anna.accountID), "Anna is still a member")
        print("anna: left; me: the leave checked under her key")

        let adminSync = try await sync(TaoGroupsState(), pins: TaoAccountPinStore(), as: admin)
        let adminRecord = try require(adminSync.state.record(groupID), "the admin has no group")
        let cleanup = try require(TaoGroupAdmin.cleanup(adminRecord, deleted: [], now: scope.clock.sentAtNow()), "no clean-up revision")
        let revision2: TaoGroupViewPayload = try await send(
            "PUT", "/v1/groups/\(groupID)", TaoGroupPutPayload(document: try admin.signGroupDocument(cleanup), readd: []), as: admin)
        precondition(revision2.document.revision == 2 && !revision2.document.members.contains(anna.accountID))
        mine = try await sync(mine.state, pins: mine.pins, as: me)
        let final = try require(mine.state.record(groupID), "the group went")
        precondition(final.latest.revision == 2 && mine.log.isEmpty, "revision 2 was not applied: \(mine.log)")
        let events = TaoGroupEvents.events(final) { $0 == anna.accountID ? "Anna" : "?" }.map(\.text)
        precondition(events.contains(TaoGroupEvents.groupCreated) && events.contains(TaoGroupEvents.leftGroup("Anna")))
        precondition(!events.contains(TaoGroupEvents.noLongerInGroup("Anna")), "the leave was told twice")
        print("admin: the revision without Anna accepted; me: applied, the system lines drawn")
        print("Group transport smoke passed")
    }

    private static func require<T>(_ value: T?, _ message: String) throws -> T {
        guard let value else { throw TaoClientError.server(message) }
        return value
    }

    /// A TaoS broker registers nobody uninvited; the fixture's own broker takes its disposable operator token.
    private static func register(_ account: TaoAccount, name: String, at url: String) async throws {
        var request = URLRequest(url: URL(string: url + "/v1/accounts")!)
        request.httpMethod = "POST"
        request.httpBody = try JSONEncoder().encode(account.registration(displayName: name))
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(ProcessInfo.processInfo.environment["FIXTURE_ADMIN_TOKEN"], forHTTPHeaderField: "x-tao-admin-token")
        let (data, response) = try await URLSession.shared.data(for: request)
        precondition((response as? HTTPURLResponse)?.statusCode == 200, "registration: \(String(decoding: data, as: UTF8.self))")
    }
}
