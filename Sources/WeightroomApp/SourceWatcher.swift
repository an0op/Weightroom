import Foundation
import CoreServices

/// Watches model-source directories with FSEvents and reports changes
/// (debounced) so the library can rescan automatically.
///
/// The C callback is bridged via an unretained `self` pointer; the watcher
/// must outlive the stream, which `stop()` guarantees by invalidating it.
final class SourceWatcher: @unchecked Sendable {

    private var stream: FSEventStreamRef?
    private var paths: [URL] = []
    /// Debounce: fire `onChange` once this long after the last event.
    private let quietPeriod: TimeInterval = 4.0
    private let debounceQueue = DispatchQueue(label: "dev.weightroom.fsevents.debounce")
    private var pendingWork: DispatchWorkItem?
    private let onChange: @Sendable () -> Void
    private var started = false

    init(paths: [URL], onChange: @escaping @Sendable () -> Void) {
        self.paths = paths
        self.onChange = onChange
    }

    deinit {
        stop()
    }

    func start() {
        guard !started else { return }
        started = true

        // Only watch paths that exist; FSEventStreamCreate fails on missing dirs.
        let existing = paths.filter { url in
            var isDir: ObjCBool = false
            return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
        }
        guard !existing.isEmpty else { return }

        let context = Unmanaged.passUnretained(self).toOpaque()
        let callback: FSEventStreamCallback = { _, contextRef, _, _, _, _ in
            guard let contextRef else { return }
            let watcher = Unmanaged<SourceWatcher>.fromOpaque(contextRef).takeUnretainedValue()
            watcher.eventFired()
        }

        // The stream copies this struct; `info` is handed back to the callback.
        var streamContext = FSEventStreamContext()
        streamContext.version = 0
        streamContext.info = context
        streamContext.retain = nil
        streamContext.release = nil
        streamContext.copyDescription = nil

        guard let created = FSEventStreamCreate(
            nil, // kCFAllocatorDefault
            callback,
            &streamContext,
            existing as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            1.0, // latency: kernel coalesces events within 1s windows
            FSEventStreamCreateFlags(kFSEventStreamCreateFlagNoDefer | kFSEventStreamCreateFlagWatchRoot)
        ) else {
            started = false
            return
        }
        stream = created
        FSEventStreamSetDispatchQueue(created, debounceQueue)
        FSEventStreamStart(created)
    }

    func stop() {
        guard started else { return }
        started = false
        pendingWork?.cancel()
        pendingWork = nil
        if let stream {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            self.stream = nil
        }
    }

    /// Called on the FSEvents dispatch queue. Debounces bursts of events
    /// (a single model download emits thousands) into one callback.
    private func eventFired() {
        pendingWork?.cancel()
        let work = DispatchWorkItem { [onChange] in
            onChange()
        }
        pendingWork = work
        debounceQueue.asyncAfter(deadline: .now() + quietPeriod, execute: work)
    }
}