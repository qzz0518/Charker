import AppKit
import CharkerCore
import Foundation
import UserNotifications

/// Delivers charge-done alerts (#6): a system notification, plus a POST to the
/// user's own URL when one is set. Deciding *when* is ``ChargeDoneDetector``'s job.
@MainActor
final class ChargeDoneNotifier: NSObject, UNUserNotificationCenterDelegate {
    /// `UNUserNotificationCenter` needs an app bundle, and traps in the bare
    /// binary `mise run run` starts.
    static var isAvailable: Bool { Bundle.main.bundleURL.pathExtension == "app" }

    /// Clicking a notification opens the main window.
    var onOpen: (() -> Void)?

    override init() {
        super.init()
        if Self.isAvailable { UNUserNotificationCenter.current().delegate = self }
    }

    /// Asks the first time; afterwards answers with what System Settings says.
    /// `problem` is nil when notifications can be shown, otherwise why not;
    /// `evidence` is what the system actually answered, for the diagnostics log.
    func authorize() async -> (problem: String?, evidence: String) {
        let off = L10n.text("通知已在系统设置里关闭")
        guard Self.isAvailable else { return (off, "no app bundle") }
        let center = UNUserNotificationCenter.current()
        let status = await center.notificationSettings().authorizationStatus
        switch status {
        case .notDetermined:
            do {
                let granted = try await center.requestAuthorization(options: [.alert, .sound])
                return (granted ? nil : off, "status notDetermined, request granted=\(granted)")
            } catch {
                return (
                    L10n.format("通知没能打开：%@", error.localizedDescription),
                    "status notDetermined, request failed: \(error)"
                )
            }
        case .denied:
            return (off, "status denied")
        default:
            return (nil, "status \(status.rawValue)")
        }
    }

    func post(title: String, body: String) {
        guard Self.isAvailable else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        )
    }

    /// Nil when the URL took it, otherwise a sentence for the settings page.
    static func send(_ request: URLRequest) async -> String? {
        do {
            let (_, response) = try await URLSession.shared.data(for: request)
            if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                return L10n.format("推送网址返回了 %d", http.statusCode)
            }
            return nil
        } catch {
            return L10n.format("推送失败：%@", error.localizedDescription)
        }
    }

    /// Shown even while Charker is the active app; the default hides it.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .sound]
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        await MainActor.run { self.onOpen?() }
    }
}
