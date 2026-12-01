import XCTest

final class LuckyClashMacUITests: XCTestCase {
    @MainActor func testDesktopNavigationAndImportPreview() {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-testing"]
        app.launchEnvironment["LUCKYCLASH_TESTING"] = "1"
        app.launch()
        XCTAssertTrue(app.buttons["add-profile"].waitForExistence(timeout: 10))
        app.buttons["add-profile"].click()
        app.menuItems["粘贴配置"].click()
        let editor = app.textViews["配置内容"]
        XCTAssertTrue(editor.waitForExistence(timeout: 5))
        editor.click()
        editor.typeText("proxies:\n  - name: Test\n    type: ss\n    server: 192.0.2.1\n    port: 443\n    cipher: aes-128-gcm\n    password: test\nproxy-groups:\n  - name: Proxy\n    type: select\n    proxies: [Test]\nrules:\n  - MATCH,Proxy\n")
        app.buttons["预览"].click()
        XCTAssertTrue(app.textFields["import-name"].waitForExistence(timeout: 5))
        app.buttons["取消"].click()
        XCTAssertTrue(app.buttons["add-profile"].waitForExistence(timeout: 5))
        app.descendants(matching: .any)["mac-page-profiles"].firstMatch.click()
        XCTAssertTrue(app.staticTexts["选择配置"].waitForExistence(timeout: 5))
        app.descendants(matching: .any)["mac-page-network"].firstMatch.click()
        XCTAssertTrue(app.tables.firstMatch.waitForExistence(timeout: 5))
        app.descendants(matching: .any)["mac-page-connection"].firstMatch.click()
        XCTAssertTrue(app.buttons["add-profile"].waitForExistence(timeout: 5))
    }
}
