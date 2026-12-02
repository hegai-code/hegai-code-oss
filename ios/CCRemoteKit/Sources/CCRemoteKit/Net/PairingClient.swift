import CryptoKit
import Foundation

// «Войти по QR-коду»: the phone half of docs/PHONE-PAIRING.md. Foundation +
// CryptoKit only (the UI lives in the app). Unauthenticated on purpose — this
// is how a phone without a session gets one. The QR secret and the PKCE
// verifier never leave this type except in the request bodies below.

/// One-time short code `XXXX-XXXX` (Crockford base32). Case and the dash are
/// ignored on input; `O`→`0`, `I`/`L`→`1` as Crockford decoding prescribes.
public enum PairingCode {
    private nonisolated static let alphabet = Set("0123456789ABCDEFGHJKMNPQRSTVWXYZ")

    /// `"abcd 1234"` → `"ABCD-1234"`; nil when it is not 8 valid characters.
    public nonisolated static func normalize(_ input: String) -> String? {
        var out = ""
        for ch in input.uppercased() where ch != "-" && !ch.isWhitespace {
            switch ch {
            case "O": out.append("0")
            case "I", "L": out.append("1")
            default:
                guard alphabet.contains(ch) else { return nil }
                out.append(ch)
            }
        }
        guard out.count == 8 else { return nil }
        return String(out.prefix(4)) + "-" + String(out.suffix(4))
    }
}

/// PKCE (RFC 7636, S256): the phone proves at `exchange` that it is the one that claimed.
public enum PairingPKCE {
    public nonisolated static func makeVerifier() -> String {
        var generator = SystemRandomNumberGenerator()
        let bytes = (0..<32).map { _ in UInt8.random(in: .min ... .max, using: &generator) }
        return base64url(Data(bytes))
    }

    public nonisolated static func challenge(for verifier: String) -> String {
        base64url(Data(SHA256.hash(data: Data(verifier.utf8))))
    }

