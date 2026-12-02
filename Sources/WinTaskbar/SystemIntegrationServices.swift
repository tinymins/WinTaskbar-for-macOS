import AppKit
import ApplicationServices
import Combine
import Foundation
import ScreenCaptureKit
import ServiceManagement

enum PowerAction: String, CaseIterable, Identifiable {
    case sleep = "Sleep"
    case restart = "Restart"
    case shutDown = "Shut Down"
    case lockScreen = "Lock Screen"
    case logOut = "Log Out"

    var id: String { rawValue }

    var requiresConfirmation: Bool { self != .lockScreen }
}

@MainActor
final class PowerService {
    func perform(_ action: PowerAction) {
        let script: String
        switch action {
        case .sleep: script = "tell application \"System Events\" to sleep"
        case .restart: script = "tell application \"System Events\" to restart"
        case .shutDown: script = "tell application \"System Events\" to shut down"
        case .lockScreen: script = "tell application \"System Events\" to keystroke \"q\" using {control down, command down}"
        case .logOut: script = "tell application \"System Events\" to log out"
        }
        NSAppleScript(source: script)?.executeAndReturnError(nil)
    }
}

@MainActor
final class ShowDesktopService {
    private let ownBundleID: String
    private var minimizedWindows: [AXUIElement] = []
    private var minimizedOtherWindows: [AXUIElement] = []
    private(set) var isDesktopShown = false

    init(ownBundleID: String = Bundle.main.bundleIdentifier ?? "io.github.tinymins.WinTaskbar") {
        self.ownBundleID = ownBundleID
    }

    func toggle() {
        if isDesktopShown { restore() } else { showDesktop() }
    }

    func minimizeAll() {
        if isDesktopShown { return }
        showDesktop()
    }

    func restoreMinimized() {
        restore()
    }

    func toggleOtherWindows() {
        if !minimizedOtherWindows.isEmpty {
            minimizedOtherWindows.forEach {
                AXUIElementSetAttributeValue($0, kAXMinimizedAttribute as CFString, false as CFBoolean)
            }
            minimizedOtherWindows.removeAll()
            return
        }
        let activePID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        for app in NSWorkspace.shared.runningApplications
        where app.activationPolicy == .regular
            && app.bundleIdentifier != ownBundleID
            && app.processIdentifier != activePID {
            let element = AXUIElementCreateApplication(app.processIdentifier)
            for window in windows(of: element) where !isMinimized(window) {
                if AXUIElementSetAttributeValue(
                    window,
                    kAXMinimizedAttribute as CFString,
                    true as CFBoolean
                ) == .success {
                    minimizedOtherWindows.append(window)
                }
            }
        }
    }

    private func showDesktop() {
        minimizedWindows.removeAll()
        for app in NSWorkspace.shared.runningApplications
        where app.activationPolicy == .regular && app.bundleIdentifier != ownBundleID {
            let element = AXUIElementCreateApplication(app.processIdentifier)
            for window in windows(of: element) where !isMinimized(window) {
                if AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, true as CFBoolean) == .success {
                    minimizedWindows.append(window)
                }
            }
        }
        isDesktopShown = true
    }

    private func restore() {
        minimizedWindows.forEach {
            AXUIElementSetAttributeValue($0, kAXMinimizedAttribute as CFString, false as CFBoolean)
        }
        minimizedWindows.removeAll()
        isDesktopShown = false
    }

    private func windows(of element: AXUIElement) -> [AXUIElement] {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXWindowsAttribute as CFString, &value) == .success else { return [] }
        return value as? [AXUIElement] ?? []
    }

    private func isMinimized(_ element: AXUIElement) -> Bool {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXMinimizedAttribute as CFString, &value) == .success else { return false }
        return value as? Bool ?? false
    }
}

