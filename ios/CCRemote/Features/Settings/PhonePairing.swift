import SwiftUI
import UIKit
import CCRemoteKit

/// «Войти по QR-коду» (docs/PHONE-PAIRING.md): телефон забирает вход у
/// компьютера, где человек уже вошёл. Три двери в один экран — сканер, «Ввести
/// код» и ссылка `ccremote://connect?…&pair=`. Экран ведёт `PhonePairingModel`;
/// токен после подтверждения ложится ТЕМ ЖЕ путём, что после входа через
/// Telegram (`finish` ниже), с переходом на хаб из QR, если он другой.

/// Что открыть в `PhonePairingSheet`. Хранится в `Router.pendingPairing`.
enum PairingStart: Identifiable, Equatable {
    case scan
    case code
    /// Ссылка/QR с секретом: сначала подтверждение «Войти на сервер …?».
    /// `alongside` — хост сервера, где человек уже вошёл: он остаётся, новый добавляется.
    case link(hub: String, secret: String, alongside: String?)
    /// Сказать и закрыться (например, «телефон уже подключён»).
    case notice(String)

    var id: String {
        switch self {
        case .scan: "scan"
        case .code: "code"
        case .link(let hub, _, _): "link:\(hub)"
        case .notice(let text): "notice:\(text)"
        }
    }
}

@MainActor
@Observable
final class PhonePairingModel {
    enum Phase: Equatable {
        case notice(String)
        case confirmLink(hub: String, secret: String, alongside: String?)
        case scanning
        case entering
        case claiming
        case waiting(PairingClaim)
        case failed(String)
    }

    private(set) var phase: Phase = .entering
    /// Ошибка под полями «Ввести код» (неверный код — можно поправить и повторить).
    private(set) var entryError: String?
    /// Хаб текущей пары (канонический адрес).
    private(set) var hub = ""

    /// `(hub, token)` → nil = сохранено; иначе причина, по которой нет.
    var onIssued: ((String, String) -> String?)?

    private var verifier = ""
    private var task: Task<Void, Never>?
    private var typed = false

    func show(_ p: Phase) { phase = p; entryError = nil }

    func claim(hub: String, credential: PairingClient.Credential, typed: Bool) {
        guard let client = PairingClient(hub: hub) else {
            fail(PairingError(status: 0, code: "network").words, typed: typed)
            return
        }
        cancel()
        self.hub = hub
        self.typed = typed
        entryError = nil
        phase = .claiming
        let verifier = PairingPKCE.makeVerifier()
        self.verifier = verifier
        task = Task { [weak self] in
            do {
                let claim = try await client.claim(credential,
                                                   codeChallenge: PairingPKCE.challenge(for: verifier),
                                                   deviceLabel: Self.deviceLabel)
                guard let self, !Task.isCancelled else { return }
                self.phase = .waiting(claim)
                self.poll(client: client, claim: claim)
            } catch is CancellationError {
            } catch {
                guard let self, !Task.isCancelled else { return }
                self.fail((error as? PairingError)?.words ?? PairingError(status: 0, code: "network").words, typed: self.typed)
            }
        }
    }

    /// Стоп: поллинг, запрос. Телефон хаб не уведомляет — компьютер увидит истечение.
    func cancel() {
        task?.cancel()
        task = nil
    }

    private func fail(_ text: String, typed: Bool) {
        if typed {
            entryError = text
            phase = .entering
        } else {
            phase = .failed(text)
        }
        Haptics.error()
    }

    private func poll(client: PairingClient, claim: PairingClaim) {
        let hub = self.hub
        let verifier = self.verifier
        let deadline = (claim.expiresAt ?? Date().addingTimeInterval(5 * 60)).addingTimeInterval(5)
        task = Task { [weak self] in
            var transient = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                if Task.isCancelled { return }
                guard let self else { return }
                if Date() > deadline {
                    self.phase = .failed(PairingError.words(code: "expired", status: 410))
                    return
                }
                do {
                    // The request itself runs outside this task: «Отмена» while it is in
                    // flight must not drop an answer that already carries a token —
                    // it is checked (and revoked) below instead.
                    let request = Task { try await client.exchange(pairingId: claim.pairingId, codeVerifier: verifier) }
                    switch try await request.value {
                    case .pending:
                        transient = 0
                    case .issued(let token, _):
                        guard !Task.isCancelled else {
                            // Отменили, пока ответ летел: сессия никому не нужна.
                            CentralClient.revoke(session: token, at: hub)
                            return
                        }
                        if let reason = self.onIssued?(hub, token) { self.phase = .failed(reason) }
                        return
                    }
                } catch is CancellationError {
                    return
                } catch {
                    let err = error as? PairingError
                    if err?.isFinal == true || err?.status == 410 {
                        self.phase = .failed(err?.words ?? PairingError(status: 410, code: "expired").words)
                        return
                    }
                    transient += 1
                    if transient >= 6 {
                        self.phase = .failed(err?.words ?? PairingError(status: 0, code: "network").words)
                        return
                    }
                }
            }
        }
    }

    private static var deviceLabel: String {
        let name = UIDevice.current.name.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? UIDevice.current.model : name
    }
}

