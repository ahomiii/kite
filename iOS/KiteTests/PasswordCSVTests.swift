import XCTest
@testable import Kite

/// Password CSV import and export (docs/passwords.md), the Mac's cases: every export format
/// by its header, nothing overwritten, formulas neutralized, passwords kept byte for byte.
@MainActor
final class PasswordCSVTests: XCTestCase {
    private func origin(_ text: String) -> SiteOrigin { SiteOrigin(string: text)! }
    private func freshStore() -> PasswordStore { PasswordStore(backend: MemoryBackend(), metaURL: nil) }

    private func importing(_ text: String, into store: PasswordStore) async -> Result<PasswordCSV.Report, PasswordCSV.ImportError> {
        await withCheckedContinuation { done in PasswordCSV.importCSV(text, into: store) { done.resume(returning: $0) } }
    }

    private func password(_ login: Login, in store: PasswordStore) async -> String? {
        await withCheckedContinuation { done in store.password(for: login) { done.resume(returning: $0) } }
    }

    func testImportRequiresReadableKeychain() async {
        final class Locked: CredentialBackend {
            func list() -> [Login]? { nil }
            func read(_ login: Login) -> String? { nil }
            func write(_ login: Login, password: String) -> Bool { XCTFail("unexpected overwrite"); return false }
            func delete(_ login: Login) -> Bool { XCTFail("unexpected delete"); return false }
        }
        let store = PasswordStore(backend: Locked(), metaURL: nil)
        let result = await importing("url,username,password\nhttps://example.com,me,new\n", into: store)
        guard case .failure(.unavailable) = result else { return XCTFail("unreadable store accepted import") }
        XCTAssertFalse(store.loaded)
    }

    func testParsesRFC4180() {
        let text = "\u{FEFF}a,b,c\r\n\"x,1\",\"he said \"\"hi\"\"\",\"two\nlines\"\nlast,,\n"
        XCTAssertEqual(PasswordCSV.parse(text), [["a", "b", "c"], ["x,1", "he said \"hi\"", "two\nlines"], ["last", "", ""]])
        XCTAssertEqual(PasswordCSV.parse("no,newline"), [["no", "newline"]])
        XCTAssertEqual(PasswordCSV.parse(""), [])
    }

    func testReadsEveryBrowsersExport() async throws {
        let exports = [
            "Chrome": "name,url,username,password,note\nexample.com,https://example.com/,alice,pw-chrome,\n",
            "Safari": "Title,URL,Username,Password,Notes,OTPAuth\nexample.com (alice),https://example.com/,alice,pw-safari,,\n",
            "1Password": "Title,Url,Username,Password,OTPAuth,Favorite,Archived,Tags,Notes\nExample,https://example.com/login,alice,pw-1p,,false,false,,\n",
            "Firefox": "\"url\",\"username\",\"password\",\"httpRealm\",\"formActionOrigin\",\"guid\",\"timeCreated\",\"timeLastUsed\",\"timePasswordChanged\"\n\"https://example.com\",\"alice\",\"pw-fox\",,\"https://example.com\",\"{1}\",\"1\",\"1\",\"1\"\n",
            "Bitwarden": "folder,favorite,type,name,notes,fields,reprompt,login_uri,login_username,login_password,login_totp\n,,login,Example,,,0,https://example.com/,alice,pw-bw,\n",
        ]
        for (browser, text) in exports {
            let store = freshStore()
            let result = await importing(text, into: store)
            XCTAssertEqual(try result.get(), PasswordCSV.Report(added: 1), browser)
            let saved = await password(Login(origin: origin("https://example.com"), username: "alice"), in: store)
            XCTAssertNotNil(saved, browser)
        }
    }

    func testSafariFixture() async throws {
        // Tests/Fixtures/Import/Safari Passwords.csv (the Mac's import self-test).
        let text = "Title,URL,Username,Password,Notes,OTPAuth\nbank.example (dora),https://bank.example/,dora,\"Saf,ari\"\"pw\",,\naccounts.example.com (alice),https://accounts.example.com/,alice,s3cret-Alice!,,\n"
        let store = freshStore()
        let first = await importing(text, into: store)
        XCTAssertEqual(try first.get().added, 2)
        let secret = await password(Login(origin: origin("https://bank.example"), username: "dora"), in: store)
        XCTAssertEqual(secret, "Saf,ari\"pw", "a password with a comma and a quote")
        let again = await importing(text, into: store)
        XCTAssertEqual(try again.get(), PasswordCSV.Report(skipped: 2), "importing twice adds nothing")
    }

    func testNeverOverwritesASavedLogin() async throws {
        let store = freshStore()
        let kept = Login(origin: origin("https://example.com"), username: "alice")
        await withCheckedContinuation { done in store.save([(kept, "original")]) { _ in done.resume() } }
        let text = """
            name,url,username,password,note
            example.com,https://example.com/,alice,changed,
            example.com,https://example.com/,bob,new-one,
            app,android://com.example.app,carol,pw,
            nopass,https://nopass.example/,dave,,
            """
        let report = try await importing(text, into: store).get()
        XCTAssertEqual(report, PasswordCSV.Report(added: 1, conflicts: 1, errors: 2))
        let original = await password(kept, in: store)
        XCTAssertEqual(original, "original")
        let added = await password(Login(origin: origin("https://example.com"), username: "bob"), in: store)
        XCTAssertEqual(added, "new-one")
        XCTAssertEqual(PasswordsViewController.describe(report),
                       "Added 1 password.\n1 kept as it was: Kite has a different password saved for it.\n2 rows had no password or website.")
    }

    func testUnrecognizedFile() async {
        let result = await importing("first,last\nAnna,Kovács\n", into: freshStore())
        guard case .failure(.unrecognized) = result else { return XCTFail("\(result)") }
    }

    func testExportNeutralizesFormulasAndRoundTrips() async throws {
        XCTAssertEqual(PasswordCSV.neutralized("=HYPERLINK(1)"), "'=HYPERLINK(1)")
        XCTAssertEqual(PasswordCSV.neutralized("bob"), "bob")
        let store = freshStore()
        let logins: [(Login, String)] = [
            (Login(origin: origin("https://example.com"), username: "=cmd|' /C calc'!A0"), "=1+1"),
            (Login(origin: origin("http://localhost:8080"), username: "anna"), "a,b\"c\nd"),
        ]
        await withCheckedContinuation { done in store.save(logins) { _ in done.resume() } }
        let (csv, count) = await withCheckedContinuation { done in PasswordCSV.export(store: store) { done.resume(returning: ($0, $1)) } }
        let text = try XCTUnwrap(csv)
        XCTAssertEqual(count, 2)
        XCTAssertTrue(text.hasPrefix("name,url,username,password,note\n"), "Chrome's format")
        XCTAssertTrue(text.contains("'=cmd|' /C calc'!A0"), "the user name can't run as a formula")
        XCTAssertTrue(text.contains(",=1+1,"), "the password is written as saved")

        let copy = freshStore()
        let report = try await importing(text, into: copy).get()
        XCTAssertEqual(report.added, 2)
        let tricky = await password(Login(origin: origin("http://localhost:8080"), username: "anna"), in: copy)
        XCTAssertEqual(tricky, "a,b\"c\nd")
    }
}
