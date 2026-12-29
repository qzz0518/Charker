import A2687Protocol
import A2345Protocol
import AppKit
import CharkerCore
import Combine
import Foundation
import ServiceManagement

/// Main-actor façade over ``ChargerSession`` for the UI layer.
@MainActor
final class AppModel: ObservableObject {
    @Published private(set) var snapshot = SessionSnapshot()
    /// Separate state for the A2345 cloud path. Keeping it out of
    /// `ChargerSession` is intentional: MQTT account telemetry must never look
    /// like a local A2687 BLE notification or inherit its write surface.
    @Published private(set) var a2345Snapshot = A2345ConnectionSnapshot() {
        didSet {
            feedMatter()
            let history = a2345Snapshot.history
            let previous = oldValue.history
            guard history.count != previous.count
                || history.last?.at != previous.last?.at
                || history.first?.at != previous.first?.at else { return }
            a2345PlottedHistory = PowerSample.decimated(history)
        }
    }
    /// Public metadata for every A2345 bound to the signed-in account. The list
    /// stays in memory; only the user's selected serial is persisted.
    @Published private(set) var a2345BoundDevices: [A2345DeviceSummary] = []
    @Published var preferences: Preferences {
        didSet { preferencesChanged(from: oldValue) }
    }
    @Published private(set) var loginItemStatus: SMAppService.Status = .notRegistered
    @Published private(set) var lastActionMessage: String?
    /// Accepted charger-side auto-off commands that have not reached their local
    /// projected deadline. Persistent because the charger keeps counting while
    /// Charker is hidden, disconnected or relaunched.
    @Published private(set) var portShutdownSchedules: [PortShutdownSchedule]
    @Published private(set) var isSigningIn = false
    @Published private(set) var signInError: String?
    @Published private(set) var accountNickname: String?
    @Published private(set) var energyHistory: EnergyHistory
    @Published private(set) var a2345EnergyHistory: EnergyHistory
    @Published private(set) var demoEnergyHistory = EnergyHistory()
    @Published private(set) var energyHistoryWarning: String?
    @Published private(set) var a2345EnergyHistoryWarning: String?
    @Published private(set) var modelScreenArtworks = ModelScreenArtworkStore.loadArtworks()
    @Published private(set) var modelScreenArtworkRevision = 0
    @Published private(set) var modelScreenArtworkError: String?
    /// The 同步屏保 push, as the UI has to see it. See ``CoverPushState``.
    @Published private(set) var coverPush = CoverPushState()
    /// The charging-mode switch, as the settings card has to see it — including
    /// the outcome that is neither success nor failure. See
    /// ``ChargingModeChange``.
    @Published private(set) var chargingModeChange: ChargingModeChange?
    /// One of the five display-setting writes confirmed on firmware v0.0.5.2.
    /// Kept separate from charging mode because its verification deliberately
    /// crosses a reconnect.
    @Published private(set) var chargerSettingChange: ChargerSettingChange?
    /// Custom screens whose pixels have been written into the charger.
    ///
    /// The crop/vignette editor has to know which tier an edit belongs to.
    /// Re-cropping or re-tinting a screen that only dresses the 3D model costs
    /// nothing; doing it to a screen that is already inside the charger leaves
    /// the charger showing the *old* pixels until another push — and every push
    /// spends one of the four device slots, which no command frees. That is a
    /// warning worth showing, and a warning worth *not* showing to someone who
    /// has never pushed anything.
    ///
    /// ``coverPush`` cannot answer the question: it is cleared the moment the
    /// result card is dismissed, while the pixels stay in the charger for good.
    ///
    /// Persisted — the earlier argument for keeping it in memory ("after a
    /// relaunch Charker does not know what is resident") answered a question the
    /// warning never asks. What no BLE command can tell us is whether that copy
    /// is still one of the four covers; only the displayed one can be read back.
    /// The warning claims something else entirely: 「这张我推过，想让充电器跟着改
    /// 就得再推一次，再推就再占一格」— three facts about what *this Mac* did, no
    /// less certain tomorrow than today. Kept in memory the set was empty on the
    /// most ordinary path there is — push today, quit, come back tomorrow to
    /// change the vignette — so the one edit that really does cost a slot was
    /// exactly the edit that got no warning.
    @Published private(set) var coverSyncedSlots: Set<Int> = AppModel.loadCoverSyncedSlots()
    /// The id and hash each slot's last complete push went out under, per
    /// charger, so the screen can be pointed back at that picture with one
    /// `0x021F` instead of a second push that spends another of the four device
    /// slots (#7). Keyed slot → charger (``coverChargerKey``) → reference.
    ///
    /// Only the pixels this Mac sent are here. Pictures the official app pushed
    /// carry cloud ids that only Anker's server lists, and a 160W sign-in keeps
    /// no token to ask it with.
    @Published private(set) var coverPushedReferences: [Int: [String: CoverImageReference]] =
        AppModel.loadCoverPushedReferences()
    @Published var selectedSection: Section = .dashboard {
        didSet {
            guard selectedSection != oldValue else { return }
            preferences.lastSection = selectedSection.rawValue
        }
    }

    /// The overview chart's series, thinned once per publish.
    ///
    /// The plot is roughly 700 pt wide and the history holds 600 readings, so
    /// most marks land within a pixel of their neighbour while Swift Charts
    /// still resolves every one of them — measured at ~20% of the main thread
    /// on a session that had filled the buffer.
    private(set) var plottedHistory: [PowerSample] = []

    /// The A2345 counterpart of ``plottedHistory``, kept in step by
    /// `a2345Snapshot`'s observer so every path that rewrites the history
    /// refreshes it before the publish renders.
    private(set) var a2345PlottedHistory: [PowerSample] = []

    /// True once the dashboard has played its entrance once this app run.
    /// Lives here, not in view @State, so revisiting the tab does not replay it.
    private(set) var dashboardHasEntered = false
    func markDashboardEntered() { dashboardHasEntered = true }

    var selectedModelScreenArtwork: ModelScreenArtworkItem? {
        guard preferences.modelScreenStyle == .custom else { return nil }
        return modelScreenArtworks.first { $0.id == preferences.modelScreenCustomSlot }
    }

    var modelScreenCustomImage: NSImage? {
        selectedModelScreenArtwork?.textureImage
    }

    /// Set by DeviceCommands from `@Environment(\.openWindow)`: the supported
    /// way to materialise a Window scene that SwiftUI has not built.
    var openMainWindowAction: (() -> Void)?
    /// Set by AppDelegate: sizes a freshly opened main window.
    var mainWindowDidOpen: ((NSWindow) -> Void)?
    /// Set before terminating to have the app open itself again.
    var reopensAfterQuit = false

    enum Section: String, CaseIterable, Identifiable, Hashable {
        case dashboard, energy, devices, menuBar, appleHome, advanced, about

        var id: String { rawValue }

        var title: String {
            switch self {
            case .dashboard: return L10n.text("总览")
            case .energy: return L10n.text("能耗记录")
            case .devices: return L10n.text("设备与连接")
            case .menuBar: return L10n.text("菜单栏")
            case .appleHome: return L10n.text("Apple 家庭")
            case .advanced: return L10n.text("高级")
            case .about: return L10n.text("关于")
            }
        }

        var symbol: String {
            switch self {
            case .dashboard: return "bolt.fill"
            case .energy: return "chart.bar.xaxis"
            case .devices: return "antenna.radiowaves.left.and.right"
            case .menuBar: return "menubar.rectangle"
            case .appleHome: return "homekit"
            case .advanced: return "wrench.and.screwdriver"
            case .about: return "info.circle"
            }
        }
    }

    private let store = PreferencesStore()
    private let a2345AuthenticationStore = AnkerKeychainAuthenticationStore()
    private let energyHistoryStore: EnergyHistoryStore
    private let a2345EnergyHistoryStore: EnergyHistoryStore
    private let portShutdownScheduleStore: PortShutdownScheduleStore
    private let fileLog = FileLog()
    private lazy var diagnostics = DiagnosticsLog(mirror: fileLog)
    /// The Apple Home helpers: the whole charger as one accessory, and every
    /// port as one of its own. Lazy only because they write to ``fileLog``.
    private(set) lazy var matter = makeMatterService(logPrefix: "Matter")
    private(set) lazy var matterPorts = makeMatterService(logPrefix: "Matter ports")
    private var matterServices: [MatterService] { [matter, matterPorts] }
    /// The grouped accessory's layout; nil while the helpers should not run.
    /// Both accessories share its port indices.
    private var matterLayout: MatterAccessoryLayout?
    /// The port states last handed to the helpers.
    private var matterStates: [MatterPortState] = []
    private var session: ChargerSession?
    private var a2345DemoTask: Task<Void, Never>?
    private var a2345CloudTask: Task<Void, Never>?
    /// The unattended retry after a cloud failure while Home shows the A2345.
    private var a2345HomeRetryTask: Task<Void, Never>?
    private var a2345StaleTask: Task<Void, Never>?
    private var a2345TelemetryWatchdogTask: Task<Void, Never>?
    private var a2345MQTTSubscriber: A2345MQTTSubscriber?
    private var a2345CloudGeneration = UUID()
    /// Last parser failure written to diagnostics. MQTT wildcard topics can
    /// repeat the same housekeeping payload every second; retaining only its
    /// safe, value-free error shape keeps the bounded log useful.
    private var lastA2345PayloadDiagnostic: String?
    private var hasStoredA2345Authentication = false
    /// A2345 writes waiting for their `0x0ANN` acknowledgement.
    @Published private(set) var a2345PendingWrites: Set<A2345WriteKey> = []
    private var a2345WriteTasks: [A2345WriteKey: Task<Void, Never>] = [:]
    private var a2345WriteLabels: [A2345WriteKey: String?] = [:]
    private var a2345WriteCompletions: [A2345WriteKey: (Bool) -> Void] = [:]
    private var a2345ReadbackTask: Task<Void, Never>?
    /// When the full snapshot was last asked for, so a lost reply is asked for
    /// again while telemetry keeps the session otherwise healthy.
    private var a2345SettingsRequestedAt: Date?
    /// Account-side A2345 data: the laboratory switches, stored custom
    /// charging profiles and clock themes. Nil until loaded.
    @Published private(set) var a2345CloudSettings: A2345CloudSettings?
    @Published private(set) var a2345ChargingModes: [A2345CloudChargingMode]?
    @Published private(set) var a2345Themes: [A2345CloudTheme]?
    @Published private(set) var a2345CustomPictures: [A2345CloudTheme]?
    @Published private(set) var a2345CloudWork: Set<A2345CloudWork> = []
    /// The picture theme the charger is downloading, until it reports back.
    @Published private(set) var a2345ThemeDownload: UInt32?
    private var a2345CloudClient: AnkerCloudClient?
    private var a2345CloudDevice: AnkerBoundDevice?
    private var a2345CloudExtrasTask: Task<Void, Never>?
    private var a2345ThemeDownloadTask: Task<Void, Never>?
    private var updatesTask: Task<Void, Never>?
    private var messageClearTask: Task<Void, Never>?
    private var portShutdownExpiryTasks: [String: Task<Void, Never>] = [:]
    private var energySaveTask: Task<Void, Never>?
    private var lastRecordedEnergyAt: Date?
    /// The running cover push. Held so the card's 取消 can cancel it: the state
    /// machine watches `Task.isCancelled` at every slice boundary, and its own
    /// `cancel()` is not reachable from here — ``ChargerSession/pushCover`` owns
    /// the ``CoverTransferSession`` it builds.
    private var coverPushTask: Task<Void, Never>?
    /// Charge-done alert (#6). One detector: only one charger is read at a time,
    /// and it starts over whenever that changes.
    let chargeDoneNotifier = ChargeDoneNotifier()
    private var chargeDoneDetector = ChargeDoneDetector(threshold: 1, duration: 60)
    private var chargeDoneProduct: ChargerProduct?
    private var lastChargeDoneReadingAt: Date?
    /// Why notifications cannot be shown (turned off in System Settings, or the
    /// request failed); nil when they can.
    @Published private(set) var chargeDoneNotificationProblem: String?
    /// Why the last POST to the user's URL failed; nil after one that worked.
    @Published private(set) var chargeDoneWebhookError: String?
    /// The reference the last push used, so a failed *selection* can be retried
    /// with one cheap frame instead of re-uploading 24 KB of pixels.
    private var lastCoverReference: CoverImageReference?
    /// When the last progress frame was published; see ``noteCoverProgress``.
    private var lastCoverProgressPublish: ContinuousClock.Instant?
    /// Retires the charging-mode note once it has had time to be read. Held so a
    /// second switch is not un-noted by the first one's countdown.
    private var chargingModeClearTask: Task<Void, Never>?
    private var chargerSettingClearTask: Task<Void, Never>?
    private var chargerSettingVerificationTask: Task<Void, Never>?
    private var isRunning = false
    /// From the Mac starting to sleep until it is fully awake again. The
    /// DarkWakes in between, with the lid closed, still count as asleep.
    @Published private var isAsleep = false
    private var sleepObserver: AnyCancellable?
    private var isApplyingLoginItem = false
    /// When demo mode hands back to a first-time real-device session, open that
    /// new session as a picker instead of letting it auto-attach to whichever
    /// matching advertisement happens to arrive first.
    private var browseAfterNextSessionBuild = false
    /// Chargers forgotten during this run. A snapshot already queued behind the
    /// forget can still report one of them reaching `.monitoring`; without this
    /// it would be saved straight back. Picking it again lifts the block.
    private var forgottenChargers: Set<UUID> = []
    /// The last real charger any snapshot named. Compared against instead of
    /// the previous snapshot because forgetting the charger in use passes
    /// through a snapshot that names none: home → nil → office is a change too.
    private var lastChargerID: UUID?
    /// When the current connection reached `.monitoring`. Survives short
    /// reconnects; cleared when the session starts over from scratch.
    private(set) var connectedAt: Date?

    init() {
        let energyHistoryStore = EnergyHistoryStore()
        let a2345EnergyHistoryStore = EnergyHistoryStore(
            url: EnergyHistoryStore.defaultURL().map {
                $0.deletingLastPathComponent()
                    .appendingPathComponent("energy-history-a2345-v1.json")
            }
        )
        let portShutdownScheduleStore = PortShutdownScheduleStore()
        let historyLoad = energyHistoryStore.load()
        let a2345HistoryLoad = a2345EnergyHistoryStore.load()
        self.energyHistoryStore = energyHistoryStore
        self.a2345EnergyHistoryStore = a2345EnergyHistoryStore
        self.portShutdownScheduleStore = portShutdownScheduleStore
        energyHistory = historyLoad.history
        a2345EnergyHistory = a2345HistoryLoad.history
        energyHistoryWarning = historyLoad.warning
        a2345EnergyHistoryWarning = a2345HistoryLoad.warning
        portShutdownSchedules = portShutdownScheduleStore.load()
        preferences = store.load()
        if preferences.modelScreenStyle == .custom,
           !modelScreenArtworks.contains(where: {
               $0.id == preferences.modelScreenCustomSlot
           }) {
            if let first = modelScreenArtworks.first {
                preferences.modelScreenCustomSlot = first.id
            } else {
                preferences.modelScreenStyle = .ankerPrime
            }
        }
        selectedSection = Section(rawValue: preferences.lastSection) ?? .dashboard
        diagnostics.captureRawPayloads = preferences.captureRawPayloads
        loginItemStatus = SMAppService.mainApp.status
        applyAppearance()
    }

    /// Forces the whole app (windows and popover alike) into the chosen
    /// appearance; "system" hands control back to macOS.
    private func applyAppearance() {
        switch preferences.appearance {
        case "light": NSApp.appearance = NSAppearance(named: .aqua)
        case "dark": NSApp.appearance = NSAppearance(named: .darkAqua)
        default: NSApp.appearance = nil
        }
    }

    /// True while the main window is open, minimized included. Set by AppDelegate.
    var mainWindowIsOpen = false {
        didSet {
            guard mainWindowIsOpen != oldValue else { return }
            applyActivationPolicy()
            mainWindowIsOpenDidChange?(mainWindowIsOpen)
        }
    }
    var mainWindowIsOpenDidChange: ((Bool) -> Void)?

    /// True while the main window's interface and native render caches are
    /// released after it has stayed closed for a minute. The menu bar and the
    /// charger session keep running; reopening the window rebuilds its page.
    @Published private(set) var isLightweightMode = false

    func enterLightweightMode() {
        guard !isLightweightMode else { return }
        isLightweightMode = true
    }

    func exitLightweightMode() {
        guard isLightweightMode else { return }
        isLightweightMode = false
    }

    /// With the Dock icon off Charker is an accessory app, and macOS leaves an
    /// accessory app's windows out of Stage Manager, ⌘Tab and full screen, so
    /// the icon still shows while the main window is open and goes once it
    /// closes. Turning accessory while a window is in full screen strands it
    /// there: AppKit marks it full-screen-none, and the green button, 退出全屏幕
    /// and ⌃⌘F stop working until the app quits. That switch waits for the
    /// window to leave full screen.
    private func applyActivationPolicy() {
        policyAfterFullScreenExit = nil
        let regular = preferences.showDockIcon || mainWindowIsOpen
        if !regular,
           let window = NSApp.windows.first(where: {
               $0.identifier?.rawValue.hasPrefix(AppDelegate.mainWindowID) == true
                   && $0.styleMask.contains(.fullScreen)
           }) {
            policyAfterFullScreenExit = NotificationCenter.default
                .publisher(for: NSWindow.didExitFullScreenNotification, object: window)
                .first()
                .sink { [weak self] _ in self?.applyActivationPolicy() }
            if window.isVisible { window.toggleFullScreen(nil) }
            return
        }
        let policy: NSApplication.ActivationPolicy = regular ? .regular : .accessory
        if NSApp.activationPolicy() != policy { NSApp.setActivationPolicy(policy) }
    }
    private var policyAfterFullScreenExit: AnyCancellable?

    // MARK: - Lifecycle

    func start() {
        guard !isRunning else { return }
        isRunning = true
        observeSleep()
        refreshPortShutdownSchedules()
        if preferences.initialSetupCompleted {
            buildSession()
        }
        reconcileMatter()
    }

    private func observeSleep() {
        let center = NSWorkspace.shared.notificationCenter
        sleepObserver = center.publisher(for: NSWorkspace.willSleepNotification).map { _ in true }
            .merge(with: center.publisher(for: NSWorkspace.didWakeNotification).map { _ in false })
            .sink { [weak self] in self?.setAsleep($0) }
    }

    /// The 160W's reports keep waking a sleeping Mac (issue #10). The A2345's
    /// come over the network every few seconds, which very likely does the
    /// same, so both are let go of until the Mac is awake.
    private func setAsleep(_ asleep: Bool) {
        guard asleep != isAsleep else { return }
        isAsleep = asleep
        diagnostics.record("POWER", asleep ? "sleep: letting go of the charger" : "awake: reconnecting")
        guard asleep else {
            // The cloud loop picks up by itself now that `isAsleep` is clear.
            Task { await session?.setAsleep(false) }
            return
        }
        a2345MQTTSubscriber?.stop()
        guard let session else { return }
        // The Mac sleeps on as soon as this returns, so wait for the link to
        // be let go of. Detached: this thread is the one waiting.
        let released = DispatchSemaphore(value: 0)
        Task.detached(priority: .userInitiated) {
            await session.setAsleep(true)
            released.signal()
        }
        _ = released.wait(timeout: .now() + 1)
    }

    func stop() {
        isRunning = false
        reconcileMatter()
        finishEnergyObservation()
        a2345DemoTask?.cancel()
        a2345DemoTask = nil
        stopA2345Cloud()
        // A push outlives the session it was writing through otherwise: the task
        // holds the actor strongly and would keep pumping slices into a stopped
        // link for another minute.
        coverPushTask?.cancel()
        noteChargingModeChange(nil, clearAfter: nil)
        noteChargerSettingChange(nil, clearAfter: nil)
        updatesTask?.cancel()
        updatesTask = nil
        let session = self.session
        self.session = nil
        Task { await session?.stop() }
    }

    /// Awaited teardown for app termination: gives the BLE goodbye a real chance
    /// to run (the charger stops advertising while a link lingers), capped so
    /// quitting can never hang.
    func shutdown() async {
        isRunning = false
        matterLayout = nil
        // Runs beside the BLE goodbye: a helper exits on its own once its
        // stdin closes, and waiting for it frees its UDP port before we go.
        let matterStopped = Task { [matterServices] in
            await withTaskGroup(of: Void.self) { group in
                for service in matterServices {
                    group.addTask { await service.shutdown() }
                }
            }
        }
        finishEnergyObservation()
        a2345DemoTask?.cancel()
        a2345DemoTask = nil
        stopA2345Cloud()
        coverPushTask?.cancel()
        updatesTask?.cancel()
        updatesTask = nil
        let session = self.session
        self.session = nil
        if let session {
            await withTaskGroup(of: Void.self) { group in
                group.addTask { await session.stop() }
                group.addTask { try? await Task.sleep(for: .seconds(1.5)) }
                await group.next()
                group.cancelAll()
            }
        }
        await matterStopped.value
    }

    func reconnect() {
        setActionMessage(nil)
        if usesA2345 {
            retryA2345Connection()
            return
        }
        guard let session else { return }
        Task { await session.reconnectNow() }
    }

    /// Whether this install has a real charger it can reconnect to quickly.
    /// The simulated peripheral is deliberately never stored here.
    var hasRememberedCharger: Bool {
        activeProduct == .a2345
            ? hasStoredA2345Authentication
            : !preferences.savedChargers.isEmpty || store.peripheralID != nil
    }

    /// A fresh install cannot infer either the product or the desired data
    /// source. RootView keeps the normal dashboard out of the way until both
    /// choices have been made once; remembered users migrate past this state.
    var needsInitialSetup: Bool { !preferences.initialSetupCompleted || needsA2687Account }

    /// The 160W keeps a link only with the account it is bound to: without
    /// that id it drops the connection about once a minute, so the real
    /// charger waits until the id is in (InitialSetupView's account step).
    var needsA2687Account: Bool {
        preferences.initialSetupCompleted && !preferences.demoMode
            && activeProduct == .a2687 && !hasA2687Account
    }

    var hasA2687Account: Bool { Self.effectiveOwnerID(preferences.ownerUserID) != nil }

    var activeProduct: ChargerProduct { Self.product(for: preferences) }

    nonisolated static func product(for preferences: Preferences) -> ChargerProduct {
        if preferences.demoMode { return preferences.demoProduct }
        return preferences.connectionMode == "cloud" ? .a2345 : .a2687
    }

    var usesA2345: Bool { activeProduct == .a2345 }

    /// The A2345 broker provides a PEM certificate and matching RSA key. Both
    /// are converted to a Security identity in memory and released when the
    /// subscriber stops; nothing is imported into the user's Keychain.
    var supportsA2345Cloud: Bool {
        A2345MQTTSubscriber.supportsMemoryOnlyClientIdentity
    }

    /// One source of truth for every reconnect affordance. A remembered token
    /// alone is not sufficient during an in-flight attempt or in demo mode;
    /// advertising Retry in those states only starts a duplicate generation.
    var canRetryA2345: Bool {
        usesA2345
            && supportsA2345Cloud
            && hasStoredA2345Authentication
            && !preferences.demoMode
            && !a2345Snapshot.phase.isBusy
            && a2345Snapshot.phase != .waitingForTelemetry
            && !isSigningIn
            && hasRetryableA2345DeviceSelection
    }