@MainActor
final class DockToggleService: ObservableObject {
    static let shared = DockToggleService()
    @Published private(set) var isDockHidden: Bool
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        isDockHidden = defaults.bool(forKey: "wintaskbar.dockHidden")
    }

    func applyConfiguredStateOnLaunch() {
        guard isDockHidden,
              !DockExitPolicy.shouldRestoreDock(configuration: Self.currentDockConfiguration()) else { return }
        applyHiddenDockConfiguration()
    }

    func hideDock() {
        applyHiddenDockConfiguration()
        isDockHidden = true
        defaults.set(true, forKey: "wintaskbar.dockHidden")
    }

    func restoreDock() {
        applyVisibleDockConfiguration()
        isDockHidden = false
        defaults.set(false, forKey: "wintaskbar.dockHidden")
    }

    func restoreDockOnExit() {
        guard DockExitPolicy.shouldRestoreDock(configuration: Self.currentDockConfiguration()) else { return }
        applyVisibleDockConfiguration()
    }

    func syncDock(orientation: String) {
        run("/usr/bin/defaults", ["write", "com.apple.dock", "orientation", "-string", orientation])
        restartDock()
    }

    private func applyHiddenDockConfiguration() {
        run("/usr/bin/defaults", ["write", "com.apple.dock", "autohide", "-bool", "true"])
        run("/usr/bin/defaults", ["write", "com.apple.dock", "autohide-delay", "-float", "1000"])
        run("/usr/bin/defaults", ["write", "com.apple.dock", "autohide-time-modifier", "-float", "0"])
        restartDock()
    }

    private func applyVisibleDockConfiguration() {
        run("/usr/bin/defaults", ["delete", "com.apple.dock", "autohide-delay"])
        run("/usr/bin/defaults", ["delete", "com.apple.dock", "autohide-time-modifier"])
        run("/usr/bin/defaults", ["write", "com.apple.dock", "autohide", "-bool", "false"])
        restartDock()
    }

    private func restartDock() { run("/usr/bin/killall", ["Dock"]) }

    private func run(_ launchPath: String, _ arguments: [String]) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: launchPath)
        process.arguments = arguments
        try? process.run()
        process.waitUntilExit()
    }

    private static func currentDockConfiguration() -> DockConfiguration {
        DockConfiguration(
            autohide: readDockValue("autohide").flatMap(DockConfiguration.parseBool),
            autohideDelay: readDockValue("autohide-delay").flatMap(Double.init),
            autohideTimeModifier: readDockValue("autohide-time-modifier").flatMap(Double.init)
        )
    }

    private static func readDockValue(_ key: String) -> String? {
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/defaults")
        process.arguments = ["read", "com.apple.dock", key]
        process.standardOutput = output
        process.standardError = Pipe()

        guard (try? process.run()) != nil else { return nil }
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return nil }

        let data = output.fileHandleForReading.readDataToEndOfFile()
        return String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

struct DockConfiguration {
    let autohide: Bool?
    let autohideDelay: Double?
    let autohideTimeModifier: Double?

    static func parseBool(_ value: String) -> Bool? {
        switch value.lowercased() {
        case "1", "true", "yes": true
        case "0", "false", "no": false
        default: nil
        }
    }
}

struct DockExitPolicy {
    static func shouldRestoreDock(configuration: DockConfiguration) -> Bool {
        configuration.autohide == true
            && configuration.autohideDelay == 1000
            && configuration.autohideTimeModifier == 0
    }
}

enum TaskbarScreenGeometry {
    static func effectiveVisibleFrame(
        screenFrame: CGRect,
        systemVisibleFrame: CGRect,
        position: TaskbarPosition,
        ignoresSystemDock: Bool
    ) -> CGRect {
        guard ignoresSystemDock else { return systemVisibleFrame }

        var frame = systemVisibleFrame
        switch position {
        case .bottom, .top:
            frame.origin.y = screenFrame.minY
            frame.size.height = max(0, systemVisibleFrame.maxY - screenFrame.minY)
        case .left:
            frame.size.width = max(0, screenFrame.maxX - systemVisibleFrame.minX)
        case .right:
            frame.origin.x = screenFrame.minX
            frame.size.width = max(0, systemVisibleFrame.maxX - screenFrame.minX)
        }
        return frame
    }
}

