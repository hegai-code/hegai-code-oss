import Foundation

/// A «server code»: what a QR code, a pasted line or a `ccremote://connect` link
/// may carry to point the app at a self-hosted hub. Pure parsing — the app never
/// switches on it directly: it only PROPOSES a server, and the person confirms.
public enum HubLink {
    /// `ccremote://connect?hub=<percent-encoded https origin>`, `https://host[:port]/app[/]`
    /// (what the hub's `/app/qr.svg` encodes), `https://host`, a bare `host`, or the
    /// legacy `wss://host/mobile/ui` → the canonical hub address
    /// (`HubSwitchPlan.normalizedHub`), or nil. Any other scheme (`javascript:`,
    /// `file:` …), plain http for a non-loopback host, credentials, a query or
    /// another path → nil.
    public nonisolated static func parse(_ text: String) -> String? {
        parseTarget(text)?.hub
    }

    /// A parsed link: the hub it names and, for a phone-sign-in QR, the pairing secret.
    public struct Target: Equatable, Sendable {
        public let hub: String
        /// base64url pairing secret from `https://<hub>/pair#p=<secret>` or
        /// `ccremote://connect?hub=<origin>&pair=<secret>`; nil for an address-only link.
        public let pair: String?
        public nonisolated init(hub: String, pair: String?) {
            self.hub = hub
            self.pair = pair
        }
    }

    /// `parse` plus the pairing secret (docs/PHONE-PAIRING.md). A link that carries
    /// a malformed `pair` is refused as a whole — it is never silently downgraded
    /// to «just switch the server».
    public nonisolated static func parseTarget(_ text: String) -> Target? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, t.count <= 2048, !t.contains(where: { $0.isWhitespace }) else { return nil }
        let lower = t.lowercased()
        if lower.hasPrefix("ccremote:") {
            guard let c = URLComponents(string: t), c.scheme?.lowercased() == "ccremote",
                  c.host?.lowercased() == "connect",
                  let hub = c.queryItems?.first(where: { $0.name == "hub" })?.value,
                  !hub.lowercased().hasPrefix("ccremote:"),
                  let address = address(hub) else { return nil }
            if let raw = c.queryItems?.first(where: { $0.name == "pair" })?.value {
                guard isSecret(raw) else { return nil }
                return Target(hub: address, pair: raw)
            }
            return Target(hub: address, pair: nil)
        }
        if lower.hasPrefix("https://") || lower.hasPrefix("http://"),
           var c = URLComponents(string: t), c.path == "/pair" || c.path == "/pair/" {
            guard c.query == nil, let fragment = c.fragment,
                  let secret = fragment.split(separator: "&").lazy
                    .compactMap({ part -> String? in
                        part.hasPrefix("p=") ? String(part.dropFirst(2)) : nil
                    }).first,
                  isSecret(secret) else { return nil }
            c.path = ""
            c.fragment = nil
            guard let origin = c.string, let hub = address(origin) else { return nil }
            return Target(hub: hub, pair: secret)
        }
        return address(t).map { Target(hub: $0, pair: nil) }
    }

    /// 32 random bytes as base64url are 43 characters; anything from 22 to 128 of
    /// the base64url alphabet is accepted so a longer secret later needs no app update.
    public nonisolated static func isSecret(_ s: String) -> Bool {
        guard (22...128).contains(s.count) else { return false }
        return s.utf8.allSatisfy { b in
            (b >= 0x30 && b <= 0x39) || (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A) || b == 0x2D || b == 0x5F
        }
    }

    /// `ccremote://connect?hub=https%3A%2F%2Fcode.acme.com` for a canonical hub address.
    public nonisolated static func connectURL(hub: String, pair: String? = nil) -> URL? {
        guard let origin = HegaiAuth.apiBase(hubURL: hub)?.absoluteString else { return nil }
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        guard let encoded = origin.addingPercentEncoding(withAllowedCharacters: allowed) else { return nil }
        if let pair {
            guard isSecret(pair) else { return nil }
            return URL(string: "ccremote://connect?hub=" + encoded + "&pair=" + pair)
        }
        return URL(string: "ccremote://connect?hub=" + encoded)
    }

    private nonisolated static func address(_ raw: String) -> String? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if !text.contains("://") {
            // `javascript:alert(1)`, `mailto:a@b` — a scheme with no `//` is not a
            // host. Only `host:port` (digits after the colon) may carry a colon.
            if let colon = text.firstIndex(of: ":"), !text.hasPrefix("[") {
                let rest = text[text.index(after: colon)...]
                guard let first = rest.first, first.isNumber else { return nil }
            }
            text = "https://" + text
        }
        guard var comps = URLComponents(string: text) else { return nil }
        // The hub's own QR points at its web app page.
        if comps.path == "/app" || comps.path == "/app/" { comps.path = "" }
        guard let cleaned = comps.string else { return nil }
        return HubSwitchPlan.normalizedHub(cleaned)
    }
}