    private var hasRetryableA2345DeviceSelection: Bool {
        a2345BoundDevices.count <= 1 || a2345BoundDevices.contains {
            $0.serialNumber == preferences.a2345SelectedSerial
        }
    }

    var activeDisplayName: String? {
        if usesA2345 { return a2345Snapshot.displayName }
        // Only once the session knows this charger: while it is still waiting
        // for any saved charger to show up, naming the last one would claim a
        // connection that does not exist.
        return snapshot.displayName.map { currentChargerNickname ?? $0 }
    }

    // MARK: - Saved chargers

    /// The saved charger the session is on or waiting for. Nil in demo mode:
    /// the simulator is never saved.
    var currentSavedCharger: SavedCharger? {
        guard !preferences.demoMode else { return nil }
        return preferences.savedChargers.charger(snapshot.peripheralID)
    }

    /// The name the user gave the charger on screen, if any.
    var currentChargerNickname: String? {
        guard let nickname = currentSavedCharger?.nickname, !nickname.isEmpty else { return nil }
        return nickname
    }

    /// Saved chargers in the order the list shows them: most recently used first.
    var savedChargersInUseOrder: [SavedCharger] {
        preferences.savedChargers.reconnectOrder.compactMap {
            preferences.savedChargers.charger($0)
        }
    }

    /// Why moving to another charger has to wait, or nil when it can happen now.
    /// Each of these is a write whose outcome is only knowable on the charger
    /// that received it; switching mid-way would strand it or, worse, finish it
    /// against the other charger.
    var chargerSwitchBlocker: String? {
        if coverPush.isRunning { return L10n.text("正在推送屏保，完成后再切换") }
        if isChangingChargerSetting { return L10n.text("正在写入设备设置，完成后再切换") }
        if chargingModeChange?.outcome == .sending { return L10n.text("正在切换充电模式，完成后再切换") }
        return nil
    }

    func renameCharger(_ id: UUID, to nickname: String) {
        var chargers = preferences.savedChargers
        chargers.rename(id, to: nickname)
        guard chargers != preferences.savedChargers else { return }
        preferences.savedChargers = chargers
    }

    /// Removes a saved charger. When it is the one in use, the session lets it
    /// go and carries on with the others — or starts listing nearby devices
    /// when it was the last. Energy history, port nicknames and the account id
    /// stay; the binding in the official app is untouched.
    func forgetCharger(_ id: UUID) {
        if id == snapshot.peripheralID, let blocker = chargerSwitchBlocker {
            setActionMessage(blocker)
            return
        }
        setActionMessage(nil)
        forgottenChargers.insert(id)
        if store.peripheralID == id { store.peripheralID = nil }
        var chargers = preferences.savedChargers
        chargers.forget(id)
        if chargers != preferences.savedChargers {
            preferences.savedChargers = chargers
        }
        let schedules = portShutdownSchedules.filter { $0.peripheralID != id }
        if schedules.count != portShutdownSchedules.count {
            portShutdownSchedules = schedules
            portShutdownScheduleStore.save(schedules, activeAt: Date())
        }
        Task { await session?.forget(id) }
    }

    /// Lets go of the current charger and scans, so a new one can be picked
    /// from the list and saved beside the others.
    func beginAddingCharger() {
        setActionMessage(nil)
        Task { await session?.browseForNewCharger() }
    }

    /// Leaves the add-charger scan without picking anything: the charger it let
    /// go of first, then whichever saved charger is in range.
    func cancelAddingCharger() {
        Task { await session?.cancelBrowseForNewCharger() }
    }

    var activeStatusLabel: String {
        guard usesA2345 else { return snapshot.statusLabel }
        if a2345Snapshot.isDemo { return L10n.text("模拟设备") }
        switch a2345Snapshot.phase {
        case .failed, .reconnecting:
            return a2345Snapshot.phase.shortLabel
        default:
            break
        }
        if a2345Snapshot.phase == .monitoring, a2345Snapshot.isStale {
            return L10n.text("数据已陈旧")
        }
        return a2345Snapshot.phase.shortLabel
    }

    var activeStatusDetail: String {
        guard usesA2345 else { return snapshot.statusDetail }
        if a2345Snapshot.isDemo {
            return L10n.text("模拟数据")
        }
        switch a2345Snapshot.phase {
        case .failed, .reconnecting:
            return a2345Snapshot.phase.detail
        default:
            break
        }
        if a2345Snapshot.phase == .monitoring, a2345Snapshot.isStale {
            return L10n.text("超过 15 秒没有收到新数据，当前显示最后一次读数")
        }
        return a2345Snapshot.phase.detail
    }

    var activeIsLive: Bool {
        usesA2345 ? a2345Snapshot.hasFreshTelemetry : snapshot.phase.isLive
    }

    var activeIsStale: Bool {
        usesA2345 ? a2345Snapshot.isStale : snapshot.isStale
    }

    var activeTotalPower: Double? {
        usesA2345 ? a2345Snapshot.totalPower : snapshot.totalPower
    }

    var activeReading: ChargerReading? {
        if usesA2345 { return a2345Snapshot.reading }
        return snapshot.telemetry.map(ChargerReading.init(a2687:))
    }

    var activePowerHistory: [PowerSample] {
        usesA2345 ? a2345Snapshot.history : snapshot.history
    }

    /// Makes discovery an explicit destination. Entering the picker also turns
    /// off transport auto-connect, so a first-time user chooses the charger
    /// rather than silently taking the first matching device in a busy room.
    func openDevicePicker() {
        guard !preferences.demoMode else {
            exitDemoMode()
            return
        }
        selectedSection = .devices
        browse()
    }

    func useBluetoothConnection() {
        var updated = preferences
        updated.initialSetupCompleted = true
        updated.demoMode = false
        updated.connectionMode = "bluetooth"
        preferences = updated
        selectedSection = .devices
        browse()
    }

    func useA2345CloudConnection() {
        let wasAlreadySelected = preferences.initialSetupCompleted
            && !preferences.demoMode
            && preferences.connectionMode == "cloud"
        var updated = preferences
        updated.initialSetupCompleted = true
        updated.demoMode = false
        updated.connectionMode = "cloud"
        preferences = updated
        selectedSection = .devices
        if wasAlreadySelected, isRunning { startA2345Cloud() }
    }

    func retryA2345Connection() {
        guard supportsA2345Cloud,
              hasStoredA2345Authentication,
              !preferences.demoMode,
              !a2345Snapshot.phase.isBusy,
              a2345Snapshot.phase != .waitingForTelemetry,
              !isSigningIn,
              hasRetryableA2345DeviceSelection else { return }
        if preferences.connectionMode != "cloud" {
            useA2345CloudConnection()
        } else {
            startA2345Cloud()
        }
    }

    func selectA2345Device(serialNumber: String) {
        guard supportsA2345Cloud,
              hasStoredA2345Authentication,
              !preferences.demoMode,
              !a2345Snapshot.phase.isBusy,
              a2345BoundDevices.contains(where: { $0.serialNumber == serialNumber })
        else { return }
        guard preferences.a2345SelectedSerial != serialNumber else { return }
        if let blocker = a2345SwitchBlocker {
            setActionMessage(blocker)
            return
        }
        // Never integrate the first sample from device B across the last
        // sample from device A. Finish and persist A's active segment at the
        // exact selection boundary before starting B's subscription.
        finishA2345EnergyObservation()
        preferences.a2345SelectedSerial = serialNumber
        startA2345Cloud()
    }

    func forgetA2345Account() {
        do {
            try a2345AuthenticationStore.delete()
        } catch {
            // Keep the current subscription alive when Keychain refuses the
            // deletion. Otherwise the last live reading would remain on
            // screen after its only producer had already been stopped.
            setActionMessage(L10n.format("无法删除钥匙串令牌：%@", error.localizedDescription))
            return
        }
        finishA2345EnergyObservation()
        stopA2345Cloud()
        hasStoredA2345Authentication = false
        accountNickname = nil
        a2345BoundDevices = []
        a2345Snapshot = A2345ConnectionSnapshot()
        selectedSection = .devices
        setActionMessage(L10n.text("已退出 A2345 云端连接"))
    }

    /// Starts the existing protocol simulator as a first-class product mode.
    /// Its energy history and peripheral identity are already isolated from the
    /// real charger; the navigation here only makes that boundary discoverable.
    func enterDemoMode(product: ChargerProduct = .a2687) {
        guard !preferences.demoMode
                || preferences.demoProduct != product
                || !preferences.initialSetupCompleted else {
            selectedSection = .dashboard
            return
        }
        var updated = preferences
        updated.initialSetupCompleted = true
        updated.demoProduct = product
        updated.demoMode = true
        preferences = updated
        selectedSection = .dashboard
    }

    /// Returns to the product-level chooser. Both connection pages share this
    /// escape hatch instead of growing separate cross-product button rows.
    func restartInitialSetup() {
        setActionMessage(nil)
        var updated = preferences
        updated.initialSetupCompleted = false
        preferences = updated
        selectedSection = .dashboard
    }

    /// Leaves the simulator and returns to the real-device connection flow.
    /// A remembered charger keeps its normal fast reconnect; a new user lands
    /// in manual browsing so the page and radio remain in sync.
    func exitDemoMode() {
        guard preferences.demoMode else {
            openDevicePicker()
            return
        }
        browseAfterNextSessionBuild = !hasRememberedCharger
        var updated = preferences
        updated.demoMode = false
        preferences = updated
        selectedSection = .devices
    }

    /// Scans without auto-connecting so the picker can show everything nearby.
    func browse() {
        Task { await session?.browse() }
    }

    /// Connects to one charger — a pick from the nearby list or a switch
    /// between saved chargers. Every other device is let go first.
    func connect(to identifier: UUID) {
        // Already on it: re-picking the live charger must not drop its link.
        if identifier == snapshot.peripheralID {
            switch snapshot.phase {
            case .monitoring, .negotiating: return
            default: break
            }
        }
        if let blocker = chargerSwitchBlocker, identifier != snapshot.peripheralID {
            setActionMessage(blocker)
            return
        }
        setActionMessage(nil)
        forgottenChargers.remove(identifier)
        Task { await session?.connect(to: identifier) }
    }

    private func buildSession() {
        if session != nil || a2345DemoTask != nil || a2345CloudTask != nil {
            finishEnergyObservation()
        }
        // Toggling demo mode or the owner id rebuilds the session under a
        // running push. Stop it here rather than letting it discover the swap
        // as an acknowledgement timeout twenty slices later.
        coverPushTask?.cancel()
        // A note left over from the previous link describes a charger this
        // session may not even be talking to — and 「重新连接后再看这一行」 is
        // about to be answered by the reconnect happening right here.
        noteChargingModeChange(nil, clearAfter: nil)
        noteChargerSettingChange(nil, clearAfter: nil)
        updatesTask?.cancel()
        a2345DemoTask?.cancel()
        a2345DemoTask = nil
        stopA2345Cloud()
        let previous = session
        session = nil
        Task { await previous?.stop() }
        connectedAt = nil
        lastRecordedEnergyAt = nil
        if preferences.demoMode {
            demoEnergyHistory = Self.makeDemoEnergyHistory(product: preferences.demoProduct)
        }

        // Product and route are deliberately unknown on a fresh install. Do
        // not scan Bluetooth or touch the cloud until the user makes both
        // choices in InitialSetupView, nor reach the 160W without its account.
        guard preferences.initialSetupCompleted, !needsA2687Account else { return }

        if preferences.demoMode, preferences.demoProduct == .a2345 {
            startA2345Demo()
            return
        }

        if !preferences.demoMode, preferences.connectionMode == "cloud" {
            startA2345Cloud()
            return
        }

        let browseAfterStart = browseAfterNextSessionBuild
        browseAfterNextSessionBuild = false

        var configuration = SessionConfiguration(clientID: store.clientID())
        // Simulator writes cannot affect hardware, so its port controls are
        // available immediately. Real-device writes still require the user's
        // explicit opt-in and retain every existing safety confirmation.
        configuration.writesEnabled = preferences.demoMode || preferences.writesEnabled
        configuration.ownerUserID = Self.effectiveOwnerID(preferences.ownerUserID)
        configuration.pollInterval = .seconds(max(3, preferences.pollSeconds))
        let saved = preferences.savedChargers.reconnectOrder
        configuration.rememberedPeripherals = preferences.demoMode ? [] : saved

        let transport: ChargerTransport
        if preferences.demoMode {
            // The review fixture starts in the same readable display state as
            // the verified hardware so every reversible screen control can be
            // explored, not just the animated wattage dashboard.
            let device = MockA2687Device()
            device.firmwareVersion = "v0.0.5.2"
            device.screenTimeout = .oneMinute
            device.screenBrightness = 70
            device.screenOrientation = .up
            device.gyroscopeEnabled = true
            device.chargingMode = .standard
            transport = MockChargerTransport(device: device, lively: true)
        } else {
            transport = CoreBluetoothTransport(fileLog: fileLog)
        }

        let session = ChargerSession(
            transport: transport, configuration: configuration, diagnostics: diagnostics
        )
        self.session = session

        let preferred = preferences.demoMode ? nil : (store.peripheralID ?? saved.first)
        // A remembered charger is safe to reconnect automatically. With no
        // remembered identity, discovery stays a picker: auto-attaching the
        // first plausible advertisement makes the onboarding vanish and can
        // select the wrong charger in a room containing several of them.
        let shouldBrowseAfterStart = browseAfterStart
            || (!preferences.demoMode && preferred == nil)
        updatesTask = Task { [weak self] in
            for await snapshot in await session.updates() {
                guard let self else { return }
                self.apply(snapshot)
            }
        }
        Task {
            await session.start(
                preferred: preferred,
                autoConnect: !shouldBrowseAfterStart
            )
        }
    }

    private func apply(_ snapshot: SessionSnapshot) {
        let previous = self.snapshot
        // Checked before the energy ledger sees the new snapshot, so the first
        // reading from the office charger opens its own segment instead of
        // being integrated against the last one from home.
        if !snapshot.isDemo, let id = snapshot.peripheralID {
            if let old = lastChargerID, old != id { chargerChanged() }
            lastChargerID = id
        }
        recordEnergy(from: snapshot)
        if preferences.chargeDoneAlertEnabled, !snapshot.isDemo, let telemetry = snapshot.telemetry {
            checkChargeDone(ChargerReading(a2687: telemetry))
        }
        // Derived before the publish so the render that the publish triggers
        // already sees the matching series. Deliberately not @Published: it
        // changes exactly when `snapshot` does, and a second published property
        // would only double the invalidation.
        plottedHistory = PowerSample.decimated(snapshot.history)
        self.snapshot = snapshot
        feedMatter()
        switch snapshot.phase {
        case .monitoring:
            if connectedAt == nil { connectedAt = Date() }
        case .reconnecting, .connecting, .negotiating:
            // A blip, not a new session: the retry ladder runs
            // .reconnecting → .connecting → .negotiating, and the clock must
            // survive the whole chain. buildSession() clears it for real restarts.
            //
            break
        case .idle, .scanning, .failed, .bluetoothUnavailable:
            connectedAt = nil
        }
        // Mirrors the session, nil included: a forgotten charger must not be
        // written back by the next publish. The idle snapshot a fresh session
        // yields before `start()` says nothing yet and is skipped.
        if !preferences.demoMode, snapshot.phase != .idle, store.peripheralID != snapshot.peripheralID {
            store.peripheralID = snapshot.peripheralID
        }
        // Saved only once it has actually worked: a device picked by mistake,
        // or one that refuses the handshake, does not join the list.
        if !preferences.demoMode, snapshot.phase == .monitoring, previous.phase != .monitoring,
           let id = snapshot.peripheralID, !forgottenChargers.contains(id) {
            var chargers = preferences.savedChargers
            chargers.recordConnection(
                id: id, serialNumber: snapshot.deviceInfo.serialNumber, at: Date()
            )
            if chargers != preferences.savedChargers {
                preferences.savedChargers = chargers
            }
        }
        retireChargingModeNoteIfAnswered(snapshot)
        resolveChargerSettingChange(with: snapshot)
    }

    /// The session moved to a different charger: a saved one came into range,
    /// or the user switched. What this model holds about "the charger on
    /// screen" belonged to the previous one.
    private func chargerChanged() {
        energySaveTask?.cancel()
        energySaveTask = nil
        energyHistory.finishCurrentSession()
        saveEnergyHistory()
        lastRecordedEnergyAt = nil
        connectedAt = nil
        chargeDoneDetector.reset()
        // A push still running was writing into the other charger's slots.
        coverPushTask?.cancel()
        lastCoverReference = nil
        // A finished push's card describes the other charger's screen. A
        // running one is cancelled above and closes its own card.
        if !coverPush.isRunning { coverPush = CoverPushState() }
        // Both notes describe a write to the previous charger; resolving them
        // against this one's read-back would report the wrong outcome.
        noteChargingModeChange(nil, clearAfter: nil)
        noteChargerSettingChange(nil, clearAfter: nil)
    }

