import AppKit
import ApplicationServices
import Combine
import Darwin

enum EventTapRecoveryDecision: Equatable, Sendable {
    case recreateTap
    case tripCircuitBreaker
}

struct EventTapTimeoutGuard: Sendable {
    static let windowSeconds: TimeInterval = 15
    static let maxAutomaticRecoveries = 1

    private(set) var tripped = false
    private var timeoutTimestamps: [TimeInterval] = []

    mutating func recordDisable(
        type: CGEventType,
        at now: TimeInterval,
        hasPermission: Bool
    ) -> EventTapRecoveryDecision {
        guard hasPermission, type == .tapDisabledByTimeout else {
            tripped = true
            timeoutTimestamps.removeAll()
            return .tripCircuitBreaker
        }
        timeoutTimestamps.removeAll { now - $0 >= Self.windowSeconds }
        if timeoutTimestamps.count >= Self.maxAutomaticRecoveries {
            tripped = true
            timeoutTimestamps.append(now)
            return .tripCircuitBreaker
        }
        timeoutTimestamps.append(now)
        return .recreateTap
    }

    mutating func reset() {
        tripped = false
        timeoutTimestamps.removeAll()
    }
}

struct MouseEnhancementTapPolicy: Sendable {
    static func modifiesScrollWheel(
        configuration: MouseEnhancementPreferences,
        verticalReversalBlocked: Bool,
        horizontalReversalBlocked: Bool
    ) -> Bool {
        configuration.smoothScrolling
            || (configuration.reverseVertical && !verticalReversalBlocked)
            || (configuration.reverseHorizontal && !horizontalReversalBlocked)
    }

    static func baseFilterMask(
        configuration: MouseEnhancementPreferences,
        verticalReversalBlocked: Bool,
        horizontalReversalBlocked: Bool
    ) -> CGEventMask {
        guard configuration.enabled else { return 0 }
        var mask: CGEventMask = 0
        if modifiesScrollWheel(
            configuration: configuration,
            verticalReversalBlocked: verticalReversalBlocked,
            horizontalReversalBlocked: horizontalReversalBlocked
        ) {
            mask |= (CGEventMask(1) << CGEventType.scrollWheel.rawValue)
        }
        if configuration.middleClickAutoScroll {
            mask |= (CGEventMask(1) << CGEventType.otherMouseDown.rawValue)
        }
        return mask
    }

    static func transientFilterMask(
        autoScrollActive: Bool,
        swallowMiddleUp: Bool
    ) -> CGEventMask {
        var mask: CGEventMask = 0
        if swallowMiddleUp {
            mask |= (CGEventMask(1) << CGEventType.otherMouseUp.rawValue)
        }
        if autoScrollActive {
            mask |= (CGEventMask(1) << CGEventType.keyDown.rawValue)
        }
        return mask
    }

    static func passiveListenMask(
        baseFilterMask: CGEventMask,
        autoScrollActive: Bool
    ) -> CGEventMask {
        guard baseFilterMask != 0 || autoScrollActive else { return 0 }
        var mask = (CGEventMask(1) << CGEventType.leftMouseDown.rawValue)
            | (CGEventMask(1) << CGEventType.rightMouseDown.rawValue)
            | (CGEventMask(1) << CGEventType.otherMouseDown.rawValue)
        if autoScrollActive {
            mask |= (CGEventMask(1) << CGEventType.keyDown.rawValue)
        }
        return mask
    }
}

private let mouseEnhancementCallback: CGEventTapCallBack = { _, type, event, context in
    guard let context else { return Unmanaged.passUnretained(event) }
    let service = Unmanaged<MouseEnhancementService>.fromOpaque(context).takeUnretainedValue()
    // The tap source is installed exclusively on the main run loop. The C
    // callback borrows this event synchronously; it never crosses a queue.
    nonisolated(unsafe) let callbackEvent = event
    let consumed = MainActor.assumeIsolated { service.handle(type, event: callbackEvent) }
    return consumed ? nil : Unmanaged.passUnretained(event)
}

