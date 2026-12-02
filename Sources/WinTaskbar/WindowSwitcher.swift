import AppKit
import Combine
import ApplicationServices
import SwiftUI

struct WindowSwitcherApplicationPolicy {
    static func shouldInclude(
        activationPolicy: NSApplication.ActivationPolicy,
        isTerminated: Bool
    ) -> Bool {
        !isTerminated && activationPolicy != .prohibited
    }
}

struct WindowActivationOrder {
    private(set) var windowIDs: [CGWindowID] = []

    mutating func record(_ windowID: CGWindowID) {
        windowIDs.removeAll { $0 == windowID }
        windowIDs.insert(windowID, at: 0)
    }

    mutating func reconcile(
        availableWindowIDs: [CGWindowID],
        liveWindowIDs: Set<CGWindowID>?
    ) -> [CGWindowID] {
        // An unselected tab can leave the candidate list while its window stays alive.
        if let liveWindowIDs {
            windowIDs.removeAll { !liveWindowIDs.contains($0) }
        }
        let available = Set(availableWindowIDs)
        var included = Set(windowIDs)
        for windowID in availableWindowIDs where included.insert(windowID).inserted {
            windowIDs.append(windowID)
        }
        return windowIDs.filter(available.contains)
    }
}

private let windowNotificationCallback: AXObserverCallback = { _, element, notification, context in
    guard let context else { return }
    let history = Unmanaged<WindowActivationHistory>.fromOpaque(context).takeUnretainedValue()
    var pid: pid_t = 0
    guard AXUIElementGetPid(element, &pid) == .success else { return }
    let notification = notification as String
    let windowID: CGWindowID?
    switch notification {
    case kAXFocusedWindowChangedNotification, kAXMainWindowChangedNotification:
        AXUIElementSetMessagingTimeout(element, 0.1)
        windowID = AccessibilityWindowIdentity.windowID(of: element)
    default:
        windowID = nil
    }
    MainActor.assumeIsolated {
        history.handleWindowNotification(notification, windowID: windowID, forPID: pid)
    }
}

struct FocusedAccessibilityWindow {
    let ownerPID: pid_t
    let windowID: CGWindowID
    let element: AXUIElement
}

@MainActor
final class WindowActivationHistory {
    private struct Observation {
        let observer: AXObserver
        let source: CFRunLoopSource
    }

    private let workspace: NSWorkspace
    private let windowsService: WindowsService
    private var activationOrder = WindowActivationOrder()
    private var observations: [pid_t: Observation] = [:]
    private var workspaceObservers: [NSObjectProtocol] = []
    private var isStarted = false
    private var focusedWindowCaptureTask: Task<Void, Never>?
    private var focusedWindowCaptureGeneration = 0
    var onWindowChanged: ((pid_t) -> Void)?

    init(workspace: NSWorkspace = .shared, windowsService: WindowsService) {
        self.workspace = workspace
        self.windowsService = windowsService
    }

    func start() {
        guard !isStarted else { return }
        isStarted = true
        let center = workspace.notificationCenter
        workspaceObservers.append(center.addObserver(
            forName: NSWorkspace.didLaunchApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let pid = (notification.userInfo?[NSWorkspace.applicationUserInfoKey]
                as? NSRunningApplication)?.processIdentifier
            MainActor.assumeIsolated {
                guard let pid,
                      let application = NSRunningApplication(processIdentifier: pid) else { return }
                self?.attach(to: application)
            }
        })
        workspaceObservers.append(center.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let pid = (notification.userInfo?[NSWorkspace.applicationUserInfoKey]
                as? NSRunningApplication)?.processIdentifier
            MainActor.assumeIsolated {
                guard let pid else { return }
                self?.detach(fromPID: pid)
            }
        })
        workspaceObservers.append(center.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let pid = (notification.userInfo?[NSWorkspace.applicationUserInfoKey]
                as? NSRunningApplication)?.processIdentifier
            MainActor.assumeIsolated {
                guard let pid else { return }
                self?.recordFocusedWindow(forPID: pid)
            }
        })

        for application in eligibleApplications() { attach(to: application) }
        if let frontmostApplication = workspace.frontmostApplication {
            recordFocusedWindow(forPID: frontmostApplication.processIdentifier)
        }
    }

    func stop() {
        guard isStarted else { return }
        isStarted = false
        focusedWindowCaptureTask?.cancel()
        focusedWindowCaptureTask = nil
        focusedWindowCaptureGeneration &+= 1
        for pid in Array(observations.keys) { detach(fromPID: pid) }
        for observer in workspaceObservers { workspace.notificationCenter.removeObserver(observer) }
        workspaceObservers.removeAll()
    }

    func captureCurrentFocusedWindow() -> (pid: pid_t, accessibilityWindow: FocusedAccessibilityWindow?)? {
        guard let pid = workspace.frontmostApplication?.processIdentifier else { return nil }
        let window = Self.focusedWindow(forPID: pid)
        guard workspace.frontmostApplication?.processIdentifier == pid else { return nil }
        return (pid, window)
    }

    func recordCurrentFocusedWindow(_ windowID: CGWindowID?, forPID pid: pid_t) -> CGWindowID? {
        guard let windowID, workspace.frontmostApplication?.processIdentifier == pid else { return nil }
        focusedWindowCaptureTask?.cancel()
        focusedWindowCaptureTask = nil
        focusedWindowCaptureGeneration &+= 1
        activationOrder.record(windowID)
        return windowID
    }

    func orderedWindows(
        from frontToBackWindows: [WindowInfo],
        liveWindowIDs: Set<CGWindowID>?
    ) -> [WindowInfo] {
        let windowIDs = frontToBackWindows.map(\.windowID)
        let orderedIDs = activationOrder.reconcile(
            availableWindowIDs: windowIDs,
            liveWindowIDs: liveWindowIDs
        )
        let windowsByID = Dictionary(uniqueKeysWithValues: frontToBackWindows.map { ($0.windowID, $0) })
        return orderedIDs.compactMap { windowsByID[$0] }
    }

    fileprivate func handleWindowNotification(
        _ notification: String,
        windowID: CGWindowID?,
        forPID pid: pid_t
    ) {
        switch notification {
        case kAXWindowCreatedNotification:
            onWindowChanged?(pid)
        case kAXFocusedWindowChangedNotification, kAXMainWindowChangedNotification:
            recordFocusedWindow(forPID: pid, windowID: windowID)
            onWindowChanged?(pid)
        default:
            break
        }
    }

    private func recordFocusedWindow(forPID pid: pid_t, windowID: CGWindowID? = nil) {
        guard workspace.frontmostApplication?.processIdentifier == pid else { return }
        focusedWindowCaptureGeneration &+= 1
        let generation = focusedWindowCaptureGeneration
        focusedWindowCaptureTask?.cancel()
        if let windowID {
            focusedWindowCaptureTask = nil
            activationOrder.record(windowID)
            return
        }
        let accessibilitySnapshot = windowsService.cachedAccessibilityWindowSnapshot(forPID: pid)
        focusedWindowCaptureTask = Task { [weak self] in
            let windowID = await Task.detached(priority: .userInitiated) {
                Self.focusedWindow(forPID: pid)?.windowID
                    ?? WindowsService.soleVisibleSwitcherWindowID(
                        forPID: pid, accessibilitySnapshot: accessibilitySnapshot
                    )
            }.value
            guard let self else { return }
            defer {
                if focusedWindowCaptureGeneration == generation { focusedWindowCaptureTask = nil }
            }
            guard !Task.isCancelled,
                  focusedWindowCaptureGeneration == generation,
                  workspace.frontmostApplication?.processIdentifier == pid,
                  let windowID else { return }
            activationOrder.record(windowID)
        }
    }

    private nonisolated static func focusedWindow(forPID pid: pid_t) -> FocusedAccessibilityWindow? {
        let application = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(application, 0.1)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            application,
            kAXFocusedWindowAttribute as CFString,
            &value
        ) == .success,
        let value,
        CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        let window = value as! AXUIElement
        AXUIElementSetMessagingTimeout(window, 0.1)
        guard let windowID = AccessibilityWindowIdentity.windowID(of: window) else { return nil }
        return FocusedAccessibilityWindow(ownerPID: pid, windowID: windowID, element: window)
    }

    private func eligibleApplications() -> [NSRunningApplication] {
        workspace.runningApplications.filter {
            WindowSwitcherApplicationPolicy.shouldInclude(
                activationPolicy: $0.activationPolicy,
                isTerminated: $0.isTerminated
            )
        }
    }

    private func attach(to application: NSRunningApplication) {
        let pid = application.processIdentifier
        guard WindowSwitcherApplicationPolicy.shouldInclude(
                  activationPolicy: application.activationPolicy,
                  isTerminated: application.isTerminated
              ),
              observations[pid] == nil else { return }
        var observer: AXObserver?
        guard AXObserverCreate(pid, windowNotificationCallback, &observer) == .success,
              let observer else { return }
        let applicationElement = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(applicationElement, 0.1)
        let context = Unmanaged.passUnretained(self).toOpaque()
        let notifications = [
            kAXFocusedWindowChangedNotification,
            kAXMainWindowChangedNotification,
            kAXWindowCreatedNotification,
        ]
        var registered = false
        for notification in notifications {
            if AXObserverAddNotification(
                observer, applicationElement, notification as CFString, context
            ) == .success {
                registered = true
            }
        }
        guard registered else { return }
        let source = AXObserverGetRunLoopSource(observer)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        observations[pid] = Observation(observer: observer, source: source)
    }

    private func detach(fromPID pid: pid_t) {
        guard let observation = observations.removeValue(forKey: pid) else { return }
        CFRunLoopRemoveSource(CFRunLoopGetMain(), observation.source, .commonModes)
    }
}

