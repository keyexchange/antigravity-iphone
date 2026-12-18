// Copyright 2026 KeyExchange
// SPDX-License-Identifier: Apache-2.0

import Foundation

/// Posts a user-visible alert: (title, body, sessionId).
public typealias NotificationPoster = @MainActor (String, String, String?) -> Void

#if canImport(UserNotifications)
    import UserNotifications

    /// Local notifications for permission prompts and finished turns while the
    /// app is in the background but its connection is still alive. For alerts
    /// after iOS suspends the app, use the bridge's --notify-webhook.
    public enum SystemNotifier {
        public static func requestAuthorization() {
            UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
        }

        public static func post(title: String, body: String, sessionId: String?) {
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            content.sound = .default
            if let sessionId { content.userInfo = ["sessionId": sessionId] }
            let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
            UNUserNotificationCenter.current().add(request)
        }
    }
#endif