    nonisolated static func base64url(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

/// What `claim` answers: who the phone is about to sign in as, and the number to compare.
public struct PairingClaim: Equatable, Sendable {
    public let pairingId: String
    /// Two digits the person compares with the computer.
    public let matchNumber: String
    public let accountName: String
    public let emailMasked: String
    public let expiresAt: Date?

    public nonisolated init(pairingId: String, matchNumber: String, accountName: String,
                            emailMasked: String, expiresAt: Date?) {
        self.pairingId = pairingId
        self.matchNumber = matchNumber
        self.accountName = accountName
        self.emailMasked = emailMasked
        self.expiresAt = expiresAt
    }
}

public enum PairingExchange: Equatable, Sendable {
    /// 202, or a transient refusal: keep polling.
    case pending
    /// 200, exactly once.
    case issued(token: String, userId: String?)
}

/// A refusal, with the hub's stable code and a Russian text for the person.
public struct PairingError: Error, Equatable, Sendable {
    public let status: Int
    public let code: String?
    /// The hub's own text, used only when the code is unknown to this app.
    public let hubMessage: String?

    public nonisolated init(status: Int, code: String?, hubMessage: String? = nil) {
        self.status = status
        self.code = code
        self.hubMessage = hubMessage
    }

    /// The pairing is over for good (as opposed to «try again», which a bad
    /// code or a flaky network allows).
    public var isFinal: Bool {
        switch code {
        case "expired", "already_claimed", "rejected", "cancelled", "account_inactive": return true
        default: return false
        }
    }

    public var words: String { Self.words(code: code, status: status, hubMessage: hubMessage) }

    public nonisolated static func words(code: String?, status: Int, hubMessage: String? = nil) -> String {
        switch code {
        case "invalid_code": return "Код не подошёл. Проверьте код и адрес сервера."
        case "expired": return "Время кода вышло. Покажите новый код на компьютере."
        case "already_claimed": return "Этот код уже использован. Покажите новый код на компьютере."
        case "rejected": return "Вход отклонён на компьютере."
        case "cancelled": return "Вход отменён."
        case "account_inactive": return "Эта учётная запись отключена."
        case "rate_limited": return "Слишком много попыток. Подождите минуту и повторите."
        case "network": return "Сервер недоступен. Проверьте сеть и повторите."
        default:
            if let m = hubMessage, !m.isEmpty, m.count <= 200 { return m }
            return status >= 500 ? "Сервер не смог обработать запрос. Повторите позже."
                                 : "Не удалось войти по коду. Попробуйте ещё раз."
        }
    }
}

public struct PairingClient: Sendable {
    public enum Credential: Equatable, Sendable {
        case secret(String)
        /// Already normalised (`PairingCode.normalize`).
        case code(String)
    }

    public let base: URL
    private let session: URLSession

    /// `hub` is the canonical hub address (`wss://host/mobile/ui`).
    public init?(hub: String, session: URLSession = .shared) {
        guard let base = HegaiAuth.apiBase(hubURL: hub) else { return nil }
        self.base = base
        self.session = session
    }

    public func claim(_ credential: Credential, codeChallenge: String, deviceLabel: String,
                      platform: String = "ios") async throws -> PairingClaim {
        var body: [String: String] = [
            "codeChallenge": codeChallenge,
            "deviceLabel": String(deviceLabel.prefix(64)),
            "platform": platform,
        ]
        switch credential {
        case .secret(let s): body["secret"] = s
        case .code(let c): body["code"] = c
        }
        let (status, data) = try await post("api/auth/pairings/claim", body)
        return try Self.interpretClaim(status: status, data: data)
    }

    /// One poll. `.pending` while the computer has not pressed «Подключить»;
    /// throws `PairingError` for 410 and other refusals (`rate_limited` is
    /// swallowed into `.pending`: the next poll comes later anyway).
    public func exchange(pairingId: String, codeVerifier: String) async throws -> PairingExchange {
        let (status, data) = try await post("api/auth/pairings/exchange",
                                            ["pairingId": pairingId, "codeVerifier": codeVerifier])
        return try Self.interpretExchange(status: status, data: data)
    }

    // MARK: - Pure interpretation (unit-tested)

    public nonisolated static func interpretClaim(status: Int, data: Data) throws -> PairingClaim {
        guard status == 200 else { throw refusal(status: status, data: data) }
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let id = obj["pairingId"] as? String, !id.isEmpty,
              let match = flexString(obj["matchNumber"]), !match.isEmpty else {
            throw PairingError(status: status, code: "bad_response")
        }
        let account = obj["account"] as? [String: Any]
        return PairingClaim(pairingId: id, matchNumber: match,
                            accountName: String((account?["name"] as? String ?? "").prefix(80)),
                            emailMasked: String((account?["emailMasked"] as? String ?? "").prefix(80)),
                            expiresAt: flexDate(obj["expiresAt"]))
    }

    public nonisolated static func interpretExchange(status: Int, data: Data) throws -> PairingExchange {
        let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        switch status {
        case 200:
            guard let token = obj?["token"] as? String, !token.isEmpty else {
                throw PairingError(status: status, code: "bad_response")
            }
            return .issued(token: token, userId: flexString(obj?["userId"]))
        case 202:
            return .pending
        default:
            let err = refusal(status: status, data: data)
            if err.code == "not_approved" || err.code == "rate_limited" { return .pending }
            throw err
        }
    }

    nonisolated static func refusal(status: Int, data: Data) -> PairingError {
        let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        return PairingError(status: status, code: obj?["error"] as? String,
                            hubMessage: obj?["message"] as? String)
    }

    nonisolated static func flexString(_ v: Any?) -> String? {
        if let s = v as? String { return s }
        if let n = v as? NSNumber { return n.stringValue }
        return nil
    }

    /// Epoch seconds, epoch milliseconds or ISO-8601 — the spec does not fix which.
    nonisolated static func flexDate(_ v: Any?) -> Date? {
        if let n = v as? NSNumber {
            let x = n.doubleValue
            return Date(timeIntervalSince1970: x > 1e11 ? x / 1000 : x)
        }
        if let s = v as? String {
            let f = ISO8601DateFormatter()
            f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let d = f.date(from: s) { return d }
            f.formatOptions = [.withInternetDateTime]
            return f.date(from: s)
        }
        return nil
    }

    private func post(_ path: String, _ body: [String: String]) async throws -> (Int, Data) {
        var request = URLRequest(url: base.appendingPathComponent(path))
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(body)
        do {
            let (data, response) = try await session.data(for: request)
            return ((response as? HTTPURLResponse)?.statusCode ?? 0, data)
        } catch is CancellationError {
            throw CancellationError()
        } catch let e as URLError where e.code == .cancelled {
            throw CancellationError()
        } catch {
            throw PairingError(status: 0, code: "network")
        }
    }
}
