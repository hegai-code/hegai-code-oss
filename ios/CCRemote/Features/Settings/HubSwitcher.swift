import SwiftUI
import CCRemoteKit

/// The ONE way the app moves to another hub: the typed address in Settings, the
/// server sheet on the login screen and a `ccremote://connect` link all end here,
/// so the current profile is set aside (not revoked) the same way whichever door was used.
@MainActor
enum HubSwitcher {
    /// `/health` probe, then the switch. nil = done; otherwise why nothing changed
    /// (shown under the address field / in the link dialog).
    /// Returned when the attempt was cancelled; callers that cancelled themselves ignore it.
    static let cancelledReason = "Подключение отменено"

    static func connect(_ plan: HubSwitchPlan, settings: AppSettings, client: CentralClient) async -> String? {
        let expectedHub = settings.hubURL
        let expectedToken = settings.token
        if Task.isCancelled { return cancelledReason }
        if plan.switching {
            // Nothing is changed unless the new server really is a Hegai Code hub.
            let probeFailure = await probe(plan.hub)
            // The sheet was closed (or the caller gave up) while /health was in
            // flight: nothing may change — neither hub nor token.
            if Task.isCancelled { return cancelledReason }
            if let failure = probeFailure { return failure }
            // The plan was made for the state before the probe. A sign-in or
            // another switch that landed meanwhile must not be set aside or
            // overwritten by this older one.
            guard HegaiAuth.sameHub(settings.hubURL, expectedHub), settings.token == expectedToken else {
                return "Сервер уже изменён — повторите подключение"
            }
        }
        return await commit(plan, settings: settings, client: client)
    }

    /// Stores the plan. nil = stored; otherwise the reason it was not.
    ///
    /// Another server no longer replaces the current sign-in: the active profile
    /// steps aside (it stays signed in, in the list of «Мои серверы») and the
    /// person signs in on the new one — which then ADDS a profile
    /// (docs/SERVER-PROFILES.md). A session typed for the new hub is stored as
    /// that profile right away.
    static func commit(_ plan: HubSwitchPlan, settings: AppSettings, client: CentralClient) async -> String? {
        if plan.switching {
            await ProfileSwitcher.beginAddServer(hub: plan.hub, settings: settings, client: client)
            // A hand-pasted token is another session: the Telegram banner is not about it.
            TelegramSignInMemo.forget()
            guard !plan.token.isEmpty else { return nil }
            await ProfileSwitcher.adopt(session: plan.token, hub: plan.hub, settings: settings, client: client)
            return nil
        }
        // Clearing the token on the same hub is signing out of that profile: the
        // live connection must not keep the old bearer until the next launch.
        if plan.token.isEmpty {
            if settings.profiles.active != nil {
                await ProfileSwitcher.signOutActive(settings: settings, client: client)
            }
            return nil
        }
        // A different pasted token on the same hub is another session: another profile
        // (it folds into the same one once the hub says it is the same person).
        if plan.token != settings.token {
            await ProfileSwitcher.adopt(session: plan.token, hub: settings.hubURL, settings: settings, client: client)
            return nil
        }
        client.connect(endpoint: settings.hubURL, token: settings.token,
                       workspaceId: settings.workspaceId.isEmpty ? nil : settings.workspaceId)
        Haptics.light()
        return nil
    }

    /// `nil` = the server answered `/health` with `{"ok":true}`; otherwise the reason (as on Android).
    static func probe(_ hub: String) async -> String? {
        guard let base = HegaiAuth.apiBase(hubURL: hub),
              let url = URL(string: base.absoluteString + "/health") else { return "Некорректный адрес сервера" }
        var req = URLRequest(url: url, timeoutInterval: 10)
        req.httpMethod = "GET"
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 10
        cfg.timeoutIntervalForResource = 10
        let label = HubSwitchPlan.label(hub)
        do {
            // No redirects, as on Android: the answer must come from the typed host itself.
            let (data, resp) = try await URLSession(configuration: cfg, delegate: NoRedirect(), delegateQueue: nil).data(for: req)
            if let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode),
               HubSwitchPlan.isHealthy(data) { return nil }
            return "Это не сервер Hegai Code: нет ответа {\"ok\":true} на /health"
        } catch let e as URLError {
            switch e.code {
            case .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate,
                 .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid, .clientCertificateRejected,
                 .appTransportSecurityRequiresSecureConnection:
                return "Не удалось установить защищённое соединение с \(label)"
            case .badURL, .unsupportedURL: return "Некорректный адрес сервера"
            default: return "Сервер \(label) недоступен"
            }
        } catch {
            return "Сервер \(label) недоступен"
        }
    }

    /// Refuses every redirect, so a 3xx surfaces as «не сервер Hegai Code».
    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }
}

/// Confirmation for a server proposed by `ccremote://connect?hub=…` (Router.pendingHubLink).
/// Lives at the root so it shows whether the person is signed in or not. A link
/// never switches silently: host in the title, «Подключиться» / «Отмена».
struct HubConnectPrompt: ViewModifier {
    @Environment(AppSettings.self) private var settings
    @Environment(CentralClient.self) private var client
    @Environment(Router.self) private var router
    @State private var failure: String?

    func body(content: Content) -> some View {
        content
            .alert(title, isPresented: Binding(
                get: { router.pendingHubLink != nil },
                set: { if !$0 { router.pendingHubLink = nil } }
            )) {
                Button("Подключиться") { confirm() }
                Button("Отмена", role: .cancel) {}
            } message: {
                Text(message)
            }
            .alert("Не удалось подключиться", isPresented: Binding(
                get: { failure != nil }, set: { if !$0 { failure = nil } }
            )) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(failure ?? "")
            }
    }

    private var host: String { router.pendingHubLink.map(HubSwitchPlan.label) ?? "" }
    private var title: String { "Подключиться к серверу \(host)?" }
    private var message: String {
        guard !settings.token.isEmpty else { return "Войдёте на этом сервере под своей учётной записью." }
        return "Сервер будет добавлен к вашим серверам. Вход на \(HubSwitchPlan.label(settings.hubURL)) сохранится."
    }

    private func confirm() {
        guard let hub = router.pendingHubLink,
              let plan = HubSwitchPlan.make(currentHub: settings.hubURL, currentToken: settings.token,
                                            draftHub: hub, draftToken: "") else { return }
        router.pendingHubLink = nil
        guard plan.switching else { return }
        // A server this phone already has a profile for: that profile, not a second sign-in.
        if let known = settings.profiles.profiles.filter({ HegaiAuth.sameHub($0.hub, hub) })
            .max(by: { $0.addedAt < $1.addedAt }) {
            Task { await ProfileSwitcher.activate(known.id, settings: settings, client: client) }
            return
        }
        Task {
            // Same path as typing the address by hand: /health probe, then the
            // profile switch (the current one is kept, not revoked).
            if let reason = await HubSwitcher.connect(plan, settings: settings, client: client) {
                failure = reason
            }
        }
    }
}
