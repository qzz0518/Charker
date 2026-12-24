import AppKit
import CharkerCore
import Combine
import SwiftUI

/// A normal Mac app: Dock icon, a real window, and a menu bar readout that is one
/// feature among several rather than the whole product.
///
/// The status item stays AppKit. `MenuBarExtra` cannot render the variable-width,
/// tabular-figure title that updates once a second without the menu bar visibly
/// reflowing, and that readout is the point of it.
@main
struct CharkerMainApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var updater = AppUpdater()

    init() {
        // Earliest usable hook. `NSApp` really is nil here, but
        // `NSApplication.shared` instantiates it and the policy sticks; doing this
        // in applicationDidFinishLaunching instead lets a Dock tile flash first.
        NSApplication.shared.setActivationPolicy(
            PreferencesStore().load().showDockIcon ? .regular : .accessory
        )
    }

    /// A bare assignment, like a sidebar click: the page brings its own
    /// entrance (see `SectionEntrance`), and an animated transaction here would
    /// animate the new page's scroll insets too.
    @MainActor
    private static func select(_ section: AppModel.Section, in model: AppModel) {
        model.selectedSection = section
    }

    var body: some Scene {
        Window("Charker", id: AppDelegate.mainWindowID) {
            MainWindowContent(model: appDelegate.model)
                .environmentObject(updater)
        }
        // Only the very first window uses this; AppDelegate then caps it by
        // the screen and widens it when the product needs more.
        .defaultSize(MainWindowSizing.comfortable(for: appDelegate.model.activeProduct))
        .windowToolbarStyle(.unifiedCompact(showsTitle: false))
        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandGroup(after: .appInfo) {
                Button("检查更新…") { updater.checkForUpdates() }
                    .disabled(!updater.canCheckForUpdates)
            }
            // ⌘, is muscle memory; the app's settings live in the main window.
            CommandGroup(replacing: .appSettings) {
                Button("设置…") {
                    Self.select(.menuBar, in: appDelegate.model)
                    appDelegate.openMainWindow()
                }
                .keyboardShortcut(",", modifiers: .command)
            }
            DeviceCommands(
                model: appDelegate.model,
                openMainWindow: { appDelegate.openMainWindow() }
            )
            // ⌘1–⌘7 jump between sidebar sections, macOS-tab style.
            CommandGroup(after: .sidebar) {
                Divider()
                ForEach(Array(AppModel.Section.allCases.enumerated()), id: \.element) { index, section in
                    Button(section.title) {
                        Self.select(section, in: appDelegate.model)
                    }
                    .keyboardShortcut(KeyEquivalent(Character("\(index + 1)")), modifiers: .command)
                }
            }
            CommandGroup(after: .help) {
                Divider()
                Button("关注 @zerah_eth") {
                    guard let profileURL = URL(string: "https://x.com/zerah_eth") else { return }
                    NSWorkspace.shared.open(profileURL)
                }
            }
        }
    }
}

/// Keeps the main window's content replaceable without changing the scene's
/// identity. A closed `Window` keeps its hosting view — and with it the whole
/// overview: text layout caches, charts and the retained SceneKit stages.
/// Swapping that tree for a clear view gives the memory back; reopening the
/// window mounts `RootView` again.
private struct MainWindowContent: View {
    @ObservedObject var model: AppModel

    var body: some View {
        if model.isLightweightMode {
            Color.clear
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .accessibilityHidden(true)
        } else {
            RootView(model: model)
        }
    }
}

/// Keeps the device menu subscribed to product/auth changes. Reading the model
/// directly from `App.body` produced a one-time title and left a dead reconnect
/// action visible when an A2345 account had not been saved yet.
private struct DeviceCommands: Commands {
    @ObservedObject var model: AppModel
    let openMainWindow: () -> Void

    var body: some Commands {
        CommandMenu("设备") {
            if !model.usesA2345 {
                Button("重新连接充电器") { model.reconnect() }
                    .keyboardShortcut("r", modifiers: .command)
            } else if model.a2345Snapshot.isDemo {
                Button("退出模拟") { model.exitDemoMode() }
                    .keyboardShortcut("r", modifiers: .command)
            } else if model.canRetryA2345 {
                Button("重新连接充电器") { model.retryA2345Connection() }
                    .keyboardShortcut("r", modifiers: .command)
            } else {
                Button(a2345ConnectionActionTitle) { showConnection() }
                    .keyboardShortcut("r", modifiers: .command)
            }

            if !model.usesA2345 || model.canRetryA2345 {
                Button(L10n.text(model.usesA2345 ? "打开云端连接" : "重新扫描附近设备")) {
                    selectDevices()
                    if !model.usesA2345 { model.browse() }
                    openMainWindow()
                }
                .keyboardShortcut("r", modifiers: [.command, .shift])
            }
        }
    }

