import Foundation
import SwiftUI
import Combine
import Core
import Features
import TmuxKit
import TerminalLauncher
import MuxLogging
import HotKey

@MainActor
public final class AppState: ObservableObject {
    public let sessionStore: SessionStore
    public let awakeStore: AwakeStore
    public let closedLidPreferences: ClosedLidPreferences
    public let closedLidStore: ClosedLidStore
    public let previewController: PreviewController
    public let terminalAdapter: TerminalAdapter?
    public let templateRunner: TemplateRunner
    public let templateStore: TemplateStore
    public let hotKeyCenter: HotKeyCenter
    public let notificationService: NotificationService
    public let loginItemService: LoginItemService
    public let localeService: LocaleService
    public let usageStore: UsageStore
    public let usagePreferences: UsagePreferences
    public private(set) var controlClient: ControlClient?
    private var bootstrapTask: Task<Void, Never>?
    private var didReconcileLaunch = false

    @Published public var previewSession: TmuxSession?

    private let logger = MuxLogging.logger("MuxBarApp.AppState")

    /// Menu onAppear 에서 호출. 첫 호출엔 bootstrap 수행, 이후는 no-op.
    /// .task 가 아닌 unstructured Task 로 돌아 메뉴 닫혀도 취소 안 됨.
    public func ensureBootstrapped() async {
        if bootstrapTask == nil {
            bootstrapTask = Task { @MainActor [weak self] in
                await self?.bootstrap()
            }
        }
        await bootstrapTask?.value
    }

    public init() {
        self.previewController = PreviewController()
        self.sessionStore = SessionStore()
        self.awakeStore = AwakeStore()
        self.closedLidPreferences = ClosedLidPreferences()
        self.closedLidStore = ClosedLidStore(
            power: DefaultPowerController(),
            preferences: self.closedLidPreferences
        )
        self.templateRunner = TemplateRunner()
        self.templateStore = TemplateStore()
        self.hotKeyCenter = HotKeyCenter()
        self.notificationService = NotificationService()
        self.closedLidStore.onPmsetRestoreNeeded = { [notificationService = self.notificationService] in
            notificationService.postPmsetRestoreNeeded()
        }
        self.loginItemService = LoginItemService()
        self.localeService = LocaleService()
        self.usageStore = UsageStore()
        self.usagePreferences = UsagePreferences()

        if let tmuxPath = TmuxPath.resolve() {
            self.terminalAdapter = TerminalAdapter(tmuxPath: tmuxPath)
        } else {
            self.terminalAdapter = nil
        }

        // self 캡처는 모든 stored property 초기화 후에. terminalAdapter 까지 끝난 다음 wire-up.
        self.closedLidStore.onEndShouldStopKeepAwake = { [weak self] in
            guard let self, let client = self.controlClient else { return }
            guard self.awakeStore.isAwake(in: self.sessionStore) else { return }
            Task { await self.awakeStore.toggle(in: self.sessionStore, via: client) }
        }

        // 비정상 종료(크래시/강제종료/auto 복원실패)로 stranded 된 disablesleep 을 launch 시점에 self-heal.
        // bootstrap(menu open)에 의존하지 않도록 init 에서 바로 — 단, prompt 는 실제 stranded 일 때만.
        Task { @MainActor [weak self] in await self?.reconcileClosedLidOnLaunch() }

        // 메뉴바 숫자는 메뉴를 열기 전부터 보여야 하므로 bootstrap 이 아니라 init 에서 시작.
        usageStore.start()

        // Connect to tmux at launch, not on the first menu open: session-ended
        // notifications and hotkeys depend on it, and after a login or restart the
        // menu may not be opened for hours. ensureBootstrapped runs it only once.
        Task { @MainActor [weak self] in await self?.ensureBootstrapped() }
    }

    public func bootstrap() async {
        templateStore.reload()
        do {
            let client = try ControlClient()
            self.controlClient = client
            try await client.bootstrap()
            sessionStore.bind(to: client)
            // 비정상 종료로 남은 closed-lid caffeinate 세션 정리 — state .off 인데 세션만 살아있는 경우.
            // (pmset stranded 는 init 의 reconcile 이, 여기선 orphan tmux/caffeinate 세션을 처리.)
            if !closedLidStore.state.isOn {
                try? await client.kill(sessionName: ClosedLidStore.sessionName)
            }
            registerHotkeys()
            notificationService.requestAuthorization()
            notificationService.startIdleCheck(store: sessionStore)
            Task { [weak self] in
                guard let self else { return }
                for await _ in sessionStore.$sessions.values {
                    self.notificationService.observeSessionsChange(current: self.sessionStore.sessions)
                }
            }
        } catch {
            sessionStore.apply(error: L.errorBootstrapFailed(error.localizedDescription))
            sessionStore.apply(connectionState: .failed(reason: error.localizedDescription))
            logger.error("bootstrap failed: \(error.localizedDescription)")
        }
    }

