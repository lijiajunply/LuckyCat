import AppKit
import XCTest

final class LuckyClashMacUITests: XCTestCase {
    @MainActor func testAppearanceSwitching() {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-testing"]
        app.launchEnvironment["LUCKYCLASH_TESTING"] = "1"
        app.launch()
        app.descendants(matching: .any)["mac-page-settings"].firstMatch.click()
        app.buttons["外观与强调色"].click()
        let picker = app.popUpButtons["appearance-mode"]
        XCTAssertTrue(picker.waitForExistence(timeout: 5))
        let systemIsDark = NSApp.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        let initialMode = picker.value as? String
        defer {
            if let initialMode {
                picker.click()
                app.menuItems[initialMode].click()
            }
        }
        for mode in ["深色", "跟随系统", "浅色", "跟随系统"] {
            picker.click()
            app.menuItems[mode].click()
            XCTAssertEqual(picker.value as? String, mode)
            let isDark = mode == "深色" || (mode == "跟随系统" && systemIsDark)
            assertWindowAppearance(app, isDark: isDark)
            let screenshot = XCTAttachment(screenshot: app.windows["main"].screenshot())
            screenshot.name = "外观-" + mode
            screenshot.lifetime = .keepAlways
            add(screenshot)
        }
    }

    /// Check rendered pixels, not just the selected option. The lower trailing
    /// area of the appearance form is an unobstructed system window background.
    @MainActor private func assertWindowAppearance(_ app: XCUIApplication, isDark: Bool,
                                                  file: StaticString = #filePath, line: UInt = #line) {
        let matches = NSPredicate { _, _ in
            guard let data = app.windows["main"].screenshot().image.tiffRepresentation,
                  let bitmap = NSBitmapImageRep(data: data),
                  let color = bitmap.colorAt(x: bitmap.pixelsWide * 9 / 10,
                                            y: bitmap.pixelsHigh * 9 / 10)?.usingColorSpace(.sRGB)
            else { return false }
            let luminance = (color.redComponent + color.greenComponent + color.blueComponent) / 3
            return isDark ? luminance < 0.3 : luminance > 0.8
        }
        let expectation = XCTNSPredicateExpectation(predicate: matches, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [expectation], timeout: 5), .completed,
                       "Window should render in \(isDark ? "dark" : "light") appearance", file: file, line: line)
    }

    @MainActor func testDesktopNavigationAndImportPreview() {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-testing"]
        app.launchEnvironment["LUCKYCLASH_TESTING"] = "1"
        app.launch()
        XCTAssertTrue(app.menuButtons["add-profile"].waitForExistence(timeout: 10))
        app.menuButtons["add-profile"].click()
        app.menuItems["粘贴配置"].click()
        let editor = app.textViews["配置内容"]
        XCTAssertTrue(editor.waitForExistence(timeout: 5))
        editor.click()
        // Flow-style YAML avoids Return actions and system smart-quote substitutions during typing.
        editor.typeText("{proxies: [{name: Test, type: ss, server: 192.0.2.1, port: 443, cipher: aes-128-gcm, password: test}], proxy-groups: [{name: Proxy, type: select, proxies: [Test]}]}")
        app.buttons["预览"].click()
        XCTAssertTrue(app.textFields["import-name"].waitForExistence(timeout: 5))
        app.buttons["取消"].click()
        XCTAssertTrue(app.menuButtons["add-profile"].waitForExistence(timeout: 5))
        app.descendants(matching: .any)["mac-page-profiles"].firstMatch.click()
        XCTAssertTrue(app.staticTexts["选择配置"].waitForExistence(timeout: 5))
        app.descendants(matching: .any)["mac-page-network"].firstMatch.click()
        XCTAssertTrue(app.buttons["目标"].waitForExistence(timeout: 5))
        app.descendants(matching: .any)["mac-page-settings"].firstMatch.click()
        XCTAssertTrue(app.buttons["外观与强调色"].waitForExistence(timeout: 5))
        app.descendants(matching: .any)["mac-page-connection"].firstMatch.click()
        XCTAssertTrue(app.menuButtons["add-profile"].waitForExistence(timeout: 5))
    }
}
