import AppKit
import ApplicationServices
import CoreGraphics
import Darwin
import Foundation

enum TaskbarAppClickAction: Equatable {
    case activateApplication
    case doNothing
    case restoreWindow
    case minimizeWindow
    case bringWindowToFront
}

struct TaskbarAppClickPolicy {
    static func action(
        windows: [WindowInfo],
        isApplicationActive: Bool,
        isSingleWindowFocused: Bool,
        minimizeOnClick: Bool = true
    ) -> TaskbarAppClickAction {
        guard windows.count == 1, let window = windows.first else {
            return windows.isEmpty ? .activateApplication : .doNothing
        }
        if window.isMinimized { return .restoreWindow }
        if isApplicationActive && isSingleWindowFocused {
            return minimizeOnClick ? .minimizeWindow : .doNothing
        }
        return .bringWindowToFront
    }
}

struct TaskbarAppPrimaryClickPolicy {
    static func showsPreviewsImmediately(windowCount: Int, previewsEnabled: Bool) -> Bool {
        previewsEnabled && windowCount > 1
    }
}

enum AccessibilityWindowIdentity {
    private typealias GetWindowID = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError

    // AX has no public window-ID attribute. Resolve this SPI optionally so its
    // absence on a future macOS cannot prevent the application from launching.
    private static let getWindowID: GetWindowID? = {
        guard let handle = dlopen(nil, RTLD_LAZY) else { return nil }
        defer { dlclose(handle) }
        guard let symbol = dlsym(handle, "_AXUIElementGetWindow") else { return nil }
        return unsafeBitCast(symbol, to: GetWindowID.self)
    }()

    static var isAvailable: Bool { getWindowID != nil }

    static func windowID(of element: AXUIElement) -> CGWindowID? {
        var windowID = kCGNullWindowID
        guard getWindowID?(element, &windowID) == .success,
              windowID != kCGNullWindowID else { return nil }
        return windowID
    }

    static func windows(of application: AXUIElement) -> [AXUIElement]? {
        var rawWindows: CFTypeRef?
        guard AXUIElementCopyAttributeValue(application, kAXWindowsAttribute as CFString, &rawWindows) == .success,
              var windows = rawWindows as? [AXUIElement] else { return nil }
        for attribute in [kAXFocusedWindowAttribute, kAXMainWindowAttribute] {
            var rawWindow: CFTypeRef?
            guard AXUIElementCopyAttributeValue(application, attribute as CFString, &rawWindow) == .success,
                  let rawWindow,
                  CFGetTypeID(rawWindow) == AXUIElementGetTypeID() else { continue }
            let window = rawWindow as! AXUIElement
            if !windows.contains(where: { CFEqual($0, window) }) { windows.append(window) }
        }
        return windows
    }
}

struct WindowIdentityCandidate {
    let windowID: CGWindowID?
    let title: String?
    let frame: CGRect?
}

struct WindowIdentityPolicy {
    static func matchingIndex(for window: WindowInfo, in candidates: [WindowIdentityCandidate]) -> Int? {
        if let index = candidates.firstIndex(where: { $0.windowID == window.windowID }) { return index }
        let fallbackIndices = candidates.indices.filter { index in
            let candidate = candidates[index]
            guard candidate.windowID == nil,
                  let frame = candidate.frame,
                  abs(frame.minX - window.frame.minX) < 4,
                  abs(frame.minY - window.frame.minY) < 4,
                  abs(frame.width - window.frame.width) < 4,
                  abs(frame.height - window.frame.height) < 4 else { return false }
            return candidate.title == nil || candidate.title == window.title || window.title == "Window"
        }
        // Never guess which same-title/overlapping window to activate or close.
        return fallbackIndices.count == 1 ? fallbackIndices.first : nil
    }
}

struct WindowControlCapabilities: OptionSet, Sendable {
    let rawValue: UInt8

    static let close = WindowControlCapabilities(rawValue: 1 << 0)
    static let minimize = WindowControlCapabilities(rawValue: 1 << 1)
    static let fullScreen = WindowControlCapabilities(rawValue: 1 << 2)
}

@MainActor
final class WindowActivationService {
    nonisolated private static let fullScreenAttribute = "AXFullScreen"
    private let windowsService: WindowsService
    private let minimizeTransitionAnimator = WindowMinimizeTransitionAnimator()
    private var pendingMinimizations: [pid_t: Task<Void, Never>] = [:]
    private var activationRequestGeneration = 0
    private let isRemoteSessionActive: @MainActor () -> Bool
    var onWindowStateMayChange: (@MainActor () -> Void)?

    init(
        windowsService: WindowsService,
        isRemoteSessionActive: @escaping @MainActor () -> Bool = { RemoteSessionDetector.isActive }
    ) {
        self.windowsService = windowsService
        self.isRemoteSessionActive = isRemoteSessionActive
    }

    @discardableResult
    func beginActivationRequest() -> Int {
        activationRequestGeneration &+= 1
        return activationRequestGeneration
    }

    func isCurrentActivationRequest(_ generation: Int) -> Bool {
        activationRequestGeneration == generation
    }

