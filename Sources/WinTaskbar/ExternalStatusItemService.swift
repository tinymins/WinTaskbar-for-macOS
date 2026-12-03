import AppKit
@preconcurrency import ApplicationServices
import Combine
import OSLog
import SwiftUI

struct ExternalStatusItem: Identifiable {
    let id: String
    let processIdentifier: pid_t
    let accessibilityLabel: String
    let sourceFrame: CGRect
    let image: NSImage
    let captureWindowID: CGWindowID?
    let captureFrame: CGRect?

    var interactionFrame: CGRect { captureFrame ?? sourceFrame }
}

enum ExternalStatusItemVisibility {
    case visible
    case hidden
}

struct ExternalStatusItemLayout: Equatable {
    private(set) var orderedIDs: [String]
    private(set) var hiddenIDs: Set<String>

    init(orderedIDs: [String] = [], hiddenIDs: Set<String> = []) {
        var seen = Set<String>()
        self.orderedIDs = orderedIDs.filter { seen.insert($0).inserted }
        self.hiddenIDs = hiddenIDs
    }

    mutating func reconcile(discoveredIDs: [String], beforeIDs: Set<String> = []) {
        var known = Set(orderedIDs)
        let newIDs = discoveredIDs.filter { known.insert($0).inserted }
        let insertionIndex = orderedIDs.firstIndex(where: beforeIDs.contains) ?? orderedIDs.endIndex
        orderedIDs.insert(contentsOf: newIDs, at: insertionIndex)
    }

    mutating func setHidden(_ hidden: Bool, itemID: String) {
        if hidden { hiddenIDs.insert(itemID) }
        else { hiddenIDs.remove(itemID) }
    }

    mutating func move(
        itemID: String,
        relativeTo destinationID: String,
        after: Bool,
        hidden: Bool
    ) {
        guard itemID != destinationID,
              let sourceIndex = orderedIDs.firstIndex(of: itemID),
              let destinationIndex = orderedIDs.firstIndex(of: destinationID) else {
            setHidden(hidden, itemID: itemID)
            return
        }

        let value = orderedIDs.remove(at: sourceIndex)
        let adjustedDestination = sourceIndex < destinationIndex ? destinationIndex - 1 : destinationIndex
        orderedIDs.insert(value, at: after ? adjustedDestination + 1 : adjustedDestination)
        setHidden(hidden, itemID: itemID)
    }

    func ordered(_ items: [ExternalStatusItem]) -> [ExternalStatusItem] {
        ordered(items, id: \ExternalStatusItem.id)
    }

    func ordered<Item>(_ items: [Item], id: (Item) -> String) -> [Item] {
        let rank = Dictionary(uniqueKeysWithValues: orderedIDs.enumerated().map { ($1, $0) })
        return items.sorted {
            let lhsID = id($0)
            let rhsID = id($1)
            return (rank[lhsID] ?? Int.max, lhsID) < (rank[rhsID] ?? Int.max, rhsID)
        }
    }
}

struct ExternalStatusItemIdentity {
    static func make(
        ownerIdentifier: String,
        accessibilityIdentifier: String?,
        childIndex: Int
    ) -> String {
        let itemIdentifier = accessibilityIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines)
        return ownerIdentifier + "|" + ((itemIdentifier?.isEmpty == false ? itemIdentifier : nil) ?? "item-\(childIndex)")
    }
}

enum ExternalStatusItemImageFingerprint {
    static func make(width: Int, height: Int, rgbaBytes: [UInt8]) -> UInt64 {
        var digest: UInt64 = 14_695_981_039_346_656_037
        digest ^= UInt64(width)
        digest &*= 1_099_511_628_211
        digest ^= UInt64(height)
        digest &*= 1_099_511_628_211
        for byte in rgbaBytes {
            digest ^= UInt64(byte)
            digest &*= 1_099_511_628_211
        }
        return digest
    }
}

struct ExternalStatusItemImageSource: @unchecked Sendable {
    private let image: CGImage
    private let data: CFData

    init?(_ image: CGImage) {
        // A custom decode array changes how identical bytes are interpreted.
        guard image.decode == nil, let data = image.dataProvider?.data else { return nil }
        self.image = image
        self.data = data
    }

    func matches(_ other: Self) -> Bool {
        image.width == other.image.width
            && image.height == other.image.height
            && image.bitsPerComponent == other.image.bitsPerComponent
            && image.bitsPerPixel == other.image.bitsPerPixel
            && image.bytesPerRow == other.image.bytesPerRow
            && image.bitmapInfo == other.image.bitmapInfo
            && image.isMask == other.image.isMask
            && image.shouldInterpolate == other.image.shouldInterpolate
            && image.renderingIntent == other.image.renderingIntent
            && image.colorSpace == other.image.colorSpace
            && CFEqual(data, other.data)
    }
}

enum ExternalStatusItemClickMapper {
    static func sourcePoint(
        activationLocation: CGPoint?,
        controlBounds: CGRect,
        renderedContentSize: CGSize,
        sourceFrame: CGRect
    ) -> CGPoint? {
        guard ExternalStatusItemLiveCapturePolicy.shouldRefresh(sourceFrame: sourceFrame),
              renderedContentSize.width > 0,
              renderedContentSize.height > 0,
              let activationLocation else { return nil }
        let contentFrame = CGRect(
            x: controlBounds.midX - renderedContentSize.width / 2,
            y: controlBounds.midY - renderedContentSize.height / 2,
            width: renderedContentSize.width,
            height: renderedContentSize.height
        )
        guard contentFrame.contains(activationLocation) else { return nil }
        let horizontalProgress = (activationLocation.x - contentFrame.minX) / contentFrame.width
        return CGPoint(
            x: sourceFrame.minX + horizontalProgress * sourceFrame.width,
            y: sourceFrame.midY
        )
    }
}

enum ExternalStatusItemPopupPlacement {
    static let gap: CGFloat = 8

    static func cocoaOrigin(
        anchor: CGRect,
        popupSize: CGSize,
        screenFrame: CGRect,
        position: TaskbarPosition?
    ) -> CGPoint {
        let resolvedPosition = position ?? nearestEdge(to: anchor, in: screenFrame)
        let proposed: CGPoint
        switch resolvedPosition {
        case .bottom:
            proposed = CGPoint(
                x: anchor.midX - popupSize.width / 2,
                y: anchor.maxY + gap
            )
        case .top:
            proposed = CGPoint(
                x: anchor.midX - popupSize.width / 2,
                y: anchor.minY - popupSize.height - gap
            )
        case .left:
            proposed = CGPoint(
                x: anchor.maxX + gap,
                y: anchor.midY - popupSize.height / 2
            )
        case .right:
            proposed = CGPoint(
                x: anchor.minX - popupSize.width - gap,
                y: anchor.midY - popupSize.height / 2
            )
        }
        return CGPoint(
            x: clamp(
                proposed.x,
                minimum: screenFrame.minX + gap,
                maximum: screenFrame.maxX - popupSize.width - gap
            ),
            y: clamp(
                proposed.y,
                minimum: screenFrame.minY + gap,
                maximum: screenFrame.maxY - popupSize.height - gap
            )
        )
    }

    private static func nearestEdge(to anchor: CGRect, in screenFrame: CGRect) -> TaskbarPosition {
        let distances: [(TaskbarPosition, CGFloat)] = [
            (.bottom, abs(anchor.minY - screenFrame.minY)),
            (.top, abs(screenFrame.maxY - anchor.maxY)),
            (.left, abs(anchor.minX - screenFrame.minX)),
            (.right, abs(screenFrame.maxX - anchor.maxX)),
        ]
        return distances.min(by: { $0.1 < $1.1 })?.0 ?? .bottom
    }

    private static func clamp(_ value: CGFloat, minimum: CGFloat, maximum: CGFloat) -> CGFloat {
        min(max(value, minimum), max(minimum, maximum))
    }
}

enum ExternalStatusItemLiveCapturePolicy {
    static let framesPerSecond: TimeInterval = 25
    static let interval = 1 / framesPerSecond

    static func shouldRefresh(sourceFrame: CGRect) -> Bool {
        sourceFrame.height > 0 && sourceFrame.width >= sourceFrame.height * 2
    }
}

struct ExternalStatusItemCaptureCadence {
    private(set) var nextCaptureTime: TimeInterval = 0
    private var interval = ExternalStatusItemLiveCapturePolicy.interval
    private var fingerprint: UInt64?

    mutating func record(fingerprint: UInt64?, at time: TimeInterval, sourceFrame: CGRect) {
        if !ExternalStatusItemLiveCapturePolicy.shouldRefresh(sourceFrame: sourceFrame) {
            interval = 2
        } else if let fingerprint, fingerprint != self.fingerprint {
            interval = ExternalStatusItemLiveCapturePolicy.interval
            self.fingerprint = fingerprint
        } else {
            interval = min(interval * 2, 1)
        }
        nextCaptureTime = time + interval
    }
}

struct ExternalStatusItemRefreshState: Equatable, Sendable {
    let id: String
    let processIdentifier: pid_t
    let accessibilityLabel: String
    let sourceFrame: CGRect
    let captureWindowID: CGWindowID?
    let captureFrame: CGRect?
    let imageFingerprint: UInt64?
    let fallbackPath: String?
}

final class ExternalStatusItemLayoutStore {
    private static let orderKey = "wintaskbar.externalStatusItems.order"
    private static let hiddenKey = "wintaskbar.externalStatusItems.hidden"
    private let defaults: UserDefaults