private let mouseEnhancementTransientCallback: CGEventTapCallBack = { _, type, event, context in
    guard let context else { return Unmanaged.passUnretained(event) }
    let service = Unmanaged<MouseEnhancementService>.fromOpaque(context).takeUnretainedValue()
    nonisolated(unsafe) let callbackEvent = event
    let consumed = MainActor.assumeIsolated { service.handleTransient(type, event: callbackEvent) }
    return consumed ? nil : Unmanaged.passUnretained(event)
}

private let mouseEnhancementListenCallback: CGEventTapCallBack = { _, type, event, context in
    guard let context else { return Unmanaged.passUnretained(event) }
    let service = Unmanaged<MouseEnhancementService>.fromOpaque(context).takeUnretainedValue()
    let rawFlags = event.getIntegerValueField(.eventSourceUserData)
    let buttonNumber = event.getIntegerValueField(.mouseEventButtonNumber)
    let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
    MainActor.assumeIsolated {
        service.handlePassive(
            type,
            userData: rawFlags,
            buttonNumber: buttonNumber,
            keyCode: keyCode
        )
    }
    return Unmanaged.passUnretained(event)
}

@MainActor
final class MouseEnhancementService: ObservableObject {
    static let shared = MouseEnhancementService()
    private static let eventMarker: Int64 = 0x57544D4F555345
    private let renderer = MouseScrollRenderer(marker: eventMarker)

    @Published private(set) var statusKey = "Mouse enhancement is off."
    @Published private(set) var isPaused = false
    @Published private(set) var needsAccessibilityPermission = false
    @Published private(set) var verticalReversalBlocked = false
    @Published private(set) var horizontalReversalBlocked = false

    private var configuration = MouseEnhancementPreferences()
    private var subscription: AnyCancellable?
    private var observers: [NSObjectProtocol] = []
    private var tap: CFMachPort?
    private var tapSource: CFRunLoopSource?
    private var installedFilterMask: CGEventMask = 0
    private var transientTap: CFMachPort?
    private var transientTapSource: CFRunLoopSource?
    private var installedTransientMask: CGEventMask = 0
    private var listenTap: CFMachPort?
    private var listenTapSource: CFRunLoopSource?
    private var installedListenMask: CGEventMask = 0
    private var timeoutGuard = EventTapTimeoutGuard()
    private var autoScroll: MiddleClickAutoScroll?
    private var swallowMiddleUp = false
    private var sleeping = false
    private enum ScrollSource {
        case local, toDesk, passThrough
    }

    private var sourcePolicyCache: (pid: pid_t, expires: TimeInterval, source: ScrollSource)?

