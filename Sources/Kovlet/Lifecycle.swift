import Foundation
#if canImport(SwiftUI)
import SwiftUI
#endif
#if canImport(UIKit)
import UIKit
#endif
#if canImport(BackgroundTasks) && os(iOS)
import BackgroundTasks
#endif

// Mobile lifecycle (ADR 0017 §1 "Mobile background execution"):
//
// - Background: `pause()` flushes the outbox within the grace period, then
//   closes sockets. On iOS, `scenePhaseChanged(.background)` wraps it in a
//   `beginBackgroundTask` so the OS grants the time.
// - Foreground: `resume()` reconnects at once.
// - Background slots: a `BGAppRefreshTask` handler calls `syncOnce(deadline:)`;
//   `handle(_:)` below does it and completes the task.
//
// SwiftUI:
//
//     WindowGroup { ContentView() }
//         .onChange(of: scenePhase) { kovlet.scenePhaseChanged($0) }
//     // or, on any view: .kovletLifecycle(kovlet)
//
// BGAppRefreshTask (add the identifier to Info.plist `BGTaskSchedulerPermittedIdentifiers`
// and enable the "Background fetch" capability):
//
//     BGTaskScheduler.shared.register(forTaskWithIdentifier: "com.example.todos.sync", using: nil) { task in
//         kovlet.handle(task as! BGAppRefreshTask)
//         // schedule the next BGAppRefreshTaskRequest here
//     }

#if canImport(SwiftUI)
extension KovletClient {
    /// Pauses in the background and resumes in the foreground.
    @MainActor
    public func scenePhaseChanged(_ phase: ScenePhase, grace: TimeInterval = 5) {
        switch phase {
        case .active:
            resume()
        case .background:
            #if canImport(UIKit) && !os(watchOS)
            let background = BackgroundTask()
            background.id = UIApplication.shared.beginBackgroundTask(withName: "Kovlet pause") {
                background.end()
            }
            Task { @MainActor in
                await self.pause(grace: grace)
                background.end()
            }
            #else
            Task { await self.pause(grace: grace) }
            #endif
        default:
            break
        }
    }
}

/// Calls `scenePhaseChanged(_:)` on every scene phase change of the view's scene.
struct KovletLifecycleModifier: ViewModifier {
    let client: KovletClient
    @Environment(\.scenePhase) private var scenePhase

    func body(content: Content) -> some View {
        content.onChange(of: scenePhase) { phase in client.scenePhaseChanged(phase) }
    }
}

extension View {
    /// Pauses Kovlet in the background and resumes it in the foreground.
    public func kovletLifecycle(_ client: KovletClient) -> some View {
        modifier(KovletLifecycleModifier(client: client))
    }
}
#endif

#if canImport(BackgroundTasks) && os(iOS)
extension KovletClient {
    /// Runs `syncOnce` in a background app refresh slot and completes the task.
    /// iOS gives refresh tasks about 30 seconds; the default deadline leaves margin.
    public func handle(_ task: BGAppRefreshTask, deadline: TimeInterval = 25) {
        let done = OneShot()
        let box = TaskBox(task)
        task.expirationHandler = {
            if done.fire() { box.task.setTaskCompleted(success: false) }
        }
        Task {
            let summary = await self.syncOnce(deadline: deadline)
            if done.fire() { box.task.setTaskCompleted(success: summary?.completed ?? false) }
        }
    }
}

private final class TaskBox: @unchecked Sendable {
    let task: BGAppRefreshTask
    init(_ task: BGAppRefreshTask) { self.task = task }
}
#endif

#if canImport(UIKit) && !os(watchOS)
/// A `beginBackgroundTask` identifier, ended exactly once (main thread only).
private final class BackgroundTask: @unchecked Sendable {
    var id: UIBackgroundTaskIdentifier = .invalid
    private let once = OneShot()

    @MainActor
    func end() {
        if once.fire(), id != .invalid { UIApplication.shared.endBackgroundTask(id) }
    }
}
#endif

/// True exactly once.
final class OneShot: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false

    func fire() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if fired { return false }
        fired = true
        return true
    }
}
