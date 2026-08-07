import Foundation
import UserNotifications

/// Handles a reminder once the system has it.
///
/// Two jobs, both of which are silent failures when nobody does them — and nobody did:
/// the previous version never set a delegate at all.
///
/// Without `willPresent`, a notification arriving while Sticky Notes happens to be the
/// frontmost app is suppressed entirely, on the assumption that an app in front of you can
/// show its own UI. That assumption is wrong for a menu-bar app whose windows sit on the
/// desktop, and it fails exactly when you are most likely to be testing it.
///
/// Without `didReceive`, clicking the banner does nothing at all, which reads as broken even
/// when the reminder itself worked perfectly.
final class NotificationDelegate: NSObject, UNUserNotificationCenterDelegate {

    /// Set once at launch. Clicking a notification is the only thing that ever brings a note
    /// forward — reminders never raise a window on their own.
    @MainActor var onOpenNote: ((UUID) -> Void)?

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .list, .sound]
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        guard response.actionIdentifier == UNNotificationDefaultActionIdentifier,
              let raw = response.notification.request.content
                  .userInfo[ReminderScheduler.noteIDKey] as? String,
              let noteID = UUID(uuidString: raw)
        else { return }
        await MainActor.run { self.onOpenNote?(noteID) }
    }
}