    private var a2345ConnectionActionTitle: String {
        guard model.supportsA2345Cloud else { return L10n.text("查看系统要求") }
        return model.hasRememberedCharger
            ? L10n.text("查看连接状态")
            : L10n.text("登录并连接")
    }

    private func showConnection() {
        selectDevices()
        openMainWindow()
    }

    private func selectDevices() {
        model.selectedSection = .devices
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    static let mainWindowID = "main"

    let model = AppModel()
    private var statusItem: StatusItemController?
    private var lightweightMode: LightweightModeController?
    private var sizingObservers: [AnyCancellable] = []
    private var presenceObservers: [AnyCancellable] = []
    /// The window instance last fitted on opening; a reopened scene is a new one.
    private weak var fittedWindow: NSWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // The charger accepts one client and stops advertising while held, so a
        // second copy of Charker would make the charger invisible to both.
        // The copy this one replaces has already let go of it.
        let replaced = pid_t(UserDefaults.standard.integer(forKey: Self.replacedProcessKey))
        UserDefaults.standard.removeObject(forKey: Self.replacedProcessKey)
        let others = NSRunningApplication.runningApplications(
            withBundleIdentifier: Bundle.main.bundleIdentifier ?? ""
        ).filter { $0 != .current && $0.processIdentifier != replaced }
        if !others.isEmpty {
            others.first?.activate()
            NSApp.terminate(nil)
            return
        }
        // A dev build run straight from the repo has no bundle and would show
        // the generic executable icon in the Dock and app switcher; hand AppKit
        // the real one.
        if Bundle.main.bundleIdentifier == nil, let icon = AppIconImage.image {
            NSApp.applicationIconImage = icon
        }
        statusItem = StatusItemController(model: model, openMainWindow: { [weak self] in
            self?.openMainWindow()
        })
        lightweightMode = LightweightModeController(model: model)
        model.chargeDoneNotifier.onOpen = { [weak self] in self?.openMainWindow() }
        model.refreshChargeDoneAuthorization()
        observeWindowSizing()
        observeMainWindowPresence()
        model.start()
    }