enum WindowSwitcherLayout {
    static let titleBarHeight: CGFloat = 40
    static let previewHeight: CGFloat = 156
    static let minimumPreviewHeight: CGFloat = 92
    static let maximumPreviewHeight: CGFloat = 320
    static let previewHeightStep: CGFloat = 4
    static let tileHeight = titleBarHeight + previewHeight
    static let minimumTileWidth: CGFloat = 160
    static let maximumTileWidth: CGFloat = 320
    static let fallbackTileWidth: CGFloat = 264
    static let spacing: CGFloat = 12
    static let panelPadding: CGFloat = 18
    static let maximumPanelWidthRatio: CGFloat = 0.88
    static let maximumPanelHeightRatio: CGFloat = 0.76
    static let maximumFullyVisibleRows = 5
    static let captionButtonWidth: CGFloat = 26
    static let compactControlStripWidth = captionButtonWidth * 3
    static let scrollbarWidth: CGFloat = 7
    static let scrollIndicatorWidth: CGFloat = 3

    struct Metrics {
        let previewHeight: CGFloat
        let itemWidths: [CGFloat]
        let rows: [[Int]]
        let panelSize: CGSize
        let needsScrolling: Bool
    }

    static func tileHeight(for previewHeight: CGFloat) -> CGFloat {
        titleBarHeight + previewHeight
    }

    static func tileWidth(
        for windowFrame: CGRect,
        previewHeight: CGFloat = previewHeight
    ) -> CGFloat {
        let scale = previewHeight / Self.previewHeight
        let maximumWidth = (maximumTileWidth * scale).rounded()
        let fallbackWidth = (fallbackTileWidth * scale).rounded()
        guard windowFrame.width > 0, windowFrame.height > 0 else { return fallbackWidth }
        return min(
            maximumWidth,
            max(minimumTileWidth, (previewHeight * windowFrame.width / windowFrame.height).rounded())
        )
    }

    static func rowIndices(itemWidths: [CGFloat], maximumWidth: CGFloat) -> [[Int]] {
        guard !itemWidths.isEmpty else { return [] }
        var minimumRowCount = 1
        var currentWidth: CGFloat = 0
        for width in itemWidths {
            let proposedWidth = currentWidth == 0 ? width : currentWidth + spacing + width
            if currentWidth > 0, proposedWidth > maximumWidth {
                minimumRowCount += 1
                currentWidth = width
            } else {
                currentWidth = proposedWidth
            }
        }
        guard minimumRowCount > 1 else {
            return [Array(itemWidths.indices)]
        }

        let itemCount = itemWidths.count
        var prefixWidths = Array(repeating: CGFloat.zero, count: itemCount + 1)
        for index in itemWidths.indices {
            prefixWidths[index + 1] = prefixWidths[index] + itemWidths[index]
        }

        func rowWidth(from start: Int, to end: Int) -> CGFloat {
            prefixWidths[end] - prefixWidths[start]
                + CGFloat(max(0, end - start - 1)) * spacing
        }

        let targetWidth = (
            prefixWidths[itemCount]
                + CGFloat(itemCount - minimumRowCount) * spacing
        ) / CGFloat(minimumRowCount)
        var costs = Array(
            repeating: Array(repeating: CGFloat.infinity, count: itemCount + 1),
            count: minimumRowCount + 1
        )
        var splitIndices = Array(
            repeating: Array(repeating: -1, count: itemCount + 1),
            count: minimumRowCount + 1
        )
        costs[0][0] = 0

        for rowCount in 1...minimumRowCount {
            let lastEnd = itemCount - (minimumRowCount - rowCount)
            for end in rowCount...lastEnd {
                for start in (rowCount - 1)..<end where costs[rowCount - 1][start].isFinite {
                    let width = rowWidth(from: start, to: end)
                    guard width <= maximumWidth || end - start == 1 else { continue }
                    let deviation = width - targetWidth
                    let cost = costs[rowCount - 1][start] + deviation * deviation
                    if cost < costs[rowCount][end] {
                        costs[rowCount][end] = cost
                        splitIndices[rowCount][end] = start
                    }
                }
            }
        }

        guard costs[minimumRowCount][itemCount].isFinite else { return [] }
        var rows: [[Int]] = []
        var end = itemCount
        for rowCount in stride(from: minimumRowCount, through: 1, by: -1) {
            let start = splitIndices[rowCount][end]
            rows.insert(Array(start..<end), at: 0)
            end = start
        }
        return rows
    }