    private func startA2345Demo() {
        a2345BoundDevices = []
        var initial = A2345ConnectionSnapshot()
        initial.phase = .monitoring
        initial.device = A2345DeviceSummary(
            serialNumber: "A2345-DEMO",
            name: ChargerProduct.a2345.displayName,
            firmwareVersion: "2.1.1.6",
            isWiFiOnline: true
        )
        initial.isDemo = true
        initial.settings = .demo
        a2345Snapshot = initial
        a2345CloudSettings = A2345CloudSettings(
            customModeEnabled: true, maxCompatibility: false, deviceIdentification: true
        )
        a2345ChargingModes = [
            {
                var mode = A2345CloudChargingMode.template(number: 1, name: L10n.text("办公桌"), mainland: false)
                mode.id = 1
                return mode
            }(),
        ]
        a2345Themes = []
        a2345CustomPictures = []

        a2345DemoTask = Task { [weak self] in
            var tick = 0
            while !Task.isCancelled {
                guard let self else { return }
                let now = Date()
                let reading = Self.makeA2345DemoReading(
                    tick: tick, at: now, settings: self.a2345Snapshot.settings
                )
                var next = self.a2345Snapshot
                // The simulated charger runs its countdowns too.
                if var settings = next.settings {
                    for group in A2345PortGroup.allCases where next.countdownRemaining(group, at: now) == 0 {
                        settings.apply(.portOutput(group, isOn: false))
                    }
                    next.settings = settings
                }
                next.phase = .monitoring
                next.reading = reading
                next.isStale = false
                next.history.append(PowerSample(
                    at: now,
                    total: reading.totalPower,
                    perPort: reading.orderedPortPower
                ))
                if next.history.count > 600 { next.history.removeFirst(next.history.count - 600) }
                self.applyA2345(next)
                tick += 1
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    private static func makeA2345DemoReading(
        tick: Int,
        at date: Date,
        settings: A2345DeviceSettings?
    ) -> ChargerReading {
        let t = Double(tick) * 2
        let rawPowers: [Double] = [
            68 + 8 * sin(t / 13),
            36 + 5 * sin(t / 9 + 0.8),
            18 + 3 * sin(t / 7 + 1.7),
            tick % 42 < 28 ? 9 + 2 * sin(t / 5) : 0,
            tick % 30 < 18 ? 5.4 : 0,
            tick % 54 < 12 ? 7.5 : 0,
        ]
        let switchedOn: [Bool] = A2345Port.allCases.map {
            settings?.portControls[A2345PortGroup(port: $0)]?.isOn ?? true
        }
        let powers = rawPowers.enumerated().map { index, power in
            switchedOn[index] ? Swift.max(0, power) : 0
        }
        var readings: [ChargerPortReading] = []
        readings.reserveCapacity(ChargerProduct.a2345.ports.count)
        for (index, port) in ChargerProduct.a2345.ports.enumerated() {
            let power = powers[index]
            let voltage: Double = power > 0 ? (index < 4 ? 20 : 5) : 0
            let hasIdentity = index < 3 && power > 0
            readings.append(ChargerPortReading(
                port: port,
                statusCode: power > 0 ? 1 : 0,
                voltage: voltage,
                current: voltage > 0 ? power / voltage : 0,
                power: power,
                usbVendorID: hasIdentity ? UInt16(0x05AC) : nil,
                usbProductID: hasIdentity ? UInt16(0x7309 + index) : nil
            ))
        }
        return ChargerReading(product: .a2345, ports: readings, receivedAt: date)
    }

    private func applyA2345(_ next: A2345ConnectionSnapshot) {
        guard next.reading?.receivedAt != a2345Snapshot.reading?.receivedAt else {
            a2345Snapshot = next
            return
        }
        if let sample = next.history.last {
            let measurement = EnergyMeasurement(
                at: sample.at,
                totalWatts: sample.total,
                perPortWatts: sample.perPort
            )
            if next.isDemo {
                demoEnergyHistory.record(measurement)
            } else {
                a2345EnergyHistory.record(measurement)
                scheduleEnergySave()
            }
        }
        if preferences.chargeDoneAlertEnabled, !next.isDemo, let reading = next.reading {
            checkChargeDone(reading)
        }
        a2345Snapshot = next
    }

    // MARK: - A2345 cloud connection

    /// Starts the account-scoped A2345 session. This path never enters
    /// ``ChargerSession``: that actor owns a local BLE transport, while the
    /// A2345 connection is an Anker-cloud MQTT subscription whose only outbound
    /// messages are allowlisted ``A2345Command`` values.
    private func startA2345Cloud() {
        stopA2345Cloud()
        guard isRunning,
              !preferences.demoMode,
              preferences.connectionMode == "cloud" else { return }
        var next = a2345Snapshot.isDemo ? A2345ConnectionSnapshot() : a2345Snapshot
        next.isDemo = false
        // A cloud reconnect must earn freshness again. Keeping the old graph
        // while clearing its stale badge makes cached watts look live during a
        // failed reconnect, so transient telemetry is discarded here. Durable
        // energy sessions live in the per-product history store and are not
        // affected.
        next.reading = nil
        next.history = []
        next.isStale = false
        next.warning = nil
        next.settings = nil
        next.countdownReportedAt = [:]
        next.phase = .loadingDevices
        a2345Snapshot = next
        lastA2345PayloadDiagnostic = nil
        diagnostics.record("MQTT", "starting A2345 cloud session")

        let generation = UUID()
        a2345CloudGeneration = generation
        let authenticationStore = a2345AuthenticationStore
        a2345CloudTask = Task { [weak self] in
            let loadResult = await Self.loadA2345Authentication(
                from: authenticationStore
            )
            guard let self, self.isCurrentA2345Cloud(generation) else { return }

            let authentication: AnkerAuthentication
            switch loadResult {
            case .success(nil):
                self.hasStoredA2345Authentication = false
                self.finishA2345EnergyObservation()
                self.a2345Snapshot = A2345ConnectionSnapshot()
                return

            case .success(let stored?):
                guard stored.isValid() else {
                    self.hasStoredA2345Authentication = false
                    self.accountNickname = nil
                    try? self.a2345AuthenticationStore.delete()
                    self.failA2345Cloud(
                        L10n.text("Anker 登录已过期，请重新登录。"),
                        resetSnapshot: true
                    )
                    return
                }
                authentication = stored
                self.hasStoredA2345Authentication = true
                self.accountNickname = stored.account.nickname

            case .failure(let error):
                self.hasStoredA2345Authentication = false
                self.failA2345Cloud(error.localizedDescription, resetSnapshot: true)
                return
            }

            await self.runA2345Cloud(
                authentication: authentication,
                generation: generation
            )
        }
    }

    /// Keychain access can legitimately wait while the login keychain is
    /// locked. Never perform that synchronous Security.framework call on the
    /// main actor: the connection page must remain visible and cancellable even
    /// when macOS cannot release the stored token yet.
    private nonisolated static func loadA2345Authentication(
        from store: AnkerKeychainAuthenticationStore
    ) async -> Result<AnkerAuthentication?, AnkerCredentialStoreError> {
        await Task.detached(priority: .userInitiated) {
            do {
                return .success(try store.load())
            } catch let error as AnkerCredentialStoreError {
                return .failure(error)
            } catch {
                return .failure(.malformedRecord)
            }
        }.value
    }

    private func stopA2345Cloud() {
        a2345CloudGeneration = UUID()
        a2345CloudTask?.cancel()
        a2345CloudTask = nil
        a2345HomeRetryTask?.cancel()
        a2345HomeRetryTask = nil
        cancelA2345Writes()
        a2345StaleTask?.cancel()
        a2345StaleTask = nil
        a2345TelemetryWatchdogTask?.cancel()
        a2345TelemetryWatchdogTask = nil
        a2345MQTTSubscriber?.stop()
        a2345MQTTSubscriber = nil
        a2345BoundDevices = []
        a2345CloudExtrasTask?.cancel()
        a2345CloudExtrasTask = nil
        a2345ThemeDownloadTask?.cancel()
        a2345ThemeDownloadTask = nil
        a2345ThemeDownload = nil
        a2345CloudClient = nil
        a2345CloudDevice = nil
        a2345CloudSettings = nil
        a2345ChargingModes = nil
        a2345Themes = nil
        a2345CustomPictures = nil
        if !a2345CloudWork.isEmpty { a2345CloudWork = [] }
    }

    private func runA2345Cloud(
        authentication: AnkerAuthentication,
        generation: UUID
    ) async {
        let client = AnkerCloudClient(authentication: authentication)
        let devices: [AnkerBoundDevice]
        do {
            devices = try await client.boundDevices(productCode: "A2345")
        } catch is CancellationError {
            return
        } catch let error as AnkerCloudError where error == .expiredAuthentication {
            guard isCurrentA2345Cloud(generation) else { return }
            hasStoredA2345Authentication = false
            accountNickname = nil
            a2345BoundDevices = []
            try? a2345AuthenticationStore.delete()
            failA2345Cloud(error.localizedDescription, resetSnapshot: true)
            return
        } catch {
            guard isCurrentA2345Cloud(generation) else { return }
            failA2345Cloud(error.localizedDescription)
            return
        }

        guard isCurrentA2345Cloud(generation) else { return }
        let sortedDevices = devices.sorted(by: { $0.deviceSerial < $1.deviceSerial })
        diagnostics.record("MQTT", "bound A2345 device count=\(sortedDevices.count)")
        a2345BoundDevices = sortedDevices.map {
            A2345DeviceSummary(
                serialNumber: $0.deviceSerial,
                name: $0.displayName,
                firmwareVersion: $0.softwareVersion,
                isWiFiOnline: $0.wifiOnline
            )
        }
        guard let firstDevice = sortedDevices.first else {
            failA2345Cloud(
                L10n.text("这个账号下没有找到已绑定的 A2345。请先在官方 Anker App 中完成绑定与 Wi-Fi 配网。"),
                resetSnapshot: true
            )
            return
        }

        let selectedDevice = sortedDevices.first {
            $0.deviceSerial == preferences.a2345SelectedSerial
        }
        if sortedDevices.count > 1, selectedDevice == nil {
            failA2345Cloud(
                L10n.format("账号下找到 %d 台 A2345。请选择要监控的设备。", sortedDevices.count),
                resetSnapshot: true
            )
            return
        }
        let device = selectedDevice ?? firstDevice
        if preferences.a2345SelectedSerial != device.deviceSerial {
            // A previously selected charger can disappear from the account and
            // leave exactly one different device. That automatic fallback is a
            // real device switch just like the picker path: close the old
            // ledger before B's first sample can integrate from A's last one.
            finishA2345EnergyObservation()
            preferences.a2345SelectedSerial = device.deviceSerial
        }

        a2345Snapshot.device = A2345DeviceSummary(
            serialNumber: device.deviceSerial,
            name: device.displayName,
            firmwareVersion: device.softwareVersion,
            isWiFiOnline: device.wifiOnline
        )
        a2345Snapshot.warning = nil
        a2345CloudClient = client
        a2345CloudDevice = device
        loadA2345CloudExtras()

        var lastFailure = L10n.text("A2345 云端连接已中断。")
        var reconnectBudget = A2345ReconnectBudget()
        while isCurrentA2345Cloud(generation) {
            if isAsleep {
                _ = await $isAsleep.values.first { !$0 }
                // The sleep was no failure. Tries for about a minute and a
                // half, since the network can take a while to come back.
                reconnectBudget = A2345ReconnectBudget(maximumConsecutiveFailures: 10)
            }
            guard isCurrentA2345Cloud(generation) else { return }
            a2345Snapshot.phase = reconnectBudget.consecutiveFailures == 0
                ? .connecting
                : .reconnecting(attempt: reconnectBudget.consecutiveFailures)

            do {
                let credentials = try await client.mqttCredentials()
                let topic = try credentials.subscriptionTopic(for: device)
                diagnostics.record("MQTT", "temporary client identity acquired")
                let subscriber = A2345MQTTSubscriber(configuration: A2345MQTTConfiguration(
                    credentials: credentials,
                    device: device,
                    topic: topic,
                    clientID: credentials.clientID(randomSuffix: UInt32.random(in: 0..<100_000))
                ))
                guard isCurrentA2345Cloud(generation) else { return }
                // Fell asleep while fetching these: back to waiting.
                if isAsleep { continue }
                a2345MQTTSubscriber = subscriber
                subscriber.start()

                var connectionEnded = false
                for await event in subscriber.events {
                    guard isCurrentA2345Cloud(generation) else {
                        subscriber.stop()
                        return
                    }
                    switch event {
                    case .connected:
                        diagnostics.record("MQTT", "broker accepted connection")
                        a2345Snapshot.phase = .connecting
                    case .subscribed:
                        a2345SettingsRequestedAt = Date()
                        diagnostics.record("MQTT", "device topic subscription active")
                        a2345Snapshot.phase = .waitingForTelemetry
                        armA2345TelemetryWatchdog(
                            for: subscriber,
                            generation: generation
                        )
                    case .message(_, let payload):
                        if handleA2345MQTTMessage(payload) {
                            reconnectBudget.recordValidTelemetry()
                            armA2345TelemetryWatchdog(
                                for: subscriber,
                                generation: generation
                            )
                        }
                    case .disconnected:
                        diagnostics.record("MQTT", "subscription disconnected")
                        lastFailure = L10n.text("Anker MQTT 连接已断开。")
                        connectionEnded = true
                    case .failed(let error):
                        diagnostics.record(
                            "MQTT",
                            "subscription failed (\(String(describing: error)))"
                        )
                        lastFailure = error.localizedDescription
                        connectionEnded = true
                    }
                    if connectionEnded { break }
                }
                if a2345MQTTSubscriber === subscriber {
                    a2345TelemetryWatchdogTask?.cancel()
                    a2345TelemetryWatchdogTask = nil
                    a2345MQTTSubscriber = nil
                }
            } catch is CancellationError {
                return
            } catch let error as AnkerCloudError where error == .expiredAuthentication {
                guard isCurrentA2345Cloud(generation) else { return }
                hasStoredA2345Authentication = false
                accountNickname = nil
                a2345BoundDevices = []
                try? a2345AuthenticationStore.delete()
                failA2345Cloud(error.localizedDescription, resetSnapshot: true)
                return
            } catch {
                guard isCurrentA2345Cloud(generation) else { return }
                lastFailure = error.localizedDescription
                a2345MQTTSubscriber = nil
            }

            guard isCurrentA2345Cloud(generation) else { return }
            // Letting go for sleep must not use up the last try.
            guard reconnectBudget.recordFailure() || isAsleep else { break }
            a2345StaleTask?.cancel()
            a2345StaleTask = nil
            var reconnecting = a2345Snapshot
            reconnecting.isStale = reconnecting.reading != nil
            reconnecting.settings = nil
            reconnecting.countdownReportedAt = [:]
            reconnecting.phase = .reconnecting(attempt: reconnectBudget.consecutiveFailures)
            a2345Snapshot = reconnecting
            cancelA2345Writes()
            do {
                try await Task.sleep(for: .seconds(reconnectBudget.retryDelaySeconds))
            } catch {
                return
            }
        }

        guard isCurrentA2345Cloud(generation) else { return }
        failA2345Cloud(lastFailure)
        scheduleA2345HomeRetry()
    }

    /// Apple Home has no Retry button, so while it shows this charger a
    /// failed cloud connection gets one more try a minute later. Any start or
    /// stop of the connection cancels it.
    private func scheduleA2345HomeRetry() {
        guard isA2345InHome else { return }
        a2345HomeRetryTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(60))
            guard !Task.isCancelled, let self, self.isA2345InHome else { return }
            self.a2345HomeRetryTask = nil
            self.retryA2345Connection()
        }
    }

    private var isA2345InHome: Bool {
        guard matterLayout?.product == .a2345 else { return false }
        return matterServices.contains { $0.status != .unavailable && $0.status != .failed }
    }

    /// Applies every terminal cloud edge consistently. A failed phase must not
    /// be masked by a late stale timer, and the next successful manual retry
    /// must begin a fresh persisted energy segment.
    private func failA2345Cloud(
        _ reason: String,
        resetSnapshot: Bool = false
    ) {
        a2345StaleTask?.cancel()
        a2345StaleTask = nil
        a2345TelemetryWatchdogTask?.cancel()
        a2345TelemetryWatchdogTask = nil
        finishA2345EnergyObservation()
        if resetSnapshot {
            var next = A2345ConnectionSnapshot()
            next.phase = .failed(reason)
            a2345Snapshot = next
        } else {
            // A terminal failure can keep the last reading for context, but it
            // must never regain the full-strength treatment reserved for live
            // telemetry. `activeStatusLabel` still prioritises `.failed`, so
            // marking the cached values stale does not hide the root cause.
            var next = a2345Snapshot
            next.isStale = next.reading != nil
            next.settings = nil
            next.countdownReportedAt = [:]
            next.phase = .failed(reason)
            a2345Snapshot = next
        }
        cancelA2345Writes()
    }

    private func isCurrentA2345Cloud(_ generation: UUID) -> Bool {
        !Task.isCancelled && a2345CloudGeneration == generation
    }

    @discardableResult
    private func handleA2345MQTTMessage(_ payload: Data) -> Bool {
        do {
            let bytes = try A2345CloudPayloadDecoder.decode(payload)
            let frame = try A2345PacketCodec.decode(bytes)
            switch try A2345MessageDecoder.decode(frame) {
            case .realtime(let telemetry):
                let now = Date()
                let reading = ChargerReading(a2345: telemetry, receivedAt: now)
                applyA2345Reading(
                    reading,
                    firstFrameDiagnostic: "first valid A2345 realtime frame received"
                )
                // The snapshot request goes out once per subscription and its
                // reply can be lost; without it no control is shown.
                if a2345Snapshot.settings == nil,
                   let subscriber = a2345MQTTSubscriber,
                   a2345SettingsRequestedAt.map({ now.timeIntervalSince($0) >= 10 }) ?? true {
                    a2345SettingsRequestedAt = now
                    subscriber.send(.statusSnapshot)
                    subscriber.send(.themeStatus)
                }
                return true

            case .statusSnapshot(let snapshot):
                let now = Date()
                applyA2345Settings(snapshot.settings, at: now)
                let reading = ChargerReading(a2345: snapshot, receivedAt: now)
                applyA2345Reading(
                    reading,
                    firstFrameDiagnostic: "first valid A2345 status snapshot received"
                )
                return true

            case .settingsUpdate(let updates):
                applyA2345Updates(updates, at: Date())
                // 0x0301 means new firmware is running. Read everything again,
                // as the official app does, so the update flag and the
                // capability bits catch up.
                if updates.contains(where: {
                    if case .firmwareVersion = $0 { return true }
                    return false
                }) {
                    requestA2345Readback(includeTheme: true)
                }
                return false

            case .acknowledgement(let acknowledgement):
                resolveA2345Write(acknowledgement)
                return false

            case .versionInfo(let version):
                diagnostics.record("MQTT", "A2345 version frame received")
                if a2345Snapshot.device?.firmwareVersion != version.softwareVersion {
                    a2345Snapshot.device?.firmwareVersion = version.softwareVersion
                }
                return false

            case .unknown:
                return false
            }
        } catch {
            // MQTT topics may also carry non-A2345 housekeeping messages. Keep
            // diagnostics useful without recording raw JSON, serials or topic
            // strings that can identify the user's account/device.
            let safeDiagnostic = "\(String(describing: type(of: error))):\(String(describing: error))"
            if safeDiagnostic != lastA2345PayloadDiagnostic {
                lastA2345PayloadDiagnostic = safeDiagnostic
                diagnostics.record("MQTT", "ignored unsupported A2345 payload (\(safeDiagnostic))")
            }
            return false
        }
    }

    /// Both confirmed A2345 electrical frames are equivalent evidence of live
    /// telemetry. Returning `true` from their switch cases makes the caller
    /// cancel and renew the telemetry watchdog; this helper keeps their UI,
    /// history, stale timer and energy-observation semantics identical.
    private func applyA2345Reading(
        _ reading: ChargerReading,
        firstFrameDiagnostic: String
    ) {
        var next = a2345Snapshot
        if next.phase != .monitoring {
            diagnostics.record("MQTT", firstFrameDiagnostic)
        }
        next.phase = .monitoring
        next.reading = reading
        next.isStale = false
        next.history.append(PowerSample(
            at: reading.receivedAt,
            total: reading.totalPower,
            perPort: reading.orderedPortPower
        ))
        if next.history.count > 600 {
            next.history.removeFirst(next.history.count - 600)
        }
        applyA2345(next)
        armA2345StaleTimer(for: reading.receivedAt)
    }

    /// Broker keepalives only prove the socket is alive. If the selected
    /// charger never publishes — or stops publishing while PINGRESP continues
    /// — recycle the subscription through the existing bounded retry ladder.
    private func armA2345TelemetryWatchdog(
        for subscriber: A2345MQTTSubscriber,
        generation: UUID
    ) {
        a2345TelemetryWatchdogTask?.cancel()
        let expectedReadingAt = a2345Snapshot.reading?.receivedAt
        a2345TelemetryWatchdogTask = Task { [weak self, weak subscriber] in
            try? await Task.sleep(for: .seconds(45))
            guard !Task.isCancelled,
                  let self,
                  let subscriber,
                  self.isCurrentA2345Cloud(generation),
                  self.a2345MQTTSubscriber === subscriber,
                  self.a2345Snapshot.reading?.receivedAt == expectedReadingAt
            else { return }
            if expectedReadingAt != nil { self.a2345Snapshot.isStale = true }
            self.diagnostics.record("MQTT", "telemetry deadline reached; renewing subscription")
            subscriber.stop()
        }
    }

    private func armA2345StaleTimer(for timestamp: Date) {
        a2345StaleTask?.cancel()
        a2345StaleTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(15))
            guard !Task.isCancelled, let self,
                  self.a2345Snapshot.reading?.receivedAt == timestamp else { return }
            self.a2345Snapshot.isStale = true
        }
    }

    // MARK: - A2345 controls

    /// Why A2345 settings cannot be written right now, or nil when they can.
    /// Writes go out over the same MQTT session as the reads, so they need a
    /// live subscription and one full snapshot to start from.
    var a2345ControlBlocker: String? {
        guard usesA2345 else { return L10n.text("需要先连上充电器") }
        if a2345Snapshot.isDemo { return nil }
        guard a2345Snapshot.phase == .monitoring, a2345MQTTSubscriber != nil else {
            return L10n.text("需要先连上充电器")
        }
        guard a2345Snapshot.hasSettings else { return L10n.text("正在读取充电器设置") }
        guard !a2345Snapshot.isStale else { return L10n.text("数据已陈旧") }
        if a2345Snapshot.settings?.isUpdatingFirmware == true {
            return L10n.text("充电器正在升级固件")
        }
        return nil
    }

    /// Something is being written to the charger; switching devices now
    /// would strand it.
    var a2345SwitchBlocker: String? {
        a2345PendingWrites.isEmpty && a2345CloudWork.isEmpty
            ? nil
            : L10n.text("正在写入设备设置，完成后再切换")
    }

    /// Port switches, countdowns and schedules cut power, so they share the
    /// A2687 write opt-in. The simulator never needs it.
    var a2345PortControlBlocker: String? {
        if let blocker = a2345ControlBlocker { return blocker }
        guard a2345Snapshot.isDemo || preferences.writesEnabled else {
            return L10n.text("在「高级」里打开「允许端口开关」后才能操作")
        }
        return nil
    }

    func isA2345WritePending(_ key: A2345WriteKey) -> Bool {
        a2345PendingWrites.contains(key)
    }

    func setA2345PortOutput(_ group: A2345PortGroup, on: Bool) {
        guard a2345PortControlBlocker == nil else { return }
        sendA2345(.setPortOutput(group, on: on), label: group.label)
    }

    /// Arms the charger's countdown for a group, or cancels it with nil.
    func setA2345PortCountdown(_ group: A2345PortGroup, seconds: UInt32?) {
        guard a2345PortControlBlocker == nil else { return }
        let previous = a2345Snapshot.settings?.portControls[group]?.countdownTotal ?? 0
        sendA2345(.setPortCountdown(
            group,
            enabled: seconds != nil,
            seconds: seconds ?? previous
        ), label: group.label)
    }

    func setA2345PortSchedule(
        _ group: A2345PortGroup,
        _ slot: A2345ScheduleSlot,
        _ schedule: A2345PortSchedule
    ) {
        guard a2345PortControlBlocker == nil else { return }
        sendA2345(.setPortSchedule(group, slot, schedule), label: group.label)
    }

    func setA2345ChargingMode(_ mode: A2345ChargingMode) {
        guard a2345ControlBlocker == nil, a2345Snapshot.settings?.chargingMode != mode else { return }
        sendA2345(.setChargingMode(mode), label: L10n.text("充电模式"))
    }

    func setA2345PortPriority(_ bitmap: UInt8) {
        guard a2345ControlBlocker == nil else { return }
        sendA2345(.setPortPriority(bitmap), label: L10n.text("优先端口"))
    }

    func setA2345ScreenTimeout(_ timeout: A2345ScreenTimeout) {
        guard a2345ControlBlocker == nil else { return }
        sendA2345(.setScreenTimeout(timeout), label: L10n.text("熄屏时间"))
    }

    func setA2345Brightness(_ percent: UInt8) {
        guard a2345ControlBlocker == nil else { return }
        let value = UInt8(min(100, max(20, (Int(percent) + 2) / 5 * 5)))
        sendA2345(.setBrightness(value), label: L10n.text("屏幕亮度"))
    }

    func setA2345KnobDirection(_ direction: A2345KnobDirection) {
        guard a2345ControlBlocker == nil else { return }
        sendA2345(.setKnobDirection(direction), label: L10n.text("旋钮方向"))
    }

    func setA2345HourFormat(_ format: A2345HourFormat) {
        guard a2345ControlBlocker == nil else { return }
        sendA2345(.setHourFormat(format), label: L10n.text("时间格式"))
    }

    func setA2345ClockSchedule(_ schedule: A2345ClockSchedule) {
        guard a2345ControlBlocker == nil else { return }
        sendA2345(.setClockSchedule(schedule), label: L10n.text("显示时段"))
    }

    func setA2345HolidayTheme(_ on: Bool) {
        guard a2345ControlBlocker == nil else { return }
        sendA2345(.setHolidayTheme(on), label: L10n.text("节日屏保"))
    }

    func setA2345CustomImageTimeDisplay(_ on: Bool) {
        guard a2345ControlBlocker == nil else { return }
        sendA2345(.setCustomImageTimeDisplay(on), label: L10n.text("显示时间"))
    }

    func setA2345UFCS(_ on: Bool) {
        guard a2345ControlBlocker == nil else { return }
        sendA2345(.setUFCS(on), label: "UFCS")
    }

    /// Sends one write, shows its effect at once and waits for the charger's
    /// acknowledgement. Like the official app it resends once when nothing
    /// comes back, then reads the full state again either way.
    func sendA2345(
        _ command: A2345Command,
        label: String? = nil,
        retries: Bool = true,
        onResult: ((Bool) -> Void)? = nil
    ) {
        do {
            _ = try command.encode()
        } catch {
            diagnostics.record("WRITE", "A2345 \(String(format: "0x%04X", Int(command.messageType))) rejected locally: \(error)")
            setA2345WriteMessage(L10n.text("充电器不接受这个值。"), label: label)
            onResult?(false)
            return
        }
        if !a2345Snapshot.isDemo, let blocker = a2345ControlBlocker {
            setA2345WriteMessage(blocker, label: label)
            onResult?(false)
            return
        }
        if let settings = a2345Snapshot.settings {
            a2345Snapshot.settings = settings.applying(command)
            noteA2345CountdownChange(command)
        }
        guard !a2345Snapshot.isDemo else {
            onResult?(true)
            return
        }
        guard let subscriber = a2345MQTTSubscriber else {
            onResult?(false)
            return
        }

        let key = A2345WriteKey(command)
        a2345WriteTasks[key]?.cancel()
        a2345WriteCompletions.removeValue(forKey: key)?(false)
        if let onResult { a2345WriteCompletions[key] = onResult }
        a2345PendingWrites.insert(key)
        let typeLabel = String(format: "0x%04X", Int(command.messageType))
        diagnostics.record("WRITE", "A2345 \(typeLabel) sent")
        let waits = Self.a2345AcknowledgementWaits(for: command, retries: retries)
        a2345WriteTasks[key] = Task { [weak self, weak subscriber] in
            for wait in waits {
                subscriber?.send(command)
                try? await Task.sleep(for: .seconds(wait))
                guard !Task.isCancelled else { return }
            }
            guard let self else { return }
            self.a2345WriteTasks[key] = nil
            self.a2345WriteLabels[key] = nil
            self.a2345PendingWrites.remove(key)
            self.a2345WriteCompletions.removeValue(forKey: key)?(false)
            self.diagnostics.record("WRITE", "A2345 \(typeLabel) not acknowledged")
            self.setA2345WriteMessage(L10n.text("充电器没有回应，这次操作有没有生效不清楚。"), label: label)
            self.requestA2345Readback(includeTheme: command.messageType == 0x0205)
        }
        a2345WriteLabels[key] = label
    }

    /// How long to wait before each (re)send, as the official app paces it.
    /// Mode and priority writes make the charger re-allocate power every time,
    /// so priority goes out once and a custom profile waits three seconds.
    private static func a2345AcknowledgementWaits(for command: A2345Command, retries: Bool) -> [Double] {
        switch command {
        case .setPortPriority:
            return [4]
        case .setCustomChargingMode:
            return retries ? [3, 4] : [6]
        default:
            return retries ? [1.5, 3] : [4]
        }
    }

    private func setA2345WriteMessage(_ text: String, label: String?) {
        if let label {
            setActionMessage(L10n.format("%@：%@", label, text))
        } else {
            setActionMessage(text)
        }
    }

    private func resolveA2345Write(_ acknowledgement: A2345WriteAcknowledgement) {
        guard let key = a2345PendingWrites.first(where: { $0.matches(acknowledgement) }) else { return }
        a2345WriteTasks[key]?.cancel()
        a2345WriteTasks[key] = nil
        a2345PendingWrites.remove(key)
        let typeLabel = String(format: "0x%04X", Int(key.messageType))
        let label = a2345WriteLabels.removeValue(forKey: key) ?? nil
        a2345WriteCompletions.removeValue(forKey: key)?(!acknowledgement.isRejected)
        if acknowledgement.isRejected {
            diagnostics.record(
                "WRITE",
                "A2345 \(typeLabel) rejected, status \(String(format: "0x%02X", Int(acknowledgement.status ?? 0)))"
            )
            setA2345WriteMessage(L10n.text("充电器拒绝了这次操作。"), label: label)
        } else {
            diagnostics.record("WRITE", "A2345 \(typeLabel) acknowledged")
        }
        // Settings without a change message (12/24 h, clock hours, the
        // laboratory switches) only show up in the next snapshot.
        requestA2345Readback(includeTheme: key.messageType == 0x0205 || key.messageType == 0x0222)
    }

    /// Reads the full state again shortly after a write settles. Bursts of
    /// writes (dragging a slider, several ports) share one read.
    private func requestA2345Readback(includeTheme: Bool) {
        a2345ReadbackTask?.cancel()
        a2345ReadbackTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(800))
            guard !Task.isCancelled, let self, let subscriber = self.a2345MQTTSubscriber else { return }
            subscriber.send(.statusSnapshot)
            if includeTheme { subscriber.send(.themeStatus) }
        }
    }

    private func cancelA2345Writes() {
        a2345WriteTasks.values.forEach { $0.cancel() }
        a2345WriteTasks.removeAll()
        a2345WriteLabels.removeAll()
        let completions = a2345WriteCompletions
        a2345WriteCompletions.removeAll()
        completions.values.forEach { $0(false) }
        if !a2345PendingWrites.isEmpty { a2345PendingWrites = [] }
        a2345ReadbackTask?.cancel()
        a2345ReadbackTask = nil
    }

    private func applyA2345Settings(_ incoming: A2345DeviceSettings, at date: Date) {
        let merged = a2345Snapshot.settings?.mergingSnapshot(incoming) ?? incoming
        var anchors = a2345Snapshot.countdownReportedAt
        for (group, control) in merged.portControls where control.countdownEnabled {
            anchors[group] = date
        }
        if a2345Snapshot.settings != merged { a2345Snapshot.settings = merged }
        a2345Snapshot.countdownReportedAt = anchors
        if let version = merged.firmwareVersion, a2345Snapshot.device?.firmwareVersion != version {
            a2345Snapshot.device?.firmwareVersion = version
        }
    }

    private func applyA2345Updates(_ updates: [A2345SettingsUpdate], at date: Date) {
        guard var settings = a2345Snapshot.settings else { return }
        for update in updates {
            if case .themeDownload(let id, let status, _) = update,
               let pending = a2345ThemeDownload, id == nil || id == pending {
                // 1 = done, 0 = failed, 4 = wants a Bluetooth transfer;
                // 2 means still downloading.
                if status == 1 || status == 0 || status == 4 {
                    finishA2345ThemeDownload(succeeded: status == 1)
                }
            }
            settings.apply(update)
            if case .portCountdown(let group, _, _, _) = update {
                a2345Snapshot.countdownReportedAt[group] = date
            }
        }
        if a2345Snapshot.settings != settings { a2345Snapshot.settings = settings }
    }

    private func noteA2345CountdownChange(_ command: A2345Command) {
        if case .setPortCountdown(let group, _, _) = command {
            a2345Snapshot.countdownReportedAt[group] = Date()
        }
    }

    // MARK: - A2345 account-side settings

    /// Fetches the account-side data, retrying a few times for whatever
    /// failed. Values already loaded (or just written) are never overwritten.
    private func loadA2345CloudExtras() {
        guard a2345CloudExtrasTask == nil,
              let client = a2345CloudClient, let device = a2345CloudDevice else { return }
        let serial = device.deviceSerial
        let generation = a2345CloudGeneration
        a2345CloudExtrasTask = Task { [weak self] in
            for attempt in 0..<3 {
                if attempt > 0 { try? await Task.sleep(for: .seconds(20)) }
                guard let self, !Task.isCancelled, self.a2345CloudGeneration == generation else { return }
                let needSettings = self.a2345CloudSettings == nil
                let needModes = self.a2345ChargingModes == nil
                let needThemes = self.a2345Themes == nil
                let needPictures = self.a2345CustomPictures == nil
                guard needSettings || needModes || needThemes || needPictures else { break }
                async let settings = needSettings ? try? client.a2345CloudSettings(serial: serial) : nil
                async let modes = needModes ? try? client.a2345ChargingModes(serial: serial) : nil
                async let themes = needThemes ? try? client.a2345ClockThemes() : nil
                async let pictures = needPictures ? try? client.a2345CustomScreensavers(serial: serial) : nil
                let loaded = await (settings, modes, themes, pictures)
                guard !Task.isCancelled, self.a2345CloudGeneration == generation else { return }
                if self.a2345CloudSettings == nil, let value = loaded.0 { self.a2345CloudSettings = value }
                if self.a2345ChargingModes == nil, let value = loaded.1 { self.a2345ChargingModes = value }
                if self.a2345Themes == nil, let value = loaded.2 { self.a2345Themes = value }
                if self.a2345CustomPictures == nil, let value = loaded.3 { self.a2345CustomPictures = value }
                self.diagnostics.record(
                    "CLOUD",
                    "A2345 extras attempt \(attempt + 1): settings=\(loaded.0 != nil) modes=\(loaded.1?.count ?? -1) themes=\(loaded.2?.count ?? -1) pictures=\(loaded.3?.count ?? -1)"
                )
            }
            guard let self, self.a2345CloudGeneration == generation else { return }
            self.a2345CloudExtrasTask = nil
        }
    }

    /// Whether the charger was bound on the mainland server; its custom-mode
    /// limits and protocol bits differ.
    var a2345IsMainland: Bool { a2345CloudClient?.isMainlandAccount ?? false }

    private func runA2345CloudWork(
        _ work: A2345CloudWork,
        _ operation: @escaping (AnkerCloudClient, String) async throws -> Void,
        then: @escaping () -> Void = {}
    ) {
        if a2345Snapshot.isDemo {
            then()
            return
        }
        guard let client = a2345CloudClient, let serial = a2345CloudDevice?.deviceSerial else {
            setActionMessage(L10n.text("需要先连上充电器"))
            return
        }
        guard !a2345CloudWork.contains(work) else { return }
        a2345CloudWork.insert(work)
        let generation = a2345CloudGeneration
        Task { [weak self] in
            do {
                try await operation(client, serial)
                guard let self, self.a2345CloudGeneration == generation else { return }
                self.a2345CloudWork.remove(work)
                then()
            } catch {
                guard let self, self.a2345CloudGeneration == generation else { return }
                self.a2345CloudWork.remove(work)
                self.diagnostics.record("CLOUD", "A2345 \(work) failed: \(error)")
                self.setActionMessage(L10n.format("没有保存到 Anker 账号：%@", error.localizedDescription))
                if work == .labExclusive { self.reloadA2345CloudSettings() }
            }
        }
    }

    private func reloadA2345CloudSettings() {
        guard let client = a2345CloudClient, let serial = a2345CloudDevice?.deviceSerial else { return }
        let generation = a2345CloudGeneration
        Task { [weak self] in
            let settings = try? await client.a2345CloudSettings(serial: serial)
            guard let self, let settings, self.a2345CloudGeneration == generation else { return }
            self.a2345CloudSettings = settings
        }
    }

    /// Maximum compatibility and device identification exclude each other,
    /// as in the official app. Each step is stored in the account first and
    /// then sent to the charger; turning one on first turns the other off.
    func setA2345MaxCompatibility(_ on: Bool) {
        guard a2345ControlBlocker == nil, !a2345CloudWork.contains(.labExclusive) else { return }
        let identificationOn = a2345CloudSettings?.deviceIdentification
            ?? a2345Snapshot.settings?.deviceIdentification ?? false
        let apply = { [weak self] in
            self?.runA2345CloudWork(.labExclusive, { client, serial in
                try await client.setA2345MaxCompatibility(on, serial: serial)
            }, then: { [weak self] in
                self?.a2345CloudSettings?.maxCompatibility = on
                self?.sendA2345(.setMaxCompatibility(on), label: L10n.text("最大兼容性"))
            })
        }
        guard on, identificationOn else {
            apply()
            return
        }
        runA2345CloudWork(.labExclusive, { client, serial in
            try await client.setA2345DeviceIdentification(false, serial: serial)
        }, then: { [weak self] in
            self?.a2345CloudSettings?.deviceIdentification = false
            self?.sendA2345(.setDeviceIdentification(false), label: L10n.text("充电设备识别"))
            apply()
        })
    }

    func setA2345DeviceIdentification(_ on: Bool) {
        guard a2345ControlBlocker == nil, !a2345CloudWork.contains(.labExclusive) else { return }
        let compatibilityOn = a2345CloudSettings?.maxCompatibility
            ?? a2345Snapshot.settings?.maxCompatibility ?? false
        let apply = { [weak self] in
            self?.runA2345CloudWork(.labExclusive, { client, serial in
                try await client.setA2345DeviceIdentification(on, serial: serial)
            }, then: { [weak self] in
                self?.a2345CloudSettings?.deviceIdentification = on
                self?.sendA2345(.setDeviceIdentification(on), label: L10n.text("充电设备识别"))
            })
        }
        guard on, compatibilityOn else {
            apply()
            return
        }
        runA2345CloudWork(.labExclusive, { client, serial in
            try await client.setA2345MaxCompatibility(false, serial: serial)
        }, then: { [weak self] in
            self?.a2345CloudSettings?.maxCompatibility = false
            self?.sendA2345(.setMaxCompatibility(false), label: L10n.text("最大兼容性"))
            apply()
        })
    }

    /// The 实验室 switch that makes custom mode available. Turning it off
    /// also takes the charger out of custom mode, as the official app does.
    func setA2345CustomModeEnabled(_ on: Bool) {
        guard a2345ControlBlocker == nil else { return }
        runA2345CloudWork(.customModeSwitch, { client, serial in
            try await client.setA2345CustomModeEnabled(on, serial: serial)
        }, then: { [weak self] in
            guard let self else { return }
            self.a2345CloudSettings?.customModeEnabled = on
            guard !on else { return }
            if let blocker = self.a2345ControlBlocker {
                self.setActionMessage(blocker)
            } else if self.a2345Snapshot.settings?.isCustomChargingMode == true {
                self.sendA2345(.exitCustomChargingMode, label: L10n.text("自定义模式"))
            }
        })
    }

    var a2345SupportsCustomMode: Bool {
        guard let settings = a2345Snapshot.settings else { return false }
        return settings.supports(.customChargingMode)
    }

    /// The protocol bitmap travels with a custom profile only where the
    /// firmware has per-port protocols and no separate protocol manager.
    private func a2345Protocols(for mode: A2345CloudChargingMode) -> A2345PortProtocols? {
        guard let settings = a2345Snapshot.settings,
              settings.supports(.portProtocols),
              !settings.supports(.protocolManagement),
              mode.hasChargeProtocol else { return nil }
        return mode.protocols(mainland: a2345IsMainland)
    }

    /// Makes one stored profile the active custom mode. Every port drops out
    /// for a few seconds while the charger renegotiates.
    func applyA2345ChargingMode(_ mode: A2345CloudChargingMode) {
        guard a2345ControlBlocker == nil else { return }
        sendA2345(
            .setCustomChargingMode(mode.profile, protocols: a2345Protocols(for: mode)),
            label: L10n.text("自定义模式")
        )
    }

    /// Saves a profile to the account; when it is the one in use, the charger
    /// gets the new limits too.
    func saveA2345ChargingMode(_ mode: A2345CloudChargingMode, isNew: Bool) {
        guard a2345ControlBlocker == nil else { return }
        var saved = mode
        saved.totalPower = mode.powerSettings.reduce(0) { $0 + $1.power }
        let isActive = a2345Snapshot.settings?.isCustomChargingMode == true
            && Int(a2345Snapshot.settings?.customProfile?.number ?? 0) == mode.number
        if a2345Snapshot.isDemo {
            var modes = a2345ChargingModes ?? []
            if isNew {
                saved.id = (modes.map(\.id).max() ?? 0) + 1
                modes.append(saved)
            } else if let index = modes.firstIndex(where: { $0.id == saved.id }) {
                modes[index] = saved
            }
            a2345ChargingModes = modes.sorted { $0.number < $1.number }
            if isActive { applyA2345ChargingMode(saved) }
            return
        }
        runA2345CloudWork(.chargingModes, { client, serial in
            if isNew {
                try await client.addA2345ChargingMode(saved, serial: serial)
            } else {
                try await client.updateA2345ChargingMode(saved)
            }
        }, then: { [weak self] in
            guard let self else { return }
            if isActive {
                if let blocker = self.a2345ControlBlocker {
                    self.setActionMessage(blocker)
                } else {
                    self.applyA2345ChargingMode(saved)
                }
            }
            self.reloadA2345ChargingModes()
        })
    }

    /// Deleting the profile in use first takes the charger out of custom mode
    /// and only removes it from the account once the charger has agreed.
    func deleteA2345ChargingMode(_ mode: A2345CloudChargingMode) {
        guard a2345ControlBlocker == nil else { return }
        let isActive = a2345Snapshot.settings?.isCustomChargingMode == true
            && Int(a2345Snapshot.settings?.customProfile?.number ?? 0) == mode.number
        if a2345Snapshot.isDemo {
            if isActive { sendA2345(.exitCustomChargingMode) }
            a2345ChargingModes?.removeAll { $0.id == mode.id }
            return
        }
        let deleteFromAccount = { [weak self] in
            self?.runA2345CloudWork(.chargingModes, { client, _ in
                try await client.deleteA2345ChargingMode(id: mode.id)
            }, then: { [weak self] in
                self?.reloadA2345ChargingModes()
            })
        }
        guard isActive else {
            deleteFromAccount()
            return
        }
        sendA2345(.exitCustomChargingMode, label: L10n.text("自定义模式"), retries: false) { accepted in
            if accepted { deleteFromAccount() }
        }
    }

    /// The lowest profile number 1…4 not yet taken, or nil when all four exist.
    var a2345NextChargingModeNumber: Int? {
        let used = Set((a2345ChargingModes ?? []).map(\.number))
        return (1...4).first { !used.contains($0) }
    }

    private func reloadA2345ChargingModes() {
        guard let client = a2345CloudClient, let serial = a2345CloudDevice?.deviceSerial else { return }
        let generation = a2345CloudGeneration
        Task { [weak self] in
            let modes = try? await client.a2345ChargingModes(serial: serial)
            guard let self, let modes, self.a2345CloudGeneration == generation else { return }
            self.a2345ChargingModes = modes
        }
    }

    // MARK: - A2345 clock screensaver

    /// The cloud theme the charger currently shows, if it is a picture.
    var a2345CurrentPictureTheme: A2345CloudTheme? {
        guard let clock = a2345Snapshot.settings?.clock, let id = clock.themeID else { return nil }
        switch clock.themeCode {
        case A2345ThemeKind.picture.rawValue: return a2345Themes?.first { $0.id == id }
        case A2345ThemeKind.custom.rawValue: return a2345CustomPictures?.first { $0.id == id }
        default: return nil
        }
    }

    /// The `0x0205` that re-sends the current theme with the switch changed.
    /// Nil when the theme is a picture whose details have not loaded.
    private func a2345CurrentThemeRequest(clockOn: Bool) -> A2345ClockThemeRequest? {
        let clock = a2345Snapshot.settings?.clock
        let code = clock?.themeCode ?? 0
        if let kind = A2345ThemeKind(rawValue: code), kind.isBuiltIn {
            return A2345ClockThemeRequest(
                clockOn: clockOn, kind: kind, themeID: nil, imageCRC: 0,
                url: A2345ClockThemeRequest.builtInStyleURL(kind)
            )
        }
        guard let theme = a2345CurrentPictureTheme else { return nil }
        if theme.kind == .custom {
            // The official switch path sends a custom picture's link in A6,
            // which only has room for 254 bytes.
            let fits = theme.imageURL.utf8.count <= 254
            return A2345ClockThemeRequest(
                clockOn: clockOn, kind: .custom, themeID: theme.id, imageCRC: theme.crc32,
                url: fits ? theme.imageURL : "", customURL: fits ? nil : theme.imageURL
            )
        }
        return A2345ClockThemeRequest(
            clockOn: clockOn, kind: .picture, themeID: theme.id, imageCRC: theme.crc32,
            textColor: theme.textColor ?? 0xFFFF_FFFF, url: theme.imageURL
        )
    }

    var a2345CanToggleClock: Bool { a2345CurrentThemeRequest(clockOn: true) != nil }

    func setA2345ClockEnabled(_ on: Bool) {
        guard a2345ControlBlocker == nil else { return }
        if !on {
            a2345ThemeDownloadTask?.cancel()
            a2345ThemeDownloadTask = nil
            a2345ThemeDownload = nil
        }
        guard let request = a2345CurrentThemeRequest(clockOn: on) else {
            setActionMessage(L10n.text("主题信息还没读到，稍后再试。"))
            return
        }
        sendA2345(.setClockTheme(request), label: L10n.text("时钟屏保"))
    }

    /// Picture themes need firmware that reports protocol version 1 or the
    /// clock-schedule capability, as the official app checks.
    var a2345SupportsPictureThemes: Bool {
        guard let settings = a2345Snapshot.settings else { return false }
        return settings.protocolVersion == 1 || settings.supports(.clockSchedule)
    }

    func applyA2345BuiltInStyle(_ kind: A2345ThemeKind) {
        guard a2345ControlBlocker == nil, kind.isBuiltIn,
              a2345Snapshot.settings?.clock?.isOn == true else { return }
        sendA2345(.setClockTheme(A2345ClockThemeRequest(
            clockOn: true, kind: kind, themeID: nil, imageCRC: 0,
            url: A2345ClockThemeRequest.builtInStyleURL(kind)
        )), label: L10n.text("时钟屏保"))
        a2345ThemeDownloadTask?.cancel()
        a2345ThemeDownloadTask = nil
        a2345ThemeDownload = nil
    }

    /// Cloud and custom pictures are fetched by the charger itself over
    /// Wi-Fi; it reports the outcome with `0x0311`. A custom picture's link
    /// expires within minutes, so a fresh one is fetched first.
    func applyA2345PictureTheme(_ theme: A2345CloudTheme) {
        guard a2345ControlBlocker == nil, a2345ThemeDownload == nil,
              a2345Snapshot.settings?.clock?.isOn == true else { return }
        if theme.kind == .picture, !a2345SupportsPictureThemes { return }
        guard theme.kind == .custom, !a2345Snapshot.isDemo,
              let client = a2345CloudClient, let serial = a2345CloudDevice?.deviceSerial else {
            return sendA2345PictureTheme(theme)
        }
        let generation = a2345CloudGeneration
        a2345ThemeDownload = theme.id
        Task { [weak self] in
            let fresh = try? await client.a2345CustomScreensavers(serial: serial)
            guard let self, self.a2345CloudGeneration == generation, self.a2345ThemeDownload == theme.id else { return }
            if let fresh { self.a2345CustomPictures = fresh }
            guard self.a2345Snapshot.settings?.clock?.isOn == true else {
                self.a2345ThemeDownload = nil
                return
            }
            guard self.a2345ControlBlocker == nil,
                  let current = fresh?.first(where: { $0.id == theme.id }) else {
                self.finishA2345ThemeDownload(succeeded: false)
                return
            }
            self.sendA2345PictureTheme(current)
        }
    }

    private func sendA2345PictureTheme(_ theme: A2345CloudTheme) {
        let command = A2345Command.setClockTheme(theme.request(clockOn: true))
        guard !a2345Snapshot.isDemo else {
            a2345ThemeDownload = nil
            sendA2345(command, label: L10n.text("时钟屏保"))
            return
        }
        a2345ThemeDownload = theme.id
        a2345ThemeDownloadTask?.cancel()
        a2345ThemeDownloadTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(45))
            guard !Task.isCancelled, let self, self.a2345ThemeDownload == theme.id else { return }
            self.finishA2345ThemeDownload(succeeded: false)
        }
        // A refusal or no answer has already been reported by sendA2345; only
        // stop waiting for the download.
        sendA2345(command, label: L10n.text("时钟屏保")) { [weak self] accepted in
            guard !accepted, let self, self.a2345ThemeDownload == theme.id else { return }
            self.a2345ThemeDownloadTask?.cancel()
            self.a2345ThemeDownloadTask = nil
            self.a2345ThemeDownload = nil
        }
    }

    var a2345CanUploadPicture: Bool {
        !a2345Snapshot.isDemo
            && a2345ControlBlocker == nil
            && a2345Snapshot.settings?.supports(.customImageTimeDisplay) == true
            && (a2345CustomPictures?.count ?? AnkerCloudClient.a2345CustomPictureLimit)
                < AnkerCloudClient.a2345CustomPictureLimit
    }

    /// Uploads a prepared picture to the account; it then appears under
    /// 我的图片 and can be applied like any theme.
    func uploadA2345CustomPicture(_ jpeg: Data) {
        guard a2345CanUploadPicture else { return }
        runA2345CloudWork(.pictures, { client, serial in
            try await client.uploadA2345CustomPicture(jpeg, serial: serial)
        }, then: { [weak self] in
            self?.reloadA2345CustomPictures()
        })
    }

    func deleteA2345CustomPicture(_ theme: A2345CloudTheme) {
        guard theme.kind == .custom, a2345ControlBlocker == nil else { return }
        runA2345CloudWork(.pictures, { client, _ in
            try await client.deleteA2345CustomPicture(id: theme.id)
        }, then: { [weak self] in
            self?.reloadA2345CustomPictures()
        })
    }

    /// The picture links are signed for a few minutes only, so the list is
    /// fetched again whenever it is about to be used.
    func reloadA2345CustomPictures() {
        guard !a2345Snapshot.isDemo,
              let client = a2345CloudClient, let serial = a2345CloudDevice?.deviceSerial else { return }
        let generation = a2345CloudGeneration
        Task { [weak self] in
            let pictures = try? await client.a2345CustomScreensavers(serial: serial)
            guard let self, let pictures, self.a2345CloudGeneration == generation else { return }
            self.a2345CustomPictures = pictures
        }
    }

    private func finishA2345ThemeDownload(succeeded: Bool) {
        a2345ThemeDownloadTask?.cancel()
        a2345ThemeDownloadTask = nil
        a2345ThemeDownload = nil
        if !succeeded {
            setActionMessage(L10n.text("充电器没有换上这张主题，可能是网络不好。"))
            requestA2345Readback(includeTheme: true)
        }
    }

    /// Resolves an ACKed display write only against a fresh live session.
    /// Readable fields need an actual settings snapshot; language has no
    /// discovered field, so reaching the new live session promotes its ACK to
    /// "accepted" without pretending it was read back.
    private func resolveChargerSettingChange(with snapshot: SessionSnapshot) {
        guard var change = chargerSettingChange,
              change.outcome == .reconnecting || change.outcome == .unconfirmed else { return }
        if !snapshot.phase.isLive {
            change.sawReconnectBoundary = true
            // Move the evidence cutoff to the boundary itself. A realtime frame
            // can arrive after the ACK but just before disconnect; its timestamp
            // must not make that old-session settings snapshot look fresh.
            change.verificationStartedAt = Date()
            chargerSettingChange = change
            return
        }
        guard snapshot.phase.isLive, change.sawReconnectBoundary,
              let startedAt = change.verificationStartedAt,
              let receivedAt = snapshot.telemetry?.receivedAt,
              receivedAt >= startedAt else { return }

        let result = change.setting.readbackMatches(snapshot.telemetry?.settings)
        if result == nil {
            change.outcome = .accepted
            noteChargerSettingChange(change, clearAfter: 8)
        } else if result == true {
            change.outcome = .confirmed
            noteChargerSettingChange(change, clearAfter: 8)
        } else if snapshot.telemetry?.settings != nil {
            change.outcome = .unconfirmed
            noteChargerSettingChange(change, clearAfter: nil)
        }
    }

    /// Takes the 「这次连接里还看不到变化」 note down the moment the settings field
    /// does show the mode that was sent.
    ///
    /// That note ends by asking the user to reconnect and look at this row
    /// again; leaving it up after the row has answered would make the app go on
    /// doubting a write its own screen has just confirmed. Only the unconfirmed
    /// note is retired this way — a refusal is not undone by the byte happening
    /// to match, and the confirmed note has its own countdown.
    private func retireChargingModeNoteIfAnswered(_ snapshot: SessionSnapshot) {
        guard let change = chargingModeChange, change.outcome == .unconfirmed,
              snapshot.telemetry?.settings?.chargingMode == change.mode.code else { return }
        noteChargingModeChange(nil, clearAfter: nil)
    }

    // MARK: - Preferences

    func selectAnkerPrimeModelScreen() {
        guard preferences.modelScreenStyle != .ankerPrime else { return }
        var updated = preferences
        updated.modelScreenStyle = .ankerPrime
        preferences = updated
        modelScreenArtworkRevision &+= 1
    }

    func selectModelScreenArtwork(id: Int) {
        guard modelScreenArtworks.contains(where: { $0.id == id }) else { return }
        guard preferences.modelScreenStyle != .custom
                || preferences.modelScreenCustomSlot != id else { return }
        var updated = preferences
        updated.modelScreenStyle = .custom
        updated.modelScreenCustomSlot = id
        preferences = updated
        modelScreenArtworkRevision &+= 1
    }

    /// `vignette` travels with the crop because both are baked into the pixels
    /// by ``ModelScreenArtwork``; neither is a display setting that could be
    /// re-applied later. Passing them together keeps the model texture and the
    /// 240×240 the charger receives derived from one and the same description.
    func saveModelScreenArtwork(
        replacing slot: Int?,
        sourceImage: NSImage,
        crop: ModelScreenCrop,
        vignette: ModelScreenVignette
    ) {
        do {
            let targetSlot: Int
            if let slot {
                guard (0..<ModelScreenArtworkStore.maximumCustomImages).contains(slot) else {
                    modelScreenArtworkError = L10n.text("自定义屏保位置无效")
                    return
                }
                targetSlot = slot
            } else {
                let occupied = Set(modelScreenArtworks.map(\.id))
                guard let available = (0..<ModelScreenArtworkStore.maximumCustomImages)
                    .first(where: { !occupied.contains($0) }) else {
                    modelScreenArtworkError = L10n.text("最多只能添加 3 个自定义屏保")
                    setActionMessage(modelScreenArtworkError)
                    return
                }
                targetSlot = available
            }

            let safeCrop = crop.clamped(for: sourceImage.size)
            let item = try ModelScreenArtworkStore.saveImportedImage(
                slot: targetSlot,
                sourceImage: sourceImage,
                crop: safeCrop,
                vignette: vignette
            )

            var updatedArtworks = modelScreenArtworks
            if let index = updatedArtworks.firstIndex(where: { $0.id == targetSlot }) {
                updatedArtworks[index] = item
            } else {
                updatedArtworks.append(item)
            }
            modelScreenArtworks = updatedArtworks.sorted { $0.id < $1.id }

            var updatedPreferences = preferences
            updatedPreferences.modelScreenStyle = .custom
            updatedPreferences.modelScreenCustomSlot = targetSlot
            preferences = updatedPreferences
            modelScreenArtworkRevision &+= 1
            modelScreenArtworkError = nil
            // `coverSyncedSlots` is intentionally left alone. Re-cropping,
            // re-tinting or outright replacing the picture in a slot does not
            // reach into the charger: the copy pushed earlier is still resident
            // and still undeletable, so the editor must keep saying that another
            // push is what it would take — and what it would cost.
            setActionMessage(L10n.text("已应用自定义模型屏保"))
        } catch {
            modelScreenArtworkError = error.localizedDescription
            setActionMessage(L10n.format("屏保图片保存失败：%@", error.localizedDescription))
        }
    }

    func removeModelScreenArtwork(id: Int) {
        do {
            let removedIndex = modelScreenArtworks.firstIndex { $0.id == id }
            try ModelScreenArtworkStore.removeCustomImage(slot: id)
            let remaining = modelScreenArtworks.filter { $0.id != id }
            modelScreenArtworks = remaining
            // The slot is free for a different picture now, and that picture has
            // never been pushed. What is inside the charger cannot be removed
            // from here — this only forgets the claim, it does not make one.
            forgetCoverResident(slot: id)

            var updatedPreferences = preferences
            if preferences.modelScreenStyle == .custom,
               preferences.modelScreenCustomSlot == id {
                if let removedIndex, !remaining.isEmpty {
                    let replacementIndex = min(removedIndex, remaining.count - 1)
                    updatedPreferences.modelScreenCustomSlot = remaining[replacementIndex].id
                } else {
                    updatedPreferences.modelScreenStyle = .ankerPrime
                }
            }
            preferences = updatedPreferences
            modelScreenArtworkRevision &+= 1
            modelScreenArtworkError = nil
            setActionMessage(L10n.text(
                remaining.isEmpty
                    ? "已恢复 Anker Prime 默认屏保"
                    : "已移除自定义模型屏保"
            ))
        } catch {
            modelScreenArtworkError = error.localizedDescription
            setActionMessage(L10n.format("无法移除自定义屏保：%@", error.localizedDescription))
        }
    }

    // MARK: - 同步屏保（把同一张图推到充电器的实体屏）

    /// Why a push cannot start right now, in one sentence, or nil when it can.
    ///
    /// Reported as a sentence rather than left as a greyed-out button: a disabled
    /// control with no reason attached leaves the user guessing which of three
    /// things is wrong. Demo mode is a hard no rather than a silent failure —
    /// ``MockA2687Device`` answers nothing in the `0x021F`–`0x0221` range, so a
    /// push there is six seconds of waiting and then 「充电器没有回应选图命令」.
    ///
    /// Deliberately does **not** consult `writesEnabled`. That switch is the port
    /// opt-in — its own label and footnote talk about cutting power to a port —
    /// and making a screen push wait behind it sent the user to enable something
    /// that describes a different feature. Consent for this write is asked where
    /// the write happens: the confirm panel that gates `acknowledgedIrreversible`.
    var coverPushBlocker: String? {
        if preferences.demoMode {
            return L10n.text("演示模式里没有真实充电器可以写入")
        }
        guard session != nil, snapshot.phase.isLive else {
            return L10n.text("需要先连上充电器")
        }
        return nil
    }

    /// Pushes one custom screen to the charger's own 240×240 panel.
    ///
    /// `acknowledgedIrreversible` is not a formality and has no default anywhere
    /// down the stack. Passing it `true` is a claim that 「这一步撤不回来」 was on
    /// screen and the person ticked 「我知道推上去的图删不掉」 — that is
    /// `CoverSyncSection`'s confirm panel, shown before the first `0x021F` and
    /// not as a footnote under a progress bar. This method is the first caller in
    /// the app that can honestly make that claim; it re-checks rather than
    /// assuming, and the transfer state machine refuses a `false` regardless.
    ///
    /// The JPEG is rendered from the *same* source image and the *same* crop the
    /// 3D model's texture uses, so what the user framed on the model is what the
    /// panel gets. That correspondence is the whole point of the feature and the
    /// one thing the official app cannot do — it pushes blind.
    func pushCoverToDevice(slot: Int, acknowledgedIrreversible: Bool) {
        guard acknowledgedIrreversible, !coverPush.isRunning else { return }
        guard let session, coverPushBlocker == nil else { return }
        guard let artwork = modelScreenArtworks.first(where: { $0.id == slot }) else { return }
        guard let sourceImage = artwork.sourceImage else {
            // A slot saved by an old build kept only the flattened 960×400
            // texture. Re-cropping a square out of that would push the model's
            // bezel to a screen that already has one.
            failCoverPush(
                CoverPushFailure(
                    remedy: .nothingWritten,
                    detail: L10n.text("这个屏保只剩下模型贴图，没有原图，重新导入一次就能推。"),
                    suggestsCloudID: false,
                    pixelsMayHaveLanded: false,
                    diagnostic: "slot \(slot) has no source image"
                ),
                slot: slot
            )
            return
        }

        let jpeg: [UInt8]
        do {
            // The slot's own vignette, not the default: the ring the user chose
            // is part of the picture, and the panel would otherwise receive a
            // differently-tinted image from the one the model is wearing.
            jpeg = try ModelScreenArtwork.deviceCoverJPEG(
                from: sourceImage, crop: artwork.crop, vignette: artwork.vignette
            )
        } catch {
            // The thrown error names a Core Graphics step. What the person
            // holding the charger needs from it is that the picture is the
            // problem and nothing has been written; the step's name goes to the
            // log, where somebody can do something with it.
            failCoverPush(
                CoverPushFailure(
                    remedy: .nothingWritten,
                    detail: L10n.text("这张图没能转成充电器要的画面。"),
                    suggestsCloudID: false,
                    pixelsMayHaveLanded: false,
                    diagnostic: "cover JPEG render failed: \(error)"
                ),
                slot: slot
            )
            return
        }

        coverPush = CoverPushState(
            phase: .running(CoverTransferProgress(
                stage: .selecting,
                chunksSent: 0,
                chunkCount: CoverTransfer.chunkCount(forByteCount: jpeg.count)
            )),
            slot: slot
        )
        lastCoverProgressPublish = nil
        setActionMessage(L10n.text("正在把屏保推到充电器…"), autoClearAfter: nil)

        coverPushTask = Task { [weak self] in
            // The id the charger is showing right now, read before anything is
            // named. It is the only resident id that can be observed at all, and
            // minting over it would cost the read-back its power to tell a
            // change from a coincidence — see `mintCoverPictureID`.
            let displayed = try? await CoverTransferAdapter(session: session)
                .readCoverPictureID()
            // `init(pictureID:jpeg:)`, never the explicit one: it derives the
            // CRC-32 from the very bytes about to be sent, so `0x021F` and
            // `0x0220` cannot end up describing different images. The other
            // initialiser exists for the cloud path, where the hash arrives from
            // Anker and has to be compared rather than computed.
            let reference = CoverImageReference(
                pictureID: Self.mintCoverPictureID(jpeg: jpeg, avoiding: displayed),
                jpeg: jpeg
            )
            self?.lastCoverReference = reference
            do {
                let outcome = try await session.pushCover(
                    jpeg: jpeg,
                    as: reference,
                    acknowledgedIrreversible: true,
                    onProgress: { [weak self] progress in
                        Task { @MainActor in
                            self?.noteCoverProgress(progress, slot: slot)
                        }
                    }
                )
                self?.finishCoverPush(outcome, slot: slot)
            } catch {
                self?.failCoverPush(Self.classifyCoverFailure(error), slot: slot)
            }
        }
    }

    /// Stops at the next slice boundary. It cannot unsend anything.
    func cancelCoverPush() {
        guard coverPush.isRunning, !coverPush.isStopping else { return }
        // The button has to stop claiming the stop is instant: the deadline is
        // only read between slices, so the last one in flight still goes out.
        coverPush.isStopping = true
        coverPushTask?.cancel()
    }

    func dismissCoverPushResult() {
        guard !coverPush.isRunning else { return }
        coverPush = CoverPushState()
    }

    /// Re-sends `0x021F` after a push whose pixels all landed and whose screen
    /// did not change.
    ///
    /// Cheap and reversible in a way the push is not: no pixels move, nothing new
    /// is written to the four slots, and selecting a different cover undoes it.
    /// So it needs no irreversibility gate — the gate guards a write that cannot
    /// be taken back, and this is not one.
    func retryCoverSelection() {
        guard case .failed(let failure) = coverPush.phase,
              failure.remedy == .selectionDidNotTake,
              let reference = lastCoverReference,
              let session,
              coverPushBlocker == nil else { return }
        let slot = coverPush.slot
        coverPush = CoverPushState(
            phase: .running(CoverTransferProgress(stage: .selecting)),
            slot: slot
        )
        Task { [weak self] in
            do {
                let reported = try await session.selectCover(reference)
                self?.noteCoverSelection(
                    reported, expected: reference.reportedID, slot: slot
                )
            } catch {
                self?.failCoverSelection(error, slot: slot)
            }
        }
    }

    /// A re-selection that threw is never 「一个字节都没写进去」.
    ///
    /// ``classifyCoverFailure(_:)`` reads the remedy off the error, and the
    /// errors this path raises — a `0x021F` unanswered, a `0x021F` refused —
    /// do mean "nothing was written" when they happen during a push. Here they
    /// do not: this button only exists after a push whose slices all landed, and
    /// they are still inside the charger. Saying otherwise would send the user
    /// to push the whole picture again and spend a second slot on it.
    private func failCoverSelection(_ error: Error, slot: Int?) {
        let transfer = error as? CoverTransferError
        var suggestsCloudID = false
        if let transfer, case .selectRejected = transfer { suggestsCloudID = true }
        failCoverPush(
            CoverPushFailure(
                remedy: .selectionDidNotTake,
                detail: transfer.flatMap(Self.coverFailureDetail) ?? Self.describe(error),
                suggestsCloudID: suggestsCloudID,
                pixelsMayHaveLanded: true,
                diagnostic: "reselect failed: " + (transfer?.diagnostic ?? "\(error)")
            ),
            slot: slot
        )
    }

    /// Points the charger's screen back at a picture this Mac pushed earlier.
    ///
    /// One `0x021F`, no pixels: nothing is written and no slot is spent, so
    /// like ``retryCoverSelection()`` it needs no irreversibility gate. The
    /// four slots are shared with the official app and a fifth push evicts one,
    /// so the picture may be gone; the `0xE1` read-back is what tells.
    func showPushedCover(slot: Int) {
        guard !coverPush.isRunning,
              let charger = coverChargerKey,
              let reference = coverPushedReferences[slot]?[charger],
              let session,
              coverPushBlocker == nil else { return }
        lastCoverReference = reference
        coverPush = CoverPushState(
            phase: .running(CoverTransferProgress(stage: .selecting)),
            slot: slot
        )
        coverPushTask = Task { [weak self] in
            do {
                let reported = try await session.selectCover(reference)
                // Accepted: the same outcomes as a re-selection after a push —
                // switched, not read back, or read back as another picture —
                // and the same cards. An accepted select that reads back wrong
                // is a lagging read or a select that did not take, not proof the
                // picture is gone, so the id is kept.
                self?.noteCoverSelection(
                    reported, expected: reference.reportedID, slot: slot, isRetry: false
                )
            } catch {
                self?.failShownCover(error, slot: slot, charger: charger)
            }
        }
    }

    private func failShownCover(_ error: Error, slot: Int, charger: String) {
        let transfer = error as? CoverTransferError
        if let transfer, case .selectRejected = transfer {
            // `0x021F` for an id with no pixels behind it is refused outright
            // (`0x11`), which is how residency was probed on a real 160W.
            forgetCoverPushed(slot: slot, charger: charger)
            failCoverPush(
                CoverPushFailure(
                    remedy: .noLongerInCharger,
                    detail: nil,
                    suggestsCloudID: false,
                    pixelsMayHaveLanded: false,
                    diagnostic: "show: " + transfer.diagnostic
                ),
                slot: slot
            )
            return
        }
        failCoverPush(
            CoverPushFailure(
                remedy: .nothingWritten,
                detail: transfer.flatMap(Self.coverFailureDetail) ?? Self.describe(error),
                suggestsCloudID: false,
                pixelsMayHaveLanded: false,
                diagnostic: "show: " + (transfer?.diagnostic ?? "\(error)")
            ),
            slot: slot
        )
    }

    /// Mints the picture id a locally pushed cover is filed under.
    ///
    /// On Anker's own path the cloud allocates this. On the placeholder path
    /// nobody does, so we do, and two properties are wanted:
    ///
    /// - **Stable for the same pixels.** A retry after a failed push then reuses
    ///   the id instead of spending another of the four device slots.
    /// - **Different from what the panel is showing.** `0xE1` reports only the
    ///   low 16 bits, and that read-back is the only witness the screen changed;
    ///   mint the id already on screen and a push that did nothing at all is
    ///   indistinguishable from one that worked.
    ///
    /// There is no id range that is safe by construction. Real ids are five
    /// digits, and five digits truncated to `UInt16` land anywhere in 0…65535, so
    /// no band is free of the other three resident covers. The displayed id is
    /// the only one that can be read, so it is the only collision that can be
    /// avoided; the rest is why ``CoverVerification/inconclusive(reason:)`` has
    /// to be rendered rather than folded into success.
    private static func mintCoverPictureID(jpeg: [UInt8], avoiding displayed: UInt16?) -> UInt32 {
        // Derived from the pixels rather than drawn at random, so pushing the
        // same picture twice does not fill two slots with the same image. The
        // high half is kept non-zero purely to keep the value away from the
        // small integers the firmware uses for its built-in screensaver types.
        let low = UInt16(truncatingIfNeeded: CoverTransfer.crc32(jpeg))
        let safeLow = low == displayed ? low &+ 1 : low
        return 0x0001_0000 | UInt32(safeLow)
    }

    /// Progress arrives from the transfer actor roughly every 40 ms for half a
    /// minute. Every frame is a `@Published` write, and the settings page that
    /// hosts this sheet rebuilds its body on each one, so the stream is thinned
    /// to stage changes, the final slice, and about eight frames a second in
    /// between — more than a progress bar can show.
    private static let coverProgressInterval = Duration.milliseconds(120)

    private func noteCoverProgress(_ progress: CoverTransferProgress, slot: Int) {
        guard coverPush.slot == slot, case .running(let current) = coverPush.phase else { return }
        // Each frame is delivered by its own hop to the main actor, so two can
        // arrive out of order. A bar that walks backwards reads as a fault; a
        // bar that skips a slice does not. Drop the stale one.
        guard progress.chunksSent >= current.chunksSent else { return }
        let isFinalSlice = progress.chunkCount > 0 && progress.chunksSent == progress.chunkCount
        let now = ContinuousClock.now
        if progress.stage == current.stage, !isFinalSlice,
           let last = lastCoverProgressPublish,
           last.duration(to: now) < Self.coverProgressInterval {
            return
        }
        lastCoverProgressPublish = now
        coverPush.phase = .running(progress)
    }

    private func finishCoverPush(_ outcome: CoverTransferOutcome, slot: Int) {
        coverPushTask = nil
        coverPush = CoverPushState(phase: .done(outcome), slot: slot)
        noteCoverResident(slot: slot)
        if let lastCoverReference, let charger = coverChargerKey {
            noteCoverPushed(lastCoverReference, slot: slot, charger: charger)
        }
        // The result card says what happened; this says how we know. The `0xE1`
        // pair is the only thing that separates 「屏幕真的换了」 from 「固件应答了而
        // 已」, so it cannot simply be dropped when it comes off the card — it
        // goes where the person debugging looks and the person charging a phone
        // does not.
        diagnostics.record("COVER", Self.coverEvidence(outcome))
        // Switched, not `if witnessed`: 「像素都发完了」 and 「屏幕确实换了」 are
        // different claims, and the second one is only available when the
        // pre-push read gave us something to compare against.
        switch outcome.verification {
        case .witnessed:
            setActionMessage(L10n.text("充电器的屏幕已经换成这张图"))
        case .inconclusive:
            setActionMessage(L10n.text("图已经发完，但没能证明充电器的屏幕真换了"))
        }
    }

    private func noteCoverSelection(
        _ reported: UInt16?, expected: UInt16, slot: Int?, isRetry: Bool = true
    ) {
        coverPushTask = nil
        let evidence = "reselect: 0xE1 reported "
            + (reported.map(String.init) ?? "nothing")
            + ", expected \(expected)"
        diagnostics.record("COVER", evidence)
        guard reported == expected else {
            // 「读不到」 and 「读到了，是别的图」 are two different things, and only
            // the second one is evidence that the screen did not change. Folding
            // the first into it made Charker assert, on the firmware's behalf,
            // something no read had shown — and then offered the cloud-id
            // explanation for a mismatch nobody had seen. When the id cannot be
            // read the charger's own display is the better witness than a second
            // read-back, so the card sends the user to look at it.
            let unreadable = reported == nil
            coverPush = CoverPushState(
                phase: .failed(CoverPushFailure(
                    remedy: .selectionDidNotTake,
                    detail: L10n.text(unreadable
                        ? "没能确认屏幕换了没有。去看一眼充电器：如果已经换了，就不用再管。"
                        : isRetry ? "又试了一次，充电器的屏幕还是没换过来。" : "充电器的屏幕没换过来。"),
                    suggestsCloudID: !unreadable && isRetry,
                    pixelsMayHaveLanded: true,
                    diagnostic: evidence
                )),
                slot: slot
            )
            return
        }
        coverPush = CoverPushState(phase: .reselected(reportedID: expected), slot: slot)
        setActionMessage(L10n.text("充电器已经切到这张封面"))
    }

    private func failCoverPush(_ failure: CoverPushFailure, slot: Int?) {
        coverPushTask = nil
        coverPush = CoverPushState(phase: .failed(failure), slot: slot)
        diagnostics.record(
            "COVER", "failed (\(failure.remedy)): \(failure.diagnostic)"
        )
        // A failure that got as far as writing pixels counts as resident too:
        // the bytes are in the charger, they cannot be deleted, and the next
        // push starts the whole picture over. ``CoverPushFailure`` already draws
        // exactly that line, so reuse it rather than inventing a second one.
        if failure.pixelsMayHaveLanded, let slot { noteCoverResident(slot: slot) }
        // The status line, unlike the card, has no title above it — so it says
        // the outcome whole rather than gluing 「屏保没能推上去：」 onto a fragment
        // that, for two of the four remedies, would contradict it.
        setActionMessage(failure.remedy.notice)
    }

    /// Files a slot as resident, in memory and on disk at once.
    ///
    /// One entry point for both callers so the two cannot drift apart: a push
    /// that finished and a push that died half-written make the same claim as
    /// far as the charger is concerned — bytes went in, and nothing takes them
    /// back out.
    private func noteCoverResident(slot: Int) {
        guard !coverSyncedSlots.contains(slot) else { return }
        coverSyncedSlots.insert(slot)
        persistCoverSyncedSlots()
    }

    /// Drops the claim for a slot whose picture the user deleted. This frees
    /// nothing inside the charger; it only stops Charker attributing a push
    /// history to whatever picture lands in the slot next.
    private func forgetCoverResident(slot: Int) {
        forgetCoverPushed(slot: slot)
        guard coverSyncedSlots.remove(slot) != nil else { return }
        persistCoverSyncedSlots()
    }

    /// The charger a cover push lands in. Pixels pushed into one 160W are not
    /// in another, so the remembered ids are kept per charger. Nil in demo mode
    /// and before a charger is known, where nothing can be pushed anyway.
    var coverChargerKey: String? {
        guard !snapshot.isDemo else { return nil }
        return snapshot.peripheralID?.uuidString
    }

    /// What ``showPushedCover(slot:)`` would send for this slot to the charger
    /// in use, if anything.
    func pushedCoverReference(slot: Int) -> CoverImageReference? {
        coverChargerKey.flatMap { coverPushedReferences[slot]?[$0] }
    }

    private func noteCoverPushed(_ reference: CoverImageReference, slot: Int, charger: String) {
        guard coverPushedReferences[slot]?[charger] != reference else { return }
        coverPushedReferences[slot, default: [:]][charger] = reference
        persistCoverPushedReferences()
    }

    private func forgetCoverPushed(slot: Int, charger: String) {
        guard coverPushedReferences[slot]?.removeValue(forKey: charger) != nil else { return }
        if coverPushedReferences[slot]?.isEmpty == true { coverPushedReferences[slot] = nil }
        persistCoverPushedReferences()
    }

    private func forgetCoverPushed(slot: Int) {
        guard coverPushedReferences.removeValue(forKey: slot) != nil else { return }
        persistCoverPushedReferences()
    }

    /// `{"0": {"<charger>": [pictureID, hash]}}` — only the placeholder url key
    /// is ever pushed from here, so the pair is the whole reference.
    private static let coverPushedReferencesKey = "coverPushedReferences"

    private func persistCoverPushedReferences() {
        let stored = Dictionary(uniqueKeysWithValues: coverPushedReferences.map { slot, byCharger in
            (String(slot), byCharger.mapValues { [Int($0.pictureID), Int($0.hash)] })
        })
        UserDefaults.standard.set(stored, forKey: Self.coverPushedReferencesKey)
    }

    private static func loadCoverPushedReferences() -> [Int: [String: CoverImageReference]] {
        let stored = UserDefaults.standard.dictionary(forKey: coverPushedReferencesKey) ?? [:]
        var references: [Int: [String: CoverImageReference]] = [:]
        for (key, value) in stored {
            guard let slot = Int(key),
                  (0..<ModelScreenArtworkStore.maximumCustomImages).contains(slot),
                  let byCharger = value as? [String: [Int]] else { continue }
            for (charger, pair) in byCharger {
                guard pair.count == 2,
                      let pictureID = UInt32(exactly: pair[0]),
                      let hash = UInt32(exactly: pair[1]) else { continue }
                references[slot, default: [:]][charger] = CoverImageReference(
                    pictureID: pictureID, hash: hash
                )
            }
        }
        return references
    }

    private func persistCoverSyncedSlots() {
        UserDefaults.standard.set(
            coverSyncedSlots.sorted(), forKey: Self.coverSyncedSlotsKey
        )
    }

    /// Straight into `UserDefaults` rather than through ``Preferences``: this is
    /// not a setting anybody chose, it is a record of what this Mac has already
    /// done, and it has no row in the settings UI to earn a place in the
    /// settings model.
    private static let coverSyncedSlotsKey = "coverSyncedSlots"

    private static func loadCoverSyncedSlots() -> Set<Int> {
        let stored = UserDefaults.standard.array(forKey: coverSyncedSlotsKey) as? [Int] ?? []
        // A slot index from an older build — or from a hand-edited plist — must
        // not become a warning attached to a slot that cannot exist.
        return Set(stored.filter {
            (0..<ModelScreenArtworkStore.maximumCustomImages).contains($0)
        })
    }

    /// Everything the result card used to print under itself.
    ///
    /// Deliberately untranslated: the audience is a bug report, and a log line
    /// that changes shape with the reader's language is one nobody can grep.
    /// ``CoverVerification`` is switched over here for the same reason the card
    /// switches over it — 「没能确认」 has to stay distinguishable from 「确认了」
    /// in the record too, and the reason it could not be confirmed is exactly
    /// the part the card stopped showing.
    private static func coverEvidence(_ outcome: CoverTransferOutcome) -> String {
        let verdict: String
        switch outcome.verification {
        case .witnessed(let before):
            verdict = "witnessed: 0xE1 \(before) -> \(outcome.reportedPictureID)"
        case .inconclusive(.alreadyShowingThisPicture(let id)):
            verdict = "inconclusive: 0xE1 already reported \(id) before the push"
        case .inconclusive(.beforeStateUnreadable):
            verdict = "inconclusive: 0xE1 unreadable before the push, "
                + "now \(outcome.reportedPictureID)"
        }
        return "pushed id \(outcome.pictureID), \(outcome.byteCount) B, "
            + "\(outcome.chunkCount) chunks, "
            + "\(outcome.indexedCheckpoints)/\(outcome.checkpointCount) "
            + "checkpoints carried an index; " + verdict
    }

    /// Groups a failure by what the user can do about it, not by which line threw.
    ///
    /// ``CoverTransferError/pixelsMayHaveLanded`` is the seam that matters:
    /// 「一个字节都没写进去」 and 「有一部分已经留在充电器里，删不掉」 are different
    /// things to tell someone, and only the error knows which happened.
    private static func classifyCoverFailure(_ error: Error) -> CoverPushFailure {
        guard let transfer = error as? CoverTransferError else {
            // `SessionError.notReady` is thrown by the readiness gate before the
            // first frame; anything else here never got started either.
            return CoverPushFailure(
                remedy: .nothingWritten,
                detail: describe(error),
                suggestsCloudID: false,
                pixelsMayHaveLanded: false,
                diagnostic: "failed before the first frame: \(error)"
            )
        }

        let remedy: CoverPushFailure.Remedy
        var suggestsCloudID = false
        switch transfer {
        case .emptyImage, .tooManyChunks, .alreadyRunning,
             .irreversibilityNotAcknowledged, .hashMismatch,
             .selectUnanswered, .startUnanswered:
            remedy = .nothingWritten
        // Cancelling during 「正在选图」, before the first slice has gone out, is
        // the ordinary way this button gets pressed: the user changes their mind
        // while the charger is still being asked. `pixelsMayHaveLanded` is true
        // for every `.cancelled`, which is right for the case it was written for
        // and wrong for this one — it told somebody who had written nothing that
        // one of the four undeletable slots was now spent, and the four are the
        // reason the confirm panel exists at all.
        case .cancelled(let sent, _) where sent == 0,
             .budgetExhausted(let sent, _) where sent == 0:
            remedy = .nothingWritten
        case .selectRejected, .startRejected:
            // An explicit refusal at the naming or declaring step is the shape a
            // rejected `SmallChargingUrl` placeholder would take: the firmware
            // saying it wants an id its cloud minted. Silence is not — that is a
            // link diagnosis, so the cloud line stays off for the unanswered
            // cases even though they are equally 「nothing was written」.
            remedy = .nothingWritten
            suggestsCloudID = true
        case .chunkSendFailed, .acknowledgementTimedOut, .chunkRejected,
             .cancelled, .budgetExhausted:
            remedy = .interrupted
        case .progressMismatch:
            remedy = .lostSlices
        case .notShownAfterTransfer:
            remedy = .selectionDidNotTake
        }
        return CoverPushFailure(
            remedy: remedy,
            detail: coverFailureDetail(transfer),
            suggestsCloudID: suggestsCloudID,
            pixelsMayHaveLanded: transfer.pixelsMayHaveLanded,
            diagnostic: transfer.diagnostic
        )
    }

    /// The one sentence a failure card adds to the two its remedy already puts
    /// on screen — or nil, which is the commonest and the most deliberate answer.
    ///
    /// 「已经写进去一部分」 over 「停下之前已经写进去的部分留在充电器里，没有命令能删…」
    /// is the whole of a cancelled push. A third line naming the slice it
    /// stopped at adds nothing anyone can act on and asks the reader to audit us
    /// instead of to decide. So what earns a line here is a *cause the user can
    /// do something about* — the charger went quiet, the picture will not
    /// convert, the firmware said no — and never a number that proves it. The
    /// numbers all survive, in ``CoverTransferError/diagnostic``, in the log.
    ///
    /// The one distinction this must never blur is the one the remedy carries:
    /// whether pixels are now inside the charger. Cases collapse together here
    /// only when they share a remedy.
    private static func coverFailureDetail(_ error: CoverTransferError) -> String? {
        switch error {
        case .emptyImage, .tooManyChunks:
            return L10n.text("这张图推不过去，换一张试试。")
        case .alreadyRunning:
            return L10n.text("上一次推送还没结束。")
        // Both are ours to have got wrong, not the user's to fix, and both stop
        // before the first byte — 「一个字节都没写进去，可以直接再来一次」 is the
        // whole of what to do, and it is already on the card.
        case .irreversibilityNotAcknowledged, .hashMismatch:
            return nil
        case .selectUnanswered, .startUnanswered:
            return L10n.text("充电器没有回应。")
        // Which of the two commands was refused, and with what status, decides
        // nothing for the reader: either way the charger said no and nothing was
        // written. `suggestsCloudID` adds the one line that *is* actionable.
        case .selectRejected, .startRejected:
            return L10n.text("充电器拒绝了这张图。")
        case .chunkSendFailed, .acknowledgementTimedOut, .budgetExhausted:
            return L10n.text("传到一半中断了。")
        case .chunkRejected:
            return L10n.text("充电器中途报错，停下了。")
        // The user pressed 取消, so the cause is not news; and a slice count is
        // not what 「已经写进去一部分」 is missing.
        case .cancelled:
            return nil
        // 「图没有传完整」 plus its advice says what landed, that it will not be
        // shown, and that it cannot be deleted. Nothing is left to add.
        case .progressMismatch:
            return nil
        // `0xE1` can lag the screen. Looking at the charger settles in a second
        // what a second read-back might not settle at all.
        case .notShownAfterTransfer:
            return L10n.text("先去看一眼充电器的屏幕：如果它已经换了，就不用再管。")
        }
    }

    /// The owner id the session actually uses: normalised when valid, else nil.
    /// Session rebuilds compare THIS, not the raw text — binding a TextField to
    /// the raw string must not tear the BLE link down on every keystroke.
    private static func effectiveOwnerID(_ raw: String) -> String? {
        let normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return PreferencesStore.isValidOwnerUserID(normalized) ? normalized : nil
    }

    private func preferencesChanged(from old: Preferences) {
        store.save(preferences)
        diagnostics.captureRawPayloads = preferences.captureRawPayloads
        reconcileMatter()

        if old.showDockIcon != preferences.showDockIcon {
            applyActivationPolicy()
        }
        if old.appearance != preferences.appearance {
            // A turn later, so AppKit's relayout for the new appearance stays
            // out of the SwiftUI update that slides the picker's capsule.
            DispatchQueue.main.async { [weak self] in self?.applyAppearance() }
        }
        if old.demoMode != preferences.demoMode
            || old.demoProduct != preferences.demoProduct
            || old.connectionMode != preferences.connectionMode
            || old.initialSetupCompleted != preferences.initialSetupCompleted
            || Self.effectiveOwnerID(old.ownerUserID) != Self.effectiveOwnerID(preferences.ownerUserID) {
            if old.demoMode != preferences.demoMode { refreshPortShutdownSchedules() }
            if isRunning { buildSession() }
            return
        }
        if !preferences.demoMode,
           old.savedChargers.reconnectOrder != preferences.savedChargers.reconnectOrder {
            let order = preferences.savedChargers.reconnectOrder
            Task { await session?.setRememberedPeripherals(order) }
        }
        if old.writesEnabled != preferences.writesEnabled {
            let enabled = preferences.demoMode || preferences.writesEnabled
            Task { await session?.setWritesEnabled(enabled) }
        }
        if old.pollSeconds != preferences.pollSeconds {
            let interval = Duration.seconds(max(3, preferences.pollSeconds))
            Task { await session?.setPollInterval(interval) }
        }
        if old.launchAtLogin != preferences.launchAtLogin {
            applyLoginItem(preferences.launchAtLogin)
        }
    }

    /// The system is the source of truth for the login item, not our own flag.
    /// `.requiresApproval` counts as success-pending: flipping the flag back off
    /// there would unregister the very request the user is being asked to
    /// approve in System Settings. The guard stops the corrective flag write
    /// from re-entering this method.
    private func applyLoginItem(_ enabled: Bool) {
        guard !isApplyingLoginItem else { return }
        isApplyingLoginItem = true
        defer { isApplyingLoginItem = false }

        var registerError: String?
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            registerError = error.localizedDescription
        }
        loginItemStatus = SMAppService.mainApp.status

        if enabled {
            switch loginItemStatus {
            case .enabled:
                break
            case .requiresApproval:
                setActionMessage(L10n.text("登录项等待批准——请在「系统设置 › 通用 › 登录项」中允许 Charker"))
            default:
                preferences.launchAtLogin = false
                if let registerError {
                    setActionMessage(L10n.format("登录项设置失败：%@", registerError))
                }
            }
        } else if let registerError {
            setActionMessage(L10n.format("登录项设置失败：%@", registerError))
        }
    }

    func refreshLoginItemStatus() {
        // Called as the Advanced page appears; republishing an unchanged
        // value re-rendered the whole window in the middle of the transition.
        let status = SMAppService.mainApp.status
        if status != loginItemStatus { loginItemStatus = status }
    }

    // MARK: - Presentation

    var statusTitle: String { statusTitle(figureDigits: 1) }

    /// `figureDigits` left-pads every watt figure to that many whole digits;
    /// the status item passes the widest it has shown so far.
    func statusTitle(figureDigits: Int) -> String {
        if preferences.showIconOnly { return "" }
        if usesA2345 {
            guard a2345Snapshot.phase == .monitoring, a2345Snapshot.reading != nil else {
                return a2345Snapshot.phase == .waitingForTelemetry
                    ? L10n.text("A2345 等待数据")
                    : L10n.text("A2345 未连接")
            }
            return MenuBarConfig.render(
                preferences.menuBarItems,
                reading: a2345Snapshot.reading,
                stateLabel: activeStatusLabel,
                deviceName: a2345Snapshot.displayName,
                defaultDecimals: preferences.decimals,
                hideIdlePorts: preferences.hideIdlePorts,
                portNicknames: preferences.portNicknames,
                figureDigits: figureDigits
            )
        }
        guard snapshot.phase.isLive, snapshot.telemetry != nil else {
            return StatusTemplate.offlineTitle(snapshot)
        }
        // Staleness is carried by the bolt.badge.clock symbol; a bare "·" suffix
        // here explained nothing. Same renderer as the settings preview — the
        // preview must never look different from the real menu bar.
        return MenuBarConfig.render(
            preferences.menuBarItems, snapshot: snapshot,
            defaultDecimals: preferences.decimals, hideIdlePorts: preferences.hideIdlePorts,
            portNicknames: preferences.portNicknames,
            deviceName: activeDisplayName,
            figureDigits: figureDigits
        )
    }

    /// Whole digits of the widest watt figure the title prints right now.
    var statusFigureDigits: Int {
        if preferences.showIconOnly { return 0 }
        if usesA2345 {
            return MenuBarConfig.widestFigure(
                preferences.menuBarItems,
                reading: a2345Snapshot.reading,
                defaultDecimals: preferences.decimals,
                hideIdlePorts: preferences.hideIdlePorts
            )
        }
        return MenuBarConfig.widestFigure(
            preferences.menuBarItems,
            snapshot: snapshot,
            defaultDecimals: preferences.decimals,
            hideIdlePorts: preferences.hideIdlePorts
        )
    }

    /// The bolt image is forced on while the title is off — a menu-bar item
    /// with neither image nor title would be an invisible click target.
    var statusShowsIcon: Bool {
        preferences.showsMenuBarIcon || preferences.showIconOnly || statusTitle.isEmpty
    }

    /// Symbols offered by the icon inspector. All present since macOS 14;
    /// availability is still verified at pick time and render time.
    static let menuBarIconChoices = [
        "bolt.fill", "bolt", "bolt.circle.fill", "bolt.horizontal.fill",
        "powerplug.fill", "powercord.fill", "battery.100percent.bolt",
        "minus.plus.batteryblock.fill",
    ]

    var statusSymbolName: String {
        if usesA2345 {
            if a2345Snapshot.phase == .monitoring, a2345Snapshot.isStale {
                return "bolt.badge.clock"
            }
            if a2345Snapshot.hasFreshTelemetry {
                let symbol = preferences.menuBarIconSymbol
                return NSImage(systemSymbolName: symbol, accessibilityDescription: nil) != nil
                    ? symbol : "bolt.fill"
            }
            switch a2345Snapshot.phase {
            case .failed: return "bolt.slash"
            default: return "bolt"
            }
        }
        switch snapshot.phase {
        case .monitoring where snapshot.isStale: return "bolt.badge.clock"
        case .monitoring:
            // The user's pick applies to the healthy state; a symbol the OS
            // doesn't know falls back rather than blanking the menu bar.
            let symbol = preferences.menuBarIconSymbol
            return NSImage(systemSymbolName: symbol, accessibilityDescription: nil) != nil
                ? symbol : "bolt.fill"
        case .bluetoothUnavailable, .failed: return "bolt.slash"
        default: return "bolt"
        }
    }

    var diagnosticsPath: String { fileLog.path }

    /// Selects the log in Finder rather than printing its path into the UI.
    func revealDiagnosticsLog() {
        let url = URL(fileURLWithPath: fileLog.path)
        guard FileManager.default.fileExists(atPath: url.path) else {
            NSWorkspace.shared.open(url.deletingLastPathComponent())
            return
        }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    /// Demo telemetry is useful for checking the screen, but must never become
    /// indistinguishable from observations of the user's real charger.
    var displayedEnergyHistory: EnergyHistory {
        if preferences.demoMode { return demoEnergyHistory }
        return usesA2345 ? a2345EnergyHistory : energyHistory
    }

    var displayedEnergyHistoryWarning: String? {
        usesA2345 ? a2345EnergyHistoryWarning : energyHistoryWarning
    }

    var energyHistoryIsEphemeral: Bool { preferences.demoMode }

    var hasActiveEnergySession: Bool {
        displayedEnergyHistory.activeSession != nil
    }

    /// A recovery warning also counts: a corrupt archive can decode to an empty
    /// in-memory history while still leaving both the original and its recovery
    /// copy on disk. The clear action is the user's way to remove those too.
    var canClearEnergyHistory: Bool {
        guard !energyHistoryIsEphemeral else { return false }
        let history = displayedEnergyHistory
        return !history.sessions.isEmpty
            || !history.hourly.isEmpty
            || history.activeSession != nil
            || history.archivedSessionCount > 0
            || history.skippedCompaction != nil
            || displayedEnergyHistoryWarning != nil
    }

    /// Ends only Charker's local energy segment. It neither changes the BLE
    /// session nor sends a command to the charger; the next distinct telemetry
    /// sample becomes the first point of a fresh segment.
    func endCurrentEnergySession() {
        guard hasActiveEnergySession else {
            setActionMessage(L10n.text("当前没有正在记录的能耗段"))
            return
        }

        energySaveTask?.cancel()
        energySaveTask = nil
        if preferences.demoMode {
            demoEnergyHistory.finishCurrentSession()
        } else if usesA2345 {
            a2345EnergyHistory.finishCurrentSession()
            saveEnergyHistory()
        } else {
            energyHistory.finishCurrentSession()
            saveEnergyHistory()
        }
        // Do not reuse the sample that ended the previous segment. Waiting for
        // a new timestamp makes “下一次开始” literal and avoids a zero-time run.
        lastRecordedEnergyAt = activePowerHistory.last?.at
        setActionMessage(L10n.text("本次能耗记录已结束；下一次采样会开始新记录"))
    }

    /// Permanently clears Charker's local energy log without touching the BLE
    /// link or the charger's power delivery. If telemetry is still arriving,
    /// the next distinct sample starts a new segment from zero.
    @discardableResult
    func clearEnergyHistory() -> Bool {
        guard !preferences.demoMode, canClearEnergyHistory else { return false }

        energySaveTask?.cancel()
        energySaveTask = nil
        if usesA2345 {
            var cleared = a2345EnergyHistory
            do {
                try a2345EnergyHistoryStore.clear(&cleared)
                a2345EnergyHistory = cleared
                a2345EnergyHistoryWarning = nil
            } catch {
                try? a2345EnergyHistoryStore.save(a2345EnergyHistory)
                let warning = L10n.format("能耗历史清空失败：%@", error.localizedDescription)
                a2345EnergyHistoryWarning = warning
                setActionMessage(warning)
                return false
            }
        } else {
            var cleared = energyHistory
            do {
                try energyHistoryStore.clear(&cleared)
                energyHistory = cleared
                energyHistoryWarning = nil
            } catch {
                // `removeArchive()` may have deleted the primary file before a
                // recovery-copy deletion failed. Re-save the untouched in-memory
                // value so the failure cannot silently discard the user's history.
                try? energyHistoryStore.save(energyHistory)
                let warning = L10n.format("能耗历史清空失败：%@", error.localizedDescription)
                energyHistoryWarning = warning
                setActionMessage(warning)
                return false
            }
        }
        // Do not let the sample already visible in the active product snapshot
        // immediately reappear as a new zero-length run. Wait for fresh telemetry.
        lastRecordedEnergyAt = activePowerHistory.last?.at
        setActionMessage(L10n.text("能耗记录已清空"))
        return true
    }

    /// Permanently removes one calendar-aligned slice while preserving every
    /// bucket outside it. The active run is reset when it intersects the slice;
    /// fresh telemetry then starts a new run without crossing the deletion.
    @discardableResult
    func clearEnergyHistory(from start: Date, to end: Date) -> Bool {
        guard !preferences.demoMode, start < end else { return false }

        energySaveTask?.cancel()
        energySaveTask = nil
        if usesA2345 {
            var cleared = a2345EnergyHistory
            guard cleared.removeRecords(from: start, to: end) else { return false }
            do {
                try a2345EnergyHistoryStore.replaceAfterRemoval(cleared)
                a2345EnergyHistory = cleared
                a2345EnergyHistoryWarning = nil
            } catch {
                try? a2345EnergyHistoryStore.save(a2345EnergyHistory)
                let warning = L10n.format("能耗历史清空失败：%@", error.localizedDescription)
                a2345EnergyHistoryWarning = warning
                setActionMessage(warning)
                return false
            }
        } else {
            var cleared = energyHistory
            guard cleared.removeRecords(from: start, to: end) else { return false }
            do {
                try energyHistoryStore.replaceAfterRemoval(cleared)
                energyHistory = cleared
                energyHistoryWarning = nil
            } catch {
                // `replaceAfterRemoval` may already have replaced the primary file
                // before deleting a stale recovery copy failed. Restore the
                // untouched value so a reported failure never becomes silent loss.
                try? energyHistoryStore.save(energyHistory)
                let warning = L10n.format("能耗历史清空失败：%@", error.localizedDescription)
                energyHistoryWarning = warning
                setActionMessage(warning)
                return false
            }
        }
        lastRecordedEnergyAt = activePowerHistory.last?.at
        setActionMessage(L10n.text("所选范围的能耗记录已清空"))
        return true
    }

    /// "1.0.0" from a bundled build; nil under `swift run`, where the About page
    /// and sidebar say "开发构建" instead of a fake version.
    var versionText: String? {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String
    }

    // MARK: - Session stats

    struct SessionStats: Equatable {
        var peak: Double
        var average: Double
        var energyWh: Double
        var connectedAt: Date?
    }

    /// Derived from the rolling history: honest about its window (the buffer
    /// holds the last ~600 samples), which at default polling covers the whole
    /// session for hours.
    var sessionStats: SessionStats? {
        let history = activePowerHistory
        guard history.count > 1 else { return nil }
        var peak = 0.0
        var sum = 0.0
        var energyWattSeconds = 0.0
        for (index, sample) in history.enumerated() {
            peak = max(peak, sample.total)
            sum += sample.total
            if index > 0 {
                let previous = history[index - 1]
                let dt = sample.at.timeIntervalSince(previous.at)
                // Gaps (disconnects, sleep) are not energy; skip implausible steps.
                if dt > 0, dt < 120 {
                    energyWattSeconds += dt * (sample.total + previous.total) / 2
                }
            }
        }
        return SessionStats(
            peak: peak,
            average: sum / Double(history.count),
            energyWh: energyWattSeconds / 3600,
            connectedAt: connectedAt
        )
    }

    // MARK: - Charge-done alert

    private func checkChargeDone(_ reading: ChargerReading) {
        guard reading.receivedAt != lastChargeDoneReadingAt else { return }
        lastChargeDoneReadingAt = reading.receivedAt
        if chargeDoneProduct != reading.product {
            chargeDoneProduct = reading.product
            chargeDoneDetector.reset()
        }
        chargeDoneDetector.threshold = Double(preferences.chargeDoneWatts)
        chargeDoneDetector.duration = TimeInterval(preferences.chargeDoneMinutes * 60)
        for port in chargeDoneDetector.observe(reading) {
            alertChargeDone(port, product: reading.product, at: reading.receivedAt)
        }
    }

    private func alertChargeDone(_ port: ChargerPortReading, product: ChargerProduct, at date: Date) {
        let index = port.port.rawValue
        let nickname = index < preferences.portNicknames.count
            ? preferences.portNicknames[index].trimmingCharacters(in: .whitespaces)
            : ""
        let title = nickname.isEmpty
            ? L10n.format("%@ 充满了", port.port.label)
            : L10n.format("%@（%@）充满了", nickname, port.port.label)
        let device = activeDisplayName ?? product.displayName
        diagnostics.record("ALERT", "charge done on \(port.port.label) at \(port.power) W")
        deliverChargeDone(ChargeDoneWebhook.Event(
            title: title, device: device, port: port.port.label,
            voltage: port.voltage, current: port.current, power: port.power, at: date
        ))
    }

    private func deliverChargeDone(_ event: ChargeDoneWebhook.Event) {
        chargeDoneNotifier.post(title: event.title, body: event.device)
        guard let url = ChargeDoneWebhook.url(from: preferences.chargeDoneWebhookURL) else { return }
        let request = ChargeDoneWebhook.request(to: url, event: event)
        Task { [weak self] in
            let failure = await ChargeDoneNotifier.send(request)
            guard let self else { return }
            self.chargeDoneWebhookError = failure
            if let failure { self.diagnostics.record("ALERT", "webhook failed: \(failure)") }
        }
    }

    /// Turning the alert on asks for notification permission there and then,
    /// so the answer is on screen next to the switch rather than at 2 a.m.
    func setChargeDoneAlert(_ enabled: Bool) {
        preferences.chargeDoneAlertEnabled = enabled
        chargeDoneDetector.reset()
        guard enabled else { return }
        refreshChargeDoneAuthorization()
    }

    func refreshChargeDoneAuthorization() {
        guard preferences.chargeDoneAlertEnabled else { return }
        Task { [weak self] in
            guard let self else { return }
            let (problem, evidence) = await self.chargeDoneNotifier.authorize()
            if problem != self.chargeDoneNotificationProblem {
                self.diagnostics.record("ALERT", "notifications: \(evidence)")
            }
            self.chargeDoneNotificationProblem = problem
        }
    }

    /// The same notification and POST a real alert sends, so the URL can be
    /// checked without waiting for a phone to fill up.
    func sendTestChargeDoneAlert() {
        let device = activeDisplayName ?? activeProduct.displayName
        deliverChargeDone(ChargeDoneWebhook.Event(
            title: L10n.text("测试：C1 充满了"), device: device, port: "C1",
            voltage: 5, current: 0.1, power: 0.5, at: Date()
        ))
    }

    func openNotificationSettings() {
        let id = Bundle.main.bundleIdentifier ?? ""
        if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=\(id)") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: - Energy history

    private func recordEnergy(from snapshot: SessionSnapshot) {
        guard let sample = snapshot.history.last,
              sample.at != lastRecordedEnergyAt else { return }
        lastRecordedEnergyAt = sample.at
        let measurement = EnergyMeasurement(
            at: sample.at,
            totalWatts: sample.total,
            perPortWatts: sample.perPort
        )
        if snapshot.isDemo {
            demoEnergyHistory.record(measurement)
        } else {
            energyHistory.record(measurement)
            scheduleEnergySave()
        }
    }

    /// At most one save per 15 s while samples arrive. Restarting the wait on
    /// every sample (one every 1–2 s) meant nothing reached disk until the
    /// feed paused, so a crash mid-charge lost the whole charge.
    private func scheduleEnergySave() {
        guard energySaveTask == nil else { return }
        energySaveTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(15))
            guard !Task.isCancelled, let self else { return }
            self.energySaveTask = nil
            self.saveEnergyHistory()
        }
    }

    private func finishEnergyObservation() {
        energySaveTask?.cancel()
        energySaveTask = nil
        // Session rebuilds can change the selected product before this method
        // runs, so close both stores. `finishCurrentSession` is idempotent and
        // this avoids misclassifying an A2345 demo segment as real history.
        demoEnergyHistory.finishCurrentSession()
        energyHistory.finishCurrentSession()
        a2345EnergyHistory.finishCurrentSession()
        saveEnergyHistory()
        lastRecordedEnergyAt = nil
    }

    /// Closes only the A2345 ledger at account, mode, token and terminal cloud
    /// boundaries. This is separate from the BLE session because the cloud and
    /// demo paths never populate `session`.
    private func finishA2345EnergyObservation() {
        demoEnergyHistory.finishCurrentSession()
        a2345EnergyHistory.finishCurrentSession()
        saveA2345EnergyHistory()
        lastRecordedEnergyAt = nil
    }

    private func saveEnergyHistory() {
        do {
            try energyHistoryStore.save(energyHistory)
            energyHistoryWarning = nil
        } catch {
            energyHistoryWarning = L10n.format("能耗历史保存失败：%@", error.localizedDescription)
        }
        saveA2345EnergyHistory()
    }

    private func saveA2345EnergyHistory() {
        do {
            try a2345EnergyHistoryStore.save(a2345EnergyHistory)
            a2345EnergyHistoryWarning = nil
        } catch {
            a2345EnergyHistoryWarning = L10n.format(
                "能耗历史保存失败：%@",
                error.localizedDescription
            )
        }
    }

    /// A deterministic, explicitly labelled fixture for exercising every range
    /// in demo mode. It is never assigned to or saved through `energyHistory`.
    private static func makeDemoEnergyHistory(
        product: ChargerProduct,
        now: Date = Date()
    ) -> EnergyHistory {
        var history = EnergyHistory()
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: now)

        for dayOffset in -89 ..< 0 {
            // Real logs have quiet days. Leaving a regular gap makes the chart's
            // absence semantics visible instead of painting an implausible wall.
            if abs(dayOffset).isMultiple(of: 11) { continue }
            let day = calendar.date(byAdding: .day, value: dayOffset, to: today) ?? today
            let runCount = abs(dayOffset).isMultiple(of: 4) ? 2 : 1

            for run in 0..<runCount {
                let minuteOfDay = (8 + (abs(dayOffset) % 6) + run * 7) * 60 + run * 13
                let start = calendar.date(byAdding: .minute, value: minuteOfDay, to: day) ?? day
                let observedMinutes = 5 + (abs(dayOffset + run) % 6)
                let base = 38.0 + Double((abs(dayOffset) * 13 + run * 19) % 64)

                for minute in 0...observedMinutes {
                    let at = start.addingTimeInterval(Double(minute) * 60)
                    let wave = Double((minute * 7 + abs(dayOffset)) % 9) - 4
                    let total = max(8, base + wave)
                    let c1Share = 0.46 + Double(abs(dayOffset) % 4) * 0.05
                    let c2Share = run == 0 ? 0.30 : 0.18
                    let c1 = total * c1Share
                    let c2 = total * c2Share
                    let firstThree = [c1, c2, max(0, total - c1 - c2)]
                    let perPort: [Double]
                    if product == .a2345 {
                        // Keep the fixture honest for the six-port product. The
                        // extra ports take a small, stable share and all six are
                        // normalised back to the same total wattage.
                        let unscaled = firstThree + [
                            total * 0.08,
                            total * (run == 0 ? 0.05 : 0.03),
                            total * (abs(dayOffset).isMultiple(of: 3) ? 0.04 : 0.02),
                        ]
                        let scale = total / unscaled.reduce(0, +)
                        perPort = unscaled.map { $0 * scale }
                    } else {
                        perPort = firstThree
                    }
                    history.record(EnergyMeasurement(
                        at: at,
                        totalWatts: total,
                        perPortWatts: perPort
                    ), calendar: calendar)
                }
                history.finishCurrentSession()
            }
        }
        return history
    }

    // MARK: - Actions

    func dismissActionMessage() {
        setActionMessage(nil)
    }

    func setActionMessage(_ text: String?, autoClearAfter seconds: Double? = 12) {
        messageClearTask?.cancel()
        messageClearTask = nil
        lastActionMessage = text
        guard text != nil, let seconds else { return }
        messageClearTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled else { return }
            self?.lastActionMessage = nil
        }
    }

    func setPort(_ port: A2687.Port, on: Bool) {
        guard preferences.demoMode || preferences.writesEnabled, let session else { return }
        Task { await writePort(port, on: on, through: session) }
    }

    /// The write behind ``setPort(_:on:)``, awaitable for callers that have to
    /// act once it has settled. True only when the read-back confirmed it.
    @discardableResult
    private func writePort(_ port: A2687.Port, on: Bool, through session: ChargerSession) async -> Bool {
        setActionMessage(L10n.format("%@：正在发送…", port.label), autoClearAfter: nil)
        do {
            let confirmed = try await session.setPortOutput(port, on: on)
            setActionMessage(confirmed
                ? (on
                    ? L10n.format("%@ 已打开", port.label)
                    : L10n.format("%@ 已关闭", port.label))
                : L10n.format("%@：充电器没有确认，当前状态未知", port.label))
            return confirmed
        } catch {
            noteWriteFailure("port \(port.label) \(on ? "on" : "off")", error)
            setActionMessage(L10n.format("%@：%@", port.label, Self.describe(error)))
            return false
        }
    }

    /// Arms the charger's own shutdown countdown for one port.
    ///
    /// ``ChargerSession/setPortTimer(_:seconds:)`` returns Void rather than
    /// Bool, and that shapes what this may claim. The acknowledgement is real —
    /// its status byte is checked — but nothing on this firmware reads an armed
    /// timer back, so 「已设定」 is the strongest honest word. 「已确认」 would be
    /// claiming a read-back that does not exist.
    ///
    /// The duration is formatted by ``PortCard/durationText(_:)``, the same
    /// function that wrote the confirmation the user just agreed to.
    func setPortTimer(_ port: A2687.Port, seconds: UInt32) {
        guard preferences.demoMode || preferences.writesEnabled, let session else { return }
        setActionMessage(L10n.format("%@：正在发送…", port.label), autoClearAfter: nil)
        Task { [weak self] in
            do {
                try await session.setPortTimer(port, seconds: seconds)
                await MainActor.run {
                    self?.notePortShutdownSchedule(
                        port: port,
                        seconds: seconds,
                        acceptedAt: Date()
                    )
                    // The persistent result now lives inside this port's own
                    // row. A second, short-lived success notice floating over
                    // the page only repeats it and pulls attention away.
                    self?.setActionMessage(nil)
                }
            } catch {
                await MainActor.run {
                    self?.noteWriteFailure("port timer \(port.label) \(seconds)s", error)
                    self?.setActionMessage(
                        L10n.format("%@：%@", port.label, Self.describe(error))
                    )
                }
            }
        }
    }

    /// Active projections for the charger this app is currently talking to (or
    /// the remembered charger during a reconnect). A timer armed on another
    /// charger must never be presented as belonging to the one now on screen.
    func activePortShutdownSchedules(at date: Date = Date()) -> [PortShutdownSchedule] {
        guard let peripheralID = snapshot.peripheralID ?? store.peripheralID else { return [] }
        return portShutdownSchedules.filter {
            $0.peripheralID == peripheralID && $0.isActive(at: date)
        }
    }

    /// The charger's own running countdown when its port struct reports one,
    /// otherwise the local projection of the last accepted write.
    func activePortShutdownSchedule(
        for port: A2687.Port,
        at date: Date = Date()
    ) -> PortShutdownSchedule? {
        if let telemetry = snapshot.telemetry,
           let running = telemetry.port(port)?.control?.runningCountdown,
           let peripheralID = snapshot.peripheralID ?? store.peripheralID {
            let elapsed = TimeInterval(running.total - running.remaining)
            let reported = PortShutdownSchedule(
                peripheralID: peripheralID,
                port: port,
                durationSeconds: running.total,
                armedAt: telemetry.receivedAt.addingTimeInterval(-elapsed)
            )
            if reported.isActive(at: date) { return reported }
        }
        return activePortShutdownSchedules(at: date).first { $0.port == port }
    }

    /// Cancels a port's countdown (`0x0209` with zero seconds).
    func cancelPortTimer(_ port: A2687.Port) {
        guard preferences.demoMode || preferences.writesEnabled, let session else { return }
        setActionMessage(L10n.format("%@：正在发送…", port.label), autoClearAfter: nil)
        Task { [weak self] in
            do {
                try await session.setPortTimer(port, seconds: 0)
                await MainActor.run {
                    guard let self else { return }
                    let now = Date()
                    self.portShutdownSchedules.removeAll { $0.port == port && $0.peripheralID == (self.snapshot.peripheralID ?? self.store.peripheralID) }
                    if !self.preferences.demoMode {
                        self.portShutdownScheduleStore.save(self.portShutdownSchedules, activeAt: now)
                    }
                    self.setActionMessage(L10n.format("%@ 的倒计时已关闭", port.label))
                }
            } catch {
                await MainActor.run {
                    self?.noteWriteFailure("port timer \(port.label) cancel", error)
                    self?.setActionMessage(L10n.format("%@：%@", port.label, Self.describe(error)))
                }
            }
        }
    }

    /// Replaces only the same device/port. The charger accepts another non-zero
    /// duration as a new countdown, so retaining both would show two mutually
    /// exclusive deadlines for one outlet.
    private func notePortShutdownSchedule(
        port: A2687.Port,
        seconds: UInt32,
        acceptedAt: Date
    ) {
        guard let peripheralID = snapshot.peripheralID ?? store.peripheralID else {
            diagnostics.record(
                "UI", "timer ACK for \(port.label) could not be projected: no peripheral id"
            )
            return
        }
        let schedule = PortShutdownSchedule(
            peripheralID: peripheralID,
            port: port,
            durationSeconds: seconds,
            armedAt: acceptedAt
        )
        portShutdownSchedules.removeAll { $0.id == schedule.id || !$0.isActive(at: acceptedAt) }
        portShutdownSchedules.append(schedule)
        portShutdownSchedules.sort {
            if $0.deadline != $1.deadline { return $0.deadline < $1.deadline }
            return $0.id < $1.id
        }
        // Demo actions belong to the simulated charger only. They stay visible
        // for review this run but must never enter the real charger's history.
        if !preferences.demoMode {
            portShutdownScheduleStore.save(portShutdownSchedules, activeAt: acceptedAt)
        }
        armPortShutdownExpiry(for: schedule)
    }

    /// Reloading on every session start prunes deadlines that elapsed while the
    /// process was not running and re-arms the local retirement tasks. The timer
    /// itself remains charger-owned; these tasks only retire the dashboard row.
    private func refreshPortShutdownSchedules(at date: Date = Date()) {
        portShutdownExpiryTasks.values.forEach { $0.cancel() }
        portShutdownExpiryTasks.removeAll()
        if preferences.demoMode {
            portShutdownSchedules = []
            return
        }
        portShutdownSchedules = portShutdownScheduleStore.load(activeAt: date)
        portShutdownScheduleStore.save(portShutdownSchedules, activeAt: date)
        for schedule in portShutdownSchedules { armPortShutdownExpiry(for: schedule) }
    }

    private func armPortShutdownExpiry(for schedule: PortShutdownSchedule) {
        portShutdownExpiryTasks[schedule.id]?.cancel()
        let id = schedule.id
        let deadline = schedule.deadline
        portShutdownExpiryTasks[id] = Task { [weak self] in
            let delay = max(0, deadline.timeIntervalSinceNow)
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self else { return }
            self.expirePortShutdownSchedule(id: id, expectedDeadline: deadline)
        }
    }

    private func expirePortShutdownSchedule(id: String, expectedDeadline: Date) {
        guard let current = portShutdownSchedules.first(where: { $0.id == id }),
              current.deadline == expectedDeadline else { return }
        let now = Date()
        guard current.deadline <= now else {
            // A wall-clock correction moved the deadline back into the future.
            armPortShutdownExpiry(for: current)
            return
        }
        portShutdownSchedules.removeAll { $0.id == id }
        if !preferences.demoMode {
            portShutdownScheduleStore.save(portShutdownSchedules, activeAt: now)
        }
        portShutdownExpiryTasks[id] = nil
    }

    /// What a failed write means for the person holding the charger — never how
    /// we know it failed.
    ///
    /// The status byte used to be rendered right here, into the dashboard's
    /// notice card: 「充电器拒绝了命令（状态码 0x11）」. `0x11` decides nothing for
    /// the reader and reads as the app showing its working; it belongs in the
    /// log, and ``noteWriteFailure(_:_:)`` puts it there. So did the fallback,
    /// which printed `localizedDescription` — an English `NSError` sentence
    /// nobody translated, dropped into the middle of a Chinese one.
    ///
    /// Subject-neutral on purpose. Three call sites share this, and *what did
    /// not change* differs for each: a refused port write moved no port, a
    /// refused re-selection still leaves the pixels inside the charger, and a
    /// refused mode write leaves the allocation alone. Naming one of them here
    /// would make the sentence wrong for the other two, so each caller frames
    /// the consequence and this says only what the charger did. The one case
    /// that must not be framed at all is ``SessionError/timedOut``: silence is
    /// not a refusal, and claiming nothing happened would be an assertion the
    /// link cannot support.
    private static func describe(_ error: Error) -> String {
        if let settingError = error as? ChargerSettingError {
            return settingError.errorDescription ?? L10n.text("操作没有完成。")
        }
        if let sessionError = error as? SessionError {
            switch sessionError {
            case .notReady: return L10n.text("连接还没就绪，命令没有发出去。")
            case .writesDisabled: return L10n.text("写入开关还没打开，命令没有发出去。")
            case .timedOut: return L10n.text("充电器没有回应，这次操作有没有生效不清楚。")
            case .deviceRejected: return L10n.text("充电器拒绝了这次操作。")
            }
        }
        return L10n.text("操作没有完成。")
    }

    func recordDiagnostic(_ category: String, _ message: String) {
        diagnostics.record(category, message)
    }

    /// Files the evidence half of a failed write where somebody can act on it.
    private func noteWriteFailure(_ what: String, _ error: Error) {
        diagnostics.record("WRITE", "\(what) failed: \(Self.diagnostic(for: error))")
    }

    /// The opcode, the status byte, the raw error. Deliberately untranslated,
    /// for the reason ``coverEvidence(_:)`` gives: a log line that changes shape
    /// with the reader's language is one nobody can grep.
    private static func diagnostic(for error: Error) -> String {
        guard let sessionError = error as? SessionError else { return "\(error)" }
        switch sessionError {
        case .notReady:
            return "session not ready"
        case .writesDisabled:
            return "writes disabled"
        case .timedOut(let opcode):
            return String(format: "0x%04X timed out", Int(opcode))
        case .deviceRejected(let opcode, let status):
            return String(format: "0x%04X rejected, status 0x%02X", Int(opcode), Int(status))
        }
    }

    // MARK: - Apple Home

    private func makeMatterService(logPrefix: String) -> MatterService {
        let service = MatterService(fileLog: fileLog, logPrefix: logPrefix)
        service.onCommand = { [weak self] index, on in
            self?.handleMatterCommand(index: index, on: on)
        }
        return service
    }

    /// Runs the helpers for the charger on screen while the user wants them.
    /// The simulator never reaches Home, and neither does an install that has
    /// not picked its charger yet.
    private func reconcileMatter() {
        let wanted = isRunning && preferences.matterEnabled && !preferences.demoMode
            && preferences.initialSetupCompleted
            ? MatterAccessoryLayout(product: activeProduct)
            : nil
        guard wanted != matterLayout else { return }
        // The other product's snapshot is from a connection that is gone.
        let switchedProduct = matterLayout != nil
        matterLayout = wanted
        matterStates = []
        guard let wanted,
              let folder = EnergyHistoryStore.defaultURL()?
                .deletingLastPathComponent()
                .appendingPathComponent("Matter", isDirectory: true)
        else {
            matterServices.forEach { $0.stop() }
            return
        }
        // Started first, so an outgoing helper never hears the new layout.
        for (service, kind) in [(matter, MatterAccessoryLayout.Kind.grouped), (matterPorts, .bridged)] {
            let layout = MatterAccessoryLayout(product: wanted.product, kind: kind)
            service.start(
                storage: folder.appendingPathComponent(layout.storageName, isDirectory: true),
                name: layout.name,
                labels: layout.labels,
                bridge: kind == .bridged,
                udpPort: layout.udpPort
            )
        }
        if !switchedProduct {
            matterStates = wanted.portStates(a2687: snapshot, a2345: a2345Snapshot)
        }
        matterServices.forEach { $0.update(matterStates) }
    }

    /// Called on every snapshot change, staleness included.
    private func feedMatter() {
        guard let matterLayout else { return }
        let states = matterLayout.portStates(a2687: snapshot, a2345: a2345Snapshot, previous: matterStates)
        guard states != matterStates else { return }
        matterStates = states
        matterServices.forEach { $0.update(states) }
    }

    /// A Home switch request, from either accessory, goes through exactly the
    /// gate the port's own switch in the app does, and is always answered
    /// with the real state.
    private func handleMatterCommand(index: Int, on: Bool) {
        guard let layout = matterLayout, let target = layout.target(at: index) else {
            diagnostics.record("MATTER", "command for unknown port \(index) ignored")
            return
        }
        switch target {
        case .a2687(let port):
            guard preferences.writesEnabled, snapshot.writesEnabled, snapshot.phase.isLive,
                  snapshot.telemetry?.port(port) != nil, let session else {
                refuseMatterCommand(index, label: port.label, reason: preferences.writesEnabled
                    ? L10n.text("需要先连上充电器")
                    : L10n.text("在「高级」里打开「允许端口开关」后才能操作"))
                return
            }
            Task { [weak self] in
                await self?.writePort(port, on: on, through: session)
                self?.resendMatter(index: index)
            }
        case .a2345(let group):
            if let blocker = a2345PortControlBlocker {
                refuseMatterCommand(index, label: group.label, reason: blocker)
                return
            }
            guard a2345Snapshot.settings?.portControls[group] != nil else {
                refuseMatterCommand(index, label: group.label, reason: L10n.text("正在读取充电器设置"))
                return
            }
            // `sendA2345` shows the new switch state at once. If the charger
            // then refuses, the answer still carries it until the read-back
            // snapshot corrects the app and Home together.
            sendA2345(.setPortOutput(group, on: on), label: group.label) { [weak self] _ in
                self?.resendMatter(index: index)
            }
        }
    }

    private func refuseMatterCommand(_ index: Int, label: String, reason: String) {
        resendMatter(index: index)
        setActionMessage(L10n.format("已忽略「家庭」对 %@ 的操作：%@", label, reason))
    }

    /// Both accessories show the port, so both hear its real state.
    private func resendMatter(index: Int) {
        matterServices.forEach { $0.resend(index: index) }
    }

    // MARK: - Display settings

    /// Why the confirmed display controls cannot write right now.
    ///
    /// The frame shapes were physically verified on v0.0.5.2. Keeping an exact
    /// firmware allow-list is intentional: a future firmware can still be read,
    /// but Charker will not silently assume its write contract stayed identical.
    /// The demo fixture reports that same version and implements the same ACK +
    /// reconnect/read-back path, so these reversible controls remain useful in
    /// simulation without weakening the real-hardware gate.
    var chargerSettingBlocker: String? {
        guard session != nil, snapshot.phase.isLive else {
            return L10n.text("需要先连上充电器")
        }
        let reportedVersion = snapshot.deviceInfo.firmwareVersion?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let version = reportedVersion.map { $0.hasPrefix("v") ? String($0.dropFirst()) : $0 }
        guard version == "0.0.5.2" else {
            return L10n.text("这些写入目前只在固件 v0.0.5.2 上验证过")
        }
        return nil
    }

    var isChangingChargerSetting: Bool {
        guard let outcome = chargerSettingChange?.outcome else { return false }
        return outcome == .sending || outcome == .reconnecting
    }

    /// Sends a confirmed display-setting command, reconnects, and then lets
    /// `resolveChargerSettingChange` compare the new handshake snapshot.
    func setChargerSetting(_ setting: ChargerSetting) {
        guard chargerSettingBlocker == nil, let session else { return }
        guard !isChangingChargerSetting, chargingModeChange?.outcome != .sending else { return }

        let change = ChargerSettingChange(setting: setting, outcome: .sending)
        noteChargerSettingChange(change, clearAfter: nil)
        Task { [weak self] in
            do {
                try await session.setChargerSetting(setting)
                guard let self, self.chargerSettingChange?.id == change.id else { return }
                var reconnecting = change
                reconnecting.outcome = .reconnecting
                reconnecting.verificationStartedAt = Date()
                self.noteChargerSettingChange(reconnecting, clearAfter: nil)
                self.beginChargerSettingVerificationTimeout(for: reconnecting)
                await session.reconnectNow()
            } catch {
                guard let self, self.chargerSettingChange?.id == change.id else { return }
                self.noteWriteFailure(
                    String(format: "display setting 0x%04X", Int(setting.opcode)), error
                )
                var failed = change
                failed.outcome = .failed(Self.describe(error))
                self.noteChargerSettingChange(failed, clearAfter: 10)
            }
        }
    }

    private func beginChargerSettingVerificationTimeout(for change: ChargerSettingChange) {
        chargerSettingVerificationTask?.cancel()
        chargerSettingVerificationTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(30))
            guard !Task.isCancelled, let self,
                  var current = self.chargerSettingChange,
                  current.id == change.id, current.outcome == .reconnecting else { return }
            if current.setting.readbackMatches(nil) == nil {
                // Language has no read-back field. Its successful ACK remains a
                // firm fact even if the monitoring link did not return in time.
                current.outcome = .accepted
                self.noteChargerSettingChange(current, clearAfter: 8)
            } else {
                current.outcome = .unconfirmed
                self.noteChargerSettingChange(current, clearAfter: nil)
            }
        }
    }

    private func noteChargerSettingChange(
        _ change: ChargerSettingChange?, clearAfter seconds: Double?
    ) {
        chargerSettingClearTask?.cancel()
        chargerSettingClearTask = nil
        if change == nil || change?.outcome != .reconnecting {
            chargerSettingVerificationTask?.cancel()
            chargerSettingVerificationTask = nil
        }
        chargerSettingChange = change
        guard change != nil, let seconds else { return }
        chargerSettingClearTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled else { return }
            self?.chargerSettingChange = nil
        }
    }

    // MARK: - 充电模式

    /// Why the charging mode cannot be switched right now, in one sentence, or
    /// nil when it can.
    ///
    /// A greyed-out control with no reason attached leaves the user guessing why
    /// it cannot be used. Demo telemetry currently has no charging-mode field,
    /// so the UI renders a reading dash and never offers the picker; it needs no
    /// separate mode-wide prohibition here.
    ///
    /// Deliberately does **not** consult `writesEnabled`, for the reason
    /// ``ChargerSession/setChargingMode(_:)`` sets out: that switch is the port
    /// opt-in, its label talks about cutting power to a port, and this write
    /// cuts nothing off.
    var chargingModeBlocker: String? {
        guard session != nil, snapshot.phase.isLive else {
            return L10n.text("需要先连上充电器")
        }
        return nil
    }

    /// Switches the charger's power-allocation mode.
    ///
    /// **A `false` here is not a failure, and must never be reported as one.**
    /// ``ChargerSession/setChargingMode(_:)`` returns `true` only when the
    /// settings field came back holding the code that was sent. It returns
    /// `false` for two situations that look identical from this side: the write
    /// did nothing, and the write worked while the settings snapshot — which is
    /// taken at handshake time — simply does not move until the next link.
    /// Which of the two this firmware does has never been established. Calling
    /// that 「失败」 would send the user to retry a write that may well have
    /// landed, and every retry re-negotiates the charger's allocation for real.
    /// So the honest report is that the command went out and this connection
    /// cannot show the result yet.
    ///
    /// A thrown error is the failure case, and only that.
    func setChargingMode(_ mode: ChargingMode) {
        guard chargingModeBlocker == nil, let session else { return }
        guard chargingModeChange?.outcome != .sending, !isChangingChargerSetting else { return }
        noteChargingModeChange(
            ChargingModeChange(mode: mode, outcome: .sending), clearAfter: nil
        )
        Task { [weak self] in
            do {
                let confirmed = try await session.setChargingMode(mode)
                await MainActor.run { self?.finishChargingModeChange(mode, confirmed: confirmed) }
            } catch {
                await MainActor.run { self?.failChargingModeChange(mode, error) }
            }
        }
    }

    /// Custom mode with the user's C1–C3 limits. Reported through the same
    /// note as the preset modes.
    func setCustomChargingMode(_ power: CustomChargingPower) {
        guard chargingModeBlocker == nil, power.isValid, let session else { return }
        guard chargingModeChange?.outcome != .sending, !isChangingChargerSetting else { return }
        noteChargingModeChange(
            ChargingModeChange(mode: .custom, outcome: .sending), clearAfter: nil
        )
        Task { [weak self] in
            do {
                let confirmed = try await session.setCustomChargingMode(power)
                await MainActor.run { self?.finishChargingModeChange(.custom, confirmed: confirmed) }
            } catch {
                await MainActor.run { self?.failChargingModeChange(.custom, error) }
            }
        }
    }

    private func finishChargingModeChange(_ mode: ChargingMode, confirmed: Bool) {
        diagnostics.record(
            "WRITE",
            String(format: "charging mode 0x%02X: settings read-back ", Int(mode.code))
                + (confirmed ? "matches" : "unchanged")
        )
        guard confirmed else {
            // Left standing rather than timed out. The note ends by asking the
            // user to reconnect and look at the row again, which is not an
            // errand anyone should have to hold in their head while a countdown
            // runs; `retireChargingModeNoteIfAnswered` takes it down the moment
            // the row can answer for itself.
            noteChargingModeChange(
                ChargingModeChange(mode: mode, outcome: .unconfirmed), clearAfter: nil
            )
            return
        }
        noteChargingModeChange(
            ChargingModeChange(mode: mode, outcome: .confirmed), clearAfter: 6
        )
    }

    private func failChargingModeChange(_ mode: ChargingMode, _ error: Error) {
        noteWriteFailure(String(format: "charging mode 0x%02X", Int(mode.code)), error)
        noteChargingModeChange(
            ChargingModeChange(mode: mode, outcome: .failed(Self.describe(error))),
            clearAfter: 10
        )
    }

    private func noteChargingModeChange(
        _ change: ChargingModeChange?, clearAfter seconds: Double?
    ) {
        chargingModeClearTask?.cancel()
        chargingModeClearTask = nil
        chargingModeChange = change
        guard change != nil, let seconds else { return }
        chargingModeClearTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled else { return }
            self?.chargingModeChange = nil
        }
    }

    // MARK: - Anker account

    /// Signs in for one of two intentionally distinct purposes. A2687 keeps
    /// only the public owner id required by its BLE handshake. A2345 persists
    /// the short-lived access token in Keychain because its connection is an
    /// account-scoped cloud subscription. Neither path stores the password.
    func signIn(
        email: String,
        password: String,
        country: String,
        connectA2345: Bool = false
    ) async -> Bool {
        let client = AnkerAccountClient()
        return await finishSignIn(
            connectA2345: connectA2345,
            authenticate: { try await client.authenticate(email: email, password: password, country: country) },
            login: { try await client.login(email: email, password: password, country: country) }
        )
    }

    func signIn(
        phoneNumber: String,
        verificationCode: String,
        client: AnkerAccountClient,
        connectA2345: Bool = false
    ) async -> Bool {
        await finishSignIn(
            connectA2345: connectA2345,
            authenticate: { try await client.authenticate(phoneNumber: phoneNumber, verificationCode: verificationCode) },
            login: { try await client.login(phoneNumber: phoneNumber, verificationCode: verificationCode) }
        )
    }

    func sendPhoneVerificationCode(_ phoneNumber: String, client: AnkerAccountClient) async -> Bool {
        signInError = nil
        do {
            try Task.checkCancellation()
            try await client.sendPhoneVerificationCode(phoneNumber: phoneNumber)
            try Task.checkCancellation()
            return true
        } catch {
            guard !Task.isCancelled else { return false }
            signInError = (error as? AnkerLoginError)?.errorDescription ?? error.localizedDescription
            return false
        }
    }

    private func finishSignIn(
        connectA2345: Bool,
        authenticate: () async throws -> AnkerAuthentication,
        login: () async throws -> AnkerAccount
    ) async -> Bool {
        guard !isSigningIn, !Task.isCancelled else { return false }
        let previousA2345Phase = a2345Snapshot.phase
        isSigningIn = true
        signInError = nil
        defer { isSigningIn = false }
        do {
            if connectA2345 {
                a2345Snapshot.phase = .signingIn
                let authentication = try await authenticate()
                // Closing the sheet cancels its task. Check after the network
                // suspension and before the first persistent side effect so a
                // late response can never save a token or switch products.
                try Task.checkCancellation()
                try a2345AuthenticationStore.save(authentication)
                hasStoredA2345Authentication = true
                accountNickname = authentication.account.nickname

                var updated = preferences
                // Keeping the public user id also means switching back to this
                // account's A2687 later does not require another login.
                updated.ownerUserID = authentication.account.userID
                updated.connectionMode = "cloud"
                updated.demoMode = false
                let preferencesWillRebuildSession = preferences.demoMode != updated.demoMode
                    || preferences.connectionMode != updated.connectionMode
                    || Self.effectiveOwnerID(preferences.ownerUserID)
                        != Self.effectiveOwnerID(updated.ownerUserID)
                preferences = updated
                // A product/mode/account change rebuilds the session from the
                // preference observer. Only restart explicitly when the user
                // refreshed credentials for the already-selected account.
                if isRunning, !preferencesWillRebuildSession { startA2345Cloud() }
                setActionMessage(L10n.text("账号已验证，正在连接 A2345"))
            } else {
                let account = try await login()
                // Match the token-bearing A2345 path: closing the sheet after
                // the request completes must not persist a late account switch.
                try Task.checkCancellation()
                accountNickname = account.nickname
                preferences.ownerUserID = account.userID
                setActionMessage(L10n.text("已获取账号 ID，正在用它重新连接充电器"))
            }
            return true
        } catch is CancellationError {
            if connectA2345, a2345Snapshot.phase == .signingIn {
                a2345Snapshot.phase = previousA2345Phase == .signingIn
                    ? .idle
                    : previousA2345Phase
            }
            return false
        } catch {
            if !Task.isCancelled {
                signInError = (error as? AnkerLoginError)?.errorDescription ?? error.localizedDescription
            }
            if connectA2345, a2345Snapshot.phase == .signingIn {
                a2345Snapshot.phase = previousA2345Phase == .signingIn
                    ? .idle
                    : previousA2345Phase
            }
            return false
        }
    }

    func clearSignInError() {
        signInError = nil
    }

    /// Best guess at the account's region, only used to prefill the picker.
    /// Falls back to a code Anker actually accepts if the Mac's region is not one.
    var defaultCountryCode: String {
        let system = Locale.current.region?.identifier ?? ""
        return AnkerRegion.named(system)?.code ?? "CN"
    }

    func exportDiagnostics() {
        let a2345Device = a2345Snapshot.device
        let header: [String: String] = [
            "app": "Charker \(versionText ?? "dev")",
            "macOS": ProcessInfo.processInfo.operatingSystemVersionString,
            "mode": preferences.demoMode
                ? "demo-\(activeProduct.rawValue)"
                : (usesA2345 ? "anker-cloud" : "bluetooth"),
            "device": usesA2345
                ? ChargerProduct.a2345.displayName
                : (snapshot.deviceInfo.productName ?? "unknown"),
            "firmware": usesA2345
                ? (a2345Device?.firmwareVersion ?? "unknown")
                : (snapshot.deviceInfo.firmwareVersion ?? "unknown"),
            "serial": Redact.identifier(
                usesA2345 ? a2345Device?.serialNumber : snapshot.deviceInfo.serialNumber
            ),
            "mac": usesA2345 ? "not-applicable" : Redact.mac(snapshot.deviceInfo.macAddress),
            "phase": activeStatusLabel,
        ]
        let text = diagnostics.export(header: header)

        let panel = NSSavePanel()
        panel.nameFieldStringValue = L10n.text("charker-诊断.txt")
        panel.canCreateDirectories = true
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try text.write(to: url, atomically: true, encoding: .utf8)
            setActionMessage(L10n.text("诊断已保存"))
        } catch {
            setActionMessage(L10n.format("导出失败：%@", error.localizedDescription))
        }
    }
}

