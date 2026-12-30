import AppKit
import OrangeBeamCore

@MainActor
final class ScrollApplicationRules {
    private let runningApplications: () -> [Int32: String]
    private let observeChanges: (@escaping @MainActor () -> Void) -> () -> Void
    private var cancelObservation: (() -> Void)?
    private var exceptions: [String: ScrollException] = [:]
    private var rulesByPID: [Int32: ScrollException] = [:]

    convenience init() {
        let workspace = NSWorkspace.shared
        self.init(runningApplications: {
            var bundleIDs: [Int32: String] = [:]
            for application in workspace.runningApplications where !application.isTerminated {
                if let bundleID = application.bundleIdentifier {
                    bundleIDs[application.processIdentifier] = bundleID
                }
            }
            return bundleIDs
        }, observeChanges: { onChange in
            // Workspace launch and termination notifications omit some background apps.
            // The runningApplications property changes on the main run loop.
            let observation = workspace.observe(\.runningApplications) { _, _ in
                MainActor.assumeIsolated { onChange() }
            }
            return { observation.invalidate() }
        })
    }

    init(
        runningApplications: @escaping () -> [Int32: String],
        observeChanges: @escaping (@escaping @MainActor () -> Void) -> () -> Void
    ) {
        self.runningApplications = runningApplications
        self.observeChanges = observeChanges
    }

    func apply(_ exceptions: [String: ScrollException]) {
        guard exceptions != self.exceptions else { return }
        self.exceptions = exceptions
        if exceptions.isEmpty {
            stop()
            return
        }
        if cancelObservation == nil {
            cancelObservation = observeChanges { [weak self] in self?.refresh() }
        }
        refresh()
    }

    func stop() {
        cancelObservation?()
        cancelObservation = nil
        exceptions.removeAll()
        rulesByPID.removeAll()
    }

    func exceptions(sourcePID: Int32, targetPID: Int32) -> ScrollException {
        (rulesByPID[sourcePID] ?? []).union(rulesByPID[targetPID] ?? [])
    }

    private func refresh() {
        var rules: [Int32: ScrollException] = [:]
        for (pid, rawID) in runningApplications() where pid > 0 {
            if let bundleID = ScrollException.normalizedBundleID(rawID),
               let exception = exceptions[bundleID], !exception.isEmpty {
                rules[pid] = exception
            }
        }
        rulesByPID = rules
    }
}