    static func metrics(windowFrames: [CGRect], screenFrame: CGRect) -> Metrics {
        let maximumContentWidth = max(
            minimumTileWidth,
            screenFrame.width * maximumPanelWidthRatio
                - panelPadding * 2
        )
        let maximumPanelHeight = screenFrame.height * maximumPanelHeightRatio
        let screenLimitedMaximumPreviewHeight = max(
            minimumPreviewHeight,
            maximumPanelHeight - panelPadding * 2 - titleBarHeight
        )
        let largestPreviewHeight = min(maximumPreviewHeight, screenLimitedMaximumPreviewHeight)
        let baselinePreviewHeight = min(previewHeight, largestPreviewHeight)

        func geometry(for candidatePreviewHeight: CGFloat) -> (
            itemWidths: [CGFloat],
            rows: [[Int]],
            contentHeight: CGFloat
        ) {
            let itemWidths = windowFrames.map {
                tileWidth(for: $0, previewHeight: candidatePreviewHeight)
            }
            let rows = rowIndices(itemWidths: itemWidths, maximumWidth: maximumContentWidth)
            let rowCount = max(1, rows.count)
            let contentHeight = CGFloat(rowCount) * Self.tileHeight(for: candidatePreviewHeight)
                + CGFloat(max(0, rowCount - 1)) * spacing
            return (itemWidths, rows, contentHeight)
        }

        let baseline = geometry(for: baselinePreviewHeight)
        let maximumContentHeight = maximumPanelHeight - panelPadding * 2
        var selectedPreviewHeight = baselinePreviewHeight

        if baseline.contentHeight <= maximumContentHeight {
            let baselineRowCount = baseline.rows.count
            var candidatePreviewHeight = baselinePreviewHeight + previewHeightStep
            while candidatePreviewHeight <= largestPreviewHeight {
                let candidate = geometry(for: candidatePreviewHeight)
                guard candidate.rows.count == baselineRowCount,
                      candidate.contentHeight <= maximumContentHeight else { break }
                selectedPreviewHeight = candidatePreviewHeight
                candidatePreviewHeight += previewHeightStep
            }
        } else {
            var candidatePreviewHeight = baselinePreviewHeight - previewHeightStep
            selectedPreviewHeight = minimumPreviewHeight
            while candidatePreviewHeight >= minimumPreviewHeight {
                let candidate = geometry(for: candidatePreviewHeight)
                if candidate.contentHeight <= maximumContentHeight {
                    selectedPreviewHeight = candidatePreviewHeight
                    break
                }
                candidatePreviewHeight -= previewHeightStep
            }
        }

        let selected = geometry(for: selectedPreviewHeight)
        let rows = selected.rows
        let itemWidths = selected.itemWidths
        let contentWidth = rows.map { row in
            row.reduce(CGFloat.zero) { $0 + itemWidths[$1] }
                + CGFloat(max(0, row.count - 1)) * spacing
        }.max() ?? minimumTileWidth
        let needsScrolling = rows.count > maximumFullyVisibleRows
            || selected.contentHeight > maximumContentHeight
        return Metrics(
            previewHeight: selectedPreviewHeight,
            itemWidths: itemWidths,
            rows: rows,
            panelSize: CGSize(
                width: needsScrolling
                    ? screenFrame.width * maximumPanelWidthRatio
                    : contentWidth + panelPadding * 2,
                height: needsScrolling
                    ? maximumPanelHeight
                    : selected.contentHeight + panelPadding * 2
            ),
            needsScrolling: needsScrolling
        )
    }

    static func panelSize(windowFrames: [CGRect], screenFrame: CGRect) -> CGSize {
        metrics(windowFrames: windowFrames, screenFrame: screenFrame).panelSize
    }

    static func workArea(
        visibleFrame: CGRect,
        taskbarPosition: TaskbarPosition,
        taskbarThickness: CGFloat,
        reservesTaskbar: Bool
    ) -> CGRect {
        guard reservesTaskbar else { return visibleFrame }
        var workArea = visibleFrame
        switch taskbarPosition {
        case .bottom:
            let thickness = min(max(0, taskbarThickness), workArea.height)
            workArea.origin.y += thickness
            workArea.size.height -= thickness
        case .top:
            workArea.size.height -= min(max(0, taskbarThickness), workArea.height)
        case .left:
            let thickness = min(max(0, taskbarThickness), workArea.width)
            workArea.origin.x += thickness
            workArea.size.width -= thickness
        case .right:
            workArea.size.width -= min(max(0, taskbarThickness), workArea.width)
        }
        return workArea
    }
}

enum WindowSwitcherSelection {
    static func initialIndex(
        windowIDs: [CGWindowID],
        focusedWindowID: CGWindowID?,
        reverse: Bool
    ) -> Int {
        let indices = reverse ? Array(windowIDs.indices.reversed()) : Array(windowIDs.indices)
        return indices.first { windowIDs[$0] != focusedWindowID } ?? 0
    }

    static func indexAfterRemoving(
        removedIndex: Int,
        selectedIndex: Int,
        remainingCount: Int
    ) -> Int {
        guard remainingCount > 0 else { return 0 }
        if removedIndex < selectedIndex { return selectedIndex - 1 }
        return min(selectedIndex, remainingCount - 1)
    }
}

enum WindowSwitcherDismissalPolicy {
    static func shouldDismissForMouseDown(panelFrame: CGRect, mouseLocation: CGPoint) -> Bool {
        !panelFrame.contains(mouseLocation)
    }
}

enum WindowSwitcherBackdrop {
    static func tint(for colorScheme: ColorScheme) -> Color {
        Color.white.opacity(colorScheme == .dark ? 0.20 : 0.08)
    }
}

private enum WindowSwitcherWindowAction: CaseIterable {
    case toggleMinimized
    case toggleFullScreen
    case close

    var capability: WindowControlCapabilities {
        switch self {
        case .toggleMinimized: .minimize
        case .toggleFullScreen: .fullScreen
        case .close: .close
        }
    }

    var systemImage: String {
        switch self {
        case .toggleMinimized: "minus"
        case .toggleFullScreen: "square"
        case .close: "xmark"
        }
    }