/// A charging-mode switch, as the settings card has to see it.
///
/// Four outcomes rather than a `Bool` plus a message, because the third one is
/// the whole point: the charger's settings field is a handshake-time snapshot,
/// and an unchanged read-back after a write covers both 「写没生效」 and 「写生效
/// 了，快照要到下一次连接才动」. Nothing distinguishes them from this side, so
/// ``unconfirmed`` is its own outcome sitting between success and failure, and
/// the card is obliged to say so instead of picking one.
struct ChargingModeChange: Equatable {
    enum Outcome: Equatable {
        /// The command is out and the read-back has not come back yet.
        case sending
        /// The settings field came back holding the code that was sent. The one
        /// self-proving result any write in this protocol can produce.
        case confirmed
        /// The command went out and this connection cannot show whether it took.
        /// Not a failure — see ``AppModel/setChargingMode(_:)``.
        case unconfirmed
        /// The charger refused, or the link never got the command out. Carries
        /// the sentence to show, which never names a status byte.
        case failed(String)
    }

    var mode: ChargingMode
    var outcome: Outcome
}

/// One confirmed display-setting write as it crosses the reconnect required for
/// a trustworthy settings read-back.
struct ChargerSettingChange: Equatable {
    enum Outcome: Equatable {
        case sending
        case reconnecting
        /// A fresh handshake carried the exact value that was sent.
        case confirmed
        /// The charger ACKed a command whose value has no discovered read-back
        /// field (currently language). This is deliberately weaker than
        /// `confirmed` and the UI says so.
        case accepted
        /// ACKed, but a fresh readable value did not prove the change.
        case unconfirmed
        case failed(String)
    }