struct PhonePairingSheet: View {
    let start: PairingStart

    @Environment(AppSettings.self) private var settings
    @Environment(CentralClient.self) private var client
    @Environment(\.dismiss) private var dismiss

    @State private var model = PhonePairingModel()
    @State private var addressDraft = ""
    @State private var codeDraft = ""

    private var parsedHub: String? { HubLink.parse(addressDraft) }
    private var parsedCode: String? { PairingCode.normalize(codeDraft) }
    private var typedAddress: Bool { !addressDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        Group {
            switch model.phase {
            case .scanning:
                QRScannerScreen(
                    accept: { HubLink.parseTarget($0)?.pair != nil },
                    hint: "Наведите камеру на QR-код на экране компьютера, где вы вошли в Hegai Code",
                    fallbackTitle: "Ввести код",
                    onFallback: { openEntry() },
                    onCode: { text in
                        guard let t = HubLink.parseTarget(text), let pair = t.pair else { return }
                        model.claim(hub: t.hub, credential: .secret(pair), typed: false)
                    },
                    onCancel: { close() })
            default:
                content
            }
        }
        .interactiveDismissDisabled()
        .onAppear { begin() }
        .onDisappear { model.cancel() }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: Theme.s4) {
            switch model.phase {
            case .notice(let text):
                Text(text).font(SettingsStyle.body).foregroundStyle(Theme.text)
                Spacer(minLength: 0)
                ActionButton("Понятно", wide: true) { close() }
            case .confirmLink(let hub, let secret, let alongside):
                Text("Войти на сервер \(HubSwitchPlan.label(hub))?")
                    .font(.ui(Theme.sizePage, weight: .bold)).foregroundStyle(Theme.text)
                Text(alongside.map { "Сервер будет добавлен. Вход на \($0) сохранится." }
                     ?? "На компьютере понадобится подтвердить вход.")
                    .font(SettingsStyle.body).foregroundStyle(Theme.textMuted)
                Spacer(minLength: 0)
                ActionButton("Войти", wide: true) {
                    model.claim(hub: hub, credential: .secret(secret), typed: false)
                }
                ActionButton("Отмена", kind: .quiet, wide: true) { close() }
            case .entering:
                entering
            case .claiming:
                Spacer(minLength: 0)
                HStack { Spacer(); ProgressView(); Spacer() }
                Spacer(minLength: 0)
                ActionButton("Отмена", kind: .quiet, wide: true) { close() }
            case .waiting(let claim):
                waiting(claim)
            case .failed(let text):
                Text(text).font(SettingsStyle.body).foregroundStyle(Theme.text)
                Spacer(minLength: 0)
                ActionButton("Ввести код", wide: true) { openEntry() }
                ActionButton("Закрыть", kind: .quiet, wide: true) { close() }
            case .scanning:
                EmptyView()
            }
        }
        .padding(Theme.s5)
        .frame(maxWidth: Theme.readingWidth, maxHeight: .infinity, alignment: .top)
        .frame(maxWidth: .infinity)
        .background(Theme.settingsBackground.ignoresSafeArea())
    }

    private var entering: some View {
        VStack(alignment: .leading, spacing: Theme.s4) {
            Text("Ввести код").font(.ui(Theme.sizePage, weight: .bold)).foregroundStyle(Theme.text)
            Text("На компьютере откройте Hegai Code, нажмите «Подключить телефон» и введите адрес сервера и код оттуда.")
                .font(SettingsStyle.body).foregroundStyle(Theme.textMuted)
            VStack(spacing: 0) {
                TextField("Адрес сервера, например code.example.com", text: $addressDraft)
                    .keyboardType(.URL)
                    .textFieldStyle(.plain)
                    .font(SettingsStyle.body)
                    .plainTextEntry()
                    .padding(Theme.s3)
                    .frame(minHeight: SettingsStyle.rowHeight)
                    .accessibilityIdentifier("pair.address")
                Divider().overlay(Theme.divider)
                TextField("Код, например ABCD-1234", text: $codeDraft)
                    .textFieldStyle(.plain)
                    .font(.ui(Theme.sizePage, weight: .semibold).monospaced())
                    .textInputAutocapitalization(.characters)
                    .autocorrectionDisabled()
                    .padding(Theme.s3)
                    .frame(minHeight: SettingsStyle.rowHeight)
                    .accessibilityIdentifier("pair.code")
            }
            .settingsCard()
            if typedAddress, parsedHub == nil {
                Text("Это не адрес сервера Hegai Code")
                    .font(SettingsStyle.caption).foregroundStyle(Theme.negative)
            }
            if let error = model.entryError {
                Text(error).font(SettingsStyle.caption).foregroundStyle(Theme.negative)
            }
            Spacer(minLength: 0)
            ActionButton("Войти", wide: true, enabled: parsedHub != nil && parsedCode != nil) {
                guard let hub = parsedHub, let code = parsedCode else { return }
                model.claim(hub: hub, credential: .code(code), typed: true)
            }
            ActionButton("Отмена", kind: .quiet, wide: true) { close() }
        }
    }

    private func waiting(_ claim: PairingClaim) -> some View {
        VStack(alignment: .leading, spacing: Theme.s4) {
            Text("Сервер: \(HubSwitchPlan.label(model.hub))")
                .font(SettingsStyle.caption).foregroundStyle(Theme.textMuted)
            if !claim.accountName.isEmpty || !claim.emailMasked.isEmpty {
                VStack(alignment: .leading, spacing: Theme.s1) {
                    if !claim.accountName.isEmpty {
                        Text(claim.accountName).font(SettingsStyle.heading).foregroundStyle(Theme.text)
                    }
                    if !claim.emailMasked.isEmpty {
                        Text(claim.emailMasked).font(SettingsStyle.body).foregroundStyle(Theme.textMuted)
                    }
                }
            }
            Spacer(minLength: 0)
            Text(claim.matchNumber)
                .font(.ui(88, weight: .bold)).monospacedDigit().foregroundStyle(Theme.text)
                .frame(maxWidth: .infinity)
                .accessibilityIdentifier("pair.match")
                .accessibilityLabel("Число для сверки \(claim.matchNumber)")
            Text("Подтвердите на компьютере")
                .font(SettingsStyle.heading).foregroundStyle(Theme.text)
                .frame(maxWidth: .infinity)
            Text("На компьютере должно быть то же число. Если оно другое — нажмите «Отмена».")
                .font(SettingsStyle.caption).foregroundStyle(Theme.textMuted)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
            if let expires = claim.expiresAt {
                TimelineView(.periodic(from: .now, by: 1)) { ctx in
                    let left = max(0, Int(expires.timeIntervalSince(ctx.date)))
                    Text("Осталось \(left / 60):\(String(format: "%02d", left % 60))")
                        .font(SettingsStyle.caption).monospacedDigit().foregroundStyle(Theme.textMuted)
                        .frame(maxWidth: .infinity)
                }
            }
            Spacer(minLength: 0)
            ActionButton("Отмена", kind: .quiet, wide: true) { close() }
                .accessibilityIdentifier("pair.cancel")
        }
    }

    private func begin() {
        model.onIssued = { hub, token in finish(hub: hub, token: token) }
        switch start {
        case .scan:
            model.show(.scanning)
        case .code:
            openEntry()
        case .link(let hub, let secret, let alongside):
            model.show(.confirmLink(hub: hub, secret: secret, alongside: alongside))
        case .notice(let text):
            model.show(.notice(text))
        }
    }

    /// «Ввести код»: адрес сервера подставлен, пока человек не вошёл (у большинства он тот же).
    private func openEntry() {
        if addressDraft.isEmpty, settings.token.isEmpty { addressDraft = HubSwitchPlan.label(settings.hubURL) }
        model.show(.entering)
    }

    private func close() {
        model.cancel()
        dismiss()
    }

    /// Сохранить токен как после обычного входа (ср. `TelegramSignInSheet.onApproved`):
    /// вход по QR ДОБАВЛЯЕТ сервер (профиль) и делает его активным; уже выполненный
    /// вход — на этом или другом хабе — остаётся в списке «Мои серверы».
    private func finish(hub: String, token: String) -> String? {
        Task {
            await ProfileSwitcher.adopt(session: token, hub: hub, settings: settings, client: client)
        }
        dismiss()
        return nil
    }
}

/// Полноэкранный показ `PhonePairingSheet` из корня: сюда ведут и кнопки экрана
/// входа, и ссылка `ccremote://connect?…&pair=`.
struct PhonePairingPresenter: ViewModifier {
    @Environment(Router.self) private var router

    func body(content: Content) -> some View {
        @Bindable var router = router
        content.fullScreenCover(item: $router.pendingPairing) { PhonePairingSheet(start: $0) }
    }
}