@MainActor
final class LoginItemService: ObservableObject {
    static let shared = LoginItemService()
    @Published private(set) var isEnabled = false

    init() { refresh() }

    func refresh() {
        if #available(macOS 13.0, *) { isEnabled = SMAppService.mainApp.status == .enabled }
    }

    func setEnabled(_ enabled: Bool) {
        if #available(macOS 13.0, *) {
            if enabled { try? SMAppService.mainApp.register() }
            else { try? SMAppService.mainApp.unregister() }
            refresh()
        }
    }
}

enum EventSynthesisPermission {
    nonisolated static var canSynthesizeEvents: Bool {
        AXIsProcessTrusted() && CGPreflightPostEventAccess()
    }
}

@MainActor
final class PermissionsService: ObservableObject {
    static let shared = PermissionsService()
    @Published private(set) var accessibilityTrusted = false
    @Published private(set) var eventSynthesisGranted = false
    @Published private(set) var screenRecordingGranted = false

    func refresh() {
        accessibilityTrusted = AXIsProcessTrusted()
        eventSynthesisGranted = EventSynthesisPermission.canSynthesizeEvents
        screenRecordingGranted = CGPreflightScreenCaptureAccess()
    }

    func promptForAccessibility() {
        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        accessibilityTrusted = AXIsProcessTrustedWithOptions(options)
        eventSynthesisGranted = accessibilityTrusted && CGPreflightPostEventAccess()
    }

    func requestScreenRecording() { screenRecordingGranted = CGRequestScreenCaptureAccess() }

    func openAccessibilitySettings() { AppPermission.accessibility.openSettings() }
    func openScreenRecordingSettings() { AppPermission.screenRecording.openSettings() }
    func openAutomationSettings() { AppPermission.automation.openSettings() }
}

struct WindowFittingScreenBox: Equatable, Sendable {
    let frame: CGRect
    let visibleFrame: CGRect
    let systemVisibleFrame: CGRect

    init(frame: CGRect, visibleFrame: CGRect, systemVisibleFrame: CGRect? = nil) {
        self.frame = frame
        self.visibleFrame = visibleFrame
        self.systemVisibleFrame = systemVisibleFrame ?? visibleFrame
    }
}

enum WindowFittingGeometry {
    static let safetyInset: CGFloat = 3
    static let minimumWindowSize = CGSize(width: 100, height: 60)
    private static let reservationTolerance: CGFloat = 8
    private static let standardGridFractions: [CGFloat] = [0, 0.25, 1.0 / 3.0, 0.5, 2.0 / 3.0, 0.75, 1]

    static func freeRect(
        on screen: WindowFittingScreenBox,
        position: TaskbarPosition,
        barHeight: CGFloat
    ) -> CGRect {
        var target = screen.visibleFrame
        let reserved = barHeight > 0 ? barHeight + safetyInset : 0
        switch position {
        case .bottom:
            target.origin.y += reserved
            target.size.height -= reserved
        case .top:
            target.size.height -= reserved
        case .left:
            target.origin.x += reserved
            target.size.width -= reserved
        case .right:
            target.size.width -= reserved
        }
        target.size.width = max(0, target.width)
        target.size.height = max(0, target.height)
        return target
    }

    static func clampedRect(
        _ rect: CGRect,
        on screen: WindowFittingScreenBox,
        position: TaskbarPosition,
        barHeight: CGFloat
    ) -> CGRect? {
        let free = freeRect(on: screen, position: position, barHeight: barHeight)
        var result = rect
        switch position {
        case .bottom where rect.minY < free.minY:
            result.origin.y = free.minY
            if result.height > free.height { result.size.height = free.height }
        case .top where rect.maxY > free.maxY:
            if result.height > free.height { result.size.height = free.height }
            result.origin.y = free.maxY - result.height
        case .left where rect.minX < free.minX:
            result.origin.x = free.minX
            if result.width > free.width { result.size.width = free.width }
        case .right where rect.maxX > free.maxX:
            if result.width > free.width { result.size.width = free.width }
            result.origin.x = free.maxX - result.width
        default:
            return nil
        }
        guard result.width > minimumWindowSize.width,
              result.height > minimumWindowSize.height,
              result != rect else { return nil }
        return result
    }