    var buttonWidth: CGFloat {
        WindowSwitcherLayout.captionButtonWidth
    }

    var accessibilityLabel: String {
        switch self {
        case .toggleMinimized: "Minimize or restore window"
        case .toggleFullScreen: "Enter or exit full screen"
        case .close: "Close window"
        }
    }

    func backgroundColor(isHovering: Bool) -> Color {
        switch self {
        case .close:
            isHovering ? Color(red: 0.82, green: 0.04, blue: 0.10) : .clear
        case .toggleMinimized, .toggleFullScreen:
            isHovering ? Color.primary.opacity(0.11) : .clear
        }
    }
}

private final class WindowSwitcherPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

@MainActor
private final class WindowSwitcherThumbnailModel: ObservableObject {
    @Published private(set) var image: NSImage?

    init(image: NSImage?) { self.image = image }

    func update(_ image: NSImage) {
        guard self.image !== image else { return }
        self.image = image
    }
}

struct WindowSwitcherRefreshPlan: Equatable {
    let thumbnailWindowIDs: Set<CGWindowID>
    let capabilityWindowIDs: Set<CGWindowID>

    static func make(
        windowIDs: [CGWindowID],
        excludedThumbnailWindowIDs: Set<CGWindowID>,
        cachedCapabilityWindowIDs: Set<CGWindowID>
    ) -> WindowSwitcherRefreshPlan {
        let presentedWindowIDs = Set(windowIDs)
        return WindowSwitcherRefreshPlan(
            thumbnailWindowIDs: presentedWindowIDs.subtracting(excludedThumbnailWindowIDs),
            capabilityWindowIDs: presentedWindowIDs.subtracting(cachedCapabilityWindowIDs)
        )
    }
}

@MainActor
private final class WindowSwitcherSelectionModel: ObservableObject {
    @Published var windowID: CGWindowID?
}

@MainActor
final class WindowSwitcherPanelController {
    private static let presentationDelayMilliseconds = 100

    private let windowsService: WindowsService
    private let activationService: WindowActivationService
    private let activationHistory: WindowActivationHistory
    private let preferences: PreferencesStore
    private let workspace: NSWorkspace
    private let panel: WindowSwitcherPanel
    private let backdrop = NSVisualEffectView()
    private let hostingView = NSHostingView(rootView: AnyView(EmptyView()))
    private let selection = WindowSwitcherSelectionModel()
    private var windows: [WindowInfo] = []
    private var thumbnails: [CGWindowID: WindowSwitcherThumbnailModel] = [:]
    private var thumbnailUpdates: AnyCancellable?
    private var controlCapabilities: [CGWindowID: WindowControlCapabilities] = [:]
    private var localMouseMonitor: Any?
    private var globalMouseMonitor: Any?
    private var selectedIndex = 0
    private var tilePreviewHeight = WindowSwitcherLayout.previewHeight
    private var showsVerticalScroller = false
    private var presentationID: UInt = 0
    private var activationGeneration: UInt = 0
    private var activationTask: Task<Void, Never>?
    private var presentationWorkItem: DispatchWorkItem?
    private var refreshTask: Task<Void, Never>?
    private var windowCacheTask: Task<Void, Never>?
    private var detailedWindowsCacheDate = Date.distantPast
    private var controlCapabilitiesCache: [CGWindowID: WindowControlCapabilities] = [:]
    private var needsWindowCacheRefresh = false
    private var windowClassificationTasks: [pid_t: Task<Void, Never>] = [:]
    private var activeSpaceObserver: NSObjectProtocol?

    init(
        windowsService: WindowsService,
        activationService: WindowActivationService,
        activationHistory: WindowActivationHistory,
        preferences: PreferencesStore,
        workspace: NSWorkspace = .shared
    ) {
        self.windowsService = windowsService
        self.activationService = activationService
        self.activationHistory = activationHistory
        self.preferences = preferences
        self.workspace = workspace
        panel = WindowSwitcherPanel(
            contentRect: .zero,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 2)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.animationBehavior = .none

        backdrop.material = .underWindowBackground
        backdrop.blendingMode = .behindWindow
        backdrop.state = .active
        backdrop.wantsLayer = true
        backdrop.layer?.cornerRadius = 8
        backdrop.layer?.masksToBounds = true

        hostingView.sizingOptions = []
        hostingView.translatesAutoresizingMaskIntoConstraints = false
        backdrop.addSubview(hostingView)
        NSLayoutConstraint.activate([
            hostingView.leadingAnchor.constraint(equalTo: backdrop.leadingAnchor),
            hostingView.trailingAnchor.constraint(equalTo: backdrop.trailingAnchor),
            hostingView.topAnchor.constraint(equalTo: backdrop.topAnchor),
            hostingView.bottomAnchor.constraint(equalTo: backdrop.bottomAnchor),
        ])
        panel.contentView = backdrop
    }

    func handle(_ action: AltTabGestureAction) {
        switch action {
        case let .present(reverse): present(reverse: reverse)
        case .advance: moveSelection(by: 1)
        case .retreat: moveSelection(by: -1)
        case .commit: commitSelection()
        case .cancel: dismiss()
        }
    }

