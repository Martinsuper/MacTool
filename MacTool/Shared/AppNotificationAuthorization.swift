import UserNotifications

enum AppNotificationAuthorization {
    static func request() {
        Task {
            _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
        }
    }
}