    func activateOrMinimize(
        _ item: TaskbarItem,
        windows suppliedWindows: [WindowInfo]? = nil,
        requestID: Int? = nil,
        minimizeOnClick: Bool,
        targetFrame: CGRect? = nil,
        reduceMotion: Bool = false,
        disableAnimationWhenRemote: Bool = false
    ) async {
        let requestID = requestID ?? beginActivationRequest()
        guard !Task.isCancelled, isCurrentActivationRequest(requestID) else { return }
        guard let pid = item.processIdentifier,
              let application = NSRunningApplication(processIdentifier: pid) else {
            reopenOrLaunchApplication(at: item.url)
            return
        }

        pendingMinimizations.removeValue(forKey: pid)?.cancel()
        if minimizeTransitionAnimator.restore(ownerPID: pid, reveal: {
            application.unhide()
            application.activate(options: [.activateIgnoringOtherApps])
        }) {
            onWindowStateMayChange?()
            return
        }

        let windows: [WindowInfo]
        if let suppliedWindows { windows = suppliedWindows }
        else { windows = await windowsService.windows(forPID: pid) }
        guard !Task.isCancelled, isCurrentActivationRequest(requestID) else { return }
        let isSingleWindowFocused: Bool
        if windows.count == 1, let window = windows.first {
            isSingleWindowFocused = await Task.detached(priority: .userInitiated) { [self] in
                let applicationElement = AXUIElementCreateApplication(pid)
                AXUIElementSetMessagingTimeout(applicationElement, 0.1)
                return isFocused(window, in: applicationElement)
            }.value
        } else {
            isSingleWindowFocused = false
        }
        guard !Task.isCancelled, isCurrentActivationRequest(requestID) else { return }

        switch TaskbarAppClickPolicy.action(
            windows: windows,
            isApplicationActive: application.isActive && !application.isHidden,
            isSingleWindowFocused: isSingleWindowFocused,
            minimizeOnClick: minimizeOnClick
        ) {
        case .activateApplication:
            reopenOrLaunchApplication(at: item.url, runningApplication: application)
        case .doNothing:
            break
        case .restoreWindow, .bringWindowToFront:
            raise(window: windows[0])
        case .minimizeWindow:
            minimize(
                window: windows[0],
                application: application,
                targetFrame: targetFrame,
                reduceMotion: reduceMotion,
                suppressAnimation: disableAnimationWhenRemote && isRemoteSessionActive()
            )
        }
    }

    func raise(window: WindowInfo) {
        beginActivationRequest()
        pendingMinimizations.removeValue(forKey: window.ownerPID)?.cancel()
        if minimizeTransitionAnimator.restore(ownerPID: window.ownerPID, reveal: {
            let application = NSRunningApplication(processIdentifier: window.ownerPID)
            application?.unhide()
            application?.activate(options: [.activateIgnoringOtherApps])
        }) {
            onWindowStateMayChange?()
            return
        }
        raiseAccessibilityWindow(window)
        activateApplication(for: window)
    }

    nonisolated func raiseAccessibilityWindow(_ window: WindowInfo) {
        guard let match = matchingWindow(for: window) else { return }
        AXUIElementSetAttributeValue(match, kAXMinimizedAttribute as CFString, false as CFBoolean)
        AXUIElementPerformAction(match, kAXRaiseAction as CFString)
    }

    func activateApplication(for window: WindowInfo) {
        pendingMinimizations.removeValue(forKey: window.ownerPID)?.cancel()
        let application = NSRunningApplication(processIdentifier: window.ownerPID)
        application?.unhide()
        application?.activate(options: [.activateIgnoringOtherApps])
    }

    @discardableResult
    func close(window: WindowInfo) -> Bool {
        guard let match = matchingWindow(for: window),
              let closeButton: AXUIElement = attribute(match, kAXCloseButtonAttribute) else { return false }
        let closed = AXUIElementPerformAction(closeButton, kAXPressAction as CFString) == .success
        if closed { onWindowStateMayChange?() }
        return closed
    }

    nonisolated func controlCapabilities(for window: WindowInfo) -> WindowControlCapabilities {
        guard let match = matchingWindow(for: window) else { return [] }
        var capabilities: WindowControlCapabilities = []
        let closeButton: AXUIElement? = attribute(match, kAXCloseButtonAttribute)
        if closeButton != nil { capabilities.insert(.close) }
        if isSettable(match, kAXMinimizedAttribute) { capabilities.insert(.minimize) }
        if isSettable(match, Self.fullScreenAttribute) { capabilities.insert(.fullScreen) }
        return capabilities
    }

    func minimize(window: WindowInfo) {
        guard let match = matchingWindow(for: window) else { return }
        AXUIElementSetAttributeValue(match, kAXMinimizedAttribute as CFString, true as CFBoolean)
    }

    private func minimize(
        window: WindowInfo,
        application: NSRunningApplication,
        targetFrame: CGRect?,
        reduceMotion: Bool,
        suppressAnimation: Bool
    ) {
        guard let match = matchingWindow(for: window) else { return }
        pendingMinimizations[window.ownerPID] = Task { @MainActor in
            let snapshot = await windowsService.captureService.capture(
                for: window,
                fullResolution: true
            )
            guard !Task.isCancelled else { return }
            pendingMinimizations.removeValue(forKey: window.ownerPID)
            minimizeTransitionAnimator.minimize(
                window: window,
                snapshot: snapshot,
                targetFrame: targetFrame,
                reduceMotion: reduceMotion,
                suppressAnimation: suppressAnimation,
                hide: { _ = application.hide() },
                fallback: {
                    _ = AXUIElementSetAttributeValue(
                        match,
                        kAXMinimizedAttribute as CFString,
                        true as CFBoolean
                    )
                }
            )
        }
    }

    @discardableResult
    func toggleMinimized(window: WindowInfo) -> Bool {
        guard let match = matchingWindow(for: window) else { return false }
        let isMinimized: Bool = attribute(match, kAXMinimizedAttribute) ?? window.isMinimized
        return AXUIElementSetAttributeValue(
            match,
            kAXMinimizedAttribute as CFString,
            !isMinimized as CFBoolean
        ) == .success
    }

    @discardableResult
    func toggleFullScreen(window: WindowInfo) -> Bool {
        guard let match = matchingWindow(for: window) else { return false }
        let isFullScreen: Bool = attribute(match, Self.fullScreenAttribute) ?? false
        return AXUIElementSetAttributeValue(
            match,
            Self.fullScreenAttribute as CFString,
            !isFullScreen as CFBoolean
        ) == .success
    }

    func openNewWindow(_ item: TaskbarItem) {
        if item.isRunning && item.hasWindows {
            let application = NSRunningApplication(processIdentifier: item.processIdentifier ?? 0)
            application?.unhide()
            application?.activate(options: [.activateIgnoringOtherApps])
            guard EventSynthesisPermission.canSynthesizeEvents else { return }
            let source = CGEventSource(stateID: .hidSystemState)
            let down = CGEvent(keyboardEventSource: source, virtualKey: 45, keyDown: true)
            let up = CGEvent(keyboardEventSource: source, virtualKey: 45, keyDown: false)
            down?.flags = .maskCommand
            up?.flags = .maskCommand
            down?.post(tap: .cghidEventTap)
            up?.post(tap: .cghidEventTap)
            onWindowStateMayChange?()
        } else {
            let running = item.processIdentifier.flatMap(NSRunningApplication.init(processIdentifier:))
            reopenOrLaunchApplication(at: item.url, runningApplication: running)
        }
    }

