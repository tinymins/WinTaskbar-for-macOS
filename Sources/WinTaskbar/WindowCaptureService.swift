import AppKit
import Combine
import OSLog

struct WindowCaptureFailureBackoff<Key: Hashable & Sendable>: Sendable {
    static var baseDelaySeconds: TimeInterval { 0.5 }
    static var maxDelaySeconds: TimeInterval { 5.0 }

    private struct Entry: Sendable {
        let retryAfter: TimeInterval
        let failures: Int
    }

    private var entries: [Key: Entry] = [:]

    func shouldSkip(_ key: Key, now: TimeInterval) -> Bool {
        guard let entry = entries[key] else { return false }
        return now < entry.retryAfter
    }

    mutating func recordFailure(_ key: Key, now: TimeInterval) {
        let failures = (entries[key]?.failures ?? 0) + 1
        let multiplier = pow(2.0, Double(min(failures - 1, 4)))
        let delay = min(Self.maxDelaySeconds, Self.baseDelaySeconds * multiplier)
        entries[key] = Entry(retryAfter: now + delay, failures: failures)
    }

    mutating func recordSuccess(_ key: Key) {
        entries.removeValue(forKey: key)
    }

    mutating func retain(_ isIncluded: (Key) -> Bool) {
        entries = entries.filter { isIncluded($0.key) }
    }
}

struct WindowCaptureUpdate {
    let ownerPID: pid_t
    let snapshot: WindowLiveSnapshot
    let image: NSImage
    let bestResolution: Bool
}

/// Callers keep their own refresh cadence. This service only shares capture work and results.
@MainActor
final class WindowCaptureService {
    private struct Key: Hashable, Sendable {
        let ownerPID: pid_t
        let windowID: CGWindowID

        init(_ window: WindowInfo) {
            ownerPID = window.ownerPID
            windowID = window.windowID
        }
    }

    private struct CachedCapture {
        let snapshot: WindowLiveSnapshot
        let bestResolution: Bool
        let capturedAt: TimeInterval
    }

    private struct PendingCapture {
        let id: UUID
        let bestResolution: Bool
        let fullResolution: Bool
        let task: Task<WindowLiveSnapshot?, Never>
    }

    private let captureUpdates = PassthroughSubject<WindowCaptureUpdate, Never>()
    var updates: AnyPublisher<WindowCaptureUpdate, Never> { captureUpdates.eraseToAnyPublisher() }

    private let images = WindowThumbnailCache()
    private var captures: [Key: CachedCapture] = [:]
    private var pending: [Key: PendingCapture] = [:]
    private var failureBackoff = WindowCaptureFailureBackoff<Key>()
    private let logger = Logger(subsystem: "io.github.tinymins.WinTaskbar", category: "WindowCapture")

    func cachedImage(for window: WindowInfo) -> NSImage? {
        cachedUpdate(for: window)?.image
    }

    func cachedUpdate(for window: WindowInfo) -> WindowCaptureUpdate? {
        guard let capture = captures[Key(window)],
              let image = images.cachedImage(for: window.windowID) else { return nil }
        return WindowCaptureUpdate(
            ownerPID: window.ownerPID, snapshot: capture.snapshot, image: image, bestResolution: capture.bestResolution
        )
    }