    func prewarm() {
        if activeSpaceObserver == nil {
            activeSpaceObserver = workspace.notificationCenter.addObserver(
                forName: NSWorkspace.activeSpaceDidChangeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.prewarm() }
            }
        }
        let applications = workspace.runningApplications.filter {
            WindowSwitcherApplicationPolicy.shouldInclude(
                activationPolicy: $0.activationPolicy,
                isTerminated: $0.isTerminated
            )
        }
        refreshWindowCache(forPIDs: applications.map(\.processIdentifier))
    }

    func deactivate() {
        if let activeSpaceObserver {
            workspace.notificationCenter.removeObserver(activeSpaceObserver)
            self.activeSpaceObserver = nil
        }
        activationTask?.cancel()
        activationTask = nil
        refreshTask?.cancel()
        refreshTask = nil
        windowCacheTask?.cancel()
        windowCacheTask = nil
        for task in windowClassificationTasks.values { task.cancel() }
        windowClassificationTasks = [:]
        detailedWindowsCacheDate = .distantPast
        controlCapabilitiesCache = [:]
        needsWindowCacheRefresh = false
        dismiss()
    }

    func refreshWindowClassification(forPID pid: pid_t) {
        windowClassificationTasks[pid]?.cancel()
        windowClassificationTasks[pid] = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(50))
            guard !Task.isCancelled else { return }
            let worker = Task.detached(priority: .utility) {
                WindowsService.windowClassificationSnapshot(forPIDs: [pid])
            }
            let snapshot = await withTaskCancellationHandler {
                await worker.value
            } onCancel: {
                worker.cancel()
            }
            guard let self, !Task.isCancelled else { return }
            self.windowsService.storeAccessibilityWindowSnapshots(
                snapshot
            )
            self.windowClassificationTasks.removeValue(forKey: pid)
        }
    }

    private func present(reverse: Bool) {
        let startedAt = AltTabDiagnostics.timestamp()
        thumbnailUpdates?.cancel()
        thumbnailUpdates = nil
        activationGeneration &+= 1
        activationTask?.cancel()
        activationTask = nil
        presentationWorkItem?.cancel()
        presentationWorkItem = nil
        presentationID &+= 1
        let currentPresentationID = presentationID
        let applications = workspace.runningApplications.filter {
            WindowSwitcherApplicationPolicy.shouldInclude(
                activationPolicy: $0.activationPolicy,
                isTerminated: $0.isTerminated
            )
        }
        let applicationPIDs = applications.map(\.processIdentifier)
        let focus = activationHistory.captureCurrentFocusedWindow()
        let cachedFilter = windowsService.switcherWindowSnapshot(
            forPIDs: applicationPIDs,
            focusedWindow: focus?.accessibilityWindow,
            fallbackFocusPID: focus?.accessibilityWindow == nil ? focus?.pid : nil
        )
        let focusedWindowID = focus.flatMap {
            activationHistory.recordCurrentFocusedWindow(
                $0.accessibilityWindow?.windowID ?? cachedFilter.fallbackFocusedWindowID,
                forPID: $0.pid
            )
        }
        needsWindowCacheRefresh = cachedFilter.hasUnclassifiedWindows
        windows = activationHistory.orderedWindows(
            from: cachedFilter.windows,
            liveWindowIDs: cachedFilter.liveWindowIDs
        )
        guard !windows.isEmpty else {
            dismiss()
            refreshWindowCacheIfNeeded()
            return
        }
        selectedIndex = WindowSwitcherSelection.initialIndex(
            windowIDs: windows.map(\.windowID),
            focusedWindowID: focusedWindowID,
            reverse: reverse
        )
        updateSelection(disablesAnimations: true)
        thumbnails = Dictionary(uniqueKeysWithValues: windows.map { window in
            (window.windowID, WindowSwitcherThumbnailModel(image: windowsService.cachedThumbnail(for: window)))
        })
        controlCapabilities = Dictionary(uniqueKeysWithValues: windows.compactMap { window in
            controlCapabilitiesCache[window.windowID].map { (window.windowID, $0) }
        })

        AltTabDiagnostics.logger.notice(
            "presentation=\(currentPresentationID, privacy: .public) prepared windows=\(self.windows.count, privacy: .public) durationMs=\(AltTabDiagnostics.milliseconds(since: startedAt), privacy: .public)"
        )

        let workItem = DispatchWorkItem { [weak self] in
            guard let self,
                  self.presentationID == currentPresentationID,
                  !self.windows.isEmpty else { return }
            self.presentationWorkItem = nil
            self.showPresentation(
                presentationID: currentPresentationID
            )
        }
        presentationWorkItem = workItem
        DispatchQueue.main.asyncAfter(
            deadline: .now() + .milliseconds(Self.presentationDelayMilliseconds),
            execute: workItem
        )
    }

    private func showPresentation(presentationID: UInt) {
        let startedAt = AltTabDiagnostics.timestamp()
        let screen = screenAtMouseLocation() ?? NSScreen.main ?? NSScreen.screens.first
        guard let screen else { return }
        let targetFrame = panelFrame(on: screen)
        panel.setFrame(targetFrame, display: false)
        for window in windows {
            if let image = windowsService.cachedThumbnail(for: window) { thumbnails[window.windowID]?.update(image) }
        }
        refreshContent(disablesAnimations: true)
        backdrop.layoutSubtreeIfNeeded()
        panel.orderFrontRegardless()
        thumbnailUpdates = windowsService.captureService.updates.sink { [weak self] update in
            guard let self, self.panel.isVisible, self.presentationID == presentationID,
                  self.windows.contains(where: {
                      $0.windowID == update.snapshot.windowID && $0.ownerPID == update.ownerPID
                  }) else { return }
            self.thumbnails[update.snapshot.windowID]?.update(update.image)
            AltTabDiagnostics.logger.debug(
                "presentation=\(presentationID, privacy: .public) thumbnail-notified window=\(update.snapshot.windowID, privacy: .public)"
            )
        }
        installMouseMonitors()
        AltTabDiagnostics.logger.notice(
            "presentation=\(presentationID, privacy: .public) panel-shown durationMs=\(AltTabDiagnostics.milliseconds(since: startedAt), privacy: .public)"
        )
        refreshPresentation(
            windows: windows,
            presentationID: presentationID
        )
    }

    private func moveSelection(by step: Int) {
        guard !windows.isEmpty else { return }
        selectedIndex = (selectedIndex + step + windows.count) % windows.count
        updateSelection(disablesAnimations: true)
    }

    private func commitSelection() {
        let startedAt = AltTabDiagnostics.timestamp()
        guard windows.indices.contains(selectedIndex) else {
            dismiss()
            return
        }
        let selectedWindow = windows[selectedIndex]
        dismiss()
        AltTabDiagnostics.logger.notice(
            "commit window=\(selectedWindow.windowID, privacy: .public) dismissMs=\(AltTabDiagnostics.milliseconds(since: startedAt), privacy: .public)"
        )
        activationGeneration &+= 1
        let currentActivationGeneration = activationGeneration
        let activationService = activationService
        activationTask?.cancel()
        activationTask = Task { @MainActor [weak self] in
            if selectedWindow.ownerPID == ProcessInfo.processInfo.processIdentifier {
                activationService.raiseAccessibilityWindow(selectedWindow)
            } else {
                let worker = Task.detached(priority: .userInitiated) {
                    activationService.raiseAccessibilityWindow(selectedWindow)
                }
                await withTaskCancellationHandler {
                    await worker.value
                } onCancel: {
                    worker.cancel()
                }
            }
            guard let self,
                  !Task.isCancelled,
                  self.activationGeneration == currentActivationGeneration,
                  !self.panel.isVisible else { return }
            activationService.activateApplication(for: selectedWindow)
            self.refreshWindowCacheIfNeeded()
            self.activationTask = nil
        }
    }

    private func selectAndCommit(windowID: CGWindowID) {
        guard let index = windows.firstIndex(where: { $0.windowID == windowID }) else { return }
        selectedIndex = index
        commitSelection()
    }

    private func perform(_ action: WindowSwitcherWindowAction, on windowID: CGWindowID) {
        guard panel.isVisible,
              let index = windows.firstIndex(where: { $0.windowID == windowID }) else { return }
        let window = windows[index]
        switch action {
        case .toggleMinimized:
            activationService.toggleMinimized(window: window)
        case .toggleFullScreen:
            activationService.toggleFullScreen(window: window)
        case .close:
            guard activationService.close(window: window) else { return }
            windows.remove(at: index)
            thumbnails.removeValue(forKey: windowID)
            controlCapabilities.removeValue(forKey: windowID)
            guard !windows.isEmpty else {
                dismiss()
                return
            }
            selectedIndex = WindowSwitcherSelection.indexAfterRemoving(
                removedIndex: index,
                selectedIndex: selectedIndex,
                remainingCount: windows.count
            )
            updateSelection(disablesAnimations: true)
            if let screen = panel.screen { updatePanelFrame(on: screen) }
            refreshContent()
        }
    }

    private func updateSelection(disablesAnimations: Bool) {
        let selectedWindowID = windows.indices.contains(selectedIndex)
            ? windows[selectedIndex].windowID
            : nil
        guard disablesAnimations else {
            selection.windowID = selectedWindowID
            return
        }
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            selection.windowID = selectedWindowID
        }
    }

    private func refreshContent(disablesAnimations: Bool = false) {
        let content = AnyView(WindowSwitcherView(
            windows: windows,
            thumbnails: thumbnails,
            controlCapabilities: controlCapabilities,
            selection: selection,
            previewHeight: tilePreviewHeight,
            showsVerticalScroller: showsVerticalScroller,
            onWindowAction: { [weak self] action, windowID in self?.perform(action, on: windowID) },
            onSelect: { [weak self] windowID in self?.selectAndCommit(windowID: windowID) }
        ))
        guard disablesAnimations else {
            hostingView.rootView = content
            return
        }
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            hostingView.rootView = content
        }
    }

    private func refreshWindowCache(forPIDs pids: [pid_t]) {
        windowCacheTask?.cancel()
        windowCacheTask = Task { @MainActor [weak self] in
            let worker = Task.detached(priority: .utility) {
                WindowsService.windowClassificationSnapshot(forPIDs: pids)
            }
            let snapshot = await withTaskCancellationHandler {
                await worker.value
            } onCancel: {
                worker.cancel()
            }
            guard let self, !Task.isCancelled else { return }
            self.windowsService.storeAccessibilityWindowSnapshots(
                snapshot
            )
            self.detailedWindowsCacheDate = Date()
            self.needsWindowCacheRefresh = false
            self.windowCacheTask = nil
        }
    }

    private func refreshWindowCacheIfNeeded() {
        let cacheIsStale = Date().timeIntervalSince(detailedWindowsCacheDate)
            > 10
        guard needsWindowCacheRefresh || cacheIsStale else { return }
        prewarm()
    }

    private func refreshPresentation(
        windows presentedWindows: [WindowInfo],
        presentationID: UInt
    ) {
        guard refreshTask == nil else { return }
        let refreshPlan = WindowSwitcherRefreshPlan.make(
            windowIDs: presentedWindows.map(\.windowID),
            excludedThumbnailWindowIDs: Set(
                presentedWindows.lazy.filter(\.isMinimized).map(\.windowID)
            ),
            cachedCapabilityWindowIDs: Set(controlCapabilities.keys)
        )
        guard !refreshPlan.thumbnailWindowIDs.isEmpty
                || !refreshPlan.capabilityWindowIDs.isEmpty else {
            AltTabDiagnostics.logger.notice(
                "presentation=\(presentationID, privacy: .public) refresh-skipped cache-hit windows=\(presentedWindows.count, privacy: .public)"
            )
            return
        }
        let activationService = activationService
        let captureService = windowsService.captureService
        refreshTask = Task { @MainActor [weak self] in
            let worker = Task.detached(priority: .userInitiated) {
                let startedAt = AltTabDiagnostics.timestamp()
                var thumbnailCount = 0
                var capabilities: [CGWindowID: WindowControlCapabilities] = [:]
                for window in presentedWindows {
                    guard !Task.isCancelled else { break }
                    if refreshPlan.thumbnailWindowIDs.contains(window.windowID),
                       await captureService.capture(
                           for: window,
                           imageOptions: [.boundsIgnoreFraming, .nominalResolution]
                       ) != nil {
                        thumbnailCount += 1
                    }
                    guard !Task.isCancelled else { break }
                    if refreshPlan.capabilityWindowIDs.contains(window.windowID) {
                        capabilities[window.windowID] = activationService.controlCapabilities(for: window)
                    }
                }
                AltTabDiagnostics.logger.notice(
                    "presentation=\(presentationID, privacy: .public) refresh-worker-finished thumbnails=\(thumbnailCount, privacy: .public) durationMs=\(AltTabDiagnostics.milliseconds(since: startedAt), privacy: .public)"
                )
                return capabilities
            }
            let result = await withTaskCancellationHandler {
                await worker.value
            } onCancel: {
                worker.cancel()
            }
            guard let self else { return }
            guard !Task.isCancelled else {
                self.refreshTask = nil
                return
            }
            let presentedWindowIDs = Set(presentedWindows.map(\.windowID))
            self.controlCapabilitiesCache.merge(result) { _, refreshed in refreshed }
            self.controlCapabilitiesCache = self.controlCapabilitiesCache.filter {
                presentedWindowIDs.contains($0.key)
            }
            self.refreshTask = nil
            guard self.panel.isVisible,
                  self.presentationID == presentationID else { return }

            let applyStartedAt = AltTabDiagnostics.timestamp()
            let currentWindowIDs = Set(self.windows.map(\.windowID))
            for window in self.windows {
                if let image = self.windowsService.cachedThumbnail(for: window) {
                    self.thumbnails[window.windowID]?.update(image)
                }
            }
            self.controlCapabilities = self.controlCapabilitiesCache.filter {
                currentWindowIDs.contains($0.key)
            }
            self.refreshContent()
            AltTabDiagnostics.logger.notice(
                "presentation=\(presentationID, privacy: .public) refresh-applied durationMs=\(AltTabDiagnostics.milliseconds(since: applyStartedAt), privacy: .public)"
            )
        }
    }

    private func dismiss() {
        let startedAt = AltTabDiagnostics.timestamp()
        presentationWorkItem?.cancel()
        presentationWorkItem = nil
        presentationID &+= 1
        thumbnailUpdates?.cancel()
        thumbnailUpdates = nil
        removeMouseMonitors()
        panel.orderOut(nil)
        windows = []
        thumbnails = [:]
        controlCapabilities = [:]
        selectedIndex = 0
        tilePreviewHeight = WindowSwitcherLayout.previewHeight
        AltTabDiagnostics.logger.notice(
            "presentation-dismissed orderOutMs=\(AltTabDiagnostics.milliseconds(since: startedAt), privacy: .public)"
        )
    }

    private func installMouseMonitors() {
        removeMouseMonitors()
        let mouseDownEvents: NSEvent.EventTypeMask = [
            .leftMouseDown,
            .rightMouseDown,
            .otherMouseDown,
        ]
        localMouseMonitor = NSEvent.addLocalMonitorForEvents(matching: mouseDownEvents) { [weak self] event in
            MainActor.assumeIsolated {
                guard let self, self.panel.isVisible else { return }
                let mouseLocation = event.window?.convertPoint(toScreen: event.locationInWindow)
                    ?? NSEvent.mouseLocation
                if WindowSwitcherDismissalPolicy.shouldDismissForMouseDown(
                    panelFrame: self.panel.frame,
                    mouseLocation: mouseLocation
                ) {
                    self.dismiss()
                }
            }
            return event
        }
        globalMouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: mouseDownEvents) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.panel.isVisible else { return }
                self.dismiss()
            }
        }
    }

    private func removeMouseMonitors() {
        if let localMouseMonitor { NSEvent.removeMonitor(localMouseMonitor) }
        if let globalMouseMonitor { NSEvent.removeMonitor(globalMouseMonitor) }
        localMouseMonitor = nil
        globalMouseMonitor = nil
    }

    private func updatePanelFrame(on screen: NSScreen) {
        panel.setFrame(panelFrame(on: screen), display: true)
    }

    private func panelFrame(on screen: NSScreen) -> CGRect {
        let reservesTaskbar = !preferences.autoHideTaskbar
            && (preferences.displayMode == .all || screen === NSScreen.screens.first)
        let workArea = WindowSwitcherLayout.workArea(
            visibleFrame: screen.visibleFrame,
            taskbarPosition: preferences.position,
            taskbarThickness: CGFloat(preferences.barHeight),
            reservesTaskbar: reservesTaskbar
        )
        let layout = WindowSwitcherLayout.metrics(
            windowFrames: windows.map(\.frame),
            screenFrame: workArea
        )
        tilePreviewHeight = layout.previewHeight
        showsVerticalScroller = layout.needsScrolling
        let size = layout.panelSize
        return CGRect(
            x: workArea.midX - size.width / 2,
            y: workArea.midY - size.height / 2,
            width: size.width,
            height: size.height
        )
    }

    private func screenAtMouseLocation() -> NSScreen? {
        let location = NSEvent.mouseLocation
        return NSScreen.screens.first { $0.frame.contains(location) }
    }
}

