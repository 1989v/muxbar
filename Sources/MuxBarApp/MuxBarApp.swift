import SwiftUI
import AppKit
import Core
import Features
import TerminalLauncher
import MuxLogging
import Foundation

@main
struct MuxBarApp: App {
    @NSApplicationDelegateAdaptor(MuxBarAppDelegate.self) private var appDelegate
    @StateObject private var appState = AppState()

    init() {
        MuxLogging.bootstrap()
        MuxLogging.logger("app").info("muxbar launched")
        // 가장 이른 시점에 AppleLanguages 결정 — 이후 모든 NSLocalizedString lookup 이 적절한 lproj 사용.
        LocaleService().applyAtLaunch()
    }

    var body: some Scene {
        MenuBarExtra {
            menuContent
                .onAppear {
                    appDelegate.appState = appState
                    // 메뉴를 열 때마다 세션 집계 갱신 — 첫 집계 뒤엔 늘어난 로그만 읽어 금방 끝난다
                    appState.usageStore.refreshSessions()
                    Task { @MainActor in
                        await appState.ensureBootstrapped()
                    }
                }
        } label: {
            MenuBarIcon(
                sessionStore: appState.sessionStore,
                awakeStore: appState.awakeStore,
                closedLidStore: appState.closedLidStore,
                usageStore: appState.usageStore,
                usagePreferences: appState.usagePreferences
            )
            .help(menuBarTooltip)
        }
        .menuBarExtraStyle(.window)
    }

    @ViewBuilder
    private var menuContent: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()

            // 1. 세션 리스트 (메인, 스크롤 가능)
            SessionListView(
                store: appState.sessionStore,
                onAttach: { appState.attach($0) },
                onKill: { appState.kill($0) },
                onPreview: { appState.startPreview(for: $0) }
            )
            .popover(
                isPresented: Binding(
                    get: { appState.previewSession != nil },
                    set: { if !$0 { appState.stopPreview() } }
                ),
                arrowEdge: .leading
            ) {
                SessionPreviewView(controller: appState.previewController)
            }

            Divider()

            // 2. Keep Awake 토글
            KeepAwakeMenuItem(
                sessionStore: appState.sessionStore,
                awakeStore: appState.awakeStore,
                onToggle: { appState.toggleAwake() }
            )

            Divider()

            // 2b. Closed-lid mode (KeepAwakeMenuItem 와 동일하게 외부 padding 없음 — 내부에 이미 padding 보유)
            ClosedLidMenuItem(
                store: appState.closedLidStore,
                preferences: appState.closedLidPreferences,
                onTurnOn: { duration, alsoStop in
                    appState.turnOnClosedLid(duration: duration, alsoStopKeepAwakeOnEnd: alsoStop)
                },
                onTurnOff: { appState.turnOffClosedLid() }
            )

            Divider()

            // 2c. AI 주간 한도 + 세션별 토큰 — 쓰는 AI 가 없으면 구분선까지 통째로 숨는다
            UsageMenuItem(store: appState.usageStore)

            // 3. New Session (템플릿 서브메뉴)
            NewSessionMenu(
                store: appState.templateStore,
                onRun: { appState.runTemplate($0) },
                onOpenFolder: { appState.openTemplatesFolder() },
                onReload: { appState.reloadTemplates() }
            )
            .padding(.horizontal, 8)
            .padding(.vertical, 6)

            Divider()

            // 4. Settings (Open at Login + Closed-lid mode flags)
            SettingsMenu(
                loginItemService: appState.loginItemService,
                closedLidPreferences: appState.closedLidPreferences,
                localeService: appState.localeService,
                usagePreferences: appState.usagePreferences
            )
            .padding(.horizontal, 8)
            .padding(.vertical, 6)

            Divider()

            // 5. Quit
            Button(L.menuQuit) { NSApplication.shared.terminate(nil) }
                .keyboardShortcut("q")
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
        }
        .frame(width: 320)
    }

    /// 메뉴바 아이콘 hover tooltip — 현재 활성 모드 안내.
    private var menuBarTooltip: String {
        let mode: String
        if appState.closedLidStore.state.isOn {
            mode = L.tooltipClosedLid
        } else if appState.awakeStore.isAwake(in: appState.sessionStore) {
            mode = L.tooltipKeepAwake
        } else {
            mode = L.tooltipIdle
        }
        // 메뉴바 숫자만으로는 어느 AI 인지 안 보여서 툴팁에 이름을 붙인다
        let shown = appState.usagePreferences.menuBarProviders.filter { appState.usageStore.limits[$0] != nil }
        guard !shown.isEmpty else { return mode }
        let list = shown.map { provider in
            let value = appState.usageStore.limits[provider].map { "\($0.remainingPercent())%" } ?? ""
            return "\(provider.displayName) \(value)"
        }.joined(separator: " · ")
        return "\(mode)\n\(L.tooltipUsage(list))"
    }

    private var header: some View {
        HStack {
            Image(systemName: "terminal.fill")
            Text(L.appName)
                .font(.headline)
            Spacer()
            ConnectionDot(store: appState.sessionStore)
        }
        .padding(8)
    }
}

/// Green once tmux is connected, orange otherwise. Observes the SessionStore itself:
/// MuxBarApp only re-renders when AppState changes, so reading
/// appState.sessionStore.connectionState inline left the dot stuck on its first value.
private struct ConnectionDot: View {
    @ObservedObject var store: SessionStore

    var body: some View {
        if case .connected = store.connectionState {
            Circle().fill(.green).frame(width: 8, height: 8)
        } else {
            Circle().fill(.orange).frame(width: 8, height: 8)
        }
    }
}
