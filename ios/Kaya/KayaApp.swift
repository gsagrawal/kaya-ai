import BackgroundTasks
import SwiftUI

@main
struct KayaApp: App {
    @StateObject private var model = AppModel.shared
    @Environment(\.scenePhase) private var phase

    /// Must match BGTaskSchedulerPermittedIdentifiers in Info.plist ($(PRODUCT_BUNDLE_IDENTIFIER).refresh).
    private static var refreshID: String { (Bundle.main.bundleIdentifier ?? "kaya") + ".refresh" }

    init() {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: Self.refreshID, using: nil) { task in
            Self.handle(task as! BGAppRefreshTask)
        }
    }

    var body: some Scene {
        WindowGroup {
            StatusView(model: model)
                .task { await model.start() }
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataDidBecomeAvailableNotification)) { _ in
                    Task { await model.sync(trigger: "unlock") }
                }
        }
        .onChange(of: phase) { _, new in
            switch new {
            case .active: Task { await model.sync(trigger: "foreground") }
            case .background: Self.scheduleRefresh()
            default: break
            }
        }
    }

    private static func scheduleRefresh() {
        let request = BGAppRefreshTaskRequest(identifier: refreshID)
        request.earliestBeginDate = Date(timeIntervalSinceNow: 3600)
        try? BGTaskScheduler.shared.submit(request)
    }

    private static func handle(_ task: BGAppRefreshTask) {
        scheduleRefresh()  // always queue the next one first
        let work = Task { @MainActor in
            await AppModel.shared.sync(trigger: "background")  // the same model as the screen: one state, one busy flag
            task.setTaskCompleted(success: !Task.isCancelled)
        }
        task.expirationHandler = { work.cancel() }
    }
}