    let id: UUID
    var setting: ChargerSetting
    var outcome: Outcome
    /// Timestamp and boundary latch prevent the pre-write settings snapshot from
    /// being mistaken for evidence from the requested reconnect.
    var verificationStartedAt: Date?
    var sawReconnectBoundary: Bool

    init(
        id: UUID = UUID(), setting: ChargerSetting, outcome: Outcome,
        verificationStartedAt: Date? = nil, sawReconnectBoundary: Bool = false
    ) {
        self.id = id
        self.setting = setting
        self.outcome = outcome
        self.verificationStartedAt = verificationStartedAt
        self.sawReconnectBoundary = sawReconnectBoundary
    }
}

/// The 同步屏保 push, as the UI has to see it.
///
/// `phase` is an enum rather than a `Bool` plus a message because the ways this
/// ends are not variations on one sentence: a push can fail four ways that need
/// four different next steps, and it can *succeed* two ways that make different
/// claims about whether anybody watched the screen change.
struct CoverPushState: Equatable {
    enum Phase: Equatable {
        case idle
        case running(CoverTransferProgress)
        case done(CoverTransferOutcome)
        case failed(CoverPushFailure)
        /// A `0x021F` re-sent on its own after ``CoverPushFailure/Remedy/selectionDidNotTake``
        /// took. No pixels moved; the charger simply agreed to show what was
        /// already inside it.
        case reselected(reportedID: UInt16)
    }