private struct WindowSwitcherView: View {
    let windows: [WindowInfo]
    let thumbnails: [CGWindowID: WindowSwitcherThumbnailModel]
    let controlCapabilities: [CGWindowID: WindowControlCapabilities]
    @ObservedObject var selection: WindowSwitcherSelectionModel
    let previewHeight: CGFloat
    let showsVerticalScroller: Bool
    let onWindowAction: (WindowSwitcherWindowAction, CGWindowID) -> Void
    let onSelect: (CGWindowID) -> Void
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        ScrollView(.vertical) {
            WindowSwitcherFlowLayout(spacing: WindowSwitcherLayout.spacing) {
                ForEach(windows) { window in
                    if let thumbnail = thumbnails[window.windowID] {
                        WindowSwitcherTile(
                            window: window,
                            thumbnailModel: thumbnail,
                            controlCapabilities: controlCapabilities[window.windowID] ?? [],
                            isSelected: selection.windowID == window.windowID,
                            previewHeight: previewHeight,
                            onWindowAction: { onWindowAction($0, window.windowID) },
                            action: { onSelect(window.windowID) }
                        )
                    }
                }
            }
            .padding(WindowSwitcherLayout.panelPadding)
            .background(WindowSwitcherScrollViewConfigurator(
                showsVerticalScroller: showsVerticalScroller
            ))
        }
        .scrollDisabled(!showsVerticalScroller)
        .scrollIndicators(.visible)
        .background(WindowSwitcherBackdrop.tint(for: colorScheme))
        .overlay {
            RoundedRectangle(cornerRadius: 8)
                .stroke(Color.primary.opacity(0.14), lineWidth: 1)
                .allowsHitTesting(false)
        }
    }
}