    private func reopenOrLaunchApplication(
        at url: URL,
        runningApplication: NSRunningApplication? = nil
    ) {
        runningApplication?.unhide()
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        NSWorkspace.shared.openApplication(at: url, configuration: configuration) { [weak self] app, _ in
            Task { @MainActor in
                (app ?? runningApplication)?.activate(options: [.activateIgnoringOtherApps])
                self?.onWindowStateMayChange?()
            }
        }
    }

    nonisolated private func windows(of application: AXUIElement) -> [AXUIElement] {
        AccessibilityWindowIdentity.windows(of: application) ?? []
    }

    nonisolated private func matchingWindow(for window: WindowInfo) -> AXUIElement? {
        let application = AXUIElementCreateApplication(window.ownerPID)
        AXUIElementSetMessagingTimeout(application, 0.1)
        let elements = windows(of: application)
        elements.forEach { AXUIElementSetMessagingTimeout($0, 0.1) }
        let candidates = elements.map { element in
            let windowID = AccessibilityWindowIdentity.windowID(of: element)
            return WindowIdentityCandidate(
                windowID: windowID,
                title: windowID == nil ? attribute(element, kAXTitleAttribute) : nil,
                frame: windowID == nil ? frame(of: element) : nil
            )
        }
        guard let index = WindowIdentityPolicy.matchingIndex(for: window, in: candidates) else { return nil }
        return elements[index]
    }

    nonisolated private func isFocused(_ window: WindowInfo, in application: AXUIElement) -> Bool {
        guard let focusedWindow: AXUIElement = attribute(application, kAXFocusedWindowAttribute) else { return false }
        if let focusedWindowID = AccessibilityWindowIdentity.windowID(of: focusedWindow) {
            return focusedWindowID == window.windowID
        }
        guard let match = matchingWindow(for: window) else { return false }
        return CFEqual(match, focusedWindow)
    }

    nonisolated private func frame(of element: AXUIElement) -> CGRect? {
        guard let positionValue: AXValue = attribute(element, kAXPositionAttribute),
              let sizeValue: AXValue = attribute(element, kAXSizeAttribute) else { return nil }
        var origin = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(positionValue, .cgPoint, &origin),
              AXValueGetValue(sizeValue, .cgSize, &size) else { return nil }
        return CGRect(origin: origin, size: size)
    }

    nonisolated private func attribute<T>(_ element: AXUIElement, _ name: String) -> T? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value as? T
    }

    nonisolated private func isSettable(_ element: AXUIElement, _ name: String) -> Bool {
        var result = DarwinBoolean(false)
        guard AXUIElementIsAttributeSettable(element, name as CFString, &result) == .success else { return false }
        return result.boolValue
    }
}

enum WindowThumbnailDownsampler {
    static let maxPixelDimension = 720

    static func downsampleIfNeeded(
        _ image: CGImage,
        maxPixelDimension: Int = maxPixelDimension
    ) -> CGImage {
        let width = image.width
        let height = image.height
        let longestEdge = max(width, height)
        guard longestEdge > maxPixelDimension, maxPixelDimension > 0 else { return image }
        let scale = Double(maxPixelDimension) / Double(longestEdge)
        let targetWidth = max(1, Int((Double(width) * scale).rounded()))
        let targetHeight = max(1, Int((Double(height) * scale).rounded()))
        guard let context = makeBitmapContext(
            width: targetWidth,
            height: targetHeight,
            preferredColorSpace: image.colorSpace
        ) else {
            return image
        }
        context.interpolationQuality = .medium
        context.draw(image, in: CGRect(x: 0, y: 0, width: targetWidth, height: targetHeight))
        return context.makeImage() ?? image
    }

    private static func makeBitmapContext(
        width: Int,
        height: Int,
        preferredColorSpace: CGColorSpace?
    ) -> CGContext? {
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
        if let preferredColorSpace,
           let context = CGContext(
               data: nil,
               width: width,
               height: height,
               bitsPerComponent: 8,
               bytesPerRow: 0,
               space: preferredColorSpace,
               bitmapInfo: bitmapInfo
           ) {
            return context
        }
        let fallbackSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        return CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: fallbackSpace,
            bitmapInfo: bitmapInfo
        )
    }
}

@MainActor
final class WindowThumbnailCache {
    static let defaultMaxEntries = 48

    private let maxEntries: Int
    private var images: [CGWindowID: NSImage] = [:]
    private var accessOrder: [CGWindowID] = []

    init(maxEntries: Int = defaultMaxEntries) {
        self.maxEntries = max(1, maxEntries)
    }

    func cachedImage(for windowID: CGWindowID) -> NSImage? {
        guard let image = images[windowID] else { return nil }
        touch(windowID)
        return image
    }

    func contains(_ windowID: CGWindowID) -> Bool {
        images[windowID] != nil
    }

    func store(_ image: NSImage, for windowID: CGWindowID) {
        images[windowID] = image
        touch(windowID)
        evictIfNeeded()
    }

    func image(for windowID: CGWindowID, capture: () -> NSImage?) -> NSImage? {
        if let image = cachedImage(for: windowID) { return image }
        return refreshImage(for: windowID, capture: capture)
    }

    func refreshImage(for windowID: CGWindowID, capture: () -> NSImage?) -> NSImage? {
        if let image = capture() {
            store(image, for: windowID)
            return image
        }
        return cachedImage(for: windowID)
    }

    func removeClosedWindows(liveWindowIDs: Set<CGWindowID>) {
        images = images.filter { liveWindowIDs.contains($0.key) }
        accessOrder.removeAll { !liveWindowIDs.contains($0) }
    }

    private func touch(_ windowID: CGWindowID) {
        accessOrder.removeAll { $0 == windowID }
        accessOrder.append(windowID)
    }

    private func evictIfNeeded() {
        while images.count > maxEntries, let oldest = accessOrder.first {
            accessOrder.removeFirst()
            images.removeValue(forKey: oldest)
        }
    }
}

enum WindowLiveCaptureCadence {
    static let thumbnailIntervalNanoseconds: UInt64 = 25_000_000
}