    init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    func load() -> ExternalStatusItemLayout {
        ExternalStatusItemLayout(
            orderedIDs: defaults.stringArray(forKey: Self.orderKey) ?? [],
            hiddenIDs: Set(defaults.stringArray(forKey: Self.hiddenKey) ?? [])
        )
    }

    func save(_ layout: ExternalStatusItemLayout) {
        defaults.set(layout.orderedIDs, forKey: Self.orderKey)
        defaults.set(layout.hiddenIDs.sorted(), forKey: Self.hiddenKey)
    }
}

private struct StatusItemWindow: Sendable {
    let id: CGWindowID
    let frame: CGRect
}

private final class ExternalStatusMenuAction: NSObject {
    let sourceItem: AXUIElement
    let statusItem: AXUIElement
    let route: [Int]

    init(sourceItem: AXUIElement, statusItem: AXUIElement, route: [Int]) {
        self.sourceItem = sourceItem
        self.statusItem = statusItem
        self.route = route
    }
}

@MainActor
private final class ExternalStatusItemCursorProxy {
    private let window: NSPanel

    init?(at location: CGPoint) {
        let cursor = NSCursor.current
        let image = cursor.image
        let size = image.size
        guard size.width > 0, size.height > 0 else { return nil }

        let hotSpot = cursor.hotSpot
        let frame = CGRect(
            x: location.x - hotSpot.x,
            y: location.y - size.height + hotSpot.y,
            width: size.width,
            height: size.height
        )
        window = NSPanel(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        window.backgroundColor = .clear
        window.isOpaque = false
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.cursorWindow)) + 1)
        window.collectionBehavior = [
            .canJoinAllSpaces,
            .stationary,
            .ignoresCycle,
            .fullScreenAuxiliary,
        ]
        let imageView = NSImageView(frame: CGRect(origin: .zero, size: size))
        imageView.image = image
        imageView.imageScaling = .scaleNone
        window.contentView = imageView
    }

    func show() {
        window.orderFrontRegardless()
        window.display()
    }

    func close() {
        window.orderOut(nil)
        window.close()
    }
}

enum ExternalStatusItemPolicy {
    static func shouldInspectApplication(
        processIdentifier: pid_t,
        bundleIdentifier: String?,
        ownProcessIdentifier: pid_t
    ) -> Bool {
        processIdentifier != ownProcessIdentifier
            && bundleIdentifier?.hasPrefix("com.apple.") != true
    }

    static func shouldInclude(
        processIdentifier: pid_t,
        bundleIdentifier: String?,
        role: String?,
        frame: CGRect,
        ownProcessIdentifier: pid_t
    ) -> Bool {
        guard shouldInspectApplication(
                  processIdentifier: processIdentifier,
                  bundleIdentifier: bundleIdentifier,
                  ownProcessIdentifier: ownProcessIdentifier
              ),
              role == kAXMenuBarItemRole as String,
              frame.width >= 8,
              frame.width <= 160,
              frame.height >= 8,
              frame.height <= 64 else { return false }
        return true
    }
}

private struct ExternalStatusApplicationSnapshot: Sendable {
    let processIdentifier: pid_t
    let bundleIdentifier: String?
    let bundleURL: URL?
    let localizedName: String?
}

private struct ExternalStatusCapturedImage: @unchecked Sendable {
    let image: CGImage
    let source: ExternalStatusItemImageSource?
    let fingerprint: UInt64
    let windowID: CGWindowID
    let windowFrame: CGRect
}

private struct ExternalStatusItemSnapshot: Sendable {
    var id: String
    let processIdentifier: pid_t
    let accessibilityLabel: String
    let sourceFrame: CGRect
    let captureWindow: StatusItemWindow?
    let fallbackURL: URL?
    let element: AXUIElement
}

struct ExternalStatusItemAttributes {
    static let names = [
        kAXPositionAttribute, kAXSizeAttribute, kAXRoleAttribute, kAXIdentifierAttribute,
        kAXHelpAttribute, kAXDescriptionAttribute, kAXTitleAttribute
    ]

    let frame: CGRect
    let role: String?
    let identifier: String?
    let label: String?

    init?(values: [Any]) {
        guard values.count == Self.names.count,
              CFGetTypeID(values[0] as CFTypeRef) == AXValueGetTypeID(),
              CFGetTypeID(values[1] as CFTypeRef) == AXValueGetTypeID() else { return nil }
        let positionValue = values[0] as! AXValue
        let sizeValue = values[1] as! AXValue
        guard AXValueGetType(positionValue) == .cgPoint,
              AXValueGetType(sizeValue) == .cgSize else { return nil }
        var position = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(positionValue, .cgPoint, &position),
              AXValueGetValue(sizeValue, .cgSize, &size) else { return nil }
        frame = CGRect(origin: position, size: size)
        role = values[2] as? String
        identifier = values[3] as? String
        label = values[4...6].compactMap { $0 as? String }.first {
            !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }
}

private enum ExternalStatusItemDiscovery {
    static func discover(
        applications: [ExternalStatusApplicationSnapshot],
        controlCenterProcessIdentifier: pid_t?,
        canCapture: Bool,
        ownProcessIdentifier: pid_t
    ) -> [ExternalStatusItemSnapshot] {
        let statusItemWindows = canCapture
            ? visibleStatusItemWindows(controlCenterProcessIdentifier: controlCenterProcessIdentifier)
            : []
        var items: [ExternalStatusItemSnapshot] = []

        for application in applications {
            let root = AXUIElementCreateApplication(application.processIdentifier)
            AXUIElementSetMessagingTimeout(root, 0.1)
            guard let extrasMenuBar = element(root, attribute: kAXExtrasMenuBarAttribute) else { continue }
            AXUIElementSetMessagingTimeout(extrasMenuBar, 0.1)
            guard let children: [AXUIElement] = attribute(extrasMenuBar, kAXChildrenAttribute) else { continue }

            let ownerName = application.localizedName ?? application.bundleIdentifier ?? "App"
            let ownerIdentifier = application.bundleIdentifier
                ?? application.bundleURL?.path
                ?? ownerName
            for (childIndex, child) in children.enumerated() {
                AXUIElementSetMessagingTimeout(child, 0.1)
                var rawValues: CFArray?
                guard AXUIElementCopyMultipleAttributeValues(
                          child, ExternalStatusItemAttributes.names as CFArray, [], &rawValues
                      ) == .success,
                      let values = rawValues as? [Any],
                      let attributes = ExternalStatusItemAttributes(values: values),
                      ExternalStatusItemPolicy.shouldInclude(
                          processIdentifier: application.processIdentifier,
                          bundleIdentifier: application.bundleIdentifier,
                          role: attributes.role,
                          frame: attributes.frame,
                          ownProcessIdentifier: ownProcessIdentifier
                      ) else { continue }
                let frame = attributes.frame

                let baseItemID = ExternalStatusItemIdentity.make(
                    ownerIdentifier: ownerIdentifier,
                    accessibilityIdentifier: attributes.identifier,
                    childIndex: childIndex
                )
                items.append(ExternalStatusItemSnapshot(
                    id: baseItemID,
                    processIdentifier: application.processIdentifier,
                    accessibilityLabel: attributes.label ?? ownerName,
                    sourceFrame: frame,
                    captureWindow: statusItemWindows
                        .filter { $0.frame.minX <= frame.midX && $0.frame.maxX >= frame.midX }
                        .min { $0.frame.width < $1.frame.width },
                    fallbackURL: application.bundleURL,
                    element: child
                ))
            }
        }

        // Reserve real identifiers first: an AX identifier can itself end in "#1".
        var reservedIDs = Set(items.map(\.id))
        var nextSuffixByID: [String: Int] = [:]
        for index in items.indices {
            let baseID = items[index].id
            if var suffix = nextSuffixByID[baseID] {
                var candidate: String
                repeat {
                    candidate = "\(baseID)#\(suffix)"
                    suffix += 1
                } while !reservedIDs.insert(candidate).inserted
                items[index].id = candidate
                nextSuffixByID[baseID] = suffix
            } else {
                nextSuffixByID[baseID] = 1
            }
        }

        return items.sorted { lhs, rhs in
            if lhs.sourceFrame.minY != rhs.sourceFrame.minY {
                return lhs.sourceFrame.minY < rhs.sourceFrame.minY
            }
            return lhs.sourceFrame.minX < rhs.sourceFrame.minX
        }
    }

    private static func visibleStatusItemWindows(
        controlCenterProcessIdentifier: pid_t?
    ) -> [StatusItemWindow] {
        guard let controlCenterProcessIdentifier,
              let rawWindows = CGWindowListCopyWindowInfo(
                  [.optionOnScreenOnly, .excludeDesktopElements],
                  kCGNullWindowID
              ) as? [[String: Any]] else { return [] }

        return rawWindows.compactMap { window in
            guard window[kCGWindowOwnerPID as String] as? pid_t == controlCenterProcessIdentifier,
                  window[kCGWindowLayer as String] as? Int == 25,
                  let id = window[kCGWindowNumber as String] as? CGWindowID,
                  let bounds = window[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: bounds),
                  frame.width >= 8,
                  frame.height >= 20,
                  frame.height <= 50 else { return nil }
            return StatusItemWindow(id: id, frame: frame)
        }
    }