    var phase = Phase.idle
    /// Which custom screen this push is about. A result belonging to screen 2
    /// must not be shown under screen 1 after the user clicks another thumbnail.
    var slot: Int?
    /// Set the moment 取消 is pressed. The push only stops at the next slice
    /// boundary, so the button has to stop claiming the stop already happened.
    var isStopping = false

    var isRunning: Bool {
        if case .running = phase { return true }
        return false
    }
}

/// A failed push, grouped by what the user can do about it.
struct CoverPushFailure: Equatable {
    enum Remedy: Equatable {
        /// Refused, or never answered, before a single pixel went out. Nothing
        /// is in the charger; retrying costs nothing but time.
        case nothingWritten
        /// Slices were already inside the charger when it stopped. They stay
        /// there — no BLE command erases them.
        case interrupted
        /// The charger's own counter disagreed with ours: slices went missing,
        /// so what is now in the slot is an incomplete image.
        case lostSlices
        /// Every slice was acknowledged and the screen still shows something
        /// else. The pixels are in; only the one-frame selection did not take,
        /// and that can be re-sent on its own.
        case selectionDidNotTake
        /// Pointing the screen back at a picture this Mac pushed earlier was
        /// refused: a later push evicted it. Nothing was written.
        case noLongerInCharger
    }