    func capture(
        for window: WindowInfo,
        imageOptions: CGWindowImageOption = [.boundsIgnoreFraming, .bestResolution],
        fullResolution: Bool = false
    ) async -> WindowLiveSnapshot? {
        let key = Key(window)
        guard !Task.isCancelled, !window.isMinimized else { return captures[key]?.snapshot }
        guard CGPreflightScreenCaptureAccess() else { return nil }
        let now = ProcessInfo.processInfo.systemUptime
        if failureBackoff.shouldSkip(key, now: now) {
            return fullResolution ? nil : captures[key]?.snapshot
        }
        let bestResolution = imageOptions.contains(.bestResolution)
        // A frame just obtained by another preview can satisfy this request without another capture.
        let recentFrameLifetime = Double(
            bestResolution
                ? WindowPeekRefreshSession.intervalNanoseconds
                : WindowLiveCaptureCadence.thumbnailIntervalNanoseconds
        ) / 1_000_000_000
        if !fullResolution,
           let cached = captures[key],
           (!bestResolution || cached.bestResolution),
           now - cached.capturedAt < recentFrameLifetime {
            logger.debug("capture-reused window=\(window.windowID)")
            return cached.snapshot
        }
        if let existing = pending[key] {
            logger.debug("capture-joined window=\(window.windowID)")
            let snapshot = await existing.task.value
            guard !Task.isCancelled else { return nil }
            if (bestResolution && !existing.bestResolution)
                || (fullResolution && !existing.fullResolution) {
                return await capture(
                    for: window,
                    imageOptions: imageOptions,
                    fullResolution: fullResolution
                )
            }
            if !fullResolution, existing.fullResolution {
                return captures[key]?.snapshot ?? snapshot
            }
            return snapshot
        }

        let id = UUID()
        let captureStartedAt = now
        let maxDimension = fullResolution ? nil : WindowThumbnailDownsampler.maxPixelDimension
        let task = Task { @MainActor [weak self] in
            let captured = await Task.detached(priority: .userInitiated) { () -> (
                returned: WindowLiveSnapshot,
                thumbnail: WindowLiveSnapshot
            )? in
                guard let snapshot = WindowLiveSnapshotCapture.capture(
                    windowID: window.windowID,
                    ownerPID: window.ownerPID,
                    imageOptions: imageOptions,
                    maxPixelDimension: maxDimension
                ) else { return nil }
                if fullResolution {
                    let downsampled = WindowThumbnailDownsampler.downsampleIfNeeded(snapshot.image)
                    let thumbnail = WindowLiveSnapshot(
                        windowID: snapshot.windowID,
                        frame: snapshot.frame,
                        image: downsampled
                    )
                    return (snapshot, thumbnail)
                }
                return (snapshot, snapshot)
            }.value
            guard let self else { return captured?.returned }
            guard self.pending[key]?.id == id else { return nil }
            self.pending.removeValue(forKey: key)
            if let captured {
                self.failureBackoff.recordSuccess(key)
                let thumbnail = captured.thumbnail
                // Numeric window IDs can be reused by a different owner.
                self.captures = self.captures.filter { $0.key.windowID != key.windowID || $0.key == key }
                let image = NSImage(
                    cgImage: thumbnail.image,
                    size: NSSize(width: thumbnail.image.width, height: thumbnail.image.height)
                )
                self.images.store(image, for: window.windowID)
                self.captures[key] = CachedCapture(
                    snapshot: thumbnail, bestResolution: bestResolution,
                    capturedAt: captureStartedAt
                )
                self.captures = self.captures.filter { self.images.contains($0.key.windowID) }
                self.captureUpdates.send(WindowCaptureUpdate(
                    ownerPID: window.ownerPID, snapshot: thumbnail, image: image, bestResolution: bestResolution
                ))
            } else {
                self.failureBackoff.recordFailure(key, now: ProcessInfo.processInfo.systemUptime)
            }
            self.logger.debug("capture-finished window=\(window.windowID) success=\(captured != nil)")
            return captured?.returned
        }
        pending[key] = PendingCapture(
            id: id,
            bestResolution: bestResolution,
            fullResolution: fullResolution,
            task: task
        )
        logger.debug("capture-start window=\(window.windowID) bestResolution=\(bestResolution) workers=\(self.pending.count)")
        return await task.value
    }

    func removeClosedWindows(liveWindowIDs: Set<CGWindowID>) {
        images.removeClosedWindows(liveWindowIDs: liveWindowIDs)
        captures = captures.filter { liveWindowIDs.contains($0.key.windowID) }
        failureBackoff.retain { liveWindowIDs.contains($0.windowID) }
    }
}