    static func capture(
        windowID: CGWindowID,
        windowFrame: CGRect,
        previous: ExternalStatusCapturedImage?
    ) -> ExternalStatusCapturedImage? {
        guard let image = CGWindowListCreateImage(
            .null,
            .optionIncludingWindow,
            windowID,
            [.boundsIgnoreFraming, .bestResolution]
        ) else { return nil }
        let source = ExternalStatusItemImageSource(image)
        if let source, let previous, let previousSource = previous.source,
           source.matches(previousSource) {
            return ExternalStatusCapturedImage(
                image: previous.image, source: source, fingerprint: previous.fingerprint,
                windowID: windowID, windowFrame: windowFrame
            )
        }
        return transparentContentImage(
            image,
            source: source,
            windowID: windowID,
            windowFrame: windowFrame
        )
    }

    private static func transparentContentImage(
        _ image: CGImage,
        source: ExternalStatusItemImageSource?,
        windowID: CGWindowID,
        windowFrame: CGRect
    ) -> ExternalStatusCapturedImage? {
        let width = image.width
        let height = image.height
        guard width > 0, height > 0 else { return nil }
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let drewImage = pixels.withUnsafeMutableBytes { bytes -> Bool in
            guard let context = CGContext(
                data: bytes.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drewImage else { return nil }

        var transparentPixels = 0
        var visiblePixels = 0
        var minimumX = width
        var minimumY = height
        var maximumX = -1
        var maximumY = -1
        for y in 0..<height {
            for x in 0..<width {
                let offset = (y * width + x) * 4
                let alpha = pixels[offset + 3]
                if alpha < 245 { transparentPixels += 1 }
                if alpha > 10 {
                    visiblePixels += 1
                    minimumX = min(minimumX, x)
                    minimumY = min(minimumY, y)
                    maximumX = max(maximumX, x)
                    maximumY = max(maximumY, y)
                }
            }
        }
        let pixelCount = width * height
        guard transparentPixels > pixelCount / 20,
              visiblePixels > pixelCount / 100,
              maximumX >= minimumX,
              maximumY >= minimumY else { return nil }

        let padding = 2
        let cropMinimumX = max(0, minimumX - padding)
        let cropMaximumX = min(width - 1, maximumX + padding)
        let normalizedMinimumY = max(0, height - 1 - maximumY - padding)
        let normalizedMaximumY = min(height - 1, height - 1 - minimumY + padding)
        guard let croppedImage = image.cropping(to: CGRect(
            x: cropMinimumX,
            y: normalizedMinimumY,
            width: cropMaximumX - cropMinimumX + 1,
            height: normalizedMaximumY - normalizedMinimumY + 1
        )) else { return nil }
        return ExternalStatusCapturedImage(
            image: croppedImage,
            source: source,
            fingerprint: ExternalStatusItemImageFingerprint.make(
                width: width,
                height: height,
                rgbaBytes: pixels
            ),
            windowID: windowID,
            windowFrame: windowFrame
        )
    }

    private static func element(_ element: AXUIElement, attribute name: String) -> AXUIElement? {
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &raw) == .success,
              let raw,
              CFGetTypeID(raw) == AXUIElementGetTypeID() else { return nil }
        return (raw as! AXUIElement)
    }

    private static func attribute<T>(_ element: AXUIElement, _ name: String) -> T? {
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &raw) == .success else { return nil }
        return raw as? T
    }

}

@MainActor
final class ExternalStatusItemService: NSObject, ObservableObject {
    private struct ClickTarget {
        let windowID: CGWindowID
        let ownerProcessIdentifier: pid_t
        let frame: CGRect
    }

    private struct WindowReactionState: Equatable {
        let windowID: CGWindowID
        let ownerProcessIdentifier: pid_t
        let layer: Int
        let frame: CGRect
        let isOnScreen: Bool
    }

    private struct ActivationSnapshot: Equatable {
        let windows: [WindowReactionState]
    }

    private struct RelocatedWindow {
        let ownerProcessIdentifier: pid_t
        let originalOrigin: CGPoint
    }

    private enum ActivationOutcome {
        case noReaction
        case completed
        case unmovablePopup
    }

    @Published private(set) var items: [ExternalStatusItem] = []
    @Published private(set) var layout: ExternalStatusItemLayout
    private(set) var isEnabled = false

    private var elements: [String: AXUIElement] = [:]
    private var refreshStates: [ExternalStatusItemRefreshState] = []
    private let layoutStore: ExternalStatusItemLayoutStore
    private var timer: Timer?
    private var liveCaptureTimer: Timer?
    private var refreshTask: Task<Void, Never>?
    private var liveCaptureTask: Task<Void, Never>?
    private var refreshPending = false
    private var captureCadences: [String: ExternalStatusItemCaptureCadence] = [:]
    private var capturedImages: [CGWindowID: ExternalStatusCapturedImage] = [:]
    private var captureViews: [String: NSHashTable<NSView>] = [:]
    private var visibleCaptureItemIDs: Set<String> = []
    private var visibilityCancellable: AnyCancellable?
    private var applicationsCancellable: AnyCancellable?
    private var cachedApplications: [ExternalStatusApplicationSnapshot]?
    private var controlCenterProcessIdentifier: pid_t?
    private var presentedMenu: NSMenu?
    private var relocatedWindows: [CGWindowID: RelocatedWindow] = [:]
    private let skyLightBridge = SkyLightStatusItemBridge.shared
    private let activationLogger = Logger(
        subsystem: "io.github.tinymins.WinTaskbar",
        category: "ExternalStatusItemActivation"
    )

    init(defaults: UserDefaults = .standard) {
        let layoutStore = ExternalStatusItemLayoutStore(defaults: defaults)
        self.layoutStore = layoutStore
        var layout = layoutStore.load()
        layout.reconcile(discoveredIDs: SystemTrayItemID.allCases.map(\.rawValue))
        for item in SystemTrayItemID.allCases {
            layout.setHidden(false, itemID: item.rawValue)
        }
        self.layout = layout
        layoutStore.save(layout)
        super.init()
        visibilityCancellable = NotificationCenter.default.publisher(
            for: NSWindow.didChangeOcclusionStateNotification
        ).sink { [weak self] _ in
            self?.scheduleLiveCapture()
        }
        let workspaceCenter = NSWorkspace.shared.notificationCenter
        applicationsCancellable = Publishers.Merge(
            workspaceCenter.publisher(for: NSWorkspace.didLaunchApplicationNotification),
            workspaceCenter.publisher(for: NSWorkspace.didTerminateApplicationNotification)
        ).sink { [weak self] _ in
            self?.cachedApplications = nil
        }
    }

    isolated deinit {
        for (windowID, relocation) in relocatedWindows {
            guard Self.windowOwnerProcessIdentifier(windowID: windowID)
                    == relocation.ownerProcessIdentifier else { continue }
            _ = skyLightBridge.move(windowID: windowID, to: relocation.originalOrigin)
        }
        timer?.invalidate()
        liveCaptureTimer?.invalidate()
        refreshTask?.cancel()
        liveCaptureTask?.cancel()
    }

    func setEnabled(_ enabled: Bool) {
        guard enabled != isEnabled else { return }
        isEnabled = enabled
        if enabled {
            refresh()
            timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.refresh()
                }
            }
            return
        }