    public func attach(_ session: TmuxSession, using app: TerminalApp = .terminal) {
        guard let adapter = terminalAdapter else {
            sessionStore.apply(error: L.errorTmuxBinaryNotFound)
            return
        }
        Task {
            do {
                try await adapter.attach(sessionName: session.id, using: app)
            } catch {
                sessionStore.apply(error: L.errorAttachFailed(error.localizedDescription))
            }
        }
    }

    public func kill(_ session: TmuxSession) {
        guard let client = controlClient else { return }
        Task {
            await sessionStore.kill(session, via: client)
        }
    }

    public func toggleAwake() {
        guard let client = controlClient else { return }
        Task {
            await awakeStore.toggle(in: sessionStore, via: client)
        }
    }

    public func turnOnClosedLid(duration: Duration?, alsoStopKeepAwakeOnEnd: Bool = false) {
        guard let client = controlClient else {
            sessionStore.apply(error: L.errorTmuxNotConnected)
            return
        }
        Task {
            await closedLidStore.turnOn(
                duration: duration,
                alsoStopKeepAwakeOnEnd: alsoStopKeepAwakeOnEnd,
                sessionProvider: client
            )
            try? await Task.sleep(nanoseconds: 200_000_000)
            await sessionStore.refreshCaffeinate(from: client)
        }
    }

    public func turnOffClosedLid() {
        guard let client = controlClient else { return }
        Task {
            await closedLidStore.forceOff(sessionProvider: client, trigger: .manual)
            try? await Task.sleep(nanoseconds: 200_000_000)
            await sessionStore.refreshCaffeinate(from: client)
        }
    }

    public func turnOffClosedLidAndWait() async {
        guard let client = controlClient else { return }
        await closedLidStore.forceOff(sessionProvider: client, trigger: .manual)
    }

    /// 앱 시작 시 1회 호출. 이전 세션이 비정상 종료로 `pmset disablesleep 1` 을 남겼으면 복원.
    /// controlClient 불필요 — pmset 만 다루므로 bootstrap 전에도 안전하게 실행.
    public func reconcileClosedLidOnLaunch() async {
        guard !didReconcileLaunch else { return }
        didReconcileLaunch = true
        await closedLidStore.reconcileStrandedSleepOnLaunch()
    }

    public func startPreview(for session: TmuxSession) {
        guard let client = controlClient else { return }
        previewSession = session
        previewController.start(session: session, provider: client)
    }

    public func stopPreview() {
        previewController.stop()
        previewSession = nil
    }

    public func runTemplate(_ template: Template) {
        guard let client = controlClient else { return }
        Task {
            do {
                let sessionName = try await templateRunner.run(
                    template: template,
                    via: client,
                    existingSessions: sessionStore.sessions
                )
                sessionStore.apply(error: nil)
                _ = sessionName
            } catch {
                sessionStore.apply(error: L.errorTemplateRunFailed(error.localizedDescription))
            }
        }
    }

    public func openTemplatesFolder() {
        NSWorkspace.shared.open(templateStore.templatesDirectoryURL)
    }

    public func reloadTemplates() {
        templateStore.reload()
    }

    public func registerHotkeys() {
        // ⌘⇧A — Toggle Keep Awake
        hotKeyCenter.register(id: "awake", key: .a, modifiers: [.command, .shift]) { [weak self] in
            self?.toggleAwake()
        }
        // ⌘⇧1~9 — 세션 리스트 n번째 attach (간단 버전: index 순서)
        for (idx, key) in [Key.one, .two, .three, .four, .five, .six, .seven, .eight, .nine].enumerated() {
            hotKeyCenter.register(id: "favorite-\(idx+1)", key: key, modifiers: [.command, .shift]) { [weak self] in
                guard let self else { return }
                let visible = self.sessionStore.userVisibleSessions
                guard idx < visible.count else { return }
                self.attach(visible[idx])
            }
        }
    }
}
