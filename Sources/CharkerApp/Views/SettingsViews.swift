import A2687Protocol
import AppKit
import CharkerCore
import CoreImage.CIFilterBuiltins
import ServiceManagement
import SwiftUI

/// Shared chrome so every settings page reads as the same surface as the dashboard.
struct SettingsPage<Content: View>: View {
    let title: String
    @ViewBuilder var content: Content

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Space.l) {
                Text(L10n.text(title)).font(Typo.title).foregroundStyle(Palette.textPrimary)
                content
            }
            .padding(Space.xxl)
            .frame(maxWidth: 620, alignment: .leading)
            // Centered by the scroll view itself. Wrapping the ScrollView in an
            // outer flexible frame displaced the legacy scroller off the
            // window edge under "always show scroll bars".
            .frame(maxWidth: .infinity)
        }
        .background(Palette.bg.ignoresSafeArea())
    }
}

struct SettingsGroup<Content: View>: View {
    var title: String?
    var footnote: String?
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            if let title {
                Text(L10n.text(title))
                    .font(Typo.label)
                    .foregroundStyle(Palette.textSecondary)
                    .padding(.leading, Space.xs)
                    .accessibilityAddTraits(.isHeader)
            }
            SlateCard(padding: Space.l) {
                VStack(alignment: .leading, spacing: Space.m) { content }
                    // Cards must share the column's width; hugging content left
                    // toggle-only groups as ragged pills next to full-width ones.
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.bottom, Space.xxs)
            }
            if let footnote {
                Text(L10n.text(footnote))
                    .font(Typo.caption)
                    .foregroundStyle(Palette.textTertiary)
                    .cjkParagraph(11, target: 1.5)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, Space.xs)
            }
        }
    }
}

// MARK: - Shared rows

/// The one switch row used across all settings: label left, switch right —
/// the pattern every macOS settings pane uses.
struct SwitchRow: View {
    let title: String
    var subtitle: String?
    var titleFont: Font = Typo.body
    @Binding var isOn: Bool

    var body: some View {
        HStack(spacing: Space.m) {
            VStack(alignment: .leading, spacing: 1) {
                Text(L10n.text(title)).font(titleFont).foregroundStyle(Palette.textPrimary)
                if let subtitle {
                    Text(L10n.text(subtitle)).font(Typo.caption).foregroundStyle(Palette.textTertiary)
                }
            }
            Spacer(minLength: Space.m)
            Toggle(L10n.text(title), isOn: $isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
        }
    }
}

/// A bounded numeric preference: label left, live value right, slider with tick
/// marks below. Replaces the stepper, which never showed where the value sat
/// inside its range and made crossing that range a click per unit.
///
/// The value writes through on release, not on every intermediate position:
/// each write saves the whole preference file and re-arms the session's poll
/// timer, and one drag would otherwise fire that dozens of times.
struct SliderRow: View {
    let title: String
    var subtitle: String?
    @Binding var value: Int
    let range: ClosedRange<Int>
    /// Ticks mark real stops — one every `tickStep` units, never decoration.
    var tickStep: Int = 1
    /// Sits beside the number in the UI face: `.rounded` is a no-op on CJK, so
    /// a "6 秒" pushed through the numeral face would split its own typeface.
    var unit: String

    /// The knob's own radius, which its travel is inset by at both ends. The
    /// ticks share the inset so they line up with the positions they name.
    /// Measured off the rendered control, not guessed: 1 pt out is visible as a
    /// tick sitting beside the knob it is supposed to be under.
    private let knobRadius: CGFloat = 10

    @State private var draft: Double
    @State private var dragging = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(
        title: String,
        subtitle: String? = nil,
        value: Binding<Int>,
        range: ClosedRange<Int>,
        tickStep: Int = 1,
        unit: String
    ) {
        self.title = title
        self.subtitle = subtitle
        self._value = value
        self.range = range
        self.tickStep = tickStep
        self.unit = unit
        self._draft = State(initialValue: Double(value.wrappedValue))
    }