        timer?.invalidate()
        timer = nil
        liveCaptureTimer?.invalidate()
        liveCaptureTimer = nil
        refreshTask?.cancel()
        refreshTask = nil
        liveCaptureTask?.cancel()
        liveCaptureTask = nil
        restoreRelocatedWindows(onlyHidden: false)
        refreshPending = false
        captureCadences = [:]
        capturedImages = [:]
        visibleCaptureItemIDs = []
        items = []
        elements = [:]
        refreshStates = []
    }

    func items(
        on screen: NSScreen,
        visibility: ExternalStatusItemVisibility = .visible
    ) -> [ExternalStatusItem] {
        guard let primaryScreen = NSScreen.screens.first else { return items }
        let screenItems = items.filter { item in
            let sourceFrame = item.sourceFrame
            let cocoaFrame = CGRect(
                x: sourceFrame.minX,
                y: primaryScreen.frame.maxY - sourceFrame.maxY,
                width: sourceFrame.width,
                height: sourceFrame.height
            )
            return cocoaFrame.intersects(screen.frame)
        }
        return layout.ordered(screenItems).filter { item in
            let isHidden = layout.hiddenIDs.contains(item.id)
            return visibility == .hidden ? isHidden : !isHidden
        }
    }

    func allItems(on screen: NSScreen) -> [ExternalStatusItem] {
        items(on: screen, visibility: .visible) + items(on: screen, visibility: .hidden)
    }

    func orderedTrayItems<Item>(_ items: [Item], id: (Item) -> String) -> [Item] {
        layout.ordered(items, id: id)
    }

    func isExternalItem(_ itemID: String) -> Bool {
        items.contains { $0.id == itemID }
    }

    func isHidden(_ itemID: String) -> Bool {
        layout.hiddenIDs.contains(itemID)
    }

    func setHidden(_ hidden: Bool, itemID: String) {
        updateLayout { $0.setHidden(hidden, itemID: itemID) }
    }

    func toggleHidden(itemID: String) {
        setHidden(!isHidden(itemID), itemID: itemID)
    }

    func move(
        itemID: String,
        relativeTo destinationID: String,
        after: Bool,
        visibility: ExternalStatusItemVisibility
    ) {
        updateLayout {
            $0.move(
                itemID: itemID,
                relativeTo: destinationID,
                after: after,
                hidden: visibility == .hidden
            )
        }
    }

    private func updateLayout(_ mutation: (inout ExternalStatusItemLayout) -> Void) {
        var nextLayout = layout
        mutation(&nextLayout)
        guard nextLayout != layout else { return }
        layout = nextLayout
        layoutStore.save(nextLayout)
    }

    func performPrimaryAction(
        _ item: ExternalStatusItem,
        sourcePoint: CGPoint? = nil,
        anchorRect: CGRect? = nil,
        taskbarPosition: TaskbarPosition? = nil
    ) {
        restoreRelocatedWindows(onlyHidden: true)
        guard let cachedElement = elements[item.id] else {
            refresh()
            return
        }
        let element = liveElement(for: item, cachedElement: cachedElement) ?? cachedElement
        let sourceFrame = frame(of: element) ?? item.sourceFrame
        let target = liveClickTarget(for: item, sourceFrame: sourceFrame)
        let activationPoint: CGPoint
        if let sourcePoint, let target {
            let horizontalProgress = item.sourceFrame.width > 0
                ? (sourcePoint.x - item.sourceFrame.minX) / item.sourceFrame.width
                : 0.5
            activationPoint = CGPoint(
                x: target.frame.minX + horizontalProgress * target.frame.width,
                y: target.frame.midY
            )
        } else if let target {
            activationPoint = CGPoint(x: target.frame.midX, y: target.frame.midY)
        } else {
            activationPoint = CGPoint(x: sourceFrame.midX, y: sourceFrame.midY)
        }
        let resolvedAnchor = anchorRect ?? CGRect(origin: NSEvent.mouseLocation, size: .zero)
        if presentMirroredMenu(
            for: element,
            at: menuLocation(anchor: resolvedAnchor, position: taskbarPosition),
            cancelSourceMenu: false
        ) {
            return
        }

        guard let target else {
            activationLogger.notice("tray activation has no live window target")
            NSSound.beep()
            return
        }
        Task { [weak self] in
            guard let self else { return }
            activationLogger.notice(
                "tray activation sourcePID=\(item.processIdentifier) ownerPID=\(target.ownerProcessIdentifier) window=\(target.windowID)"
            )
            let snapshot = activationSnapshot(for: item, target: target)
            guard await postNativeClick(at: activationPoint, target: target) else {
                activationLogger.error("tray native click could not be posted")
                NSSound.beep()
                return
            }

            switch await waitForActivation(
                from: snapshot,
                item: item,
                target: target,
                anchor: resolvedAnchor,
                taskbarPosition: taskbarPosition
            ) {
            case .completed:
                activationLogger.notice("tray native click posted and reaction observed")
                finishActivation(
                    element: element,
                    anchor: resolvedAnchor,
                    taskbarPosition: taskbarPosition
                )
            case .unmovablePopup:
                activationLogger.error("tray native click opened a popup that could not be relocated")
                NSSound.beep()
            case .noReaction:
                activationLogger.notice("tray native click posted without observable window reaction")
            }
        }
    }

    private func postNativeClick(
        at point: CGPoint,
        target: ClickTarget
    ) async -> Bool {
        guard EventSynthesisPermission.canSynthesizeEvents,
              target.frame.contains(point),
              let originalPointerLocation = CGEvent(source: nil)?.location,
              let source = CGEventSource(stateID: .hidSystemState) else { return false }

        let eventTypes: [CGEventType] = [.leftMouseDown, .leftMouseUp, .leftMouseUp]
        let events = eventTypes.compactMap { type -> CGEvent? in
            guard let event = CGEvent(
                mouseEventSource: source,
                mouseType: type,
                mouseCursorPosition: point,
                mouseButton: .left
            ) else { return nil }
            event.flags = []
            event.setIntegerValueField(
                .eventTargetUnixProcessID,
                value: Int64(target.ownerProcessIdentifier)
            )
            event.setIntegerValueField(
                .mouseEventWindowUnderMousePointer,
                value: Int64(target.windowID)
            )
            event.setIntegerValueField(
                .mouseEventWindowUnderMousePointerThatCanHandleThisEvent,
                value: Int64(target.windowID)
            )
            event.setIntegerValueField(
                .mouseEventClickState,
                value: type == .leftMouseDown ? 1 : 0
            )
            return event
        }
        guard events.count == eventTypes.count else { return false }

        let suppressionSource = CGEventSource(stateID: .combinedSessionState)
        let permitAll: CGEventFilterMask = [
            .permitLocalMouseEvents,
            .permitLocalKeyboardEvents,
            .permitSystemDefinedEvents,
        ]
        suppressionSource?.setLocalEventsFilterDuringSuppressionState(
            permitAll,
            state: .eventSuppressionStateRemoteMouseDrag
        )
        suppressionSource?.setLocalEventsFilterDuringSuppressionState(
            permitAll,
            state: .eventSuppressionStateSuppressionInterval
        )
        suppressionSource?.localEventsSuppressionInterval = 0

        let cursorProxy = ExternalStatusItemCursorProxy(at: NSEvent.mouseLocation)
        cursorProxy?.show()
        try? await Task.sleep(for: .milliseconds(16))

        let displayID = displayID(at: NSEvent.mouseLocation)
        let cursorHidden = CGDisplayHideCursor(displayID) == .success
        CGWarpMouseCursorPosition(point)
        try? await Task.sleep(for: .milliseconds(10))
        for (index, event) in events.enumerated() {
            event.post(tap: .cgSessionEventTap)
            if index == 0 { try? await Task.sleep(for: .milliseconds(2)) }
        }
        try? await Task.sleep(for: .milliseconds(24))
        CGWarpMouseCursorPosition(originalPointerLocation)
        try? await Task.sleep(for: .milliseconds(16))
        if cursorHidden { CGDisplayShowCursor(displayID) }
        cursorProxy?.close()

        guard let restoredPointerLocation = CGEvent(source: nil)?.location else { return false }
        return abs(restoredPointerLocation.x - originalPointerLocation.x) < 0.5
            && abs(restoredPointerLocation.y - originalPointerLocation.y) < 0.5
    }

    private func displayID(at location: CGPoint) -> CGDirectDisplayID {
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(location) }),
              let number = screen.deviceDescription[
                  NSDeviceDescriptionKey("NSScreenNumber")
              ] as? NSNumber else { return CGMainDisplayID() }
        return CGDirectDisplayID(number.uint32Value)
    }

    private func finishActivation(
        element: AXUIElement,
        anchor: CGRect,
        taskbarPosition: TaskbarPosition?
    ) {
        let mirrored = presentMirroredMenu(
            for: element,
            at: menuLocation(anchor: anchor, position: taskbarPosition),
            cancelSourceMenu: true
        )
        activationLogger.notice("tray delayed menu mirrored=\(mirrored)")
    }

    private func liveElement(
        for item: ExternalStatusItem,
        cachedElement: AXUIElement
    ) -> AXUIElement? {
        let referenceFrame = frame(of: cachedElement) ?? item.sourceFrame
        let point = CGPoint(x: referenceFrame.midX, y: referenceFrame.midY)
        let systemWideElement = AXUIElementCreateSystemWide()
        var hitElement: AXUIElement?
        if AXUIElementCopyElementAtPosition(
            systemWideElement,
            Float(point.x),
            Float(point.y),
            &hitElement
        ) == .success,
           let hitElement,
           isStatusItem(hitElement, for: item, referenceFrame: referenceFrame) {
            activationLogger.notice("tray AX element resolved by system hit-test")
            return hitElement
        }

        let application = AXUIElementCreateApplication(item.processIdentifier)
        AXUIElementSetMessagingTimeout(application, 0.1)
        guard let extrasMenuBar: AXUIElement = attribute(application, kAXExtrasMenuBarAttribute) else {
            return nil
        }
        AXUIElementSetMessagingTimeout(extrasMenuBar, 0.1)
        let candidates = children(of: extrasMenuBar).compactMap { element -> (AXUIElement, CGFloat)? in
            AXUIElementSetMessagingTimeout(element, 0.1)
            guard attribute(element, kAXRoleAttribute) == kAXMenuBarItemRole as String,
                  let frame = frame(of: element) else { return nil }
            let distance = hypot(frame.midX - referenceFrame.midX, frame.midY - referenceFrame.midY)
            return (element, distance)
        }
        guard let match = candidates.min(by: { $0.1 < $1.1 }),
              match.1 <= max(referenceFrame.width, referenceFrame.height) else { return nil }
        activationLogger.notice("tray AX element resolved from source extras menu")
        return match.0
    }

    private func isStatusItem(
        _ element: AXUIElement,
        for _: ExternalStatusItem,
        referenceFrame: CGRect
    ) -> Bool {
        guard attribute(element, kAXRoleAttribute) == kAXMenuBarItemRole as String,
              let frame = frame(of: element) else { return false }
        return abs(frame.midX - referenceFrame.midX) <= 2
            && abs(frame.midY - referenceFrame.midY) <= 2
    }

    private func frame(of element: AXUIElement) -> CGRect? {
        guard let positionValue: AXValue = attribute(element, kAXPositionAttribute),
              let sizeValue: AXValue = attribute(element, kAXSizeAttribute),
              AXValueGetType(positionValue) == .cgPoint,
              AXValueGetType(sizeValue) == .cgSize else { return nil }
        var position = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(positionValue, .cgPoint, &position),
              AXValueGetValue(sizeValue, .cgSize, &size) else { return nil }
        return CGRect(origin: position, size: size)
    }

    private func liveClickTarget(
        for item: ExternalStatusItem,
        sourceFrame: CGRect
    ) -> ClickTarget? {
        guard let rawWindows = CGWindowListCopyWindowInfo(
                  [.optionOnScreenOnly, .excludeDesktopElements],
                  kCGNullWindowID
              ) as? [[String: Any]] else { return nil }
        let matches = rawWindows.compactMap { window -> ClickTarget? in
            guard window[kCGWindowLayer as String] as? Int == 25,
                  let id = window[kCGWindowNumber as String] as? CGWindowID,
                  let ownerProcessIdentifier = window[kCGWindowOwnerPID as String] as? pid_t,
                  let bounds = window[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: bounds),
                  frame.minX <= sourceFrame.midX,
                  frame.maxX >= sourceFrame.midX else { return nil }
            return ClickTarget(
                windowID: id,
                ownerProcessIdentifier: ownerProcessIdentifier,
                frame: frame
            )
        }
        return matches.first(where: { $0.windowID == item.captureWindowID })
            ?? matches.min(by: { $0.frame.width < $1.frame.width })
    }

    private func activationSnapshot(
        for item: ExternalStatusItem,
        target: ClickTarget
    ) -> ActivationSnapshot {
        let ownerProcessIdentifiers = Set([
            item.processIdentifier,
            target.ownerProcessIdentifier,
        ])
        let windows = windowReactionStates(ownerProcessIdentifiers: ownerProcessIdentifiers)
        return ActivationSnapshot(windows: windows)
    }

    private func windowReactionStates(
        ownerProcessIdentifiers: Set<pid_t>
    ) -> [WindowReactionState] {
        let rawWindows = CGWindowListCopyWindowInfo(
            [.optionAll, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] ?? []
        return rawWindows.compactMap { window -> WindowReactionState? in
            guard let ownerProcessIdentifier = window[kCGWindowOwnerPID as String] as? pid_t,
                  ownerProcessIdentifiers.contains(ownerProcessIdentifier),
                  let windowID = window[kCGWindowNumber as String] as? CGWindowID,
                  let layer = window[kCGWindowLayer as String] as? Int,
                  let bounds = window[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: bounds) else { return nil }
            return WindowReactionState(
                windowID: windowID,
                ownerProcessIdentifier: ownerProcessIdentifier,
                layer: layer,
                frame: frame,
                isOnScreen: window[kCGWindowIsOnscreen as String] as? Bool ?? false
            )
        }.sorted { $0.windowID < $1.windowID }
    }

    private func waitForActivation(
        from baseline: ActivationSnapshot,
        item: ExternalStatusItem,
        target: ClickTarget,
        anchor: CGRect,
        taskbarPosition: TaskbarPosition?
    ) async -> ActivationOutcome {
        let ownerProcessIdentifiers = Set([
            item.processIdentifier,
            target.ownerProcessIdentifier,
        ])
        for _ in 0..<16 {
            try? await Task.sleep(for: .milliseconds(16))
            let currentWindows = windowReactionStates(
                ownerProcessIdentifiers: ownerProcessIdentifiers
            )
            if let popup = popupCandidate(
                before: baseline.windows,
                after: currentWindows,
                excluding: target.windowID
            ) {
                let moved = relocatePopup(
                    popup,
                    anchor: anchor,
                    taskbarPosition: taskbarPosition
                )
                activationLogger.notice(
                    "tray popup window=\(popup.windowID) moved=\(moved) frame=\(String(describing: popup.frame))"
                )
                return moved ? .completed : .unmovablePopup
            }
        }
        return activationSnapshot(for: item, target: target) == baseline
            ? .noReaction
            : .completed
    }

    private func popupCandidate(
        before: [WindowReactionState],
        after: [WindowReactionState],
        excluding sourceWindowID: CGWindowID
    ) -> WindowReactionState? {
        let previousByID = Dictionary(uniqueKeysWithValues: before.map { ($0.windowID, $0) })
        return after.filter { window in
            guard window.windowID != sourceWindowID,
                  window.isOnScreen,
                  window.layer != 25,
                  window.frame.width >= 80,
                  window.frame.height >= 40 else { return false }
            guard let previous = previousByID[window.windowID] else { return true }
            return !previous.isOnScreen
        }.max { lhs, rhs in
            if lhs.layer != rhs.layer { return lhs.layer < rhs.layer }
            return lhs.frame.width * lhs.frame.height < rhs.frame.width * rhs.frame.height
        }
    }

    private func relocatePopup(
        _ popup: WindowReactionState,
        anchor: CGRect,
        taskbarPosition: TaskbarPosition?
    ) -> Bool {
        guard let screen = NSScreen.screens.first(where: {
                  $0.frame.contains(CGPoint(x: anchor.midX, y: anchor.midY))
              }) ?? NSScreen.main,
              let primaryScreen = NSScreen.screens.first else { return false }
        let cocoaOrigin = ExternalStatusItemPopupPlacement.cocoaOrigin(
            anchor: anchor,
            popupSize: popup.frame.size,
            screenFrame: screen.visibleFrame,
            position: taskbarPosition
        )
        let quartzOrigin = CGPoint(
            x: cocoaOrigin.x,
            y: primaryScreen.frame.maxY - cocoaOrigin.y - popup.frame.height
        )
        if approximatelyEqual(popup.frame.origin, quartzOrigin) { return true }

        relocatedWindows[popup.windowID] = RelocatedWindow(
            ownerProcessIdentifier: popup.ownerProcessIdentifier,
            originalOrigin: popup.frame.origin
        )
        if moveWindowUsingAccessibility(
            windowID: popup.windowID,
            processIdentifier: popup.ownerProcessIdentifier,
            origin: quartzOrigin
        ), windowIsAt(windowID: popup.windowID, origin: quartzOrigin) {
            return true
        }
        guard skyLightBridge.move(windowID: popup.windowID, to: quartzOrigin),
              windowIsAt(windowID: popup.windowID, origin: quartzOrigin) else {
            relocatedWindows[popup.windowID] = nil
            return false
        }
        return true
    }

    private func moveWindowUsingAccessibility(
        windowID: CGWindowID,
        processIdentifier: pid_t,
        origin: CGPoint
    ) -> Bool {
        let application = AXUIElementCreateApplication(processIdentifier)
        AXUIElementSetMessagingTimeout(application, 0.05)
        let windows: [AXUIElement] = attribute(application, kAXWindowsAttribute) ?? []
        guard let window = windows.first(where: {
                  AccessibilityWindowIdentity.windowID(of: $0) == windowID
              }) else { return false }
        var origin = origin
        guard let value = AXValueCreate(.cgPoint, &origin) else { return false }
        return AXUIElementSetAttributeValue(
            window,
            kAXPositionAttribute as CFString,
            value
        ) == .success
    }

    private func windowIsAt(windowID: CGWindowID, origin: CGPoint) -> Bool {
        guard let window = Self.windowState(windowID: windowID) else { return false }
        return approximatelyEqual(window.frame.origin, origin)
    }

    private func approximatelyEqual(_ lhs: CGPoint, _ rhs: CGPoint) -> Bool {
        abs(lhs.x - rhs.x) <= 2 && abs(lhs.y - rhs.y) <= 2
    }

    private func restoreRelocatedWindows(onlyHidden: Bool) {
        for (windowID, relocation) in relocatedWindows {
            guard let window = Self.windowState(windowID: windowID),
                  window.ownerProcessIdentifier == relocation.ownerProcessIdentifier else {
                relocatedWindows[windowID] = nil
                continue
            }
            guard !onlyHidden || !window.isOnScreen else { continue }
            if skyLightBridge.move(windowID: windowID, to: relocation.originalOrigin) {
                relocatedWindows[windowID] = nil
            }
        }
    }

    private static func windowState(windowID: CGWindowID) -> WindowReactionState? {
        guard let windows = CGWindowListCopyWindowInfo(
                  [.optionIncludingWindow],
                  windowID
              ) as? [[String: Any]],
              let window = windows.first(where: {
                  ($0[kCGWindowNumber as String] as? CGWindowID) == windowID
              }),
              let ownerProcessIdentifier = window[kCGWindowOwnerPID as String] as? pid_t,
              let layer = window[kCGWindowLayer as String] as? Int,
              let bounds = window[kCGWindowBounds as String] as? NSDictionary,
              let frame = CGRect(dictionaryRepresentation: bounds) else { return nil }
        return WindowReactionState(
            windowID: windowID,
            ownerProcessIdentifier: ownerProcessIdentifier,
            layer: layer,
            frame: frame,
            isOnScreen: window[kCGWindowIsOnscreen as String] as? Bool ?? false
        )
    }

    private static func windowOwnerProcessIdentifier(windowID: CGWindowID) -> pid_t? {
        windowState(windowID: windowID)?.ownerProcessIdentifier
    }

    private func menuLocation(
        anchor: CGRect,
        position: TaskbarPosition?
    ) -> CGPoint {
        switch position {
        case .bottom:
            CGPoint(x: anchor.midX, y: anchor.maxY)
        case .top:
            CGPoint(x: anchor.midX, y: anchor.minY)
        case .left:
            CGPoint(x: anchor.maxX, y: anchor.midY)
        case .right:
            CGPoint(x: anchor.minX, y: anchor.midY)
        case nil:
            CGPoint(x: anchor.midX, y: anchor.midY)
        }
    }

    func presentContextMenu(_ item: ExternalStatusItem) {
        guard let element = elements[item.id] else {
            refresh()
            return
        }
        let popupLocation = NSEvent.mouseLocation
        if presentMirroredMenu(for: element, at: popupLocation, cancelSourceMenu: false) {
            return
        }

        let result = AXUIElementPerformAction(element, kAXPressAction as CFString)
        if result == .success || result == .cannotComplete {
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(120)) { [weak self] in
                _ = self?.presentMirroredMenu(for: element, at: popupLocation, cancelSourceMenu: true)
            }
            return
        }

        NSSound.beep()
    }

    @discardableResult
    private func presentMirroredMenu(
        for statusItem: AXUIElement,
        at location: CGPoint,
        cancelSourceMenu: Bool
    ) -> Bool {
        guard let sourceMenu = children(of: statusItem).first(where: {
            attribute($0, kAXRoleAttribute) == kAXMenuRole as String
        }) else { return false }
        let menu = mirroredMenu(from: sourceMenu, statusItem: statusItem, route: [])
        guard !menu.items.isEmpty else { return false }

        if cancelSourceMenu {
            _ = AXUIElementPerformAction(sourceMenu, kAXCancelAction as CFString)
        }
        presentedMenu = menu
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(40)) { [weak self] in
            guard let self, self.presentedMenu === menu else { return }
            let switchMonitor = NSEvent.addLocalMonitorForEvents(matching: .rightMouseDown) { [weak self, weak menu] event in
                guard let self,
                      let menu,
                      self.presentedMenu === menu,
                      let control = self.externalStatusItemControl(at: NSEvent.mouseLocation) else { return event }
                menu.cancelTracking()
                DispatchQueue.main.async { control.onRightActivate?() }
                return nil
            }
            menu.popUp(positioning: nil, at: location, in: nil)
            if let switchMonitor { NSEvent.removeMonitor(switchMonitor) }
            self.presentedMenu = nil
        }
        return true
    }

    private func externalStatusItemControl(at screenPoint: CGPoint) -> WindowsTrayIconControl? {
        for window in NSApp.windows where window.frame.contains(screenPoint) {
            guard let contentView = window.contentView else { continue }
            let windowPoint = window.convertPoint(fromScreen: screenPoint)
            let contentPoint = contentView.convert(windowPoint, from: nil)
            if let control = contentView.hitTest(contentPoint) as? WindowsTrayIconControl,
               control.onRightActivate != nil {
                return control
            }
        }
        return nil
    }

    private func mirroredMenu(
        from sourceMenu: AXUIElement,
        statusItem: AXUIElement,
        route: [Int]
    ) -> NSMenu {
        let menu = NSMenu()
        for (index, sourceItem) in children(of: sourceMenu).enumerated() {
            let title: String = attribute(sourceItem, kAXTitleAttribute) ?? ""
            let itemRoute = route + [index]
            let actions = actionNames(of: sourceItem)
            let sourceSubmenu = children(of: sourceItem).first(where: {
                attribute($0, kAXRoleAttribute) == kAXMenuRole as String
            })

            if title.isEmpty, sourceSubmenu == nil {
                menu.addItem(.separator())
                continue
            }

            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            if let sourceSubmenu {
                item.submenu = mirroredMenu(from: sourceSubmenu, statusItem: statusItem, route: itemRoute)
            } else if actions.contains(kAXPickAction as String) || actions.contains(kAXPressAction as String) {
                item.target = self
                item.action = #selector(performMirroredMenuAction(_:))
                item.representedObject = ExternalStatusMenuAction(
                    sourceItem: sourceItem,
                    statusItem: statusItem,
                    route: itemRoute
                )
            }
            let enabled: Bool = attribute(sourceItem, kAXEnabledAttribute) ?? true
            item.isEnabled = enabled && (item.submenu != nil || item.action != nil)
            let mark: String? = attribute(sourceItem, kAXMenuItemMarkCharAttribute)
            item.state = mark?.isEmpty == false ? .on : .off
            menu.addItem(item)
        }
        return menu
    }

    @objc private func performMirroredMenuAction(_ sender: NSMenuItem) {
        guard let action = sender.representedObject as? ExternalStatusMenuAction else { return }
        let result = performMenuAction(action.sourceItem)
        guard result != .success, result != .cannotComplete else { return }

        _ = AXUIElementPerformAction(action.statusItem, kAXPressAction as CFString)
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(120)) { [weak self] in
            guard let self,
                  let sourceItem = self.menuItem(at: action.route, in: action.statusItem) else { return }
            _ = self.performMenuAction(sourceItem)
        }
    }

    private func performMenuAction(_ item: AXUIElement) -> AXError {
        let actions = actionNames(of: item)
        if actions.contains(kAXPickAction as String) {
            return AXUIElementPerformAction(item, kAXPickAction as CFString)
        }
        return AXUIElementPerformAction(item, kAXPressAction as CFString)
    }

    private func menuItem(at route: [Int], in statusItem: AXUIElement) -> AXUIElement? {
        guard var menu = children(of: statusItem).first(where: {
            attribute($0, kAXRoleAttribute) == kAXMenuRole as String
        }) else { return nil }

        for (offset, index) in route.enumerated() {
            let menuItems = children(of: menu)
            guard menuItems.indices.contains(index) else { return nil }
            let item = menuItems[index]
            if offset == route.count - 1 { return item }
            guard let submenu = children(of: item).first(where: {
                attribute($0, kAXRoleAttribute) == kAXMenuRole as String
            }) else { return nil }
            menu = submenu
        }
        return nil
    }

    private func children(of element: AXUIElement) -> [AXUIElement] {
        attribute(element, kAXChildrenAttribute) ?? []
    }

    private func actionNames(of element: AXUIElement) -> [String] {
        var raw: CFArray?
        guard AXUIElementCopyActionNames(element, &raw) == .success else { return [] }
        return raw as? [String] ?? []
    }

    private func applicationsForDiscovery() -> [ExternalStatusApplicationSnapshot] {
        if let cachedApplications { return cachedApplications }
        let runningApplications = NSWorkspace.shared.runningApplications
        let ownProcessIdentifier = ProcessInfo.processInfo.processIdentifier
        var applications: [ExternalStatusApplicationSnapshot] = runningApplications.compactMap { application in
            guard ExternalStatusItemPolicy.shouldInspectApplication(
                processIdentifier: application.processIdentifier,
                bundleIdentifier: application.bundleIdentifier,
                ownProcessIdentifier: ownProcessIdentifier
            ) else { return nil }
            return ExternalStatusApplicationSnapshot(
                processIdentifier: application.processIdentifier,
                bundleIdentifier: application.bundleIdentifier,
                bundleURL: application.bundleURL,
                localizedName: application.localizedName
            )
        }
        // Assign colliding item IDs consistently across refreshes and icon rearrangements.
        applications.sort {
            ($0.bundleURL?.path ?? "", $0.processIdentifier) < ($1.bundleURL?.path ?? "", $1.processIdentifier)
        }
        controlCenterProcessIdentifier = runningApplications.first(where: {
            $0.bundleIdentifier == "com.apple.controlcenter"
        })?.processIdentifier
        cachedApplications = applications
        return applications
    }

    private func refresh() {
        guard isEnabled else { return }
        restoreRelocatedWindows(onlyHidden: true)
        guard AXIsProcessTrusted() else {
            refreshTask?.cancel()
            refreshTask = nil
            items = []
            elements = [:]
            refreshStates = []
            return
        }
        guard refreshTask == nil else { return }
        guard liveCaptureTask == nil else {
            refreshPending = true
            return
        }
        refreshPending = false
        liveCaptureTimer?.invalidate()
        liveCaptureTimer = nil

        let ownProcessIdentifier = ProcessInfo.processInfo.processIdentifier
        let applications = applicationsForDiscovery()
        let canCapture = CGPreflightScreenCaptureAccess()
        let controlCenterProcessIdentifier = self.controlCenterProcessIdentifier
        refreshTask = Task { [weak self] in
            let snapshots = await Task.detached(priority: .utility) {
                ExternalStatusItemDiscovery.discover(
                    applications: applications,
                    controlCenterProcessIdentifier: controlCenterProcessIdentifier,
                    canCapture: canCapture,
                    ownProcessIdentifier: ownProcessIdentifier
                )
            }.value
            guard let self, !Task.isCancelled else { return }
            apply(snapshots)
            refreshTask = nil
            scheduleLiveCapture()
        }
    }

    func registerCaptureView(_ view: NSView, itemID: String) {
        let views = captureViews[itemID] ?? NSHashTable<NSView>.weakObjects()
        views.add(view)
        captureViews[itemID] = views
        scheduleLiveCapture()
    }

    func unregisterCaptureView(_ view: NSView, itemID: String) {
        captureViews[itemID]?.remove(view)
        if captureViews[itemID]?.allObjects.isEmpty == true {
            captureViews[itemID] = nil
        }
        scheduleLiveCapture()
    }

    private var visibleCaptureItems: [ExternalStatusItem] {
        items.filter { item in
            captureViews[item.id]?.allObjects.contains(where: { view in
                !view.isHiddenOrHasHiddenAncestor
                    && view.window?.isVisible == true
                    && view.window?.occlusionState.contains(.visible) == true
            }) == true
        }
    }

    private func scheduleLiveCapture() {
        liveCaptureTimer?.invalidate()
        liveCaptureTimer = nil
        let visibleItems = visibleCaptureItems
        let visibleWindowIDs = Set(visibleItems.compactMap(\.captureWindowID))
        capturedImages = capturedImages.filter { visibleWindowIDs.contains($0.key) }
        let visibleIDs = Set(visibleItems.map(\.id))
        for itemID in visibleIDs.subtracting(visibleCaptureItemIDs) {
            captureCadences[itemID] = ExternalStatusItemCaptureCadence()
        }
        visibleCaptureItemIDs = visibleIDs
        guard isEnabled, refreshTask == nil, liveCaptureTask == nil,
              let nextTime = visibleItems.compactMap({ item -> TimeInterval? in
                  guard item.captureWindowID != nil, item.captureFrame != nil else { return nil }
                  return captureCadences[item.id]?.nextCaptureTime ?? 0
              }).min() else { return }
        let timer = Timer(
            timeInterval: max(0.001, nextTime - ProcessInfo.processInfo.systemUptime),
            repeats: false
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshLiveImages() }
        }
        RunLoop.main.add(timer, forMode: .common)
        liveCaptureTimer = timer
    }

    private func refreshLiveImages() {
        guard isEnabled,
              refreshTask == nil,
              liveCaptureTask == nil else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let targets = visibleCaptureItems.compactMap { item -> (String, CGWindowID, CGRect)? in
            guard (captureCadences[item.id]?.nextCaptureTime ?? 0) <= now,
                  let captureWindowID = item.captureWindowID,
                  let captureFrame = item.captureFrame else { return nil }
            return (item.id, captureWindowID, captureFrame)
        }
        guard !targets.isEmpty else {
            scheduleLiveCapture()
            return
        }

        let previousCaptures = capturedImages
        liveCaptureTask = Task { [weak self] in
            let (captures, updatedImages) = await Task.detached(priority: .userInitiated) {
                var updatedImages = previousCaptures
                let captures = targets.map { itemID, windowID, windowFrame in
                    let capture = ExternalStatusItemDiscovery.capture(
                        windowID: windowID,
                        windowFrame: windowFrame,
                        previous: updatedImages[windowID]
                    )
                    updatedImages[windowID] = capture
                    return (itemID, capture)
                }
                return (captures, updatedImages)
            }.value
            guard let self, !Task.isCancelled else { return }
            capturedImages = updatedImages
            for (itemID, capture) in captures {
                guard let item = items.first(where: { $0.id == itemID }) else { continue }
                captureCadences[itemID, default: ExternalStatusItemCaptureCadence()].record(
                    fingerprint: capture?.fingerprint,
                    at: now,
                    sourceFrame: item.interactionFrame
                )
            }
            applyLiveImages(captures.compactMap { itemID, capture in
                capture.map { (itemID, $0) }
            })
            liveCaptureTask = nil
            if refreshPending { refresh() }
            else { scheduleLiveCapture() }
        }
    }

    private func applyLiveImages(_ captures: [(String, ExternalStatusCapturedImage)]) {
        let capturesByID = Dictionary(uniqueKeysWithValues: captures)
        var nextItems = items
        var nextStates = refreshStates
        var changed = false
        for itemIndex in nextItems.indices {
            let item = nextItems[itemIndex]
            guard let capture = capturesByID[item.id],
                  let stateIndex = nextStates.firstIndex(where: { $0.id == item.id }),
                  nextStates[stateIndex].imageFingerprint != capture.fingerprint else { continue }
            let image = NSImage(
                cgImage: capture.image,
                size: NSSize(width: capture.image.width, height: capture.image.height)
            )
            nextItems[itemIndex] = ExternalStatusItem(
                id: item.id,
                processIdentifier: item.processIdentifier,
                accessibilityLabel: item.accessibilityLabel,
                sourceFrame: item.sourceFrame,
                image: image,
                captureWindowID: capture.windowID,
                captureFrame: capture.windowFrame
            )
            let state = nextStates[stateIndex]
            nextStates[stateIndex] = ExternalStatusItemRefreshState(
                id: state.id,
                processIdentifier: state.processIdentifier,
                accessibilityLabel: state.accessibilityLabel,
                sourceFrame: state.sourceFrame,
                captureWindowID: capture.windowID,
                captureFrame: capture.windowFrame,
                imageFingerprint: capture.fingerprint,
                fallbackPath: nil
            )
            changed = true
        }
        guard changed else { return }
        items = nextItems
        refreshStates = nextStates
    }

    private func apply(_ snapshots: [ExternalStatusItemSnapshot]) {
        captureCadences = captureCadences.filter { entry in snapshots.contains { $0.id == entry.key } }
        let currentItemsByID = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
        let currentStatesByID = Dictionary(
            uniqueKeysWithValues: refreshStates.map { ($0.id, $0) }
        )
        var preparedSnapshots: [(
            snapshot: ExternalStatusItemSnapshot,
            state: ExternalStatusItemRefreshState
        )] = []
        var nextElements: [String: AXUIElement] = [:]
        for snapshot in snapshots {
            guard snapshot.captureWindow != nil || snapshot.fallbackURL != nil else { continue }
            let previousState = currentStatesByID[snapshot.id]
            let sameProcess = previousState?.processIdentifier == snapshot.processIdentifier
            let fingerprint = sameProcess ? previousState?.imageFingerprint : nil
            if !sameProcess
                || previousState?.captureWindowID != snapshot.captureWindow?.id
                || previousState?.captureFrame != snapshot.captureWindow?.frame
                || previousState?.accessibilityLabel != snapshot.accessibilityLabel {
                captureCadences[snapshot.id] = ExternalStatusItemCaptureCadence()
            }
            preparedSnapshots.append((
                snapshot: snapshot,
                state: ExternalStatusItemRefreshState(
                    id: snapshot.id,
                    processIdentifier: snapshot.processIdentifier,
                    accessibilityLabel: snapshot.accessibilityLabel,
                    sourceFrame: snapshot.sourceFrame,
                    captureWindowID: snapshot.captureWindow?.id,
                    captureFrame: snapshot.captureWindow?.frame,
                    imageFingerprint: fingerprint,
                    fallbackPath: fingerprint == nil ? snapshot.fallbackURL?.path : nil
                )
            ))
            nextElements[snapshot.id] = snapshot.element
        }

        let nextStates = preparedSnapshots.map(\.state)
        if nextStates != refreshStates {
            items = preparedSnapshots.map { prepared in
                let snapshot = prepared.snapshot
                let image: NSImage
                if let currentItem = currentItemsByID[snapshot.id],
                   currentItem.processIdentifier == snapshot.processIdentifier {
                    image = currentItem.image
                } else if let fallbackURL = snapshot.fallbackURL {
                    image = NSWorkspace.shared.icon(forFile: fallbackURL.path)
                } else {
                    image = NSImage(size: snapshot.sourceFrame.size)
                }
                return ExternalStatusItem(
                    id: snapshot.id,
                    processIdentifier: snapshot.processIdentifier,
                    accessibilityLabel: snapshot.accessibilityLabel,
                    sourceFrame: snapshot.sourceFrame,
                    image: image,
                    captureWindowID: snapshot.captureWindow?.id,
                    captureFrame: snapshot.captureWindow?.frame
                )
            }
            refreshStates = nextStates
        }

        var nextLayout = layout
        nextLayout.reconcile(
            discoveredIDs: nextStates.map(\.id),
            beforeIDs: Set(SystemTrayItemID.allCases.map(\.rawValue))
        )
        if nextLayout != layout {
            layout = nextLayout
            layoutStore.save(nextLayout)
        }
        elements = nextElements
    }

    private func attribute<T>(_ element: AXUIElement, _ name: String) -> T? {
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &raw) == .success else { return nil }
        return raw as? T
    }

}