    static func cocoaFrame(axPosition: CGPoint, size: CGSize, primaryHeight: CGFloat) -> CGRect {
        CGRect(
            x: axPosition.x,
            y: primaryHeight - axPosition.y - size.height,
            width: size.width,
            height: size.height
        )
    }

    static func axPosition(cocoaFrame: CGRect, primaryHeight: CGFloat) -> CGPoint {
        CGPoint(x: cocoaFrame.minX, y: primaryHeight - cocoaFrame.maxY)
    }

    static func box(containing rect: CGRect, in screens: [WindowFittingScreenBox]) -> WindowFittingScreenBox? {
        let center = CGPoint(x: rect.midX, y: rect.midY)
        return screens.first(where: { $0.frame.contains(center) }) ?? screens.first
    }

    static func isFullScreen(_ rect: CGRect, in screens: [WindowFittingScreenBox]) -> Bool {
        guard let screen = box(containing: rect, in: screens) else { return false }
        return approximatelyEqual(rect, screen.frame, tolerance: 2)
    }

    static func reservationTarget(
        for rect: CGRect,
        on screen: WindowFittingScreenBox,
        position: TaskbarPosition,
        barHeight: CGFloat
    ) -> CGRect? {
        guard barHeight > 0,
              !approximatelyEqual(rect, screen.frame, tolerance: 2) else { return nil }
        let sourceVisibleFrame: CGRect
        if isStandardManagedFrame(rect, in: screen.systemVisibleFrame),
           touchesReservedEdge(rect, of: screen.systemVisibleFrame, position: position) {
            sourceVisibleFrame = screen.systemVisibleFrame
        } else if isStandardManagedFrame(rect, in: screen.visibleFrame),
                  touchesReservedEdge(rect, of: screen.visibleFrame, position: position) {
            sourceVisibleFrame = screen.visibleFrame
        } else {
            return nil
        }
        let standardFrame = remappedRect(
            rect,
            from: sourceVisibleFrame,
            to: screen.visibleFrame
        )
        let target = standardFrame.intersection(
            freeRect(on: screen, position: position, barHeight: barHeight)
        )
        guard !target.isNull,
              target.width > minimumWindowSize.width,
              target.height > minimumWindowSize.height,
              !approximatelyEqual(target, rect) else { return nil }
        return target
    }