struct WindowLiveSnapshot: @unchecked Sendable {
    let windowID: CGWindowID
    let frame: CGRect
    let image: CGImage
}

enum WindowLiveSnapshotCapture {
    static func capture(
        windowID: CGWindowID,
        ownerPID: pid_t,
        imageOptions: CGWindowImageOption = [.boundsIgnoreFraming, .bestResolution],
        maxPixelDimension: Int? = nil
    ) -> WindowLiveSnapshot? {
        guard CGPreflightScreenCaptureAccess(),
              let rawImage = CGWindowListCreateImage(
                  .null,
                  .optionIncludingWindow,
                  windowID,
                  imageOptions
              ),
              let raw = CGWindowListCopyWindowInfo(
                  [.optionIncludingWindow, .excludeDesktopElements],
                  windowID
              ) as? [[String: Any]],
              let info = raw.first(where: { $0[kCGWindowNumber as String] as? CGWindowID == windowID }),
              (info[kCGWindowOwnerPID as String] as? pid_t) == ownerPID,
              (info[kCGWindowLayer as String] as? Int ?? 0) == 0,
              let bounds = info[kCGWindowBounds as String] as? NSDictionary,
              let frame = CGRect(dictionaryRepresentation: bounds),
              frame.width > 0,
              frame.height > 0 else { return nil }
        let image = maxPixelDimension.map {
            WindowThumbnailDownsampler.downsampleIfNeeded(rawImage, maxPixelDimension: $0)
        } ?? rawImage
        return WindowLiveSnapshot(windowID: windowID, frame: frame, image: image)
    }
}

struct WindowAppearanceOrder {
    private var orderedWindowIDsByPID: [pid_t: [CGWindowID]] = [:]

    mutating func reconcile(observedWindowIDs: [CGWindowID], forPID pid: pid_t) -> [CGWindowID] {
        guard !observedWindowIDs.isEmpty else {
            orderedWindowIDsByPID.removeValue(forKey: pid)
            return []
        }

        let observedWindowIDSet = Set(observedWindowIDs)
        var orderedWindowIDs = (orderedWindowIDsByPID[pid] ?? []).filter(observedWindowIDSet.contains)
        var knownWindowIDs = Set(orderedWindowIDs)
        let newWindowIDs = observedWindowIDs.filter { knownWindowIDs.insert($0).inserted }
        orderedWindowIDs.append(contentsOf: newWindowIDs.reversed())
        orderedWindowIDsByPID[pid] = orderedWindowIDs
        return orderedWindowIDs
    }
}

private struct WindowSnapshotCandidate: Sendable {
    let pid: pid_t
    let windowID: CGWindowID
    let title: String
    let hasWindowTitle: Bool
    let frame: CGRect
    let isOnScreen: Bool

    func isEligibleForSwitcher(
        using snapshot: AccessibilityWindowSnapshot?,
        wasPreviouslyEligible: Bool = false,
        isOnOtherSpace: Bool = false,
        isApplicationHidden: Bool = false
    ) -> Bool {
        WindowPreviewWindowPolicy.shouldIncludeInSwitcher(
            windowID: windowID,
            isOnScreen: isOnScreen,
            hasWindowTitle: hasWindowTitle,
            accessibilityWindows: snapshot?.states,
            classifiedWindowIDs: snapshot?.classifiedWindowIDs ?? [],
            wasPreviouslyEligible: wasPreviouslyEligible,
            isOnOtherSpace: isOnOtherSpace,
            isApplicationHidden: isApplicationHidden,
            isFullScreen: snapshot?.fullScreenWindowIDs.contains(windowID) == true
        )
    }
}

struct AccessibilityWindowSnapshot: Sendable {
    let states: [CGWindowID: Bool]
    let classifiedWindowIDs: Set<CGWindowID>
    let fullScreenWindowIDs: Set<CGWindowID>
}

private struct WindowDiscoverySnapshot: Sendable {
    let candidates: [WindowSnapshotCandidate]
    let accessibilitySnapshots: [pid_t: AccessibilityWindowSnapshot]
    let liveWindowIDs: Set<CGWindowID>?
}

struct CachedWindowFilterResult {
    let windows: [WindowInfo]
    let liveWindowIDs: Set<CGWindowID>?
    let hasUnclassifiedWindows: Bool
    let fallbackFocusedWindowID: CGWindowID?
}

@MainActor
private struct WindowSpaceSnapshot {
    private typealias MainConnection = @convention(c) () -> Int32
    private typealias CopyDisplaySpaces = @convention(c) (Int32) -> Unmanaged<CFArray>?
    private typealias CopyWindowSpaces = @convention(c) (Int32, Int32, CFArray) -> Unmanaged<CFArray>?

    private let connectionID: Int32
    private let copyWindowSpaces: CopyWindowSpaces
    private let visibleSpaceIDs: Set<UInt64>

    init?() {
        guard let handle = dlopen(nil, RTLD_LAZY) else { return nil }
        defer { dlclose(handle) }
        guard let connection = dlsym(handle, "CGSMainConnectionID"),
              let displaySpaces = dlsym(handle, "CGSCopyManagedDisplaySpaces"),
              let windowSpaces = dlsym(handle, "CGSCopySpacesForWindows") else { return nil }
        connectionID = unsafeBitCast(connection, to: MainConnection.self)()
        copyWindowSpaces = unsafeBitCast(windowSpaces, to: CopyWindowSpaces.self)
        guard let displays = unsafeBitCast(displaySpaces, to: CopyDisplaySpaces.self)(connectionID)?
            .takeRetainedValue() as? [[String: Any]] else { return nil }
        visibleSpaceIDs = Set(displays.compactMap {
            ($0["Current Space"] as? [String: Any])?["ManagedSpaceID"] as? UInt64
        })
        guard !visibleSpaceIDs.isEmpty else { return nil }
    }

    func isOnOtherSpace(_ windowID: CGWindowID) -> Bool {
        // Mask 7 includes user and fullscreen Spaces. Check every display's current Space.
        guard let spaces = copyWindowSpaces(connectionID, 7, [NSNumber(value: windowID)] as CFArray)?
            .takeRetainedValue() as? [UInt64], !spaces.isEmpty else { return false }
        return visibleSpaceIDs.isDisjoint(with: spaces)
    }
}