@MainActor
struct ExternalStatusItemsView: View {
    @ObservedObject var service: ExternalStatusItemService
    let screen: NSScreen
    let horizontal: Bool
    var visibility = ExternalStatusItemVisibility.visible
    var onActivate: (() -> Void)?

    var body: some View {
        let items = service.items(on: screen, visibility: visibility)
        Group {
            if horizontal { HStack(spacing: 0) { buttons(items) } }
            else { VStack(spacing: 0) { buttons(items) } }
        }
    }

    @ViewBuilder
    private func buttons(_ items: [ExternalStatusItem]) -> some View {
        ForEach(items) { item in
            ExternalStatusItemButton(
                item: item,
                service: service,
                visibility: visibility,
                horizontal: horizontal,
                controlWidth: Self.controlWidth(for: item.image, horizontal: horizontal),
                onActivate: onActivate
            )
        }
    }

    static let maximumContentWidth: CGFloat = 120

    static func controlWidth(for image: NSImage, horizontal: Bool = true) -> CGFloat {
        guard horizontal else { return WindowsTrayIconMetrics.squareControlWidth }
        guard image.size.height > 0 else { return WindowsTrayIconMetrics.squareControlWidth }
        return contentWidth(for: image) + 2 * WindowsTrayIconMetrics.horizontalContentPadding
    }

