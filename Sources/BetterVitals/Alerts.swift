import Foundation
import UserNotifications
import VitalsCore

/// Delivers notifications for the kinds of event the user picked. Permission is requested only when alerts are switched on.
final class Alerts {
    private var last: [EventKind: Date] = [:]

    func enable() async -> Bool {
        (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])) ?? false
    }

    func consider(_ e: NetEvent, prefs: Preferences) {
        guard prefs.alertsEnabled, prefs.alertRules.contains(where: { $0.kind == e.kind && $0.enabled }) else { return }
        if let l = last[e.kind], Date.now.timeIntervalSince(l) < prefs.alertCooldown { return }
        last[e.kind] = .now
        let c = UNMutableNotificationContent()
        c.title = e.title
        c.body = e.detail
        c.sound = e.state == .failure ? .default : nil
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "\(e.kind.rawValue)-\(e.id)", content: c, trigger: nil))
    }
}