private struct WindowSwitcherScrollViewConfigurator: NSViewRepresentable {
    let showsVerticalScroller: Bool

    func makeNSView(context: Context) -> WindowSwitcherScrollViewProbe {
        let probe = WindowSwitcherScrollViewProbe()
        probe.showsVerticalScroller = showsVerticalScroller
        return probe
    }

    func updateNSView(_ nsView: WindowSwitcherScrollViewProbe, context: Context) {
        nsView.showsVerticalScroller = showsVerticalScroller
        nsView.configureEnclosingScrollView()
    }
}

private final class WindowSwitcherScrollViewProbe: NSView {
    var showsVerticalScroller = false

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        configureEnclosingScrollView()
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func configureEnclosingScrollView() {
        Task { @MainActor [weak self] in
            await Task.yield()
            guard let scrollView = self?.enclosingScrollView else { return }
            scrollView.scrollerStyle = .legacy
            scrollView.autohidesScrollers = false
            scrollView.hasHorizontalScroller = false
            scrollView.verticalScrollElasticity = self?.showsVerticalScroller == true
                ? .automatic
                : .none
            if self?.showsVerticalScroller == true,
               !(scrollView.verticalScroller is WindowSwitcherThinScroller) {
                let scroller = WindowSwitcherThinScroller()
                scroller.scrollerStyle = .legacy
                scroller.controlSize = .mini
                scrollView.verticalScroller = scroller
            }
            scrollView.hasVerticalScroller = self?.showsVerticalScroller == true
            scrollView.tile()
        }
    }
}

private final class WindowSwitcherThinScroller: NSScroller {
    override class func scrollerWidth(
        for controlSize: NSControl.ControlSize,
        scrollerStyle: NSScroller.Style
    ) -> CGFloat {
        WindowSwitcherLayout.scrollbarWidth
    }

    override func drawKnobSlot(in slotRect: NSRect, highlight flag: Bool) {}

    override func drawKnob() {
        let knobRect = rect(for: .knob)
        guard !knobRect.isEmpty else { return }
        let width = WindowSwitcherLayout.scrollIndicatorWidth
        let visibleKnob = CGRect(
            x: bounds.maxX - width - 2,
            y: knobRect.minY + 2,
            width: width,
            height: max(12, knobRect.height - 4)
        )
        NSColor.white.withAlphaComponent(0.42).setFill()
        NSBezierPath(
            roundedRect: visibleKnob,
            xRadius: width / 2,
            yRadius: width / 2
        ).fill()
    }
}

private struct WindowSwitcherFlowLayout: Layout {
    let spacing: CGFloat