    var remedy: Remedy
    /// One extra sentence for the card, or nil when the remedy's own two lines
    /// have already said everything — see ``AppModel/coverFailureDetail(_:)``.
    var detail: String?
    /// Whether to add the line about this firmware possibly wanting a
    /// cloud-minted id. Only for an explicit refusal.
    var suggestsCloudID: Bool
    var pixelsMayHaveLanded: Bool
    /// The slice indices, status bytes and cover ids, in English, for the
    /// diagnostics log — see ``CoverTransferError/diagnostic``. Never rendered.
    var diagnostic: String
}

/// The three sentences a remedy is worth, kept in one place because they are one
/// fact told to three surfaces.
///
/// Every one of them answers only「充电器里现在有什么、接下来做什么」. None of them
/// names a slice, a status code or a cover id: those decide nothing for the
/// person reading, and a result that arrives with its working attached reads as
/// a result that is not sure of itself.
extension CoverPushFailure.Remedy {
    /// The card's heading: what is now inside the charger.
    var headline: String {
        switch self {
        case .nothingWritten: return L10n.text("一个字节都没写进去")
        case .interrupted: return L10n.text("已经写进去一部分")
        case .lostSlices: return L10n.text("图没有传完整")
        // 「没看到换过来」 rather than 「没换」. This heading covers a read-back
        // that named another picture *and* one that could not be read at all,
        // and only the first is evidence the screen stayed put. The advice under
        // it is the same either way, so the heading must not be the line that
        // claims more than the read did.
        case .selectionDidNotTake: return L10n.text("图传过去了，没看到屏幕换过来")
        case .noLongerInCharger: return L10n.text("充电器里已经没有这张了")
        }
    }