    static func contentWidth(for image: NSImage) -> CGFloat {
        guard image.size.height > 0 else { return WindowsTrayIconMetrics.iconSize }
        let imageWidth = WindowsTrayIconMetrics.iconSize * image.size.width / image.size.height
        return min(max(imageWidth, WindowsTrayIconMetrics.iconSize), maximumContentWidth)
    }
}

enum ExternalStatusOverflowMetrics {
    static let columnCount = 5
    static let cellSize: CGFloat = 40
    static let panelPadding: CGFloat = 4

    static func contentSize(itemCount: Int) -> CGSize {
        let rowCount = max(1, Int(ceil(Double(itemCount) / Double(columnCount))))
        return CGSize(
            width: CGFloat(columnCount) * cellSize + 2 * panelPadding,
            height: CGFloat(rowCount) * cellSize + 2 * panelPadding
        )
    }
}

enum ExternalStatusOverflowVisibilityPolicy {
    static func shouldShowButton(hiddenItemCount: Int, isDragging: Bool) -> Bool {
        hiddenItemCount > 0 || isDragging
    }
}

@MainActor
final class ExternalStatusOverflowPanelController: ObservableObject {
    private let panelController = TaskbarJumpListController()
    private var layoutCancellable: AnyCancellable?

    var isVisible: Bool { panelController.isVisible }

