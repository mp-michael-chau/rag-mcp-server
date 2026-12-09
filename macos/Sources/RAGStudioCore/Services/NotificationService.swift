import Foundation
import UserNotifications

@MainActor
public final class NotificationService {
    public static let shared = NotificationService()
    private var requested = false

    private init() {}

    public func requestAuthorizationIfNeeded() {
        guard !requested, Bundle.main.bundleURL.pathExtension == "app" else { return }
        requested = true
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    public func notifyJobFinished(_ job: JobItem) {
        guard Bundle.main.bundleURL.pathExtension == "app" else { return }
        let content = UNMutableNotificationContent()
        if job.status == "done" {
            content.title = "RAG Studio: Job Completed"
            content.body = job.target
        } else {
            content.title = "RAG Studio: Job Failed"
            content.body = "\(job.target) — \(job.error ?? "Unknown error")"
        }
        content.sound = .default
        let req = UNNotificationRequest(identifier: "job-\(job.id)", content: content, trigger: nil)
        UNUserNotificationCenter.current().add(req)
    }
}
