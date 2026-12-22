import BackgroundTasks
import Foundation

/// The system's own progress for files being transcribed while the app is out of sight: one continued-processing task
/// for the whole queue, which the system may decline (the simulator always does) — the queue then runs while the app
/// is open, and picks up where it stopped when it comes back.
@MainActor final class FileProcessing {
    static let identifier = "app.altranscribe.ios.files"
    private static var registered = false
    private var task: BGContinuedProcessingTask?
    private var submitted = false
    /// Called when the system ends the task early: the queue stops and resumes once the app is opened again.
    var expired: () -> Void = {}

    func begin(title: String, subtitle: String) {
        guard !submitted else { return }
        if !Self.registered {
            // Registered once, when first needed; a second registration of the same identifier ends the app.
            Self.registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: Self.identifier, using: .main) { [weak self] task in
                MainActor.assumeIsolated { self?.started(task) }
            }
        }
        guard Self.registered else { return }
        let request = BGContinuedProcessingTaskRequest(identifier: Self.identifier, title: title, subtitle: subtitle)
        request.strategy = .queue
        do {
            try BGTaskScheduler.shared.submit(request)
            submitted = true
        } catch {
            submitted = false
        }
    }

    private func started(_ task: BGTask) {
        guard let task = task as? BGContinuedProcessingTask else { task.setTaskCompleted(success: false); return }
        // The queue may have finished before the system got round to starting the task.
        guard submitted else { task.setTaskCompleted(success: true); return }
        self.task = task
        task.progress.totalUnitCount = 1000
        task.expirationHandler = { [weak self] in
            Task { @MainActor in
                self?.expired()
                self?.finish(success: false)
            }
        }
    }

    func update(fraction: Double, title: String, subtitle: String) {
        guard let task else { return }
        task.progress.completedUnitCount = Int64(max(0, min(1, fraction)) * 1000)
        task.updateTitle(title, subtitle: subtitle)
    }

    func finish(success: Bool) {
        task?.setTaskCompleted(success: success)
        task = nil
        submitted = false
    }
}