    func toggle(
        service: ExternalStatusItemService,
        screen: NSScreen,
        position: TaskbarPosition,
        relativeTo anchorView: NSView
    ) {
        if isVisible {
            dismiss()
            return
        }

        let itemCount = service.items(on: screen, visibility: .hidden).count
        guard itemCount > 0 else { return }
        let contentSize = ExternalStatusOverflowMetrics.contentSize(itemCount: itemCount)
        let rootView = ExternalStatusOverflowPanelView(
            service: service,
            screen: screen,
            onActivate: { [weak self] in self?.dismiss() }
        )
        panelController.show(
            rootView: AnyView(rootView),
            contentSize: contentSize,
            relativeTo: anchorView,
            position: position,
            preservesOnTrayItemMouseDown: true
        )
        layoutCancellable = service.$layout.dropFirst().sink { [weak self, weak service, weak anchorView] _ in
            DispatchQueue.main.async {
                guard let self, let service, let anchorView, self.isVisible else { return }
                let nextCount = service.items(on: screen, visibility: .hidden).count
                guard nextCount > 0 else {
                    self.dismiss()
                    return
                }
                self.panelController.updateFrame(
                    contentSize: ExternalStatusOverflowMetrics.contentSize(itemCount: nextCount),
                    relativeTo: anchorView,
                    position: position
                )
            }
        }
    }