    private static func remappedRect(_ rect: CGRect, from source: CGRect, to target: CGRect) -> CGRect {
        guard source.width > 0, source.height > 0 else { return rect }
        let minX = target.minX + (rect.minX - source.minX) / source.width * target.width
        let maxX = target.minX + (rect.maxX - source.minX) / source.width * target.width
        let minY = target.minY + (rect.minY - source.minY) / source.height * target.height
        let maxY = target.minY + (rect.maxY - source.minY) / source.height * target.height
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    static func approximatelyEqual(_ lhs: CGRect, _ rhs: CGRect, tolerance: CGFloat = 3) -> Bool {
        abs(lhs.minX - rhs.minX) < tolerance
            && abs(lhs.minY - rhs.minY) < tolerance
            && abs(lhs.width - rhs.width) < tolerance
            && abs(lhs.height - rhs.height) < tolerance
    }

    private static func isStandardManagedFrame(_ rect: CGRect, in visibleFrame: CGRect) -> Bool {
        guard visibleFrame.insetBy(dx: -reservationTolerance, dy: -reservationTolerance).contains(rect) else {
            return false
        }
        return isGridCoordinate(rect.minX, origin: visibleFrame.minX, length: visibleFrame.width)
            && isGridCoordinate(rect.maxX, origin: visibleFrame.minX, length: visibleFrame.width)
            && isGridCoordinate(rect.minY, origin: visibleFrame.minY, length: visibleFrame.height)
            && isGridCoordinate(rect.maxY, origin: visibleFrame.minY, length: visibleFrame.height)
    }

    private static func isGridCoordinate(_ value: CGFloat, origin: CGFloat, length: CGFloat) -> Bool {
        guard length > 0 else { return false }
        return standardGridFractions.contains {
            abs(value - (origin + length * $0)) < reservationTolerance
        }
    }

    private static func touchesReservedEdge(
        _ rect: CGRect,
        of visibleFrame: CGRect,
        position: TaskbarPosition
    ) -> Bool {
        switch position {
        case .bottom: abs(rect.minY - visibleFrame.minY) < reservationTolerance
        case .top: abs(rect.maxY - visibleFrame.maxY) < reservationTolerance
        case .left: abs(rect.minX - visibleFrame.minX) < reservationTolerance
        case .right: abs(rect.maxX - visibleFrame.maxX) < reservationTolerance
        }
    }
}

struct WindowReservationState: Equatable, Sendable {
    let originalFrame: CGRect?
    let systemFrame: CGRect
    let reservedFrame: CGRect
}

enum WindowReservationAction: Equatable, Sendable {
    case none
    case reserve(WindowReservationState)
    case restore(CGRect)
    case release
}

enum WindowReservationPolicy {
    static func action(
        current: CGRect,
        previous: CGRect?,
        managed: WindowReservationState?,
        screen: WindowFittingScreenBox,
        position: TaskbarPosition,
        barHeight: CGFloat
    ) -> WindowReservationAction {
        if let managed {
            if WindowFittingGeometry.approximatelyEqual(current, managed.reservedFrame) {
                return .none
            }
            if WindowFittingGeometry.approximatelyEqual(current, managed.systemFrame),
               let originalFrame = managed.originalFrame {
                return .restore(originalFrame)
            }
            return .release
        }

        guard let reservedFrame = WindowFittingGeometry.reservationTarget(
            for: current,
            on: screen,
            position: position,
            barHeight: barHeight
        ) else { return .none }
        let originalFrame = previous.flatMap {
            WindowFittingGeometry.approximatelyEqual($0, current) ? nil : $0
        }
        return .reserve(WindowReservationState(
            originalFrame: originalFrame,
            systemFrame: current,
            reservedFrame: reservedFrame
        ))
    }
}

private struct WindowFittingContext: Sendable {
    let primaryHeight: CGFloat
    let position: TaskbarPosition
    let barHeight: CGFloat
    let screens: [WindowFittingScreenBox]
}

private let windowFittingAXCallback: AXObserverCallback = { _, _, notification, refcon in
    guard let refcon else { return }
    let service = Unmanaged<WindowFittingService>.fromOpaque(refcon).takeUnretainedValue()
    let name = notification as String
    DispatchQueue.main.async {
        MainActor.assumeIsolated { service.handleAXNotification(name) }
    }
}

@MainActor
final class WindowFittingService {
    private struct WindowKey: Hashable {
        let pid: pid_t
        let elementHash: CFHashCode
    }

    private let preferences: PreferencesStore
    private let axQueue = DispatchQueue(label: "io.github.tinymins.WinTaskbar.windowfitting.ax", qos: .userInitiated)
    private var workspaceObserver: NSObjectProtocol?
    private var observer: AXObserver?
    private var observedApplication: AXUIElement?
    private var observedWindow: AXUIElement?
    private var observedWindowKey: WindowKey?
    private var pendingAttachment: DispatchWorkItem?
    private var pendingReservation: DispatchWorkItem?
    private var lastFrames: [WindowKey: CGRect] = [:]
    private var managedWindows: [WindowKey: WindowReservationState] = [:]

    init(preferences: PreferencesStore) { self.preferences = preferences }

    isolated deinit {
        pendingAttachment?.cancel()
        pendingReservation?.cancel()
        detach()
        if let workspaceObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(workspaceObserver)
        }
    }

