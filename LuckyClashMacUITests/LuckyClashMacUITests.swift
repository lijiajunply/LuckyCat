import AppKit
import XCTest

final class LuckyClashMacUITests: XCTestCase {
    @MainActor func testProfilesImportNodesAndManagement() {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-testing"]
        app.launchEnvironment["LUCKYCLASH_TESTING"] = "1"
        app.launch()
        app.descendants(matching: .any)["mac-page-profiles"].firstMatch.click()
        XCTAssertTrue(app.staticTexts["选择配置"].waitForExistence(timeout: 5))
        app.menuButtons["add-profile"].click()
        app.menuItems["粘贴配置"].click()
        let editor = app.textViews["配置内容"]
        XCTAssertTrue(editor.waitForExistence(timeout: 5))
        editor.click()
        editor.typeText("{proxies: [{name: DesktopNode, type: ss, server: 192.0.2.1, port: 443, cipher: aes-128-gcm, password: test}], proxy-groups: [{name: DesktopGroup, type: select, proxies: [DesktopNode]}]}")
        app.buttons["预览"].click()
        let name = app.textFields["import-name"]
        XCTAssertTrue(name.waitForExistence(timeout: 5))
        name.click()
        name.typeKey("a", modifierFlags: .command)
        name.typeText("DesktopProfile")
        app.buttons["保存"].click()
        XCTAssertTrue(app.buttons["latency-test-toolbar"].waitForExistence(timeout: 5))
        app.buttons["strategy-group-DesktopGroup"].click()
        XCTAssertTrue(app.buttons["node-DesktopProfile-DesktopNode"].waitForExistence(timeout: 5))
        let tabs = app.radioGroups["mac-profiles-view"]
        tabs.radioButtons["配置管理"].click()
        XCTAssertTrue(app.buttons["mac-select-profile-DesktopProfile"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["mac-edit-profile-DesktopProfile"].exists)
        let management = XCTAttachment(screenshot: app.windows["main"].screenshot())
        management.name = "macOS-配置管理"
        management.lifetime = .keepAlways
        add(management)
        app.buttons["mac-edit-profile-DesktopProfile"].click()
        XCTAssertTrue(app.textFields["profile-detail-name"].waitForExistence(timeout: 5))
        let screenshot = XCTAttachment(screenshot: app.windows["main"].screenshot())
        screenshot.name = "macOS-配置详情"
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }

    @MainActor func testAppearanceSwitching() {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-testing"]
        app.launchEnvironment["LUCKYCLASH_TESTING"] = "1"
        app.launch()
        app.descendants(matching: .any)["mac-page-settings"].firstMatch.click()
        app.buttons["外观与强调色"].click()
        let picker = app.popUpButtons["appearance-mode"]
        XCTAssertTrue(picker.waitForExistence(timeout: 5))
        let systemIsDark = UserDefaults.standard.string(forKey: "AppleInterfaceStyle") == "Dark"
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

    @MainActor func testDesktopEnhancementsAndDiagnosticsNavigation() {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-testing"]
        app.launchEnvironment["LUCKYCLASH_TESTING"] = "1"
        app.launch()
        app.descendants(matching: .any)["mac-page-settings"].firstMatch.click()
        XCTAssertTrue(app.staticTexts["通用与桌面"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.checkBoxes["登录时自动启动 LuckyClash"].exists || app.switches["登录时自动启动 LuckyClash"].exists)
        XCTAssertTrue(app.checkBoxes["菜单栏显示实时网速"].exists || app.switches["菜单栏显示实时网速"].exists)

        for entry in ["局域网共享", "网络质量与 NAT", "DNS 排查", "本地诊断"] {
            let button = app.buttons[entry]
            XCTAssertTrue(button.waitForExistence(timeout: 5), "Settings should expose \(entry) on macOS")
            button.click()
            app.buttons.matching(NSPredicate(format: "label CONTAINS '设置' OR identifier == 'Back'")).firstMatch.click()
        }
    }
}