    func dismiss() {
        layoutCancellable?.cancel()
        layoutCancellable = nil
        panelController.dismiss()
    }

    func setKeepsVisibleForSettings(_ keepsVisible: Bool) {
        panelController.setKeepsVisibleForSettings(keepsVisible)
    }
}

@MainActor
struct ExternalStatusOverflowButton: View {
    @ObservedObject var service: ExternalStatusItemService
    @ObservedObject var panelController: ExternalStatusOverflowPanelController
    let screen: NSScreen
    let position: TaskbarPosition

    var body: some View {
        WindowsTrayIconButton(
            title: NSLocalizedString("Show hidden icons", comment: ""),
            taskbarPosition: position,
            anchoredPrimaryAction: { anchorView in
                panelController.toggle(
                    service: service,
                    screen: screen,
                    position: position,
                    relativeTo: anchorView
                )
            },
            dropAxis: position.isHorizontal ? .horizontal : .vertical,
            dropValidator: service.isExternalItem,
            dropAction: { itemID, _ in
                service.setHidden(true, itemID: itemID)
                if service.items(on: screen, visibility: .hidden).isEmpty {
                    panelController.dismiss()
                }
            },
            dropTipSymbolName: "pin.slash"
        ) {
            Image(systemName: chevronName)
                .font(.system(size: 12, weight: .semibold))
                .frame(width: WindowsTrayIconMetrics.iconSize, height: WindowsTrayIconMetrics.iconSize)
        }
        .frame(width: WindowsTrayIconMetrics.squareControlWidth, height: WindowsTrayIconMetrics.controlHeight)
    }

    private var chevronName: String {
        switch position {
        case .bottom: "chevron.up"
        case .top: "chevron.down"
        case .left: "chevron.right"
        case .right: "chevron.left"
        }
    }
}

@MainActor
private struct ExternalStatusOverflowPanelView: View {
    @ObservedObject var service: ExternalStatusItemService
    let screen: NSScreen
    let onActivate: () -> Void

    var body: some View {
        let items = service.items(on: screen, visibility: .hidden)
        ZStack {
            ExternalStatusItemDropDestination(
                dropValidator: service.isExternalItem,
                onDrop: { itemID in service.setHidden(true, itemID: itemID) }
            )
            LazyVGrid(
                columns: Array(
                    repeating: GridItem(.fixed(ExternalStatusOverflowMetrics.cellSize), spacing: 0),
                    count: ExternalStatusOverflowMetrics.columnCount
                ),
                alignment: .leading,
                spacing: 0
            ) {
                ForEach(items) { item in
                    ExternalStatusItemButton(
                        item: item,
                        service: service,
                        visibility: .hidden,
                        horizontal: true,
                        controlWidth: ExternalStatusOverflowMetrics.cellSize,
                        onActivate: onActivate
                    )
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .padding(ExternalStatusOverflowMetrics.panelPadding)
        }
    }
}

@MainActor
struct ExternalStatusItemButton: View {
    let item: ExternalStatusItem
    @ObservedObject var service: ExternalStatusItemService
    let visibility: ExternalStatusItemVisibility
    let horizontal: Bool
    var taskbarPosition: TaskbarPosition? = nil
    let controlWidth: CGFloat
    let onActivate: (() -> Void)?

    private var renderedContentSize: CGSize {
        CGSize(
            width: min(
                ExternalStatusItemsView.contentWidth(for: item.image),
                max(
                    controlWidth - 2 * WindowsTrayIconMetrics.horizontalContentPadding,
                    WindowsTrayIconMetrics.iconSize
                )
            ),
            height: WindowsTrayIconMetrics.iconSize
        )
    }

    var body: some View {
        WindowsTrayIconButton(
            title: item.accessibilityLabel,
            taskbarPosition: taskbarPosition,
            anchoredPrimaryAction: { control in
                let sourcePoint = horizontal ? ExternalStatusItemClickMapper.sourcePoint(
                    activationLocation: control.activationLocation,
                    controlBounds: control.bounds,
                    renderedContentSize: renderedContentSize,
                    sourceFrame: item.interactionFrame
                ) : nil
                let anchorRect = control.window.map {
                    $0.convertToScreen(control.convert(control.bounds, to: nil))
                }
                service.performPrimaryAction(
                    item,
                    sourcePoint: sourcePoint,
                    anchorRect: anchorRect,
                    taskbarPosition: taskbarPosition
                )
                onActivate?()
            },
            contextAction: { service.presentContextMenu(item) },
            dragIdentifier: item.id,
            dropAxis: horizontal ? .horizontal : .vertical,
            dropValidator: { sourceID in
                visibility == .visible || service.isExternalItem(sourceID)
            },
            dropHoverAction: { sourceID, after in
                service.move(
                    itemID: sourceID,
                    relativeTo: item.id,
                    after: after,
                    visibility: visibility
                )
            },
            dropAction: { sourceID, after in
                service.move(
                    itemID: sourceID,
                    relativeTo: item.id,
                    after: after,
                    visibility: visibility
                )
            }
        ) {
            Image(nsImage: item.image)
                .resizable()
                .interpolation(.high)
                .aspectRatio(contentMode: .fit)
                .frame(
                    width: renderedContentSize.width,
                    height: renderedContentSize.height
                )
        }
        .frame(width: controlWidth, height: WindowsTrayIconMetrics.controlHeight)
        .background(ExternalStatusItemCaptureView(service: service, itemID: item.id))
    }
}

@MainActor
private struct ExternalStatusItemCaptureView: NSViewRepresentable {
    let service: ExternalStatusItemService
    let itemID: String

    func makeNSView(context: Context) -> CaptureView {
        CaptureView(service: service, itemID: itemID)
    }

    func updateNSView(_ view: CaptureView, context: Context) {}

    static func dismantleNSView(_ view: CaptureView, coordinator: ()) {
        view.service?.unregisterCaptureView(view, itemID: view.itemID)
    }

    final class CaptureView: NSView {
        weak var service: ExternalStatusItemService?
        let itemID: String

        init(service: ExternalStatusItemService, itemID: String) {
            self.service = service
            self.itemID = itemID
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil { service?.registerCaptureView(self, itemID: itemID) }
            else { service?.unregisterCaptureView(self, itemID: itemID) }
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}

@MainActor
private struct ExternalStatusItemDropDestination: NSViewRepresentable {
    let dropValidator: (String) -> Bool
    let onDrop: (String) -> Void

    func makeNSView(context: Context) -> ExternalStatusItemDropView {
        let view = ExternalStatusItemDropView()
        view.dropValidator = dropValidator
        view.onDrop = onDrop
        return view
    }

    func updateNSView(_ view: ExternalStatusItemDropView, context: Context) {
        view.dropValidator = dropValidator
        view.onDrop = onDrop
    }
}

@MainActor
private final class ExternalStatusItemDropView: NSView {
    var dropValidator: ((String) -> Bool)?
    var onDrop: ((String) -> Void)?
    private var isTargeted = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        registerForDraggedTypes([WindowsTrayIconControl.trayItemPasteboardType])
    }

    required init?(coder: NSCoder) { nil }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard acceptsDrop(from: sender) else { return [] }
        isTargeted = true
        needsDisplay = true
        return .move
    }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) {
        isTargeted = false
        needsDisplay = true
    }

    override func prepareForDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        acceptsDrop(from: sender)
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        guard acceptsDrop(from: sender), let itemID = draggedIdentifier(from: sender) else { return false }
        onDrop?(itemID)
        isTargeted = false
        needsDisplay = true
        return true
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard isTargeted else { return }
        NSColor.labelColor.withAlphaComponent(0.08).setFill()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 2, dy: 2), xRadius: 7, yRadius: 7).fill()
    }

    private func draggedIdentifier(from sender: any NSDraggingInfo) -> String? {
        sender.draggingPasteboard.string(forType: WindowsTrayIconControl.trayItemPasteboardType)
    }

    private func acceptsDrop(from sender: any NSDraggingInfo) -> Bool {
        guard let identifier = draggedIdentifier(from: sender) else { return false }
        return dropValidator?(identifier) ?? true
    }
}