    func start(preferences: PreferencesStore) {
        guard subscription == nil else { return }
        subscription = preferences.$mouseEnhancement.removeDuplicates().sink { [weak self] value in
            guard let self else { return }
            self.timeoutGuard.reset()
            self.configuration = value
            self.refresh()
        }
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.sessionDidResignActiveNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.sleeping = true
                    self?.removeTap()
                }
            })
        }
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.sessionDidBecomeActiveNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.sleeping = false
                    self?.timeoutGuard.reset()
                    self?.refresh()
                }
            })
        }
        observers.append(center.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        })
    }

    func stop() {
        subscription = nil
        observers.forEach(NSWorkspace.shared.notificationCenter.removeObserver)
        observers.removeAll()
        timeoutGuard.reset()
        removeTap()
    }

    func setPaused(_ paused: Bool) {
        isPaused = paused
        if !paused { timeoutGuard.reset() }
        refresh()
    }

    func userRefresh() {
        timeoutGuard.reset()
        removeTap()
        refresh()
    }

    func refresh() {
        stopAutoScroll()
        cancelAnimation()
        readKarabinerReversals()
        guard configuration.enabled else {
            needsAccessibilityPermission = false
            removeTap()
            statusKey = "Mouse enhancement is off."
            return
        }
        guard !isPaused, !sleeping else {
            needsAccessibilityPermission = false
            removeTap()
            statusKey = "Mouse enhancement is paused. Original scrolling is preserved."
            return
        }
        guard EventSynthesisPermission.canSynthesizeEvents else {
            needsAccessibilityPermission = true
            removeTap()
            statusKey = "Allow Accessibility access, then refresh to enable mouse enhancement."
            return
        }
        if timeoutGuard.tripped {
            removeTap()
            statusKey = "Could not start mouse enhancement. Original scrolling is preserved."
            return
        }
        needsAccessibilityPermission = false
        let desiredFilterMask = MouseEnhancementTapPolicy.baseFilterMask(
            configuration: configuration,
            verticalReversalBlocked: verticalReversalBlocked,
            horizontalReversalBlocked: horizontalReversalBlocked
        )
        guard desiredFilterMask != 0 else {
            removeTap()
            statusKey = "Mouse enhancement is on."
            return
        }
        if tap != nil, installedFilterMask != desiredFilterMask {
            removeTap()
        }
        if tap == nil {
            guard let (newTap, source) = makeTap(
                location: .cgAnnotatedSessionEventTap,
                options: .defaultTap,
                mask: desiredFilterMask,
                callback: mouseEnhancementCallback
            ) else {
                removeTap()
                statusKey = "Could not start mouse enhancement. Original scrolling is preserved."
                return
            }
            tap = newTap
            tapSource = source
            installedFilterMask = desiredFilterMask
        }
        syncPassiveListenTap(baseFilterMask: desiredFilterMask)
        statusKey = "Mouse enhancement is on."
    }

    private func makeTap(
        location: CGEventTapLocation,
        options: CGEventTapOptions,
        mask: CGEventMask,
        callback: @escaping CGEventTapCallBack
    ) -> (CFMachPort, CFRunLoopSource)? {
        guard let newTap = CGEvent.tapCreate(
            tap: location,
            place: .tailAppendEventTap,
            options: options,
            eventsOfInterest: mask,
            callback: callback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else {
            return nil
        }
        guard let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, newTap, 0) else {
            CFMachPortInvalidate(newTap)
            return nil
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: newTap, enable: true)
        return (newTap, source)
    }

    private func syncPassiveListenTap(baseFilterMask: CGEventMask? = nil) {
        let filterMask = baseFilterMask ?? installedFilterMask
        let desiredMask = MouseEnhancementTapPolicy.passiveListenMask(
            baseFilterMask: filterMask,
            autoScrollActive: autoScroll != nil
        )
        guard desiredMask != 0 else {
            removePassiveListenTap()
            return
        }
        if listenTap != nil, installedListenMask == desiredMask { return }
        removePassiveListenTap()
        if let (newTap, source) = makeTap(
            location: .cgSessionEventTap,
            options: .listenOnly,
            mask: desiredMask,
            callback: mouseEnhancementListenCallback
        ) {
            listenTap = newTap
            listenTapSource = source
            installedListenMask = desiredMask
        }
    }

    private func syncTransientTap() {
        let desiredMask = MouseEnhancementTapPolicy.transientFilterMask(
            autoScrollActive: autoScroll != nil,
            swallowMiddleUp: swallowMiddleUp
        )
        guard desiredMask != 0,
              configuration.enabled,
              !isPaused,
              !sleeping,
              !timeoutGuard.tripped,
              EventSynthesisPermission.canSynthesizeEvents else {
            removeTransientTap()
            syncPassiveListenTap()
            return
        }
        if transientTap != nil, installedTransientMask == desiredMask {
            syncPassiveListenTap()
            return
        }
        removeTransientTap()
        if let (newTap, source) = makeTap(
            location: .cgAnnotatedSessionEventTap,
            options: .defaultTap,
            mask: desiredMask,
            callback: mouseEnhancementTransientCallback
        ) {
            transientTap = newTap
            transientTapSource = source
            installedTransientMask = desiredMask
        }
        syncPassiveListenTap()
    }

    private func removeTransientTap() {
        if let transientTapSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), transientTapSource, .commonModes) }
        if let transientTap { CFMachPortInvalidate(transientTap) }
        transientTapSource = nil
        transientTap = nil
        installedTransientMask = 0
    }

    private func removePassiveListenTap() {
        if let listenTapSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), listenTapSource, .commonModes) }
        if let listenTap { CFMachPortInvalidate(listenTap) }
        listenTapSource = nil
        listenTap = nil
        installedListenMask = 0
    }

    private func removeTap() {
        stopAutoScroll()
        swallowMiddleUp = false
        renderer.shutDown()
        removeTransientTap()
        removePassiveListenTap()
        if let tapSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), tapSource, .commonModes) }
        if let tap { CFMachPortInvalidate(tap) }
        tapSource = nil
        tap = nil
        installedFilterMask = 0
    }

    fileprivate func handlePassive(
        _ type: CGEventType,
        userData: Int64,
        buttonNumber: Int64,
        keyCode: Int64
    ) {
        if type == .tapDisabledByTimeout {
            if let listenTap, configuration.enabled, !isPaused, !sleeping, !timeoutGuard.tripped {
                CGEvent.tapEnable(tap: listenTap, enable: true)
            }
            return
        }
        if type == .tapDisabledByUserInput {
            removePassiveListenTap()
            return
        }
        if userData == Self.eventMarker { return }
        switch type {
        case .leftMouseDown, .rightMouseDown:
            stopAutoScroll()
            cancelAnimation()
        case .otherMouseDown where buttonNumber != 2:
            stopAutoScroll()
            cancelAnimation()
        // The later, modifiable tap consumes Escape. This listener is its fallback.
        case .keyDown where keyCode == 53 && transientTap == nil:
            stopAutoScroll()
        default:
            break
        }
    }

    fileprivate func handleTransient(_ type: CGEventType, event: CGEvent) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            swallowMiddleUp = false
            stopAutoScroll()
            removeTransientTap()
            return false
        }
        if event.getIntegerValueField(.eventSourceUserData) == Self.eventMarker {
            return false
        }
        if type == .keyDown {
            guard autoScroll != nil, event.getIntegerValueField(.keyboardEventKeycode) == 53 else { return false }
            stopAutoScroll()
            return true
        }
        if type == .otherMouseUp {
            guard event.getIntegerValueField(.mouseEventButtonNumber) == 2, swallowMiddleUp else { return false }
            swallowMiddleUp = false
            syncTransientTap()
            return true
        }
        return false
    }

    // Local mouse drivers also inject events. Resolve the source instead of
    // treating every nonzero PID/private source as remote input.
    fileprivate func handle(_ type: CGEventType, event: CGEvent) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            let hasPermission = EventSynthesisPermission.canSynthesizeEvents
            let decision = timeoutGuard.recordDisable(
                type: type,
                at: ProcessInfo.processInfo.systemUptime,
                hasPermission: hasPermission
            )
            removeTap()
            switch decision {
            case .recreateTap:
                refresh()
            case .tripCircuitBreaker:
                needsAccessibilityPermission = !hasPermission
                statusKey = hasPermission
                    ? "Could not start mouse enhancement. Original scrolling is preserved."
                    : "Allow Accessibility access, then refresh to enable mouse enhancement."
            }
            return false
        }
        if event.getIntegerValueField(.eventSourceUserData) == Self.eventMarker {
            return false
        }
        if type == .otherMouseDown, event.getIntegerValueField(.mouseEventButtonNumber) == 2,
           configuration.middleClickAutoScroll, configuration.enabled, !isPaused, !sleeping,
           EventSynthesisPermission.canSynthesizeEvents,
           scrollSource(event.getIntegerValueField(.eventSourceUnixProcessID)) != .passThrough {
            if autoScroll != nil {
                stopAutoScroll()
                swallowMiddleUp = true
                syncTransientTap()
                return true
            }
            if let target = targetApplication(for: event),
               let session = MiddleClickAutoScroll(event: event, target: target, marker: Self.eventMarker) {
                cancelAnimation()
                autoScroll = session
                swallowMiddleUp = true
                syncTransientTap()
                session.start { [weak self] in self?.stopAutoScroll() }
                return true
            }
        }
        stopAutoScroll()
        guard type == .scrollWheel, configuration.enabled, !isPaused, !sleeping,
              EventSynthesisPermission.canSynthesizeEvents,
              event.getIntegerValueField(.scrollWheelEventScrollPhase) == 0,
              event.getIntegerValueField(.scrollWheelEventMomentumPhase) == 0 else {
            cancelAnimation()
            return false
        }
        let source = scrollSource(event.getIntegerValueField(.eventSourceUnixProcessID))
        // ToDesk can mark wheel steps as continuous and populate unused third-axis fields.
        guard source != .passThrough, source == .toDesk || (
            event.getIntegerValueField(.scrollWheelEventIsContinuous) == 0
                && event.getIntegerValueField(.scrollWheelEventDeltaAxis3) == 0
                && event.getDoubleValueField(.scrollWheelEventFixedPtDeltaAxis3) == 0
                && event.getDoubleValueField(.scrollWheelEventPointDeltaAxis3) == 0
        ) else {
            cancelAnimation()
            return false
        }
        guard let app = targetApplication(for: event) else {
            cancelAnimation()
            return false
        }
        let reverseY = source == .local && configuration.reverseVertical && !verticalReversalBlocked
        let reverseX = source == .local && configuration.reverseHorizontal && !horizontalReversalBlocked
        // Reverse before capturing the output template, including legacy line and
        // fixed-point metadata. If smoothing is unavailable this reversed native
        // event still follows its original route.
        if reverseY { reverse(event, axis: 1) }
        if reverseX { reverse(event, axis: 2) }
        guard configuration.smoothScrolling else {
            cancelAnimation()
            return false
        }
        guard let y = scrollLines(event, axis: 1), let x = scrollLines(event, axis: 2),
              x.isFinite, y.isFinite, abs(x) + abs(y) > 0,
              abs(x) < 100_000, abs(y) < 100_000 else {
            cancelAnimation()
            return false
        }
        let handlingWindow = event.getIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent)
        let windowNumber = handlingWindow != 0 ? handlingWindow
            : event.getIntegerValueField(.mouseEventWindowUnderMousePointer)
        // Preserve the original stream unless its snapshot and display clock are
        // ready. The first visible frame comes from the display-paced response.
        return renderer.enqueue(
            event: event, targetPID: app.processIdentifier, windowNumber: windowNumber,
            x: x, y: y, isToDesk: source == .toDesk,
            speed: configuration.effectiveSpeed, transition: configuration.transition
        )
    }

    private func stopAutoScroll() {
        let hadAutoScroll = autoScroll != nil
        autoScroll?.stop()
        autoScroll = nil
        if hadAutoScroll {
            syncTransientTap()
        }
    }

    private func targetApplication(for event: CGEvent) -> NSRunningApplication? {
        let pidValue = event.getIntegerValueField(.eventTargetUnixProcessID)
        guard pidValue > 1, pidValue <= Int64(Int32.max),
              let app = NSRunningApplication(processIdentifier: pid_t(pidValue)),
              !app.isTerminated, let bundleID = app.bundleIdentifier,
              !configuration.excludedApps.contains(where: { $0.bundleID == bundleID }) else {
            return nil
        }
        return app
    }

    private func cancelAnimation() { renderer.cancel() }

    private func scrollLines(_ event: CGEvent, axis: Int) -> Double? {
        let fixed = event.getDoubleValueField(axis == 1 ? .scrollWheelEventFixedPtDeltaAxis1 : .scrollWheelEventFixedPtDeltaAxis2)
        if fixed != 0 { return fixed }
        let lines = event.getIntegerValueField(axis == 1 ? .scrollWheelEventDeltaAxis1 : .scrollWheelEventDeltaAxis2)
        if lines != 0 { return Double(lines) }
        // Pixel-only input has no known line distance. Preserve the whole event
        // rather than guessing a conversion or discarding one of its axes.
        let point = event.getDoubleValueField(axis == 1 ? .scrollWheelEventPointDeltaAxis1 : .scrollWheelEventPointDeltaAxis2)
        return point == 0 ? 0 : nil
    }

    private func reverse(_ event: CGEvent, axis: Int) {
        let fields: [CGEventField] = axis == 1
            ? [.scrollWheelEventDeltaAxis1, .scrollWheelEventFixedPtDeltaAxis1, .scrollWheelEventPointDeltaAxis1]
            : [.scrollWheelEventDeltaAxis2, .scrollWheelEventFixedPtDeltaAxis2, .scrollWheelEventPointDeltaAxis2]
        let originalValues = fields.map { event.getDoubleValueField($0) }
        // Line writes also update fixed/point fields, so restore those explicitly.
        for (index, field) in fields.enumerated() {
            event.setDoubleValueField(field, value: -originalValues[index])
        }
    }

    private func readKarabinerReversals() {
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config/karabiner/karabiner.json")
        guard FileManager.default.fileExists(atPath: url.path) else {
            verticalReversalBlocked = false
            horizontalReversalBlocked = false
            return
        }
        guard let data = try? Data(contentsOf: url),
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let profiles = root["profiles"] as? [[String: Any]],
              let profile = profiles.first(where: { ($0["selected"] as? Bool) == true }) else {
            // An unreadable configuration cannot establish that reversal is safe.
            verticalReversalBlocked = true
            horizontalReversalBlocked = true
            return
        }
        let devices = profile["devices"] as? [[String: Any]] ?? []
        verticalReversalBlocked = devices.contains { ($0["ignore"] as? Bool) != true && ($0["mouse_flip_vertical_wheel"] as? Bool) == true }
        horizontalReversalBlocked = devices.contains { ($0["ignore"] as? Bool) != true && ($0["mouse_flip_horizontal_wheel"] as? Bool) == true }
    }

    private func scrollSource(_ value: Int64) -> ScrollSource {
        // Hardware commonly has no source process. Remote tools that strip this
        // metadata cannot be distinguished here; manual pause remains available.
        if value == 0 { return .local }
        guard value > 0, value <= Int64(Int32.max) else { return .passThrough }
        let pid = pid_t(value)
        let now = ProcessInfo.processInfo.systemUptime
        if let cached = sourcePolicyCache, cached.pid == pid, now < cached.expires {
            return cached.source
        }
        let app = NSRunningApplication(processIdentifier: pid)
        var path = app?.executableURL?.path
        if path == nil {
            var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
            if proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 {
                path = String(cString: buffer)
            }
        }
        let bundleID = app?.bundleIdentifier ?? ""
        let toDeskExecutables: Set<String> = [
            "ToDesk", "ToDesk_Service", "ToDesk_Session_Proxy", "ToDesk_Session",
            "ToDesk_Screenwall_Helper", "ToDesk_XPCHelper"
        ]
        let executable = path.map { URL(fileURLWithPath: $0).lastPathComponent } ?? ""
        let source: ScrollSource
        if bundleID.hasPrefix("com.youqu.todesk.") || toDeskExecutables.contains(executable) {
            source = .toDesk
        } else if path == nil || bundleID == "com.apple.screensharing.agent"
                    || executable == "screensharingd" || executable == "screensharingagent" {
            source = .passThrough
        } else {
            source = .local
        }
        sourcePolicyCache = (pid, now + 1, source)
        return source
    }
}
