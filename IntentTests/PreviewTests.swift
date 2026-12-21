import XCTest

final class PreviewTests:XCTestCase {
    @MainActor func testFolderListCreationAndManualUpdatePreview() throws {
        let app = XCUIApplication(); app.launchArguments = ["--integration-tests"]; app.launch()
        app.buttons["library.folders"].tap()
        app.buttons["音乐目录"].tap()
        app.buttons["测试文件夹"].tap()
        let directory=app.navigationBars["测试文件夹"]
        XCTAssertTrue(directory.waitForExistence(timeout:10))
        // During a navigation transition SwiftUI can expose both old and new
        // toolbar buttons in the current navigation bar's accessibility tree.
        let create=directory.buttons.matching(identifier:"folder.create")
        let settled=XCTNSPredicateExpectation(predicate:NSPredicate { _,_ in
            create.count == 1 && create.element(boundBy:0).isHittable
        },object:nil)
        guard XCTWaiter.wait(for:[settled],timeout:10) == .completed else {
            return XCTFail("当前目录的创建按钮未就绪")
        }
        create.element(boundBy:0).tap()
        let name = app.textFields["folder.name"]; XCTAssertTrue(name.waitForExistence(timeout:10))
        name.tap(); name.typeText("UI列表")
        app.buttons["创建"].tap()
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format:"label CONTAINS %@","已创建")).firstMatch.waitForExistence(timeout:10))
        app.tabBars.buttons["列表"].tap()
        // The generated list is visible beside server playlists, with a distinct source label.
        let list = app.buttons.matching(NSPredicate(format:"label CONTAINS %@","UI列表")).firstMatch
        XCTAssertTrue(list.waitForExistence(timeout:10)); list.tap()
        app.buttons["folder.update"].tap()
        XCTAssertTrue(app.navigationBars["更新预览"].waitForExistence(timeout:10))
        XCTAssertTrue(app.staticTexts["新增 0 首"].exists)
        app.buttons["应用更新"].tap()
        capture(app,"07-folder-playlist-update")
    }
    @MainActor func testDiagnosticVersionAndExportActionAreVisible() throws {
        let app = XCUIApplication(); app.launchArguments = ["--integration-tests"]; app.launch()
        app.tabBars.buttons["更多"].tap(); app.buttons["播放诊断与日志"].tap()
        XCTAssertTrue(app.staticTexts["diagnostics.version"].waitForExistence(timeout:10))
        XCTAssertTrue(app.staticTexts["diagnostics.version"].label.contains("1.2.14"))
        XCTAssertTrue(app.staticTexts["diagnostics.version"].label.contains("DIAG-20261222-WORDTIMING"))
        let export = app.buttons["diagnostics.export"]
        for _ in 0..<5 { if export.exists && export.isHittable { break }; app.swipeUp() }
        XCTAssertTrue(export.exists && export.isHittable)
        capture(app,"08-playback-diagnostics")
    }
    @MainActor func testThreeServerSettingsAndFailoverSwitch() throws {
        let app=XCUIApplication(); app.launchArguments=["--integration-tests"]; app.launch()
        app.tabBars.buttons["更多"].tap()
        app.buttons["服务器与缓存"].tap()
        XCTAssertTrue(app.textFields["server.primary"].waitForExistence(timeout:10))
        for id in ["server.connect.primary","server.backup1","server.connect.backup1","server.backup2","server.connect.backup2","server.failover"] {
            let element=app.descendants(matching:.any)[id]
            for _ in 0..<4 { if element.exists && element.isHittable { break }; app.swipeUp() }
            XCTAssertTrue(element.exists,"Missing server control: \(id)")
        }
        capture(app,"06-three-server-failover-settings")
    }
    @MainActor func testLyricsScrollFollowsNativeSeekForwardAndBackward() throws {
        let app=XCUIApplication()
        app.launchArguments=["--integration-tests","--preview-player","--preview-lyrics-scroll"]
        app.launch()
        XCTAssertTrue(app.staticTexts["吻別"].waitForExistence(timeout:20))
        app.segmentedControls.buttons["同步歌词"].tap()
        XCTAssertTrue(app.webViews.staticTexts["同步测试第1行"].waitForExistence(timeout:15))
        let seek=app.sliders["player.seek"]
        XCTAssertTrue(seek.waitForExistence(timeout:10))
        seek.adjust(toNormalizedSliderPosition:0.8)
        let late=app.webViews.staticTexts["同步测试第26行"]
        expectation(for:NSPredicate { _,_ in late.isHittable },evaluatedWith:nil)
        waitForExpectations(timeout:12)
        capture(app,"04-lyrics-follow-forward-seek")
        seek.adjust(toNormalizedSliderPosition:0.2)
        let early=app.webViews.staticTexts["同步测试第7行"]
        expectation(for:NSPredicate { _,_ in early.isHittable },evaluatedWith:nil)
        waitForExpectations(timeout:12)
        capture(app,"05-lyrics-follow-backward-seek")
    }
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
