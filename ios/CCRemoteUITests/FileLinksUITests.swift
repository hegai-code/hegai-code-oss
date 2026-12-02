import XCTest

/// Ссылки агента на файлы машины, живьём на стенде транскрипта (`CC_TRANSCRIPT=preview`, байты из
/// `previewSource`, без хаба): тап по ссылке открывает QuickLook, пропавший файл — алерт с текстом
/// из ТЗ, относительная ссылка внутри открытого .md работает из самого листа.
final class FileLinksUITests: XCTestCase {
    private func launch() -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment = ["CC_TRANSCRIPT": "preview", "CC_THEME": "light", "CC_HW_KEYBOARD": "false"]
        app.launch()
        return app
    }

    func testTapOpensQuickLookAndMissingFileAlerts() {
        let app = launch()
        let pdf = app.links["Конспект PDF"]
        XCTAssertTrue(pdf.waitForExistence(timeout: 15), "ссылки-файла нет на экране")
        capture(app, "1-transcript")
        // Чип есть у читаемых файлов и нет у пропавшего.
        XCTAssertTrue(app.buttons["Открыть файл Конспект.pdf"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["Открыть файл missing.zip"].exists)

        pdf.tap()
        let done = app.buttons["Готово"]
        XCTAssertTrue(done.waitForExistence(timeout: 15), "QuickLook не открылся")
        sleep(1)
        capture(app, "2-quicklook")
        done.tap()
        XCTAssertTrue(pdf.waitForExistence(timeout: 5))

        // Чип открывает тот же файл.
        app.buttons["Открыть файл Конспект.pdf"].tap()
        XCTAssertTrue(done.waitForExistence(timeout: 15), "чип не открыл QuickLook")
        done.tap()

        app.links["Пропавший"].tap()
        let alert = app.alerts["Файл не открыт"]
        XCTAssertTrue(alert.waitForExistence(timeout: 10), "алерта нет")
        XCTAssertTrue(alert.staticTexts["Файла уже нет: missing.zip"].exists, "текст алерта: \(alert.debugDescription)")
        capture(app, "3-missing-alert")
        alert.buttons["Закрыть"].tap()
    }

    func testRelativeLinkInsideOpenedMarkdownResolvesFromItsSheet() {
        let app = launch()
        let note = app.buttons["Открыть файл NOTES.md"]
        XCTAssertTrue(note.waitForExistence(timeout: 15))
        note.tap()
        let guide = app.links["гайд"]
        XCTAssertTrue(guide.waitForExistence(timeout: 10), "ссылка внутри md не живая")
        capture(app, "4-markdown-sheet")
        guide.tap()
        XCTAssertTrue(app.buttons["Готово"].waitForExistence(timeout: 15), "QuickLook из листа md не открылся")
        sleep(1)
        capture(app, "5-quicklook-from-sheet")
    }

    private func capture(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name; shot.lifetime = .keepAlways; add(shot)
    }
}