struct WindowSwitcherEligibilityCache {
    private var eligibleWindowIDsByPID: [pid_t: Set<CGWindowID>] = [:]

    mutating func record(_ snapshot: AccessibilityWindowSnapshot, forPID pid: pid_t) {
        var eligibleIDs = eligibleWindowIDsByPID[pid] ?? []
        eligibleIDs.subtract(snapshot.classifiedWindowIDs)
        eligibleIDs.formUnion(snapshot.states.keys)
        eligibleWindowIDsByPID[pid] = eligibleIDs
    }

    mutating func reconcile(
        observedWindowIDsByPID: [pid_t: Set<CGWindowID>],
        forPIDs pids: Set<pid_t>? = nil
    ) {
        let targetPIDs = pids ?? Set(eligibleWindowIDsByPID.keys)
        for pid in targetPIDs {
            eligibleWindowIDsByPID[pid]?.formIntersection(observedWindowIDsByPID[pid] ?? [])
            if eligibleWindowIDsByPID[pid]?.isEmpty == true {
                eligibleWindowIDsByPID.removeValue(forKey: pid)
            }
        }
    }

    func contains(_ windowID: CGWindowID, forPID pid: pid_t) -> Bool {
        eligibleWindowIDsByPID[pid]?.contains(windowID) == true
    }
}

@MainActor
final class WindowsService {
    let captureService = WindowCaptureService()
    private var appearanceOrder = WindowAppearanceOrder()
    private var accessibilitySnapshotsByPID: [pid_t: AccessibilityWindowSnapshot] = [:]
    private var switcherEligibilityCache = WindowSwitcherEligibilityCache()
    private var windowsByPID: [pid_t: [WindowInfo]] = [:]
    private var frontToBackWindows: [WindowInfo] = []
    private var snapshotDatesByPID: [pid_t: TimeInterval] = [:]
    private var latestSnapshotPIDs: Set<pid_t> = []
    private var pendingSnapshot: (
        id: UUID, pids: Set<pid_t>, startedAt: TimeInterval,
        task: Task<WindowDiscoverySnapshot, Never>
    )?

    func cachedWindows(forPID pid: pid_t) -> [WindowInfo] {
        windowsByPID[pid] ?? []
    }

    func windows(forPID pid: pid_t) async -> [WindowInfo] {
        await windows(forPIDs: [pid])[pid] ?? []
    }

    func windows(forPIDs pids: [pid_t]) async -> [pid_t: [WindowInfo]] {
        let requestedPIDs = Set(pids)
        guard !requestedPIDs.isEmpty else { return [:] }
        while !Task.isCancelled {
            let now = ProcessInfo.processInfo.systemUptime
            if requestedPIDs.isSubset(of: latestSnapshotPIDs),
               requestedPIDs.allSatisfy({ now - (snapshotDatesByPID[$0] ?? -.infinity) < 0.1 }) {
                break
            }
            if pendingSnapshot == nil {
                pendingSnapshot = (
                    UUID(), requestedPIDs, now,
                    Task.detached(priority: .userInitiated) {
                        let windowList = Self.windowList()
                        let candidates = Self.windowCandidates(forPIDs: pids, in: windowList ?? [])
                        let snapshots = Self.accessibilityWindowSnapshots(
                            forPIDs: Array(Set(candidates.map(\.pid)))
                        )
                        return WindowDiscoverySnapshot(
                            candidates: candidates, accessibilitySnapshots: snapshots,
                            liveWindowIDs: windowList.map { Set($0.compactMap { $0[kCGWindowNumber as String] as? CGWindowID }) }
                        )
                    }
                )
            }
            guard let pending = pendingSnapshot else { continue }
            let snapshot = await pending.task.value
            if pendingSnapshot?.id == pending.id {
                apply(snapshot, forPIDs: pending.pids)
                snapshotDatesByPID = snapshotDatesByPID.filter { windowsByPID[$0.key] != nil }
                for pid in pending.pids { snapshotDatesByPID[pid] = pending.startedAt }
                latestSnapshotPIDs = pending.pids
                pendingSnapshot = nil
            }
            // A slow collection is still fresh for callers that requested it.
            if requestedPIDs.isSubset(of: pending.pids) { break }
        }
        return windowsByPID.filter { requestedPIDs.contains($0.key) }
    }

    func windowsInFrontToBackOrder(forPIDs pids: [pid_t]) async -> [WindowInfo] {
        _ = await windows(forPIDs: pids)
        let requestedPIDs = Set(pids)
        return frontToBackWindows.filter { requestedPIDs.contains($0.ownerPID) }
    }