    /// The line under it: what to do next, and what doing it costs.
    var advice: String {
        switch self {
        case .nothingWritten:
            return L10n.text("这次没有任何数据写进充电器，可以直接再来一次。")
        case .interrupted:
            return L10n.text("停下之前已经写进去的部分留在充电器里，没有命令能删。再推一次是从头完整传一遍，会再占一个位置。")
        // Says the slot cost too. An incomplete image occupies one of the four
        // exactly as a whole one does, so the sentence that omitted it was the
        // one distinction this feature cannot afford to blur.
        case .lostSlices:
            return L10n.text("写进去的是一张不完整的图，充电器不会显示它，也删不掉。再推一次是从头完整传一遍，会再占一个位置。")
        case .selectionDidNotTake:
            return L10n.text("图已经在充电器里了，只差「显示这张」这一步，可以单独再试一次。")
        case .noLongerInCharger:
            return L10n.text("机内只放得下 4 张，后推的图把它挤掉了。再推一次会再占一个位置。")
        }
    }

    /// The same outcome for the status line, which has no heading above it to
    /// lean on. ``headline`` cannot be reused there: 「图传过去了，屏幕没换」 under a
    /// title is a result and on its own is a fragment, and the old prefix
    /// 「屏保没能推上去：」 flatly contradicts two of the four.
    var notice: String {
        switch self {
        case .nothingWritten: return L10n.text("屏保没能推上去，充电器里什么都没写进去")
        case .interrupted: return L10n.text("屏保没推完，已经写进去的部分留在充电器里")
        case .lostSlices: return L10n.text("屏保没有传完整，充电器不会显示它")
        case .selectionDidNotTake: return L10n.text("图已经传进充电器，没看到屏幕换过来")
        case .noLongerInCharger: return L10n.text("充电器里已经没有这张了")
        }
    }
}
