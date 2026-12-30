//
//  TaoSUITestsLaunchTests.swift
//  TaoSUITests
//
//  Created by Grigoriy Bakunov on 04.06.2026.
//

import XCTest

final class TaoSUITestsLaunchTests: XCTestCase {

    override class var runsForEachTargetApplicationUIConfiguration: Bool {
        true
    }

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    @MainActor
    func testLaunch() throws {
        let app = XCUIApplication()
        // XCUIApplication does not pass the XCTest variables to the app, so ask for a hermetic
        // launch explicitly: no Keychain, no saved state, no network, no permission prompts.
        app.launchArguments += ["-TaoSTestHost", "YES"]
        app.launch()

        // Insert steps here to perform after app launch but before taking a screenshot,
        // such as logging into a test account or navigating somewhere in the app

        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "Launch Screen"
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
