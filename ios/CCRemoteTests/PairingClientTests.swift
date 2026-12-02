import XCTest
import CCRemoteKit

/// Phone sign-in by QR (docs/PHONE-PAIRING.md): code input, PKCE, response and error handling.
final class PairingClientTests: XCTestCase {
    func testCodeNormalizing() {
        XCTAssertEqual(PairingCode.normalize("abcd-1234"), "ABCD-1234")
        XCTAssertEqual(PairingCode.normalize("ABCD1234"), "ABCD-1234")
        XCTAssertEqual(PairingCode.normalize("  abcd 1234 "), "ABCD-1234")
        // Crockford: O is 0, I and L are 1.
        XCTAssertEqual(PairingCode.normalize("OOOO-IlIL"), "0000-1111")
    }

    func testCodeRejects() {
        for bad in ["", "ABCD-123", "ABCD-12345", "ABCU-1234", "AB!D-1234", "ABCD-12 4U"] {
            XCTAssertNil(PairingCode.normalize(bad), bad)
        }
    }

    func testPkceMatchesRfc7636Vector() {
        XCTAssertEqual(PairingPKCE.challenge(for: "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"),
                       "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
    }

    func testVerifierShapeAndUniqueness() {
        let a = PairingPKCE.makeVerifier(), b = PairingPKCE.makeVerifier()
        XCTAssertEqual(a.count, 43)
        XCTAssertNotEqual(a, b)
        XCTAssertTrue(HubLink.isSecret(a))
    }

    private func json(_ s: String) -> Data { Data(s.utf8) }

    func testClaimDecodes() throws {
        let data = json(#"{"pairingId":"p1","matchNumber":47,"hub":"https://code.acme.com","account":{"name":"Владелец","emailMasked":"pa***@a.test"},"expiresAt":1800000000000}"#)
        let c = try PairingClient.interpretClaim(status: 200, data: data)
        XCTAssertEqual(c.pairingId, "p1")
        XCTAssertEqual(c.matchNumber, "47")
        XCTAssertEqual(c.accountName, "Владелец")
        XCTAssertEqual(c.emailMasked, "pa***@a.test")
        XCTAssertEqual(c.expiresAt, Date(timeIntervalSince1970: 1_800_000_000))
    }

    func testClaimAcceptsStringNumberAndIsoDate() throws {
        let data = json(#"{"pairingId":"p1","matchNumber":"05","account":{},"expiresAt":"2026-12-01T10:00:00.000Z"}"#)
        let c = try PairingClient.interpretClaim(status: 200, data: data)
        XCTAssertEqual(c.matchNumber, "05")
        XCTAssertNotNil(c.expiresAt)
    }

    func testClaimErrorsBecomeRussianWords() {
        for (code, status, needle) in [("invalid_code", 400, "Код не подошёл"), ("expired", 410, "Время кода вышло"),
                                       ("already_claimed", 409, "уже использован"), ("rate_limited", 429, "Слишком много")] {
            let data = json("{\"error\":\"\(code)\",\"message\":\"x\"}")
            XCTAssertThrowsError(try PairingClient.interpretClaim(status: status, data: data)) { e in
                let err = e as? PairingError
                XCTAssertEqual(err?.code, code)
                XCTAssertTrue(err?.words.contains(needle) == true, "\(code): \(err?.words ?? "")")
            }
        }
    }

    func testUnknownCodeFallsBackToHubMessage() {
        let err = PairingError(status: 400, code: "weird", hubMessage: "Сервер говорит так")
        XCTAssertEqual(err.words, "Сервер говорит так")
        XCTAssertFalse(PairingError(status: 500, code: nil).words.isEmpty)
    }

    func testBadClaimBody() {
        XCTAssertThrowsError(try PairingClient.interpretClaim(status: 200, data: json("{}")))
        XCTAssertThrowsError(try PairingClient.interpretClaim(status: 200, data: json("not json")))
    }

    func testExchangePendingAndIssued() throws {
        XCTAssertEqual(try PairingClient.interpretExchange(status: 202, data: json(#"{"status":"claimed"}"#)), .pending)
        XCTAssertEqual(try PairingClient.interpretExchange(status: 202, data: json(#"{"error":"not_approved"}"#)), .pending)
        XCTAssertEqual(try PairingClient.interpretExchange(status: 429, data: json(#"{"error":"rate_limited"}"#)), .pending)
        XCTAssertEqual(try PairingClient.interpretExchange(status: 200, data: json(#"{"token":"tok","userId":"u1"}"#)),
                       .issued(token: "tok", userId: "u1"))
    }

    func testExchangeFinalRefusals() {
        for code in ["cancelled", "expired", "rejected"] {
            XCTAssertThrowsError(try PairingClient.interpretExchange(status: 410, data: json("{\"error\":\"\(code)\"}"))) { e in
                let err = e as? PairingError
                XCTAssertEqual(err?.code, code)
                XCTAssertEqual(err?.isFinal, true)
            }
        }
        XCTAssertThrowsError(try PairingClient.interpretExchange(status: 200, data: json("{}")))
    }

    func testClientNeedsAUsableHub() {
        XCTAssertNotNil(PairingClient(hub: "wss://code.acme.com/mobile/ui"))
        XCTAssertEqual(PairingClient(hub: "wss://code.acme.com/mobile/ui")?.base.absoluteString, "https://code.acme.com")
    }
}