    func sizeThatFits(
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) -> CGSize {
        let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
        guard !sizes.isEmpty else { return .zero }
        let naturalWidth = sizes.reduce(CGFloat.zero) { $0 + $1.width }
            + CGFloat(max(0, sizes.count - 1)) * spacing
        let width = proposal.width ?? naturalWidth
        let rows = WindowSwitcherLayout.rowIndices(
            itemWidths: sizes.map(\.width),
            maximumWidth: width
        )
        let height = rows.reduce(CGFloat.zero) { partial, row in
            partial + (row.map { sizes[$0].height }.max() ?? 0)
        } + CGFloat(max(0, rows.count - 1)) * spacing
        return CGSize(width: width, height: height)
    }

    func placeSubviews(
        in bounds: CGRect,
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) {
        let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
        let rows = WindowSwitcherLayout.rowIndices(
            itemWidths: sizes.map(\.width),
            maximumWidth: bounds.width
        )
        var y = bounds.minY
        for row in rows {
            let rowWidth = row.reduce(CGFloat.zero) { $0 + sizes[$1].width }
                + CGFloat(max(0, row.count - 1)) * spacing
            let rowHeight = row.map { sizes[$0].height }.max() ?? 0
            var x = bounds.midX - rowWidth / 2
            for index in row {
                let size = sizes[index]
                subviews[index].place(
                    at: CGPoint(x: x, y: y),
                    anchor: .topLeading,
                    proposal: ProposedViewSize(width: size.width, height: size.height)
                )
                x += size.width + spacing
            }
            y += rowHeight + spacing
        }
    }
}

private struct WindowSwitcherTile: View {
    let window: WindowInfo
    @ObservedObject var thumbnailModel: WindowSwitcherThumbnailModel
    private var thumbnail: NSImage? { thumbnailModel.image }
    let controlCapabilities: WindowControlCapabilities
    let isSelected: Bool
    let previewHeight: CGFloat
    let onWindowAction: (WindowSwitcherWindowAction) -> Void
    let action: () -> Void
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovering = false

    private var availableActions: [WindowSwitcherWindowAction] {
        WindowSwitcherWindowAction.allCases.filter { controlCapabilities.contains($0.capability) }
    }

    private var controlsWidth: CGFloat {
        availableActions.reduce(CGFloat.zero) { $0 + $1.buttonWidth }
    }

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Button(action: action) {
                VStack(spacing: 0) {
                    HStack(spacing: 8) {
                        appIcon
                        Text(window.title)
                            .font(.system(size: 12, weight: .regular))
                            .foregroundStyle(Color.primary.opacity(isHovering ? 1 : 0.88))
                            .lineLimit(1)
                        Spacer(minLength: 0)
                        if isHovering, !availableActions.isEmpty {
                            Color.clear.frame(width: controlsWidth)
                        }
                    }
                    .padding(.leading, 10)
                    .frame(height: WindowSwitcherLayout.titleBarHeight)
                    .background(Color.primary.opacity(isHovering ? 0.085 : 0.045))
                    preview
                }
                .frame(
                    width: WindowSwitcherLayout.tileWidth(
                        for: window.frame,
                        previewHeight: previewHeight
                    ),
                    height: WindowSwitcherLayout.tileHeight(for: previewHeight)
                )
                .background(tileBackground)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .contentShape(Rectangle())
            }
            .buttonStyle(WindowSwitcherTileButtonStyle())
            .accessibilityLabel(window.title)
            .accessibilityAddTraits(isSelected ? .isSelected : [])

            if isHovering, !availableActions.isEmpty {
                HStack(spacing: 0) {
                    ForEach(availableActions, id: \.self) { action in
                        WindowSwitcherControlButton(action: action) {
                            onWindowAction(action)
                        }
                    }
                }
            }
        }
        .frame(
            width: WindowSwitcherLayout.tileWidth(
                for: window.frame,
                previewHeight: previewHeight
            ),
            height: WindowSwitcherLayout.tileHeight(for: previewHeight)
        )
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(
                    isSelected
                        ? Color(red: 0.20, green: 0.70, blue: 1)
                        : Color.primary.opacity(isHovering ? 0.18 : 0),
                    lineWidth: isSelected ? 3 : 1
                )
                .allowsHitTesting(false)
        }
        .onHover { isHovering = $0 }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: isHovering)
    }

    @ViewBuilder
    private var preview: some View {
        if let thumbnail {
            ZStack {
                previewBackground
                Image(nsImage: thumbnail)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
            }
            .frame(
                width: WindowSwitcherLayout.tileWidth(
                    for: window.frame,
                    previewHeight: previewHeight
                ),
                height: previewHeight
            )
            .clipped()
        } else {
            ZStack {
                previewBackground
                appIcon.frame(width: 48, height: 48)
            }
            .frame(
                width: WindowSwitcherLayout.tileWidth(
                    for: window.frame,
                    previewHeight: previewHeight
                ),
                height: previewHeight
            )
        }
    }

    private var tileBackground: Color {
        colorScheme == .dark
            ? Color(red: 0.08, green: 0.08, blue: 0.085)
            : Color.white.opacity(0.72)
    }

    private var previewBackground: Color {
        colorScheme == .dark
            ? Color(red: 0.055, green: 0.055, blue: 0.06)
            : Color(white: 0.92)
    }

    private var appIcon: some View {
        Group {
            if let icon = NSRunningApplication(processIdentifier: window.ownerPID)?.icon {
                Image(nsImage: icon).resizable().scaledToFit()
            } else {
                Image(systemName: "macwindow").resizable().scaledToFit()
            }
        }
        .frame(width: 16, height: 16)
    }
}

private struct WindowSwitcherTileButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.985 : 1)
            .animation(
                reduceMotion ? nil : .easeOut(duration: configuration.isPressed ? 0.06 : 0.10),
                value: configuration.isPressed
            )
    }
}

private struct WindowSwitcherControlButton: View {
    let action: WindowSwitcherWindowAction
    let perform: () -> Void
    @State private var isHovering = false

    private var foregroundColor: Color {
        action == .close && isHovering
            ? .white
            : Color.primary.opacity(0.92)
    }

    var body: some View {
        Button(action: perform) {
            Image(systemName: action.systemImage)
                .font(.system(size: 10, weight: .regular))
                .foregroundStyle(foregroundColor)
                .frame(width: action.buttonWidth, height: WindowSwitcherLayout.titleBarHeight)
                .background(action.backgroundColor(isHovering: isHovering))
                .contentShape(Rectangle())
        }
        .buttonStyle(WindowSwitcherControlButtonStyle())
        .onHover { isHovering = $0 }
        .help(LocalizedStringKey(action.accessibilityLabel))
        .accessibilityLabel(LocalizedStringKey(action.accessibilityLabel))
    }
}

private struct WindowSwitcherControlButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.92 : 1)
            .opacity(configuration.isPressed ? 0.76 : 1)
            .animation(.easeOut(duration: 0.06), value: configuration.isPressed)
    }
}