    func switcherWindowSnapshot(
        forPIDs pids: [pid_t],
        focusedWindow: FocusedAccessibilityWindow?,
        fallbackFocusPID: pid_t?
    ) -> CachedWindowFilterResult {
        let windowList = Self.windowList()
        let candidates = Self.windowCandidates(forPIDs: pids, in: windowList ?? [])
        let liveWindowIDs = windowList.map { windows in
            Set(windows.compactMap { $0[kCGWindowNumber as String] as? CGWindowID })
        }
        if let liveWindowIDs {
            captureService.removeClosedWindows(liveWindowIDs: liveWindowIDs)
        }
        let spaceSnapshot = WindowSpaceSnapshot()
        let hiddenPIDs = Set(pids.filter {
            NSRunningApplication(processIdentifier: $0)?.isHidden == true
        })
        switcherEligibilityCache.reconcile(
            observedWindowIDsByPID: Dictionary(grouping: candidates, by: \.pid).mapValues {
                Set($0.map(\.windowID))
            }
        )
        var hasUnclassifiedWindows = false
        var visibleFocusCandidates: [CGWindowID] = []
        let windows: [WindowInfo] = candidates.compactMap { candidate in
            var snapshot = accessibilitySnapshotsByPID[candidate.pid]
            if candidate.isOnScreen,
               snapshot?.classifiedWindowIDs.contains(candidate.windowID) != true {
                hasUnclassifiedWindows = true
                if let focusedWindow,
                   focusedWindow.ownerPID == candidate.pid,
                   focusedWindow.windowID == candidate.windowID,
                   let classification = Self.accessibilityWindowSnapshot(of: [focusedWindow.element]) {
                    // A single window cannot establish a complete app snapshot.
                    if let cached = snapshot {
                        let refreshed = AccessibilityWindowSnapshot(
                            states: cached.states.merging(classification.states) { _, state in state },
                            classifiedWindowIDs: cached.classifiedWindowIDs.union(classification.classifiedWindowIDs),
                            fullScreenWindowIDs: cached.fullScreenWindowIDs.union(classification.fullScreenWindowIDs)
                        )
                        storeAccessibilityWindowSnapshots([candidate.pid: refreshed])
                        snapshot = refreshed
                    } else {
                        snapshot = classification
                    }
                }
            }
            guard candidate.isEligibleForSwitcher(
                using: snapshot,
                wasPreviouslyEligible: switcherEligibilityCache.contains(
                    candidate.windowID, forPID: candidate.pid
                ),
                isOnOtherSpace: !candidate.isOnScreen
                    && spaceSnapshot?.isOnOtherSpace(candidate.windowID) == true,
                isApplicationHidden: hiddenPIDs.contains(candidate.pid)
            ) else { return nil }
            if candidate.pid == fallbackFocusPID, candidate.isOnScreen {
                visibleFocusCandidates.append(candidate.windowID)
            }
            return WindowInfo(
                windowID: candidate.windowID,
                title: candidate.title,
                ownerPID: candidate.pid,
                frame: candidate.frame,
                isMinimized: snapshot?.states[candidate.windowID] ?? false
            )
        }
        return CachedWindowFilterResult(
            windows: windows,
            liveWindowIDs: liveWindowIDs,
            hasUnclassifiedWindows: hasUnclassifiedWindows,
            fallbackFocusedWindowID: visibleFocusCandidates.count == 1 ? visibleFocusCandidates.first : nil
        )
    }

    func cachedAccessibilityWindowSnapshot(forPID pid: pid_t) -> AccessibilityWindowSnapshot? {
        accessibilitySnapshotsByPID[pid]
    }

    nonisolated static func soleVisibleSwitcherWindowID(
        forPID pid: pid_t,
        accessibilitySnapshot: AccessibilityWindowSnapshot?
    ) -> CGWindowID? {
        let candidates = windowCandidates(forPIDs: [pid], in: windowList() ?? [])
        let visibleCandidates = candidates.lazy.filter {
            $0.isOnScreen && $0.isEligibleForSwitcher(using: accessibilitySnapshot)
        }.prefix(2)
        return visibleCandidates.count == 1 ? visibleCandidates.first?.windowID : nil
    }

    nonisolated static func windowClassificationSnapshot(
        forPIDs pids: [pid_t]
    ) -> [pid_t: AccessibilityWindowSnapshot] {
        let candidates = windowCandidates(forPIDs: pids, in: windowList() ?? [])
        return accessibilityWindowSnapshots(forPIDs: Array(Set(candidates.map(\.pid))))
    }

    func storeAccessibilityWindowSnapshots(_ snapshots: [pid_t: AccessibilityWindowSnapshot]) {
        for (pid, snapshot) in snapshots {
            switcherEligibilityCache.record(snapshot, forPID: pid)
        }
        accessibilitySnapshotsByPID.merge(snapshots) { _, refreshed in refreshed }
    }

    private func apply(_ snapshot: WindowDiscoverySnapshot, forPIDs requestedPIDs: Set<pid_t>) {
        let candidates = snapshot.candidates
        let observedWindowIDsByPID = Dictionary(grouping: candidates, by: \.pid).mapValues {
            $0.map(\.windowID)
        }
        let spaceSnapshot = WindowSpaceSnapshot()
        let hiddenPIDs = Set(requestedPIDs.filter {
            NSRunningApplication(processIdentifier: $0)?.isHidden == true
        })

        let refreshedSnapshots = snapshot.accessibilitySnapshots
        switcherEligibilityCache.reconcile(
            observedWindowIDsByPID: observedWindowIDsByPID.mapValues(Set.init),
            forPIDs: requestedPIDs
        )
        storeAccessibilityWindowSnapshots(refreshedSnapshots)
        var windowsByPID: [pid_t: [WindowInfo]] = [:]
        var frontToBackWindows: [WindowInfo] = []
        for candidate in candidates {
            let snapshot = refreshedSnapshots[candidate.pid]
            let states = snapshot?.states
            guard WindowPreviewWindowPolicy.shouldInclude(
                windowID: candidate.windowID,
                isOnScreen: candidate.isOnScreen,
                hasWindowTitle: candidate.hasWindowTitle,
                accessibilityWindows: states,
                classifiedWindowIDs: snapshot?.classifiedWindowIDs ?? [],
                wasPreviouslyEligible: switcherEligibilityCache.contains(
                    candidate.windowID,
                    forPID: candidate.pid
                ),
                isOnOtherSpace: !candidate.isOnScreen
                    && spaceSnapshot?.isOnOtherSpace(candidate.windowID) == true,
                isApplicationHidden: hiddenPIDs.contains(candidate.pid),
                fullScreenWindowIDs: snapshot?.fullScreenWindowIDs ?? []
            ) else { continue }
            let window = WindowInfo(
                windowID: candidate.windowID,
                title: candidate.title,
                ownerPID: candidate.pid,
                frame: candidate.frame,
                isMinimized: states?[candidate.windowID] ?? false
            )
            windowsByPID[candidate.pid, default: []].append(window)
            frontToBackWindows.append(window)
        }
        for pid in requestedPIDs {
            let orderedWindowIDs = appearanceOrder.reconcile(
                observedWindowIDs: observedWindowIDsByPID[pid] ?? [], forPID: pid
            )
            let currentWindowsByID = Dictionary(
                uniqueKeysWithValues: (windowsByPID[pid] ?? []).map { ($0.windowID, $0) }
            )
            let orderedWindows = orderedWindowIDs.compactMap { currentWindowsByID[$0] }
            if orderedWindows.isEmpty {
                windowsByPID.removeValue(forKey: pid)
            } else {
                windowsByPID[pid] = orderedWindows
            }
        }
        for pid in requestedPIDs { self.windowsByPID[pid] = windowsByPID[pid] }
        self.frontToBackWindows = frontToBackWindows
        if let liveWindowIDs = snapshot.liveWindowIDs {
            for pid in Array(self.windowsByPID.keys) {
                let liveWindows = self.windowsByPID[pid]?.filter { liveWindowIDs.contains($0.windowID) } ?? []
                self.windowsByPID[pid] = liveWindows.isEmpty ? nil : liveWindows
            }
            accessibilitySnapshotsByPID = accessibilitySnapshotsByPID.filter { pid, _ in
                NSRunningApplication(processIdentifier: pid)?.isTerminated == false
            }
            captureService.removeClosedWindows(liveWindowIDs: liveWindowIDs)
        }
    }