    /// Keeps ``AppModel/mainWindowIsOpen`` current; with the Dock icon off it
    /// decides whether Charker is an accessory app right now.
    private func observeMainWindowPresence() {
        NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)
            .compactMap { $0.object as? NSWindow }
            .sink { [weak self] window in self?.mainWindowShown(window) }
            .store(in: &presenceObservers)
        NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)
            .compactMap { $0.object as? NSWindow }
            .filter { $0.identifier?.rawValue.hasPrefix(Self.mainWindowID) == true }
            // After the close has ordered the window out: a full-screen window
            // still reports itself visible while it closes.
            .sink { [weak self] _ in
                DispatchQueue.main.async { self?.model.mainWindowIsOpen = false }
            }
            .store(in: &presenceObservers)
    }

    private func mainWindowShown(_ window: NSWindow) {
        guard window.identifier?.rawValue.hasPrefix(Self.mainWindowID) == true else { return }
        model.mainWindowIsOpen = true
        // Built while Charker was an accessory app, the window came without a
        // full-screen button.
        if window.collectionBehavior.contains(.fullScreenNone) {
            window.collectionBehavior.remove(.fullScreenNone)
            window.collectionBehavior.insert(.fullScreenPrimary)
        }
    }

    /// Opens the main window at a size where the overview and 设备与连接
    /// need no scrolling, and resizes it again when the product changes.
    private func observeWindowSizing() {
        model.mainWindowDidOpen = { [weak self] window in
            self?.mainWindowShown(window)
            self?.fitOnOpen(window)
        }
        // Fallback for a window whose content attached before the restored
        // frame settled; fitting is once per window instance either way.
        NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)
            .compactMap { $0.object as? NSWindow }
            .sink { [weak self] window in self?.fitOnOpen(window) }
            .store(in: &sizingObservers)
        // `$preferences` fires before the new value is stored, so the product
        // is derived from the emitted value rather than read back.
        model.$preferences
            .map(AppModel.product(for:))
            .removeDuplicates()
            .dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] product in
                guard let window = self?.mainWindow(), window.isVisible else { return }
                MainWindowSizing.fit(window, for: product, exact: true, animate: true)
            }
            .store(in: &sizingObservers)
    }

    /// Quit waits (briefly) for the BLE goodbye: the charger stops advertising
    /// while it thinks a client still holds it, so a dropped-not-closed link
    /// delays it reappearing for other clients. Capped in `shutdown()` so a hung
    /// transport can never wedge quitting.
    private func fitOnOpen(_ window: NSWindow) {
        guard window.identifier?.rawValue.hasPrefix(Self.mainWindowID) == true,
              fittedWindow !== window else { return }
        fittedWindow = window
        // The first launch of this sizing opens at the overview's size once,
        // whatever an older version left behind; after that the size the user
        // chose stays, only widened to the product's comfortable width.
        let defaults = UserDefaults.standard
        let exact = defaults.integer(forKey: Self.windowSizingVersionKey) < Self.windowSizingVersion
        defaults.set(Self.windowSizingVersion, forKey: Self.windowSizingVersionKey)
        let before = window.frame
        MainWindowSizing.fit(window, for: model.activeProduct, exact: exact, animate: false)
        model.recordDiagnostic(
            "UI",
            String(
                format: "main window %.0fx%.0f -> %.0fx%.0f (%@)",
                before.width, before.height, window.frame.width, window.frame.height,
                exact ? "exact" : "grow"
            )
        )
    }

    private static let windowSizingVersionKey = "mainWindowSizingVersion"
    private static let windowSizingVersion = 2

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        Task { @MainActor in
            await model.shutdown()
            if model.reopensAfterQuit { await openReplacement() }
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    private static let replacedProcessKey = "replacedProcess"

    private func openReplacement() async {
        UserDefaults.standard.set(
            Int(ProcessInfo.processInfo.processIdentifier), forKey: Self.replacedProcessKey
        )
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        _ = try? await NSWorkspace.shared.openApplication(
            at: Bundle.main.bundleURL, configuration: configuration
        )
    }

    /// DO NOT REMOVE. With a `Window` scene and an AppKit `NSStatusItem` — and no
    /// `MenuBarExtra` scene — closing the main window terminates the process and
    /// takes the menu bar readout with it. A status item does not keep a SwiftUI
    /// app alive on its own. Measured: without this override the process is gone
    /// one close-button click after launch.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if !hasVisibleWindows { openMainWindow() }
        return true
    }

    func openMainWindow() {
        let wasActive = NSApp.isActive
        let before = Self.describe(mainWindow())
        // Regular before activating, so Stage Manager places the window.
        model.mainWindowIsOpen = true
        NSApp.activate(ignoringOtherApps: true)
        if mainWindow() == nil {
            // SwiftUI has not built the scene yet. RootView bridges
            // @Environment(\.openWindow) into the model on first render — the
            // supported way to materialise a SwiftUI Window — with the legacy
            // responder-chain poke as the fallback for the never-rendered case.
            // A closed window stays in NSApp.windows and takes the path below.
            if let openWindow = model.openMainWindowAction {
                openWindow()
            } else {
                NSApp.sendAction(#selector(NSWindow.newWindowForTab(_:)), to: nil, from: nil)
            }
        }
        if let window = mainWindow() {
            mainWindowShown(window)
            window.makeKeyAndOrderFront(nil)
        }
        // 打开主窗口 was reported doing nothing on macOS 27 and did not
        // reproduce there; an exported diagnostic carries this line back.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self else { return }
            // Activation declined: at least show the window above the frontmost
            // app. Only then — it does not take the keyboard from that app.
            let raised = !NSApp.isActive && mainWindow() != nil
            if raised { mainWindow()?.orderFrontRegardless() }
            // No window came up: do not keep the Dock icon for one.
            if !(mainWindow().map { $0.isVisible || $0.isMiniaturized } ?? false) {
                model.mainWindowIsOpen = false
            }
            let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
            model.recordDiagnostic(
                "UI",
                "open main window: active \(wasActive)->\(NSApp.isActive)"
                    + " policy \(NSApp.activationPolicy().rawValue)"
                    + " action \(model.openMainWindowAction == nil ? "nil" : "set")"
                    + " before[\(before)] after[\(Self.describe(mainWindow()))]"
                    + " raised \(raised)"
                    // Whether it is us is all that matters; another app's
                    // identity is the user's business.
                    + " front \(front == ProcessInfo.processInfo.processIdentifier ? "self" : "other")"
            )
        }
    }

    private static func describe(_ window: NSWindow?) -> String {
        guard let window else { return "none" }
        return "visible \(window.isVisible) mini \(window.isMiniaturized)"
            + " space \(window.isOnActiveSpace) fs \(window.styleMask.contains(.fullScreen))"
            + " key \(window.isKeyWindow) hidden \(NSApp.isHidden)"
    }

    private func mainWindow() -> NSWindow? {
        NSApp.windows.first {
            $0.identifier?.rawValue.hasPrefix(Self.mainWindowID) == true
        }
    }
}
