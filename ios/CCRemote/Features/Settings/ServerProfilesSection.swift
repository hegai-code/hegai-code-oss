import SwiftUI
import CCRemoteKit

/// «Мои серверы» (docs/SERVER-PROFILES.md): every server the phone is signed in
/// to — host and account, a check on the active one. A tap switches (nothing is
/// signed out, nothing is wiped); «Добавить сервер» opens the sign-in screen;
/// per profile «Выйти» ends the session at its own hub, «Забыть на этом телефоне»
/// only removes it here (for a hub that does not answer).
struct ServerProfilesSection: View {
    /// False on the sign-in screen itself: that screen IS where a server gets added.
    var showsAdd = true

    @Environment(AppSettings.self) private var settings
    @Environment(CentralClient.self) private var client

    @State private var confirmAdd = false
    @State private var pendingSignOut: ServerProfile?
    @State private var pendingForget: ServerProfile?
    @State private var busy = false

    private var profiles: [ServerProfile] {
        settings.profiles.profiles.sorted { $0.addedAt < $1.addedAt }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.s2) {
            SettingsSectionHeader(text: "Мои серверы", count: profiles.count > 1 ? profiles.count : nil)
            VStack(spacing: 0) {
                ForEach(Array(profiles.enumerated()), id: \.element.id) { index, profile in
                    if index > 0 { Divider().overlay(Theme.divider) }
                    row(profile)
                }
                if showsAdd {
                    Divider().overlay(Theme.divider)
                    addRow
                }
            }
            .settingsCard()
        }
        .alert("Добавить сервер?", isPresented: $confirmAdd) {
            Button("Добавить") { add() }
            Button("Отмена", role: .cancel) {}
        } message: {
            Text(addMessage)
        }
        .confirmationDialog(signOutTitle, isPresented: Binding(
            get: { pendingSignOut != nil }, set: { if !$0 { pendingSignOut = nil } }
        ), titleVisibility: .visible, presenting: pendingSignOut) { profile in
            Button("Выйти", role: .destructive) { signOut(profile, revoke: true) }
            Button("Отмена", role: .cancel) {}
        } message: { _ in
            Text("Вход на этом сервере будет завершён. Остальные серверы останутся.")
        }
        .confirmationDialog(forgetTitle, isPresented: Binding(
            get: { pendingForget != nil }, set: { if !$0 { pendingForget = nil } }
        ), titleVisibility: .visible, presenting: pendingForget) { profile in
            Button("Забыть", role: .destructive) { signOut(profile, revoke: false) }
            Button("Отмена", role: .cancel) {}
        } message: { _ in
            Text("Сервер не узнает о выходе: вход на нём останется, пока вы не завершите его сами. Остальные серверы останутся.")
        }
    }

    private var addMessage: String {
        guard settings.profiles.active != nil else { return "Откроется экран входа." }
        return "Сервер будет добавлен. Вход на \(HubSwitchPlan.label(settings.hubURL)) сохранится — к нему можно вернуться в списке «Мои серверы»."
    }
    private var signOutTitle: String {
        "Выйти с сервера \(pendingSignOut.map { HubSwitchPlan.label($0.hub) } ?? "")?"
    }
    private var forgetTitle: String {
        "Забыть сервер \(pendingForget.map { HubSwitchPlan.label($0.hub) } ?? "") на этом телефоне?"
    }

    private func row(_ profile: ServerProfile) -> some View {
        let isActive = settings.profiles.activeId == profile.id
        return HStack(spacing: 0) {
            Button {
                guard !isActive, !busy else { return }
                busy = true
                Task {
                    await ProfileSwitcher.activate(profile.id, settings: settings, client: client)
                    busy = false
                }
            } label: {
                HStack(spacing: Theme.s2) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(HubSwitchPlan.label(profile.hub))
                            .font(.ui(Theme.sizeSmall, weight: isActive ? .semibold : .regular))
                            .foregroundStyle(Theme.text)
                            .lineLimit(1).truncationMode(.middle)
                        Text(profile.label.isEmpty ? "Вход выполнен" : profile.label)
                            .font(SettingsStyle.caption).foregroundStyle(Theme.drawerSecondary)
                            .lineLimit(1).truncationMode(.middle)
                    }
                    Spacer(minLength: Theme.s2)
                    if isActive {
                        Image(systemName: "checkmark")
                            .font(.system(size: 13, weight: .semibold))  // бокс глифа
                            .foregroundStyle(Theme.textMuted)
                    }
                }
                .padding(.leading, Theme.s3)
                .frame(maxWidth: .infinity, minHeight: SettingsStyle.rowHeight, alignment: .leading)
                .contentShape(Rectangle())
                .hereTint(isActive, radius: Theme.radiusSm)
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("servers.row")
            Menu {
                Button("Выйти", role: .destructive) { pendingSignOut = profile }
                Button("Забыть на этом телефоне", role: .destructive) { pendingForget = profile }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 14))  // бокс глифа
                    .foregroundStyle(Theme.textMuted)
                    .frame(width: Theme.tapTarget, height: Theme.tapTarget)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("Действия с сервером \(HubSwitchPlan.label(profile.hub))")
        }
    }

    private var addRow: some View {
        Button {
            if settings.profiles.active != nil { confirmAdd = true } else { add() }
        } label: {
            HStack(spacing: Theme.s2) {
                Image(systemName: "plus")
                    .font(.system(size: 13, weight: .semibold))  // бокс глифа
                Text("Добавить сервер").font(SettingsStyle.body)
                Spacer()
            }
            .foregroundStyle(Theme.link)
            .padding(.horizontal, Theme.s3)
            .frame(minHeight: SettingsStyle.rowHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("servers.add")
    }

    private func add() {
        guard !busy else { return }
        busy = true
        Task {
            await ProfileSwitcher.beginAddServer(settings: settings, client: client)
            busy = false
        }
    }

    private func signOut(_ profile: ServerProfile, revoke: Bool) {
        guard !busy else { return }
        busy = true
        Task {
            await ProfileSwitcher.signOut(profile.id, revoke: revoke, settings: settings, client: client)
            busy = false
        }
    }
}

/// The quick switcher next to the team switcher: the active server's host and ▾,
/// the menu lists the profiles. Shown only with two or more of them.
struct ServerSwitcher: View {
    @Environment(CentralClient.self) private var client
    @Environment(AppSettings.self) private var settings

    var body: some View {
        if settings.profiles.profiles.count > 1 {
            let profiles = settings.profiles.profiles.sorted { $0.addedAt < $1.addedAt }
            Menu {
                ForEach(profiles) { profile in
                    Button {
                        Task { await ProfileSwitcher.activate(profile.id, settings: settings, client: client) }
                    } label: {
                        let title = profile.label.isEmpty
                            ? HubSwitchPlan.label(profile.hub)
                            : "\(HubSwitchPlan.label(profile.hub)) · \(profile.label)"
                        if profile.id == settings.profiles.activeId {
                            Label(title, systemImage: "checkmark")
                        } else {
                            Text(title)
                        }
                    }
                }
            } label: {
                HStack(spacing: 4) {
                    Text(HubSwitchPlan.label(settings.hubURL))
                        .font(.ui(Theme.sizeMeta, weight: .medium))
                        .lineLimit(1).truncationMode(.middle)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 10, weight: .semibold))  // бокс глифа
                }
                .foregroundStyle(Theme.text)
                .padding(.horizontal, Theme.s3)
                .frame(minHeight: 36)
                .frame(maxWidth: 140)
                .headerIsland()
            }
            .accessibilityIdentifier("start.server")
            .accessibilityLabel("Сервер: \(HubSwitchPlan.label(settings.hubURL)). Сменить")
        }
    }
}