    func cachedThumbnail(for window: WindowInfo) -> NSImage? {
        captureService.cachedImage(for: window)
    }

    nonisolated private static func windowList() -> [[String: Any]]? {
        CGWindowListCopyWindowInfo(WindowPreviewWindowPolicy.listOptions, kCGNullWindowID) as? [[String: Any]]
    }

    nonisolated private static func windowCandidates(
        forPIDs pids: [pid_t],
        in windowList: [[String: Any]]
    ) -> [WindowSnapshotCandidate] {
        let requestedPIDs = Set(pids)
        guard !requestedPIDs.isEmpty else { return [] }
        return windowList.compactMap { info in
            guard let ownerPID = info[kCGWindowOwnerPID as String] as? pid_t,
                  requestedPIDs.contains(ownerPID),
                  let windowID = info[kCGWindowNumber as String] as? CGWindowID,
                  let bounds = info[kCGWindowBounds as String] as? [String: CGFloat],
                  (info[kCGWindowLayer as String] as? Int ?? 0) == 0 else { return nil }
            let windowTitle = (info[kCGWindowName as String] as? String).flatMap {
                $0.isEmpty ? nil : $0
            }
            let frame = CGRect(
                x: bounds["X"] ?? 0,
                y: bounds["Y"] ?? 0,
                width: bounds["Width"] ?? 0,
                height: bounds["Height"] ?? 0
            )
            guard frame.width > 80, frame.height > 50 else { return nil }
            return WindowSnapshotCandidate(
                pid: ownerPID,
                windowID: windowID,
                title: windowTitle ?? "Window",
                hasWindowTitle: windowTitle != nil,
                frame: frame,
                isOnScreen: info[kCGWindowIsOnscreen as String] as? Bool ?? false
            )
        }
    }

    nonisolated private static func accessibilityWindowSnapshot(
        forPID pid: pid_t
    ) -> AccessibilityWindowSnapshot? {
        guard AccessibilityWindowIdentity.isAvailable else { return nil }
        let application = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(application, 0.1)
        guard let windows = AccessibilityWindowIdentity.windows(of: application) else { return nil }
        return accessibilityWindowSnapshot(of: windows)
    }

    nonisolated private static func accessibilityWindowSnapshot(
        of windows: [AXUIElement]
    ) -> AccessibilityWindowSnapshot? {
        let names = [kAXRoleAttribute, kAXSubroleAttribute, kAXMinimizedAttribute] as CFArray
        var states: [CGWindowID: Bool] = [:]
        var classifiedWindowIDs: Set<CGWindowID> = []
        var fullScreenWindowIDs: Set<CGWindowID> = []
        for window in windows {
            AXUIElementSetMessagingTimeout(window, 0.1)
            var rawValues: CFArray?
            guard AXUIElementCopyMultipleAttributeValues(window, names, [], &rawValues) == .success,
                  let values = rawValues as? [Any], values.count == 3 else { return nil }
            let role = values[0] as? String
            let subrole = values[1] as? String
            guard role == kAXWindowRole else { continue }
            guard let windowID = AccessibilityWindowIdentity.windowID(of: window) else { return nil }
            classifiedWindowIDs.insert(windowID)
            guard WindowPreviewWindowPolicy.shouldIncludeAccessibilityWindow(
                role: role,
                subrole: subrole
            ) else { continue }
            states[windowID] = values[2] as? Bool ?? false
            var rawFullScreen: CFTypeRef?
            if AXUIElementCopyAttributeValue(window, "AXFullScreen" as CFString, &rawFullScreen) == .success,
               rawFullScreen as? Bool == true {
                fullScreenWindowIDs.insert(windowID)
            }
        }
        return AccessibilityWindowSnapshot(
            states: states,
            classifiedWindowIDs: classifiedWindowIDs,
            fullScreenWindowIDs: fullScreenWindowIDs
        )
    }

    nonisolated private static func accessibilityWindowSnapshots(
        forPIDs pids: [pid_t]
    ) -> [pid_t: AccessibilityWindowSnapshot] {
        var snapshots: [pid_t: AccessibilityWindowSnapshot] = [:]
        for pid in pids {
            guard let snapshot = accessibilityWindowSnapshot(forPID: pid) else { continue }
            snapshots[pid] = snapshot
        }
        return snapshots
    }
}

struct WindowPreviewWindowPolicy {
    static let listOptions: CGWindowListOption = [.excludeDesktopElements]

    static func shouldIncludeInSwitcher(
        windowID: CGWindowID,
        isOnScreen: Bool,
        hasWindowTitle: Bool = true,
        accessibilityWindows: [CGWindowID: Bool]?,
        classifiedWindowIDs: Set<CGWindowID>,
        wasPreviouslyEligible: Bool = false,
        isOnOtherSpace: Bool = false,
        isApplicationHidden: Bool = false,
        isFullScreen: Bool = false
    ) -> Bool {
        let isRestorable = isOnOtherSpace || isApplicationHidden || isFullScreen
        guard classifiedWindowIDs.contains(windowID) else {
            if wasPreviouslyEligible && isRestorable { return true }
            // A successful AX query is authoritative for visible windows; an empty
            // result must not be treated like an unavailable query.
            return accessibilityWindows == nil && isOnScreen && hasWindowTitle
        }
        guard let isMinimized = accessibilityWindows?[windowID] else { return false }
        return isOnScreen || isMinimized || isRestorable
    }

    static func shouldIncludeAccessibilityWindow(role: String?, subrole: String?) -> Bool {
        guard role == kAXWindowRole else { return false }
        return subrole != kAXFloatingWindowSubrole && subrole != kAXSystemDialogSubrole
    }

