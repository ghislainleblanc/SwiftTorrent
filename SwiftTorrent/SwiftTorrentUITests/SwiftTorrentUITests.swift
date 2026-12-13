import XCTest
import XCUIAutomation

final class SwiftTorrentUITests: XCTestCase {
    @MainActor
    func testImportInterface() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-ApplePersistenceIgnoreState", "YES", "-SwiftTorrentUITesting", "YES"]
        app.launch()
        XCTAssertTrue(app.windows["Swift Torrent"].waitForExistence(timeout: 10), app.debugDescription)
        let add = app.buttons["Add Torrent"]
        XCTAssertTrue(add.waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertTrue(app.staticTexts["seedLimit"].waitForExistence(timeout: 5), app.debugDescription)
        add.click()
        XCTAssertTrue(app.dialogs.firstMatch.waitForExistence(timeout: 5)
            || app.sheets.firstMatch.waitForExistence(timeout: 5))
        app.typeKey(.escape, modifierFlags: [])
    }

    @MainActor
    func testImportsTorrentAndPauses() throws {
        continueAfterFailure = false
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".torrent")
        var metadata = Data("d4:infod6:lengthi1e4:name8:test.txt12:piece lengthi16384e6:pieces20:".utf8)
        metadata.append(Data(repeating: 0, count: 20))
        metadata.append(Data("ee".utf8))
        try metadata.write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let app = XCUIApplication()
        app.launchArguments = ["-ApplePersistenceIgnoreState", "YES", "-SwiftTorrentUITesting", "YES"]
        app.launch()
        let add = app.buttons["Add Torrent"]
        XCTAssertTrue(add.waitForExistence(timeout: 10))
        add.click()
        app.typeKey("g", modifierFlags: [.command, .shift])
        let pathField = app.textFields["PathTextField"]
        XCTAssertTrue(pathField.waitForExistence(timeout: 5), app.debugDescription)
        app.activate()
        pathField.click()
        app.typeKey("a", modifierFlags: .command)
        pathField.typeText(file.path)
        app.typeKey(.return, modifierFlags: [])
        XCTAssertTrue(app.sheets["GoToWindow"].waitForNonExistence(timeout: 5), app.debugDescription)
        let open = app.buttons["Open"].firstMatch
        XCTAssertTrue(open.waitForExistence(timeout: 3))
        open.click()
        XCTAssertTrue(app.staticTexts["test.txt"].waitForExistence(timeout: 10), app.debugDescription)
        let pause = app.buttons["Pause"].firstMatch
        XCTAssertTrue(pause.waitForExistence(timeout: 5))
        pause.click()
        XCTAssertTrue(app.buttons["Resume"].firstMatch.waitForExistence(timeout: 5))
    }
}