    func start() {
        guard workspaceObserver == nil else { return }
        workspaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let pid = (notification.userInfo?[NSWorkspace.applicationUserInfoKey]
                as? NSRunningApplication)?.processIdentifier
            MainActor.assumeIsolated {
                guard let self, let pid else { return }
                self.scheduleAttachment(toPID: pid)
            }
        }
        if let app = NSWorkspace.shared.frontmostApplication { attach(to: app) }
    }

    func stop() {
        pendingAttachment?.cancel()
        pendingAttachment = nil
        restoreManagedWindows()
        detach()
        if let workspaceObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(workspaceObserver)
            self.workspaceObserver = nil
        }
        lastFrames.removeAll()
    }

    func fitAllWindowsToFreeSpace() {
        guard ensureAccessibility(), let context = context() else { return }
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let pids = NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular && !$0.isTerminated && $0.processIdentifier != ownPID }
            .map(\.processIdentifier)
        axQueue.async {
            for pid in pids {
                Self.clampWindows(pid: pid, context: context)
            }
        }
    }

    fileprivate func handleAXNotification(_ name: String) {
        if name == kAXFocusedWindowChangedNotification {
            observeFocusedWindow()
            return
        }
        guard name == kAXMovedNotification || name == kAXResizedNotification else { return }
        scheduleReservation()
    }

    private func ensureAccessibility() -> Bool {
        guard !AXIsProcessTrusted() else { return true }
        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }

    private func attach(to app: NSRunningApplication) {
        pendingAttachment?.cancel()
        pendingAttachment = nil
        detach()
        guard AXIsProcessTrusted(),
              app.activationPolicy == .regular,
              !app.isTerminated,
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return }
        var createdObserver: AXObserver?
        guard AXObserverCreate(app.processIdentifier, windowFittingAXCallback, &createdObserver) == .success,
              let createdObserver else { return }
        let application = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(application, 0.1)
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        guard AXObserverAddNotification(
            createdObserver,
            application,
            kAXFocusedWindowChangedNotification as CFString,
            refcon
        ) == .success else { return }
        observer = createdObserver
        observedApplication = application
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(createdObserver), .defaultMode)
        observeFocusedWindow()
    }

    private func scheduleAttachment(toPID pid: pid_t) {
        pendingAttachment?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self,
                  NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
                  let application = NSRunningApplication(processIdentifier: pid) else { return }
            self.attach(to: application)
        }
        pendingAttachment = work
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(400), execute: work)
    }

    private func detach() {
        pendingReservation?.cancel()
        pendingReservation = nil
        if let observer, let observedWindow {
            _ = AXObserverRemoveNotification(observer, observedWindow, kAXMovedNotification as CFString)
            _ = AXObserverRemoveNotification(observer, observedWindow, kAXResizedNotification as CFString)
        }
        if let observer, let observedApplication {
            _ = AXObserverRemoveNotification(
                observer,
                observedApplication,
                kAXFocusedWindowChangedNotification as CFString
            )
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .defaultMode)
        }
        observedWindow = nil
        observedWindowKey = nil
        observedApplication = nil
        observer = nil
    }

    private func observeFocusedWindow() {
        pendingReservation?.cancel()
        pendingReservation = nil
        if let observer, let observedWindow {
            _ = AXObserverRemoveNotification(observer, observedWindow, kAXMovedNotification as CFString)
            _ = AXObserverRemoveNotification(observer, observedWindow, kAXResizedNotification as CFString)
        }
        guard let observer,
              let application = observedApplication,
              let window = Self.element(application, attribute: kAXFocusedWindowAttribute as CFString) else {
            observedWindow = nil
            observedWindowKey = nil
            return
        }
        AXUIElementSetMessagingTimeout(window, 0.1)
        guard let frame = Self.cocoaFrame(of: window, primaryHeight: primaryHeight()) else {
            observedWindow = nil
            observedWindowKey = nil
            return
        }
        let key = WindowKey(pid: pid(of: application), elementHash: CFHash(window))
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        _ = AXObserverAddNotification(observer, window, kAXMovedNotification as CFString, refcon)
        _ = AXObserverAddNotification(observer, window, kAXResizedNotification as CFString, refcon)
        observedWindow = window
        observedWindowKey = key
        if managedWindows[key] == nil { lastFrames[key] = frame }
        scheduleReservation()
    }

    private func scheduleReservation() {
        pendingReservation?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.reserveFocusedWindowIfNeeded() }
        pendingReservation = work
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(200), execute: work)
    }

    private func reserveFocusedWindowIfNeeded() {
        pendingReservation = nil
        guard AXIsProcessTrusted(),
              let window = observedWindow,
              let key = observedWindowKey,
              Self.isStandardResizableWindow(window),
              let context = context(),
              let current = Self.cocoaFrame(of: window, primaryHeight: context.primaryHeight),
              let screen = WindowFittingGeometry.box(containing: current, in: context.screens) else { return }
        let action = WindowReservationPolicy.action(
            current: current,
            previous: lastFrames[key],
            managed: managedWindows[key],
            screen: screen,
            position: context.position,
            barHeight: context.barHeight
        )
        switch action {
        case .none:
            lastFrames[key] = current
        case let .reserve(state):
            managedWindows[key] = state
            lastFrames[key] = state.reservedFrame
            Self.setFrame(window, from: current, to: state.reservedFrame, primaryHeight: context.primaryHeight)
        case let .restore(frame):
            managedWindows.removeValue(forKey: key)
            lastFrames[key] = frame
            Self.setFrame(window, from: current, to: frame, primaryHeight: context.primaryHeight)
        case .release:
            managedWindows.removeValue(forKey: key)
            lastFrames[key] = current
        }
    }

    private func context() -> WindowFittingContext? {
        let screens = NSScreen.screens.map {
            WindowFittingScreenBox(
                frame: $0.frame,
                visibleFrame: TaskbarScreenGeometry.effectiveVisibleFrame(
                    screenFrame: $0.frame,
                    systemVisibleFrame: $0.visibleFrame,
                    position: preferences.position,
                    ignoresSystemDock: DockToggleService.shared.isDockHidden
                ),
                systemVisibleFrame: $0.visibleFrame
            )
        }
        guard !screens.isEmpty else { return nil }
        let primaryHeight = screens.first(where: { $0.frame.origin == .zero })?.frame.height
            ?? NSScreen.main?.frame.height
            ?? screens[0].frame.height
        return WindowFittingContext(
            primaryHeight: primaryHeight,
            position: preferences.position,
            barHeight: preferences.taskbarEnabled && !preferences.autoHideTaskbar
                ? CGFloat(preferences.barHeight)
                : 0,
            screens: screens
        )
    }

    private func restoreManagedWindows() {
        guard !managedWindows.isEmpty else { return }
        let primaryHeight = primaryHeight()
        for application in NSWorkspace.shared.runningApplications where !application.isTerminated {
            let pid = application.processIdentifier
            let element = AXUIElementCreateApplication(pid)
            for window in Self.windows(of: element) {
                let key = WindowKey(pid: pid, elementHash: CFHash(window))
                guard let state = managedWindows[key],
                      let current = Self.cocoaFrame(of: window, primaryHeight: primaryHeight),
                      WindowFittingGeometry.approximatelyEqual(current, state.reservedFrame) else { continue }
                Self.setFrame(
                    window,
                    from: current,
                    to: state.systemFrame,
                    primaryHeight: primaryHeight
                )
            }
        }
        managedWindows.removeAll()
    }

    private func primaryHeight() -> CGFloat {
        NSScreen.screens.first(where: { $0.frame.origin == .zero })?.frame.height
            ?? NSScreen.main?.frame.height
            ?? NSScreen.screens.first?.frame.height
            ?? 0
    }

    private func pid(of application: AXUIElement) -> pid_t {
        var result: pid_t = 0
        AXUIElementGetPid(application, &result)
        return result
    }

    nonisolated private static func clampWindows(pid: pid_t, context: WindowFittingContext) {
        let application = AXUIElementCreateApplication(pid)
        for window in windows(of: application) where isFittable(window, context: context) {
            guard let current = cocoaFrame(of: window, primaryHeight: context.primaryHeight),
                  let screen = WindowFittingGeometry.box(containing: current, in: context.screens),
                  let target = WindowFittingGeometry.clampedRect(
                      current,
                      on: screen,
                      position: context.position,
                      barHeight: context.barHeight
                  ) else { continue }
            setFrame(
                window,
                from: current,
                to: target,
                primaryHeight: context.primaryHeight
            )
        }
    }

    nonisolated private static func isFittable(_ window: AXUIElement, context: WindowFittingContext) -> Bool {
        guard isStandardResizableWindow(window),
              let frame = cocoaFrame(of: window, primaryHeight: context.primaryHeight) else { return false }
        return !WindowFittingGeometry.isFullScreen(frame, in: context.screens)
    }

    nonisolated private static func isStandardResizableWindow(_ window: AXUIElement) -> Bool {
        string(window, attribute: kAXSubroleAttribute as CFString) == kAXStandardWindowSubrole
            && !bool(window, attribute: kAXMinimizedAttribute as CFString)
            && isSettable(window, attribute: kAXSizeAttribute as CFString)
    }

    nonisolated private static func setFrame(
        _ window: AXUIElement,
        from currentFrame: CGRect,
        to targetFrame: CGRect,
        primaryHeight: CGFloat
    ) {
        var position = WindowFittingGeometry.axPosition(cocoaFrame: targetFrame, primaryHeight: primaryHeight)
        guard let positionValue = AXValueCreate(.cgPoint, &position) else { return }
        _ = AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, positionValue)

        guard currentFrame.size != targetFrame.size else { return }
        var size = targetFrame.size
        guard let sizeValue = AXValueCreate(.cgSize, &size) else { return }
        _ = AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, sizeValue)
        _ = AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, positionValue)
    }

    nonisolated private static func cocoaFrame(of window: AXUIElement, primaryHeight: CGFloat) -> CGRect? {
        guard let position = point(window, attribute: kAXPositionAttribute as CFString),
              let size = size(window, attribute: kAXSizeAttribute as CFString) else { return nil }
        return WindowFittingGeometry.cocoaFrame(
            axPosition: position,
            size: size,
            primaryHeight: primaryHeight
        )
    }

    nonisolated private static func windows(of application: AXUIElement) -> [AXUIElement] {
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(application, kAXWindowsAttribute as CFString, &raw) == .success,
              let windows = raw as? [AXUIElement] else { return [] }
        return windows
    }

    nonisolated private static func element(_ element: AXUIElement, attribute: CFString) -> AXUIElement? {
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute, &raw) == .success else { return nil }
        return raw as! AXUIElement?
    }

    nonisolated private static func string(_ element: AXUIElement, attribute: CFString) -> String? {
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute, &raw) == .success else { return nil }
        return raw as? String
    }

    nonisolated private static func bool(_ element: AXUIElement, attribute: CFString) -> Bool {
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute, &raw) == .success else { return false }
        return raw as? Bool ?? false
    }

    nonisolated private static func isSettable(_ element: AXUIElement, attribute: CFString) -> Bool {
        var result = DarwinBoolean(false)
        guard AXUIElementIsAttributeSettable(element, attribute, &result) == .success else { return false }
        return result.boolValue
    }

    nonisolated private static func point(_ element: AXUIElement, attribute: CFString) -> CGPoint? {
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute, &raw) == .success,
              let value = raw as! AXValue? else { return nil }
        var result = CGPoint.zero
        return AXValueGetValue(value, .cgPoint, &result) ? result : nil
    }

    nonisolated private static func size(_ element: AXUIElement, attribute: CFString) -> CGSize? {
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute, &raw) == .success,
              let value = raw as! AXValue? else { return nil }
        var result = CGSize.zero
        return AXValueGetValue(value, .cgSize, &result) ? result : nil
    }
}