    static func shouldInclude(
        windowID: CGWindowID,
        isOnScreen: Bool,
        hasWindowTitle: Bool = true,
        accessibilityWindows: [CGWindowID: Bool]?,
        classifiedWindowIDs: Set<CGWindowID> = [],
        wasPreviouslyEligible: Bool = false,
        isOnOtherSpace: Bool = false,
        isApplicationHidden: Bool = false,
        fullScreenWindowIDs: Set<CGWindowID> = []
    ) -> Bool {
        let isRestorable = isOnOtherSpace || isApplicationHidden || fullScreenWindowIDs.contains(windowID)
        if !classifiedWindowIDs.contains(windowID) {
            if wasPreviouslyEligible && isRestorable { return true }
            if isOnOtherSpace && hasWindowTitle { return true }
        }
        // Unavailable AX data is different from a successfully read empty list.
        guard let accessibilityWindows else { return isOnScreen }
        guard let isMinimized = accessibilityWindows[windowID] else { return false }
        return isOnScreen || isMinimized || isRestorable
    }
}

enum ProjectFolder {
    private static let markers: Set<String> = [
        ".git", ".svn", "package.json", "Package.swift", "Cargo.toml", "go.mod", "pyproject.toml",
        "pom.xml", "build.gradle", "tsconfig.json",
    ]

    static func resolve(forFile url: URL) -> URL {
        let startingFolder = url.hasDirectoryPath ? url : url.deletingLastPathComponent()
        return root(forFile: startingFolder) ?? startingFolder
    }

    static func root(forFile url: URL) -> URL? {
        var folder = url.standardizedFileURL
        let fileManager = FileManager.default
        while folder.path != "/" {
            if markers.contains(where: {
                fileManager.fileExists(atPath: folder.appendingPathComponent($0).path)
            }) {
                return folder
            }
            let parent = folder.deletingLastPathComponent()
            guard parent != folder else { break }
            folder = parent
        }
        return nil
    }
}

struct RecentDocumentsHistory {
    static func recording(
        bundleID: String,
        folder: String,
        in store: [String: [String]],
        limit: Int
    ) -> [String: [String]] {
        var result = store
        var values = result[bundleID] ?? []
        values.removeAll { $0 == folder }
        values.insert(folder, at: 0)
        result[bundleID] = Array(values.prefix(limit))
        return result
    }
}

@MainActor
final class RecentDocumentsService: ObservableObject {
    private static let storageKey = "winbar.recentProjects"
    private let defaults: UserDefaults
    private let maxPerApp = 10
    @Published private var store: [String: [String]]
    nonisolated(unsafe) private var observer: NSObjectProtocol?
    private var captureTask: Task<Void, Never>?
    private var captureGeneration = 0

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        store = defaults.dictionary(forKey: Self.storageKey) as? [String: [String]] ?? [:]
    }

    isolated deinit {
        captureTask?.cancel()
        if let observer {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
    }

    func start() {
        guard observer == nil else { return }
        observer = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let application = notification.userInfo?[NSWorkspace.applicationUserInfoKey]
                    as? NSRunningApplication,
                  let bundleID = application.bundleIdentifier,
                  application.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return }
            let pid = application.processIdentifier
            MainActor.assumeIsolated {
                self?.captureFocusedDocument(pid: pid, bundleID: bundleID)
            }
        }
    }

    func stop() {
        captureTask?.cancel()
        captureTask = nil
        captureGeneration &+= 1
        if let observer {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
            self.observer = nil
        }
    }

    private func captureFocusedDocument(pid: pid_t, bundleID: String) {
        captureGeneration &+= 1
        let generation = captureGeneration
        captureTask?.cancel()
        captureTask = Task { [weak self] in
            let folder = await Task.detached(priority: .utility) {
                guard let documentURL = Self.focusedDocumentURL(pid: pid) else { return nil as String? }
                return ProjectFolder.resolve(forFile: documentURL).absoluteString
            }.value
            guard let self else { return }
            defer {
                if captureGeneration == generation { captureTask = nil }
            }
            guard !Task.isCancelled,
                  captureGeneration == generation,
                  let folder else { return }
            record(bundleID: bundleID, folder: folder)
        }
    }

    func recentDocuments(forBundleID bundleID: String, limit: Int = 10) -> [RecentDocument] {
        (store[bundleID] ?? []).prefix(limit).compactMap { raw in
            guard let url = URL(string: raw) else { return nil }
            let label = url.lastPathComponent.isEmpty ? url.absoluteString : url.lastPathComponent
            return RecentDocument(url: url, label: label)
        }
    }

    func open(_ document: RecentDocument, with item: TaskbarItem) {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        NSWorkspace.shared.open([document.url], withApplicationAt: item.url, configuration: configuration)
    }

    nonisolated static func documentURL(from rawValue: String) -> URL? {
        guard !rawValue.isEmpty else { return nil }
        if rawValue.hasPrefix("file:") {
            guard let url = URL(string: rawValue), url.isFileURL else { return nil }
            return url
        }
        guard URL(string: rawValue)?.scheme == nil else { return nil }
        let url = URL(fileURLWithPath: rawValue)
        return url.isFileURL ? url : nil
    }

    private nonisolated static func focusedDocumentURL(pid: pid_t) -> URL? {
        let application = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(application, 0.1)
        var focusedRaw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            application,
            kAXFocusedWindowAttribute as CFString,
            &focusedRaw
        ) == .success,
        let focusedRaw,
        CFGetTypeID(focusedRaw) == AXUIElementGetTypeID() else { return nil }

        let focusedWindow = focusedRaw as! AXUIElement
        AXUIElementSetMessagingTimeout(focusedWindow, 0.1)
        var documentRaw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            focusedWindow,
            kAXDocumentAttribute as CFString,
            &documentRaw
        ) == .success,
        let document = documentRaw as? String else { return nil }
        return documentURL(from: document)
    }

    private func record(bundleID: String, folder: String) {
        store = RecentDocumentsHistory.recording(
            bundleID: bundleID,
            folder: folder,
            in: store,
            limit: maxPerApp
        )
        defaults.set(store, forKey: Self.storageKey)
    }
}
