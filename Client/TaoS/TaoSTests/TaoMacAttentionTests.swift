import Foundation
import Testing
@testable import TaoS

/// docs/client-ui.md G-09 "Someone at the Mac": the open chat is read only while a person is there.
struct TaoMacAttentionTests {
    private let present = TaoMacAttentionSignals(
        appIsActive: true,
        screenIsLocked: false,
        sessionIsOnConsole: true,
        displayIsAsleep: false,
        screenSaverIsRunning: false,
        mainWindowIsVisible: true,
        secondsSinceInput: 3
    )

    @Test func aPersonAtTheFrontmostVisibleWindowIsAttending() {
        #expect(TaoMacAttention.isAttending(present))
    }

    @Test func anyAbsenceSignalMeansNobodyIsReading() {
        var signals = present
        signals.appIsActive = false
        #expect(!TaoMacAttention.isAttending(signals), "another app in front")

        signals = present
        signals.screenIsLocked = true
        #expect(!TaoMacAttention.isAttending(signals), "the screen is locked, the app still frontmost behind it")

        signals = present
        signals.sessionIsOnConsole = false
        #expect(!TaoMacAttention.isAttending(signals), "another user's session is on screen")

        signals = present
        signals.displayIsAsleep = true
        #expect(!TaoMacAttention.isAttending(signals), "the display sleeps")

        signals = present
        signals.screenSaverIsRunning = true
        #expect(!TaoMacAttention.isAttending(signals), "the screen saver runs")

        signals = present
        signals.mainWindowIsVisible = false
        #expect(!TaoMacAttention.isAttending(signals), "the main window is miniaturized or covered")
    }

    @Test func twoMinutesWithoutInputMeanThePersonLeft() {
        var signals = present
        signals.secondsSinceInput = TaoMacAttention.idleLimit - 1
        #expect(TaoMacAttention.isAttending(signals), "reading quietly for a while is still reading")
        signals.secondsSinceInput = TaoMacAttention.idleLimit
        #expect(!TaoMacAttention.isAttending(signals))
        #expect(TaoMacAttention.idleLimit == 120)
    }
}