    /// What the user is looking at: the position under their finger while
    /// dragging, the committed preference otherwise.
    private var current: Int { Int(draft.rounded()) }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            HStack(spacing: Space.m) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(L10n.text(title)).font(Typo.body).foregroundStyle(Palette.textPrimary)
                    if let subtitle {
                        Text(L10n.text(subtitle)).font(Typo.caption).foregroundStyle(Palette.textTertiary)
                    }
                }
                Spacer(minLength: Space.m)
                valuePill
            }
            VStack(spacing: 5) {
                // Deliberately continuous. Handing the slider a `step` makes
                // AppKit draw one tick per step — 57 hatch marks across this
                // range — so the stops are drawn below instead, and the knob
                // snaps onto the integer when the drag ends.
                Slider(
                    value: $draft,
                    in: Double(range.lowerBound)...Double(range.upperBound)
                ) { editing in
                    dragging = editing
                    if !editing { commit(snapping: true) }
                }
                .labelsHidden()
                // The filled part of the track is energy, like every switch on
                // this page — the system blue would be the one stray hue.
                .tint(Palette.accent)
                ticks
            }
        }
        // Keyboard nudges on a focused slider move the value without ever
        // reporting an edit session, so they commit here instead — without
        // snapping, or a sub-unit arrow press would be pulled straight back and
        // the keyboard could never move the value at all.
        .onChange(of: draft) { _, _ in
            if !dragging { commit(snapping: false) }
        }
        // A preference changed elsewhere (reset, another window) still owns the knob.
        .onChange(of: value) { _, new in
            if !dragging, Int(draft.rounded()) != new { draft = Double(new) }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text(L10n.text(title)))
        .accessibilityValue(Text(L10n.format("%d %@", current, L10n.text(unit))))
    }

    private func commit(snapping: Bool) {
        let clamped = min(max(current, range.lowerBound), range.upperBound)
        if value != clamped { value = clamped }
        if snapping, draft != Double(clamped) { draft = Double(clamped) }
    }

    private var valuePill: some View {
        HStack(spacing: 2) {
            Text("\(current)")
                .font(.numeral(11, .medium))
                .foregroundStyle(Palette.textPrimary)
                .contentTransition(.numericText(value: Double(current)))
            Text(L10n.text(unit))
                .font(.ui(10, .medium))
                .foregroundStyle(Palette.textTertiary)
        }
        // Fixed box: the pill must not resize as the number crosses 9 → 10.
        .frame(minWidth: 40)
        .padding(.horizontal, Space.s)
        .padding(.vertical, 3)
        .background(
            RoundedRectangle(cornerRadius: Radius.chip, style: .continuous)
                .fill(Palette.well)
        )
        .overlay(
            RoundedRectangle(cornerRadius: Radius.chip, style: .continuous)
                .strokeBorder(Palette.stroke, lineWidth: Stroke.hairline)
        )
        .animation(Motion.reduced(Motion.value, reduceMotion), value: current)
    }

    private var ticks: some View {
        let steps = max(1, (range.upperBound - range.lowerBound) / tickStep)
        return HStack(spacing: 0) {
            ForEach(0...steps, id: \.self) { index in
                Circle()
                    .fill(Palette.textTertiary.opacity(0.35))
                    .frame(width: 2, height: 2)
                if index < steps { Spacer(minLength: 0) }
            }
        }
        .padding(.horizontal, knobRadius)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

// MARK: - Menu bar

// MARK: - Advanced

struct AdvancedView: View {
    @ObservedObject var model: AppModel
    @State private var language = AppLanguage.selected()
    @State private var confirmingReopen = false

    var body: some View {
        SettingsPage(title: "高级") {
            SettingsGroup(title: "外观与语言") {
                HStack {
                    Text("语言").font(Typo.body)
                    Spacer()
                    CharkerSegmentedControl(
                        label: "语言",
                        selection: Binding(get: { language }, set: selectLanguage),
                        // Each language under its own name, whichever one is showing.
                        segments: [
                            CharkerSegment("跟随系统", value: .system),
                            CharkerSegment("简体中文", value: .simplifiedChinese),
                            CharkerSegment("English", value: .english),
                        ]
                    )
                    .frame(width: 270)
                }
                .alert("重新打开 Charker 后切换语言", isPresented: $confirmingReopen) {
                    Button("重新打开") {
                        model.reopensAfterQuit = true
                        NSApp.terminate(nil)
                    }
                    .keyboardShortcut(.defaultAction)
                    Button("稍后", role: .cancel) {}
                }
                HStack {
                    Text("窗口外观").font(Typo.body)
                    Spacer()
                    CharkerSegmentedControl(
                        label: "窗口外观",
                        selection: $model.preferences.appearance,
                        segments: [
                            CharkerSegment("跟随系统", value: "system"),
                            CharkerSegment("浅色", value: "light"),
                            CharkerSegment("深色", value: "dark"),
                        ]
                    )
                    .frame(width: 270)
                }
            }

            SettingsGroup(title: "常规") {
                SwitchRow(
                    title: "在程序坞显示图标",
                    subtitle: model.preferences.showDockIcon ? nil : "主窗口关闭后隐藏",
                    isOn: $model.preferences.showDockIcon
                )
                SwitchRow(
                    title: "轻量模式",
                    subtitle: "主窗口关闭 1 分钟后减少内存占用",
                    isOn: $model.preferences.lightweightModeEnabled
                )
                SwitchRow(
                    title: "登录时启动",
                    subtitle: loginStatusText,
                    isOn: $model.preferences.launchAtLogin
                )
                // 3 s is the floor the store and the session both clamp to, so
                // the track stops there rather than offering values that get
                // silently pulled back up.
                SliderRow(
                    title: "轮询间隔",
                    value: $model.preferences.pollSeconds,
                    range: 3...20,
                    unit: "秒"
                )
            }

            ChargeDoneSettings(model: model)

            SettingsGroup(title: "测试") {
                SwitchRow(
                    title: "演示模式（模拟充电器）",
                    isOn: Binding(
                        get: { model.preferences.demoMode },
                        set: { enabled in
                            if enabled {
                                model.enterDemoMode(product: model.activeProduct)
                            } else {
                                model.exitDemoMode()
                            }
                        }
                    )
                )
            }

            SettingsGroup(title: "端口控制") {
                SwitchRow(
                    title: "允许端口开关",
                    isOn: Binding(
                        get: { model.preferences.demoMode || model.preferences.writesEnabled },
                        set: { model.preferences.writesEnabled = $0 }
                    )
                )
                .disabled(model.preferences.demoMode)
            }

            SettingsGroup(title: "诊断") {
                SwitchRow(title: "记录原始报文", isOn: $model.preferences.captureRawPayloads)
                HStack(spacing: Space.s) {
                    Button("导出诊断…") { model.exportDiagnostics() }
                        .buttonStyle(CharkerActionButtonStyle(emphasis: .primary))
                    // The container path is long, mangles under a Chinese user
                    // name, and is only ever wanted in order to open it.
                    Button("在访达中显示") { model.revealDiagnosticsLog() }
                        .buttonStyle(CharkerActionButtonStyle())
                    Spacer()
                }
            }

        }
        .onAppear { model.refreshLoginItemStatus() }
    }

    private func selectLanguage(_ choice: AppLanguage) {
        language = choice
        choice.select()
        let showing: AppLanguage = L10n.locale().language.languageCode == .chinese
            ? .simplifiedChinese : .english
        confirmingReopen = choice.resolved != showing
    }

    /// Only the one status the user has to act on. Every other value narrates
    /// the switch sitting beside it, in SMAppService's vocabulary rather than
    /// theirs — and `.notFound` is reported by any ad-hoc-signed build, not
    /// just the raw binary, so hiding the row on it would take the feature
    /// away from everyone running an unsigned copy. If registration fails,
    /// `applyLoginItem` turns the switch back off and surfaces the system's
    /// own error, which says more than a status label could.
    private var loginStatusText: String? {
        model.loginItemStatus == .requiresApproval
            ? L10n.text("等待在系统设置中批准")
            : nil
    }
}

/// 充满提醒 (#6): one rule — power under N W for M minutes after charging —
/// a notification, and optionally the same alert POSTed to the user's URL.
private struct ChargeDoneSettings: View {
    @ObservedObject var model: AppModel
    @State private var webhookDraft = ""

    private var webhookIsInvalid: Bool {
        let text = webhookDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        return !text.isEmpty && ChargeDoneWebhook.url(from: text) == nil
    }

    var body: some View {
        SettingsGroup(title: "充满提醒") {
            SwitchRow(
                title: "充满时通知",
                subtitle: model.preferences.chargeDoneAlertEnabled
                    ? model.chargeDoneNotificationProblem
                    : nil,
                isOn: Binding(
                    get: { model.preferences.chargeDoneAlertEnabled },
                    set: { model.setChargeDoneAlert($0) }
                )
            )
            if model.preferences.chargeDoneAlertEnabled {
                if model.chargeDoneNotificationProblem != nil {
                    Button("打开通知设置") { model.openNotificationSettings() }
                        .buttonStyle(CharkerActionButtonStyle())
                }
                SliderRow(
                    title: "功率低于",
                    value: $model.preferences.chargeDoneWatts,
                    range: Preferences.chargeDoneWattsRange,
                    unit: "W"
                )
                SliderRow(
                    title: "持续",
                    value: $model.preferences.chargeDoneMinutes,
                    range: Preferences.chargeDoneMinutesRange,
                    unit: "分钟"
                )
                VStack(alignment: .leading, spacing: Space.xs) {
                    HStack(spacing: Space.s) {
                        TextField(L10n.text("推送网址（可选）"), text: $webhookDraft)
                            .textFieldStyle(.roundedBorder)
                            .onSubmit(commitWebhook)
                        Button("发送测试") {
                            commitWebhook()
                            model.sendTestChargeDoneAlert()
                        }
                        .buttonStyle(CharkerActionButtonStyle())
                    }
                    if webhookIsInvalid {
                        Text("只支持 http 或 https 网址")
                            .font(Typo.caption)
                            .foregroundStyle(Palette.dangerText)
                    } else if let error = model.chargeDoneWebhookError {
                        Text(verbatim: error)
                            .font(Typo.caption)
                            .foregroundStyle(Palette.dangerText)
                            .fixedSize(horizontal: false, vertical: true)
                    } else {
                        Text("提醒会以 JSON POST 到这个网址，方糖的地址可以直接填。")
                            .font(Typo.caption)
                            .foregroundStyle(Palette.textTertiary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
        .onAppear {
            webhookDraft = model.preferences.chargeDoneWebhookURL
            model.refreshChargeDoneAuthorization()
        }
        .onDisappear(perform: commitWebhook)
    }

    private func commitWebhook() {
        let text = webhookDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text != model.preferences.chargeDoneWebhookURL else { return }
        model.preferences.chargeDoneWebhookURL = text
    }
}

// MARK: - Apple Home

/// Observes both helpers itself: their status lives on ``MatterService``,
/// whose changes do not redraw views that only observe ``AppModel``.
struct AppleHomeView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var whole: MatterService
    @ObservedObject var ports: MatterService

    private var isOn: Bool { model.preferences.matterEnabled && !model.preferences.demoMode }

    var body: some View {
        SettingsPage(title: "Apple 家庭") {
            SettingsGroup(footnote: isOn ? "Mac 睡眠或 Charker 退出后，「家庭」里会显示「无响应」。" : nil) {
                HStack(spacing: Space.m) {
                    MatterGlyphTile(symbol: "homekit", lit: isOn && isReachable)
                    // Heading weight, like the accessory cards below it: the
                    // switch that governs them must not read lighter than they do.
                    SwitchRow(
                        title: "接入 Apple 家庭",
                        subtitle: subtitle,
                        titleFont: Typo.heading,
                        isOn: Binding(
                            get: { isOn },
                            set: { model.preferences.matterEnabled = $0 }
                        )
                    )
                }
                .disabled(model.preferences.demoMode)
            }

            if isOn {
                // Stacked, not side by side: the column tops out at 620 pt,
                // and half of it cannot hold the code beside its QR.
                MatterAccessoryCard(
                    title: "整台充电器",
                    symbol: "powerplug.fill",
                    names: [layout(.grouped).name],
                    showsInstruction: true,
                    matter: whole
                )
                MatterAccessoryCard(
                    title: "每个端口",
                    symbol: "square.grid.2x2.fill",
                    names: layout(.bridged).labels,
                    showsInstruction: !whole.status.isWaitingForPairing,
                    matter: ports
                )
            }
        }
    }

    private func layout(_ kind: MatterAccessoryLayout.Kind) -> MatterAccessoryLayout {
        MatterAccessoryLayout(product: model.activeProduct, kind: kind)
    }

    /// The most serious state of either helper. Pairing shows in each
    /// accessory's own card.
    private var subtitle: String? {
        if model.preferences.demoMode { return L10n.text("演示模式下不可用") }
        let statuses = [whole.status, ports.status]
        if statuses.contains(.unavailable) { return L10n.text("这个版本不支持") }
        if statuses.contains(.localNetworkDenied) {
            return L10n.text("需要在「系统设置 › 隐私与安全性 › 本地网络」中允许 Charker")
        }
        if statuses.contains(.failed) { return L10n.text("无法启动") }
        if statuses.contains(.restarting) { return L10n.text("出错了，正在重试") }
        if statuses.contains(.starting) { return L10n.text("正在启动…") }
        return nil
    }

    /// Home can find the charger: a helper is up and showing its code, or is
    /// already in Home. Not merely switched on, which the subtitle may be
    /// contradicting.
    private var isReachable: Bool {
        [whole.status, ports.status].contains { $0 == .paired || $0.isWaitingForPairing }
    }
}

private extension MatterService.Status {
    var isWaitingForPairing: Bool {
        if case .waitingForPairing = self { return true }
        return false
    }
}

/// A glyph on a small tile, lit while the thing it stands for is in Home.
private struct MatterGlyphTile: View {
    let symbol: String
    let lit: Bool

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 14, weight: .semibold))
            .foregroundStyle(lit ? Palette.accentText : Palette.textSecondary)
            .frame(width: 32, height: 32)
            .background {
                RoundedRectangle(cornerRadius: Radius.cardInner, style: .continuous)
                    .fill(lit ? Palette.accentWash : Palette.surfaceRaised)
            }
            .overlay {
                RoundedRectangle(cornerRadius: Radius.cardInner, style: .continuous)
                    .strokeBorder(lit ? Palette.accent.opacity(0.32) : Palette.stroke, lineWidth: Stroke.hairline)
            }
            .accessibilityHidden(true)
    }
}

/// One accessory: what Home calls it, then its code until it is in Home, or
/// a way to start over once it is. While its helper is starting only the
/// card's frame shows, so a restart does not collapse the page; when it
/// cannot run there is no card, and the switch's subtitle says why.
private struct MatterAccessoryCard: View {
    let title: String
    let symbol: String
    /// The accessory's name in Home, or the name of each of its tiles.
    let names: [String]
    /// The pairing sentence goes in one panel, however many are showing.
    let showsInstruction: Bool
    @ObservedObject var matter: MatterService
    @State private var confirmingReset = false

    var body: some View {
        switch matter.status {
        case .waitingForPairing(let qr, let manualCode):
            card(paired: false) {
                pairing(qr: qr, manualCode: manualCode)
            }
        case .paired:
            card(paired: true) { EmptyView() }
                .confirmationDialog("重置配对？", isPresented: $confirmingReset) {
                    Button("重置", role: .destructive) { matter.resetPairing() }
                    Button("取消", role: .cancel) {}
                } message: {
                    Text("重置后要在「家庭」App 里删除这个配件，再重新添加。")
                }
        case .starting, .restarting:
            card(paired: nil) { EmptyView() }
        default:
            EmptyView()
        }
    }

    /// `paired` is nil while the helper is starting and has no state yet.
    private func card<Detail: View>(paired: Bool?, @ViewBuilder detail: () -> Detail) -> some View {
        SlateCard {
            VStack(alignment: .leading, spacing: Space.m) {
                header(paired: paired)
                nameChips
                detail()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.bottom, Space.xxs)
        }
    }

    private func header(paired: Bool?) -> some View {
        HStack(spacing: Space.m) {
            HStack(spacing: Space.m) {
                MatterGlyphTile(symbol: symbol, lit: paired == true)
                HStack(spacing: Space.s) {
                    Text(L10n.text(title))
                        .font(Typo.heading)
                        .foregroundStyle(Palette.textPrimary)
                    if let paired {
                        HStack(spacing: Space.xs) {
                            Circle()
                                .fill(paired ? Palette.ok : Palette.idle)
                                .frame(width: 6, height: 6)
                            Text(L10n.text(paired ? "已添加" : "待添加"))
                                .font(Typo.caption.weight(.medium))
                                .foregroundStyle(Palette.textSecondary)
                        }
                    }
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
            Spacer(minLength: Space.m)
            if paired == true { actionsMenu }
        }
    }

    /// Reset is rare and undoes the pairing, so it waits in an overflow menu,
    /// as forgetting a charger does on 设备与连接.
    private var actionsMenu: some View {
        Menu {
            Button("重置配对…", role: .destructive) { confirmingReset = true }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(Palette.textSecondary)
                .frame(width: 28, height: 28)
                .background(Circle().fill(Palette.surfaceRaised))
                .overlay {
                    Circle().strokeBorder(Palette.stroke, lineWidth: Stroke.hairline)
                }
        }
        // `.borderlessButton` keeps only the glyph and tints it with the
        // accent; a plain button keeps the circle drawn above.
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(L10n.format("%@ 的更多操作", L10n.text(title)))
        .accessibilityLabel(Text(L10n.format("%@ 的更多操作", L10n.text(title))))
    }

    private var nameChips: some View {
        HStack(spacing: Space.s) {
            ForEach(names, id: \.self) { Chip(text: $0) }
        }
        .accessibilityElement(children: .combine)
    }

    private func pairing(qr: String, manualCode: String) -> some View {
        HStack(alignment: .center, spacing: Space.xl) {
            MatterQRCode(payload: qr)
            VStack(alignment: .leading, spacing: Space.m) {
                VStack(alignment: .leading, spacing: Space.xs) {
                    Text("配对码")
                        .font(Typo.micro)
                        .foregroundStyle(Palette.textTertiary)
                    HStack(spacing: Space.s) {
                        Text(verbatim: MatterHelperEvent.formattedManualCode(manualCode))
                            .font(Typo.metricSm)
                            .foregroundStyle(Palette.textPrimary)
                            .textSelection(.enabled)
                        // The bare 11 digits: Home's code field takes them as typed.
                        CopyIconButton(value: manualCode, help: "复制配对码")
                    }
                }
                if showsInstruction {
                    Text("在 iPhone「家庭」App 里添加配件，扫描二维码；提示未认证配件时选「仍然添加」。")
                        .font(Typo.caption)
                        .foregroundStyle(Palette.textTertiary)
                        .cjkParagraph(11, target: 1.5)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(Space.m)
        .background {
            RoundedRectangle(cornerRadius: Radius.cardInner, style: .continuous)
                .fill(Palette.well)
        }
        .overlay {
            RoundedRectangle(cornerRadius: Radius.cardInner, style: .continuous)
                .strokeBorder(Palette.stroke, lineWidth: Stroke.hairline)
        }
    }
}

/// The Matter setup QR code on white, quiet zone included, so the iPhone
/// camera reads it in the dark appearance too.
private struct MatterQRCode: View {
    let payload: String

    var body: some View {
        Group {
            if let image = Self.image(for: payload) {
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.none)
                    .scaledToFit()
            } else {
                Color.white
            }
        }
        .frame(width: 136, height: 136)
        // 16 pt plus the image's own one-module border is a quiet zone of
        // just over four modules, the minimum a camera relies on.
        .padding(16)
        .background(Color.white, in: RoundedRectangle(cornerRadius: Radius.control, style: .continuous))
        // Gives the plate an edge on the light well, which is nearly white too.
        .overlay {
            RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
                .strokeBorder(Palette.stroke, lineWidth: Stroke.hairline)
        }
        .accessibilityElement()
        .accessibilityLabel(Text("配对二维码"))
        .accessibilityAddTraits(.isImage)
    }

    /// One payload per helper run and two helpers, so two rendered images.
    @MainActor private static var cache: [String: NSImage] = [:]

    @MainActor private static func image(for payload: String) -> NSImage? {
        if let image = cache[payload] { return image }
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(payload.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        // Nearest-neighbour scaling keeps every module a sharp square.
        let scaled = output.samplingNearest().transformed(by: CGAffineTransform(scaleX: 10, y: 10))
        guard let cgImage = CIContext().createCGImage(scaled, from: scaled.extent) else { return nil }
        let image = NSImage(cgImage: cgImage, size: scaled.extent.size)
        if cache.count >= 2 { cache.removeAll() }
        cache[payload] = image
        return image
    }
}

// MARK: - About

struct AboutView: View {
    @ObservedObject var model: AppModel
    @EnvironmentObject private var updater: AppUpdater
    @State private var markHovering = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let githubURL = URL(string: "https://github.com/qzz0518/Charker")!
    private static let xURL = URL(string: "https://x.com/zerah_eth")!

    var body: some View {
        SettingsPage(title: "关于 Charker") {
            SlateCard {
                HStack(spacing: Space.l) {
                    appMark
                    VStack(alignment: .leading, spacing: Space.xxs) {
                        Text("Charker")
                            .font(Typo.title)
                            .foregroundStyle(Palette.textPrimary)
                        Text(model.versionText.map { L10n.format("版本 %@", $0) } ?? L10n.text("开发构建"))
                            .font(Typo.caption)
                            .foregroundStyle(Palette.textTertiary)
                    }
                    Spacer()
                    HStack(spacing: Space.s) {
                        AboutLinkButton(
                            title: "打开 Charker 的 GitHub 仓库",
                            destination: Self.githubURL,
                            mark: BrandAssets.githubLogo,
                            fallback: "GH",
                            markSize: 19
                        )
                        AboutLinkButton(
                            title: "在 X 上关注 @zerah_eth",
                            destination: Self.xURL,
                            mark: BrandAssets.xLogo,
                            fallback: "X",
                            markSize: 17
                        )
                    }
                }
                .padding(.bottom, Space.xxs)
            }

            SettingsGroup {
                HStack(spacing: Space.m) {
                    Text(L10n.text("软件更新"))
                        .font(Typo.body)
                        .foregroundStyle(Palette.textPrimary)
                    Spacer(minLength: Space.m)
                    Button("检查更新…") { updater.checkForUpdates() }
                        .buttonStyle(CharkerActionButtonStyle(emphasis: .secondary))
                        .disabled(!updater.canCheckForUpdates)
                }
            }

            // Styled as a group footnote, minus the card it would have nothing to sit under.
            Text(L10n.text("独立项目，与 Anker 无关联、未获其背书。Anker、Anker Prime 为 Anker Innovations 的商标。"))
                .font(Typo.caption)
                .foregroundStyle(Palette.textTertiary)
                .cjkParagraph(11, target: 1.5)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, Space.xs)
        }
    }

    /// The real product icon. Only when it truly cannot be found (a dev binary
    /// copied off its build machine) does the drawn bolt stand in. The tilt on
    /// hover is the About page's one wink.
    private var appMark: some View {
        Group {
            if let icon = AppIconImage.image {
                // The icon arrives on Apple's grid — shape, margins and shelf
                // shadow baked in — so it renders untouched, like the Dock does.
                Image(nsImage: icon)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
                    .frame(width: 68, height: 68)
            } else {
                ZStack {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(LinearGradient(
                            colors: [Palette.accent.opacity(0.9), Palette.accentDim],
                            startPoint: .topLeading, endPoint: .bottomTrailing
                        ))
                        .frame(width: 56, height: 56)
                        .shadow(color: Palette.accentGlow, radius: markHovering ? 14 : 8)
                    Image(systemName: "bolt.fill")
                        .font(.system(size: 24, weight: .semibold))
                        .foregroundStyle(.white)
                }
            }
        }
        .rotationEffect(.degrees(markHovering && !reduceMotion ? -6 : 0))
        .animation(Motion.reduced(Motion.pop, reduceMotion), value: markHovering)
        .onHover { markHovering = $0 }
        .accessibilityHidden(true)
    }

}

/// Brand links stay icon-only so the identity card remains about the product,
/// while the tooltip and accessibility name carry the full action. The 40 pt
/// target is deliberately larger than the mark itself for reliable clicking.
private struct AboutLinkButton: View {
    let title: String
    let destination: URL
    let mark: NSImage?
    let fallback: String
    let markSize: CGFloat

    @State private var hovering = false
    @FocusState private var focused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Link(destination: destination) {
            Group {
                if let mark {
                    Image(nsImage: mark)
                        .renderingMode(.template)
                        .resizable()
                        .interpolation(.high)
                        .scaledToFit()
                } else {
                    Text(fallback)
                        .font(.system(size: 10, weight: .semibold, design: .rounded))
                }
            }
            .frame(width: markSize, height: markSize)
            .accessibilityHidden(true)
        }
        .buttonStyle(AboutLinkButtonStyle(
            hovering: hovering,
            focused: focused,
            reduceMotion: reduceMotion
        ))
        .focused($focused)
        .onHover { hovering = $0 }
        .help(L10n.text(title))
        .accessibilityLabel(Text(L10n.text(title)))
    }
}

private struct AboutLinkButtonStyle: ButtonStyle {
    let hovering: Bool
    let focused: Bool
    let reduceMotion: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(hovering || focused ? Palette.accentText : Palette.textSecondary)
            .frame(width: 40, height: 40)
            .background {
                RoundedRectangle(cornerRadius: Radius.cardInner, style: .continuous)
                    .fill(hovering || focused ? Palette.accentWash : Palette.surfaceRaised)
            }
            .overlay {
                RoundedRectangle(cornerRadius: Radius.cardInner, style: .continuous)
                    .strokeBorder(
                        focused
                            ? Palette.accent
                            : (hovering ? Palette.accent.opacity(0.34) : Palette.stroke),
                        lineWidth: focused ? Stroke.focus : Stroke.hairline
                    )
            }
            .contentShape(RoundedRectangle(cornerRadius: Radius.cardInner, style: .continuous))
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.96 : 1)
            .opacity(configuration.isPressed ? 0.80 : 1)
            .animation(Motion.reduced(Motion.ui, reduceMotion), value: hovering)
            .animation(Motion.reduced(Motion.ui, reduceMotion), value: focused)
            .animation(.easeOut(duration: 0.10), value: configuration.isPressed)
    }
}
