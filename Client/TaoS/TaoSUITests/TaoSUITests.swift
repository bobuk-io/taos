//
//  TaoSUITests.swift
//  TaoSUITests
//
//  Created by Grigoriy Bakunov on 04.06.2026.
//

import XCTest

final class TaoSUITests: XCTestCase {

    override func setUpWithError() throws {
        // Put setup code here. This method is called before the invocation of each test method in the class.

        // In UI tests it is usually best to stop immediately when a failure occurs.
        continueAfterFailure = false

        // In UI tests it’s important to set the initial state - such as interface orientation - required for your tests before they run. The setUp method is a good place to do this.
    }

    override func tearDownWithError() throws {
        // Put teardown code here. This method is called after the invocation of each test method in the class.
    }

    @MainActor
    func testExample() throws {
        // UI tests must launch the application that they test.
        let app = XCUIApplication()
        // XCUIApplication does not pass the XCTest variables to the app, so ask for a hermetic
        // launch explicitly: no Keychain, no saved state, no network, no permission prompts.
        app.launchArguments += ["-TaoSTestHost", "YES"]
        app.launch()

        // Use XCTAssert and related functions to verify your tests produce the correct results.
    }

    @MainActor
    func testLaunchPerformance() throws {
        // This measures how long it takes to launch your application.
        measure(metrics: [XCTApplicationLaunchMetric()]) {
            let app = XCUIApplication()
            app.launchArguments += ["-TaoSTestHost", "YES"]  // hermetic launch, see testExample
            app.launch()
        }
    }
}
