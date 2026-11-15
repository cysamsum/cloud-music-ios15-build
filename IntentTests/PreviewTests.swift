import XCTest

final class PreviewTests:XCTestCase {
    @MainActor func testPlayerCoverLyricsAndEqualizer() throws {
        let app=XCUIApplication()
        app.launchArguments=["--integration-tests","--preview-player"]
        app.launch()
        XCTAssertTrue(app.staticTexts["吻別"].waitForExistence(timeout:20))
        let cover=app.segmentedControls.buttons["专辑封面"]
        XCTAssertTrue(cover.waitForExistence(timeout:10)); cover.tap()
        capture(app,"01-album-player")
        app.segmentedControls.buttons["同步歌词"].tap()
        XCTAssertTrue(app.webViews.firstMatch.waitForExistence(timeout:15))
        XCTAssertTrue(app.webViews.staticTexts["歌词跟随歌曲进度"].waitForExistence(timeout:15))
        capture(app,"02-synchronized-lyrics")
        app.buttons["player.equalizer"].tap()
        XCTAssertTrue(app.switches["eq.enabled"].waitForExistence(timeout:10))
        app.buttons["人声"].tap()
        XCTAssertTrue(app.staticTexts["当前：人声"].exists)
        capture(app,"03-ten-band-equalizer")
    }
    @MainActor private func capture(_ app:XCUIApplication,_ name:String) {
        let attachment=XCTAttachment(screenshot:app.screenshot()); attachment.name=name; attachment.lifetime = .keepAlways; add(attachment)
    }
}
