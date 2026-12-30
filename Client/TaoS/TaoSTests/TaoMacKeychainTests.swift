//
//  TaoMacKeychainTests.swift
//  TaoSTests
//
//  The move from the login keychain to the data protection keychain, on two keychains in memory:
//  nothing here reaches the real one.
//

import Foundation
import os
import Security
import Testing
@testable import TaoS

private final class MemoryPlace: TaoMacKeychainPlace {
    private struct State {
        var data: Data?
        var modified: Date?
        var readFailure: OSStatus?
        var writeFailure: OSStatus?
    }

    private let state: OSAllocatedUnfairLock<State>

    init(_ value: String? = nil, at seconds: TimeInterval = 0, readFailure: OSStatus? = nil, writeFailure: OSStatus? = nil) {
        state = OSAllocatedUnfairLock(initialState: State(
            data: value.map { Data($0.utf8) }, modified: value.map { _ in Date(timeIntervalSince1970: seconds) },
            readFailure: readFailure, writeFailure: writeFailure))
    }

    var value: String? { state.withLock { $0.data.map { String(decoding: $0, as: UTF8.self) } } }

    func read() -> (value: TaoKeychainItem.Lookup, modified: Date?) {
        state.withLock {
            if let failure = $0.readFailure { return (.unavailable(failure), nil) }
            guard let data = $0.data else { return (.missing, nil) }
            return (.found(data), $0.modified)
        }
    }

    func write(_ data: Data) -> OSStatus {
        state.withLock {
            if let failure = $0.writeFailure { return failure }
            $0.data = data
            $0.modified = Date()
            return errSecSuccess
        }
    }

    func delete() { state.withLock { $0.data = nil; $0.modified = nil } }
}

private func found(_ value: String) -> TaoKeychainItem.Lookup { .found(Data(value.utf8)) }

struct TaoMacKeychainTests {
    @Test func theLoginKeychainsItemIsCopiedAndStays() {
        let current = MemoryPlace(), legacy = MemoryPlace("identity")
        let keychain = TaoMacKeychain(current: current, legacy: legacy)
        #expect(keychain.read() == found("identity"))
        #expect(current.value == "identity")
        #expect(legacy.value == "identity")
    }

    @Test func aCopyThatFailsStillReadsTheItem() {
        let current = MemoryPlace(writeFailure: errSecIO), legacy = MemoryPlace("identity")
        #expect(TaoMacKeychain(current: current, legacy: legacy).read() == found("identity"))
        #expect(legacy.value == "identity")
    }

    @Test func missingMeansBothAreEmpty() {
        #expect(TaoMacKeychain(current: MemoryPlace(), legacy: MemoryPlace()).read() == .missing)
        let locked = MemoryPlace(readFailure: errSecInteractionNotAllowed)
        #expect(TaoMacKeychain(current: MemoryPlace(), legacy: locked).read() == .unavailable(errSecInteractionNotAllowed))
        #expect(TaoMacKeychain(current: locked, legacy: MemoryPlace()).read() == .unavailable(errSecInteractionNotAllowed))
    }

    @Test func oneKeychainThatCannotAnswerDoesNotHideTheOther() {
        let locked = MemoryPlace(readFailure: errSecInteractionNotAllowed)
        #expect(TaoMacKeychain(current: MemoryPlace("a"), legacy: locked).read() == found("a"))
        #expect(TaoMacKeychain(current: locked, legacy: MemoryPlace("a")).read() == found("a"))
    }

    @Test func aBuildWithoutATeamUsesTheLoginKeychain() {
        let none = MemoryPlace(readFailure: errSecMissingEntitlement, writeFailure: errSecMissingEntitlement)
        let legacy = MemoryPlace()
        let keychain = TaoMacKeychain(current: none, legacy: legacy)
        #expect(keychain.read() == .unanswered, "the keychain of a signed build did not answer: no proof of no account")
        #expect(keychain.write(Data("new".utf8)) == errSecSuccess)
        #expect(keychain.read() == found("new"))
    }

    @Test func aWriteReachesBothAndADeleteClearsBoth() {
        let current = MemoryPlace("old"), legacy = MemoryPlace("old")
        let keychain = TaoMacKeychain(current: current, legacy: legacy)
        #expect(keychain.write(Data("new".utf8)) == errSecSuccess)
        #expect(current.value == "new" && legacy.value == "new")
        keychain.delete()
        #expect(keychain.read() == .missing)
        #expect(current.value == nil && legacy.value == nil)
    }

    @Test func whatAnEarlierBuildWroteLaterWins() {
        let current = MemoryPlace("before", at: 100), legacy = MemoryPlace("rotated", at: 200)
        #expect(TaoMacKeychain(current: current, legacy: legacy).read() == found("rotated"))
        #expect(current.value == "rotated")
    }

    @Test func aStaleOrEquallyOldCopyDoesNotWin() {
        for seconds in [50.0, 100.0] {
            let current = MemoryPlace("now", at: 100), legacy = MemoryPlace("stale", at: seconds)
            #expect(TaoMacKeychain(current: current, legacy: legacy).read() == found("now"))
            #expect(current.value == "now")
        }
    }

    @Test func aWriteTheNewKeychainRefusesIsReadFromTheCopy() {
        let current = MemoryPlace("before", at: 100, writeFailure: errSecIO), legacy = MemoryPlace("before", at: 100)
        let keychain = TaoMacKeychain(current: current, legacy: legacy)
        #expect(keychain.write(Data("after".utf8)) == errSecSuccess)
        #expect(keychain.read() == found("after"))
    }
}
