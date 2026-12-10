import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct TaskbarDragMotion {
    static let duration: TimeInterval = 0.167
    static let reorderFirstControlPoint = CGPoint(x: 0.55, y: 0.55)
    static let reorderSecondControlPoint = CGPoint(x: 0, y: 1)
    static let reorder = Animation.timingCurve(
        reorderFirstControlPoint.x,
        reorderFirstControlPoint.y,
        reorderSecondControlPoint.x,
        reorderSecondControlPoint.y,
        duration: duration
    )
    static let decoration = Animation.timingCurve(0, 0, 0, 1, duration: duration)
}

struct TaskbarDragReorderPolicy {
    static func iconCenter(
        pointerLocation: CGPoint,
        grabOffset: CGSize,
        horizontal: Bool,
        fixedCrossAxisPosition: CGFloat
    ) -> CGPoint {
        var center = CGPoint(
            x: pointerLocation.x + grabOffset.width,
            y: pointerLocation.y + grabOffset.height
        )
        if horizontal { center.y = fixedCrossAxisPosition }
        else { center.x = fixedCrossAxisPosition }
        return center
    }
}

private enum TaskbarDragCoordinateSpace {
    static let name = "WinTaskbar.AppItems"
}

private struct TaskbarItemFramePreferenceKey: PreferenceKey {
    static let defaultValue: [String: CGRect] = [:]

    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

private final class TaskbarDragGeometryState {
    var itemFrames: [String: CGRect] = [:]
}

private struct TaskbarDragPreviewContent {
    let item: TaskbarItem
    let icon: NSImage
}

private enum TaskbarTrayItem: Identifiable {
    case external(ExternalStatusItem)
    case system(SystemTrayItemID)

    var id: String {
        switch self {
        case let .external(item): item.id
        case let .system(item): item.rawValue
        }
    }
}

private final class TaskbarDragPreviewState: ObservableObject {
    @Published var content: TaskbarDragPreviewContent?
    @Published var center: CGPoint?
}

private struct TaskbarDragPreviewLayer<Content: View>: View {
    @ObservedObject var state: TaskbarDragPreviewState
    @ViewBuilder let content: (TaskbarDragPreviewContent) -> Content

    var body: some View {
        if let preview = state.content, let center = state.center {
            content(preview)
                .position(center)
                .allowsHitTesting(false)
        }
    }
}

struct TaskbarView: View {
    @ObservedObject var preferences: PreferencesStore
    @ObservedObject var apps: AppDiscoveryService
    let status: SystemStatusService
    @ObservedObject var externalStatusItems: ExternalStatusItemService
    @ObservedObject var actions: AppActions
    @ObservedObject var dockBadges: DockBadgeService
    let windowActivator: WindowActivationService
    let windowsService: WindowsService
    let windowPeekController: WindowPeekController
    @ObservedObject var windowPreviewPanelController: WindowPreviewPanelController
    @ObservedObject var taskbarJumpListController: TaskbarJumpListController
    @ObservedObject var startButtonContextMenuController: TaskbarJumpListController
    @ObservedObject var startButtonPowerMenuController: TaskbarJumpListController
    @ObservedObject var quickSettingsPanelController: QuickSettingsPanelController
    @ObservedObject var inputSourcePanelController: InputSourcePanelController
    @ObservedObject var clockCalendarPanelController: ClockCalendarPanelController
    @ObservedObject var externalStatusOverflowPanelController: ExternalStatusOverflowPanelController
    let shortcutEditorController: ShortcutEditorController
    @ObservedObject var recentDocuments: RecentDocumentsService
    let screen: NSScreen
    let showTaskbarContextMenu: @MainActor (CGPoint, NSWindow) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var dragGeometry = TaskbarDragGeometryState()
    @State private var dragPreviewState = TaskbarDragPreviewState()
    @State private var taskbarOrderRevision = 0
    @State private var dragGrabOffset = CGSize.zero
    @State private var dragFixedCrossAxisPosition: CGFloat?
    @ObservedObject private var trayDragSession = WindowsTrayDragSessionState.shared

    var body: some View {
        GeometryReader { geometry in
            let horizontal = preferences.position.isHorizontal
            let _ = taskbarOrderRevision
            let items = apps.taskbarItems(
                pinnedBundleIDs: preferences.pinnedBundleIDs,
                badges: preferences.showBadgesOnTaskbarApps ? dockBadges.badges : [:],
                showFinder: preferences.showFinder,
                showWindowlessApps: preferences.showWindowlessApps
            )
            let capacity = visibleCapacity(length: horizontal ? geometry.size.width : geometry.size.height)
            let visible = Array(items.prefix(capacity))
            let overflow = Array(items.dropFirst(capacity))

            Group {
                if horizontal {
                    HStack(spacing: TaskbarItemGeometry.itemSpacing) {
                        if showsStartButtonAtLeadingEdge { startButton }
                        itemButtons(visible, horizontal: true)
                        if !overflow.isEmpty { overflowButton(overflow) }
                        Spacer(minLength: 8)
                        if showsStartButtonBeforeTray { startButton }
                        tray
                        if showsStartButtonAtOppositeEnd { startButton }
                    }
                    .padding(.horizontal, StartMenuGeometry.screenEdgeInset)
                    .frame(height: max(0, geometry.size.height - 0.5))
                } else {
                    VStack(spacing: TaskbarItemGeometry.itemSpacing) {
                        if showsStartButtonAtLeadingEdge { startButton }
                        itemButtons(visible, horizontal: false)
                        if !overflow.isEmpty { overflowButton(overflow) }
                        Spacer(minLength: 8)
                        if showsStartButtonBeforeTray { startButton }
                        tray
                        if showsStartButtonAtOppositeEnd { startButton }
                    }
                    .padding(.vertical, StartMenuGeometry.screenEdgeInset)
                    .frame(width: max(0, geometry.size.width - 0.5))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: contentAlignment)
            .background {
                panelBackground
                    .overlay {
                        TaskbarEmptyAreaContextClickAnchor(
                            onContextClick: showTaskbarContextMenu
                        )
                    }
            }
            .preferredColorScheme(preferredColorScheme)
            .coordinateSpace(name: TaskbarDragCoordinateSpace.name)
            .onPreferenceChange(TaskbarItemFramePreferenceKey.self) { dragGeometry.itemFrames = $0 }
            .overlay(alignment: .topLeading) {
                TaskbarDragPreviewLayer(state: dragPreviewState) { preview in
                    dragPreview(for: preview.item, icon: preview.icon)
                }
            }
            .overlay(alignment: horizontal ? .trailing : .bottom) {
                if preferences.showDesktopEnabled {
                    showDesktopStrip(horizontal: horizontal)
                }
            }
            .dropDestination(for: URL.self) { urls, _ in
                var accepted = false
                for url in urls where url.pathExtension.lowercased() == "app" {
                    if let bundleID = Bundle(url: url)?.bundleIdentifier {
                        preferences.pin(bundleID)
                        accepted = true
                    }
                }
                return accepted
            }
        }
    }

    private var startButton: some View {
        Button {
            dismissStartButtonContextMenus()
            actions.toggleStartMenu(on: screen)
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "square.grid.2x2")
                    .font(.system(size: itemGeometry.cellSize * 0.52, weight: .medium))
                if !preferences.startButtonLabel.isEmpty {
                    Text(LocalizedStringKey(preferences.startButtonLabel))
                        .font(.system(size: 12, weight: .medium))
                }
            }
            .frame(minWidth: itemGeometry.cellSize, minHeight: itemGeometry.cellSize)
            .contentShape(Rectangle())
        }
        .buttonStyle(TaskbarButtonStyle())
        .background {
            WindowsTaskbarTooltipRegion(
                title: NSLocalizedString("Open menu", comment: ""),
                taskbarPosition: preferences.position
            )
        }
        .accessibilityLabel("Open menu")
        .overlay {
            TaskbarContextClickAnchor { anchorView in
                actions.toggleQuickLinkMenu(on: anchorView.window?.screen ?? screen)
            }
        }
    }

    private func dismissStartButtonContextMenus() {
        startButtonPowerMenuController.dismiss()
        startButtonContextMenuController.dismiss()
    }

    @ViewBuilder
    private func itemButtons(_ items: [TaskbarItem], horizontal: Bool) -> some View {
        if horizontal {
            HStack(spacing: TaskbarItemGeometry.itemSpacing) {
                ForEach(items) { itemButton($0) }
            }
            .frame(maxHeight: .infinity)
            .animation(
                reduceMotion ? nil : TaskbarDragMotion.reorder,
                value: items.map(\.bundleIdentifier)
            )
        } else {
            VStack(spacing: TaskbarItemGeometry.itemSpacing) {
                ForEach(items) { itemButton($0) }
            }
            .frame(maxWidth: .infinity)
            .animation(
                reduceMotion ? nil : TaskbarDragMotion.reorder,
                value: items.map(\.bundleIdentifier)
            )
        }
    }

    private func itemButton(_ item: TaskbarItem) -> some View {
        let previewOwnerID = WindowPreviewOwnerID(
            displayID: displayID,
            bundleIdentifier: item.bundleIdentifier
        )
        return TaskbarAppButton(
            item: item,
            previewOwnerID: previewOwnerID,
            preferences: preferences,
            apps: apps,
            dockBadges: dockBadges,
            windowActivator: windowActivator,
            windowsService: windowsService,
            windowPeekController: windowPeekController,
            windowPreviewPanelController: windowPreviewPanelController,
            taskbarJumpListController: taskbarJumpListController,
            shortcutEditorController: shortcutEditorController,
            recentDocuments: recentDocuments,
            isTaskbarReordering: { dragPreviewState.content != nil },
            onReorderChanged: { updateReordering(item, value: $0) },
            onReorderEnded: { finishReordering(item) },
            onHoveringApp: { hovering in
                if hovering { dismissStartButtonContextMenus() }
            }
        )
        .equatable()
        .background {
            GeometryReader { proxy in
                Color.clear.preference(
                    key: TaskbarItemFramePreferenceKey.self,
                    value: [
                        item.bundleIdentifier: proxy.frame(in: .named(TaskbarDragCoordinateSpace.name)),
                    ]
                )
            }
        }
    }

    private func updateReordering(_ item: TaskbarItem, value: DragGesture.Value) {
        if dragPreviewState.content == nil { beginReordering(item, value: value) }
        guard dragPreviewState.content?.item.bundleIdentifier == item.bundleIdentifier else { return }
        let draggedIconCenter = TaskbarDragReorderPolicy.iconCenter(
            pointerLocation: value.location,
            grabOffset: dragGrabOffset,
            horizontal: preferences.position.isHorizontal,
            fixedCrossAxisPosition: dragFixedCrossAxisPosition
                ?? (preferences.position.isHorizontal ? value.startLocation.y : value.startLocation.x)
        )
        dragPreviewState.center = draggedIconCenter
        updateReorderTarget(for: item, draggedIconCenter: draggedIconCenter)
    }

    private func beginReordering(_ item: TaskbarItem, value: DragGesture.Value) {
        dragPreviewState.content = TaskbarDragPreviewContent(item: item, icon: item.icon)
        if let frame = dragGeometry.itemFrames[item.bundleIdentifier] {
            dragGrabOffset = CGSize(
                width: frame.midX - value.startLocation.x,
                height: frame.midY - value.startLocation.y
            )
            dragFixedCrossAxisPosition = preferences.position.isHorizontal ? frame.midY : frame.midX
            dragPreviewState.center = CGPoint(x: frame.midX, y: frame.midY)
        } else {
            dragGrabOffset = .zero
            dragFixedCrossAxisPosition = preferences.position.isHorizontal
                ? value.startLocation.y
                : value.startLocation.x
            dragPreviewState.center = value.startLocation
        }
        taskbarJumpListController.dismiss()
        windowPreviewPanelController.dismissAll()
        windowPeekController.hideImmediately()
    }

    private func updateReorderTarget(for item: TaskbarItem, draggedIconCenter: CGPoint) {
        guard dragGeometry.itemFrames[item.bundleIdentifier]?.contains(draggedIconCenter) != true else { return }
        let taskbarBounds = dragGeometry.itemFrames.values.reduce(CGRect.null) { $0.union($1) }
            .insetBy(dx: -TaskbarItemGeometry.itemSpacing, dy: -TaskbarItemGeometry.itemSpacing)
        guard taskbarBounds.contains(draggedIconCenter),
              let target = dragGeometry.itemFrames
                .filter({ $0.key != item.bundleIdentifier })
                .min(by: { lhs, rhs in
                    if preferences.position.isHorizontal {
                        return abs(lhs.value.midX - draggedIconCenter.x)
                            < abs(rhs.value.midX - draggedIconCenter.x)
                    }
                    return abs(lhs.value.midY - draggedIconCenter.y)
                        < abs(rhs.value.midY - draggedIconCenter.y)
                }) else { return }
        let after = preferences.position.isHorizontal
            ? draggedIconCenter.x > target.value.midX
            : draggedIconCenter.y > target.value.midY
        let animation: Animation? = reduceMotion ? nil : TaskbarDragMotion.reorder
        withAnimation(animation) {
            guard apps.reorderTaskbarItem(
                item.bundleIdentifier,
                relativeTo: target.key,
                after: after
            ) else { return }
            taskbarOrderRevision &+= 1
        }
    }

    private func finishReordering(_ item: TaskbarItem) {
        guard dragPreviewState.content?.item.bundleIdentifier == item.bundleIdentifier else { return }
        preferences.alignPinnedOrder(to: apps.taskbarBundleOrder)
        let animation: Animation? = reduceMotion ? nil : TaskbarDragMotion.reorder
        guard let frame = dragGeometry.itemFrames[item.bundleIdentifier] else {
            clearReorderingState()
            return
        }
        withAnimation(animation) {
            dragPreviewState.center = CGPoint(x: frame.midX, y: frame.midY)
        }
        guard !reduceMotion else {
            clearReorderingState()
            return
        }
        Task { @MainActor in
            try? await Task.sleep(
                nanoseconds: UInt64((TaskbarDragMotion.duration + (1.0 / 60.0)) * 1_000_000_000)
            )
            guard dragPreviewState.content?.item.bundleIdentifier == item.bundleIdentifier else { return }
            clearReorderingState()
        }
    }

    private func clearReorderingState() {
        dragPreviewState.content = nil
        dragPreviewState.center = nil
        dragGrabOffset = .zero
        dragFixedCrossAxisPosition = nil
    }

    private func dragPreview(for item: TaskbarItem, icon: NSImage) -> some View {
        Image(nsImage: icon)
            .resizable()
            .interpolation(.high)
            .frame(width: itemGeometry.iconSize, height: itemGeometry.iconSize)
            .overlay(alignment: .topTrailing) {
                if let badge = item.badge {
                    Text(badge)
                        .font(.system(size: 8, weight: .bold))
                        .padding(3)
                        .background(Color.red)
                        .clipShape(Capsule())
                }
            }
    }

    private func overflowButton(_ items: [TaskbarItem]) -> some View {
        Menu {
            ForEach(items) { item in
                Button {
                    Task { @MainActor in
                        await windowActivator.activateOrMinimize(item, minimizeOnClick: preferences.minimizeOnTaskbarClick)
                    }
                } label: {
                    Label {
                        Text(item.name)
                    } icon: {
                        Image(nsImage: item.icon)
                    }
                }
            }
        } label: {
            Image(systemName: preferences.position.isHorizontal ? "chevron.up" : "chevron.right")
                .frame(width: itemGeometry.cellSize, height: itemGeometry.cellSize)
        }
        .menuStyle(.borderlessButton)
        .frame(width: itemGeometry.cellSize + 6)
        .background {
            WindowsTaskbarTooltipRegion(
                title: NSLocalizedString("More apps", comment: ""),
                taskbarPosition: preferences.position
            )
        }
        .accessibilityLabel("More apps")
    }

    @ViewBuilder
    private var tray: some View {
        if preferences.position.isHorizontal {
            HStack(spacing: 0) { trayContents }
                .animation(
                    reduceMotion ? nil : TaskbarDragMotion.reorder,
                    value: reorderableTrayItems.map(\.id)
                )
        } else {
            VStack(spacing: 0) { trayContents }
                .animation(
                    reduceMotion ? nil : TaskbarDragMotion.reorder,
                    value: reorderableTrayItems.map(\.id)
                )
        }
    }

    @ViewBuilder
    private var trayContents: some View {
        if ExternalStatusOverflowVisibilityPolicy.shouldShowButton(
            hiddenItemCount: externalStatusItems.items(on: screen, visibility: .hidden).count,
            isDragging: trayDragSession.draggedItemID != nil
        ) {
            ExternalStatusOverflowButton(
                service: externalStatusItems,
                panelController: externalStatusOverflowPanelController,
                screen: screen,
                position: preferences.position
            )
        }
        ForEach(reorderableTrayItems) { item in
            reorderableTrayItem(item)
        }
        if preferences.trayClockEnabled {
            ClockTrayView(
                panelController: clockCalendarPanelController,
                position: preferences.position,
                barHeight: CGFloat(preferences.barHeight),
                theme: preferences.theme,
                showsSeconds: preferences.trayClockShowsSeconds,
                formatConfiguration: preferences.dateTimeFormatConfiguration,
                additionalClocks: preferences.additionalClocks,
                screen: screen
            )
        }
    }

    private var reorderableTrayItems: [TaskbarTrayItem] {
        var items = externalStatusItems.items(on: screen).map(TaskbarTrayItem.external)
        if preferences.trayWifiEnabled { items.append(.system(.wifi)) }
        if preferences.trayVolumeEnabled { items.append(.system(.volume)) }
        if preferences.trayBatteryEnabled { items.append(.system(.battery)) }
        if preferences.trayInputSourceEnabled { items.append(.system(.inputSource)) }
        return externalStatusItems.orderedTrayItems(items, id: \TaskbarTrayItem.id)
    }

    @ViewBuilder
    private func reorderableTrayItem(_ item: TaskbarTrayItem) -> some View {
        switch item {
        case let .external(item):
            ExternalStatusItemButton(
                item: item,
                service: externalStatusItems,
                visibility: .visible,
                horizontal: preferences.position.isHorizontal,
                taskbarPosition: preferences.position,
                controlWidth: ExternalStatusItemsView.controlWidth(
                    for: item.image,
                    horizontal: preferences.position.isHorizontal
                ),
                onActivate: { externalStatusOverflowPanelController.dismiss() }
            )
        case .system(.wifi):
            WiFiTrayView(
                service: status,
                panelController: quickSettingsPanelController,
                actions: actions,
                position: preferences.position,
                barHeight: CGFloat(preferences.barHeight),
                screen: screen,
                dragConfiguration: trayDragConfiguration(for: .wifi)
            )
        case .system(.volume):
            VolumeTrayView(
                service: status,
                panelController: quickSettingsPanelController,
                actions: actions,
                position: preferences.position,
                barHeight: CGFloat(preferences.barHeight),
                screen: screen,
                dragConfiguration: trayDragConfiguration(for: .volume)
            )
        case .system(.battery):
            BatteryTrayView(
                service: status,
                panelController: quickSettingsPanelController,
                actions: actions,
                position: preferences.position,
                barHeight: CGFloat(preferences.barHeight),
                horizontal: preferences.position.isHorizontal,
                screen: screen,
                dragConfiguration: trayDragConfiguration(for: .battery)
            )
        case .system(.inputSource):
            InputSourceTrayView(
                service: status,
                panelController: inputSourcePanelController,
                position: preferences.position,
                barHeight: CGFloat(preferences.barHeight),
                screen: screen,
                dragConfiguration: trayDragConfiguration(for: .inputSource)
            )
        }
    }

    private func trayDragConfiguration(for item: SystemTrayItemID) -> TrayItemDragConfiguration {
        TrayItemDragConfiguration(
            identifier: item.rawValue,
            dropAxis: preferences.position.isHorizontal ? .horizontal : .vertical,
            onDrop: { sourceID, after in
                externalStatusItems.move(
                    itemID: sourceID,
                    relativeTo: item.rawValue,
                    after: after,
                    visibility: .visible
                )
            }
        )
    }

    private func visibleCapacity(length: CGFloat) -> Int {
        let itemLength = itemGeometry.cellSize + TaskbarItemGeometry.itemSpacing
        let visibleExternalItems = externalStatusItems.items(on: screen)
        let externalStatusItemLength = visibleExternalItems.reduce(CGFloat.zero) {
            $0 + (preferences.position.isHorizontal
                ? ExternalStatusItemsView.controlWidth(for: $1.image)
                : WindowsTrayIconMetrics.controlHeight)
        }
        let overflowButtonLength = externalStatusItems.allItems(on: screen).isEmpty
            ? 0
            : WindowsTrayIconMetrics.squareControlWidth
        let reserved: CGFloat = (preferences.position.isHorizontal ? 250 : 240)
            + externalStatusItemLength
            + overflowButtonLength
        return max(1, Int((length - reserved) / max(itemLength, 1)))
    }

    private var showsStartButtonAtLeadingEdge: Bool {
        if preferences.startButtonAtEnd { return false }
        return preferences.menuButtonPlacement == .standard
    }

    private var showsStartButtonBeforeTray: Bool {
        if preferences.startButtonAtEnd { return false }
        return preferences.menuButtonPlacement == .beforeTray
    }

    private var showsStartButtonAtOppositeEnd: Bool {
        preferences.startButtonAtEnd || preferences.menuButtonPlacement == .oppositeEnd
    }

    private func showDesktopStrip(horizontal: Bool) -> some View {
        WindowsTrayIconButton(
            title: NSLocalizedString("Show desktop", comment: ""),
            accessibilityLabel: NSLocalizedString("Show Desktop", comment: ""),
            taskbarPosition: preferences.position,
            visualStyle: .showDesktop(horizontal: horizontal),
            primaryAction: actions.showDesktop
        ) {
            Color.clear
        }
        .frame(
            width: horizontal ? WindowsTrayIconMetrics.showDesktopHitThickness : WindowsTrayIconMetrics.controlHeight,
            height: horizontal ? WindowsTrayIconMetrics.controlHeight : WindowsTrayIconMetrics.showDesktopHitThickness
        )
    }

    private var panelBackground: some View {
        Rectangle().fill(.ultraThinMaterial)
            .overlay {
                if let tint = Color(hex: preferences.panelTintHex) {
                    tint.opacity(preferences.transparencyEnabled ? max(0.08, 1 - preferences.panelOpacity) : 0.2)
                } else {
                    Color.black.opacity(preferences.transparencyEnabled ? max(0.04, 1 - preferences.panelOpacity) : 0.18)
                }
            }
    }

    private var preferredColorScheme: ColorScheme? {
        switch preferences.theme { case .automatic: nil; case .light: .light; case .dark: .dark }
    }

    private var contentAlignment: Alignment {
        switch preferences.position {
        case .bottom: .bottom
        case .top: .top
        case .left: .leading
        case .right: .trailing
        }
    }

    private var itemGeometry: TaskbarItemGeometry {
        .calculate(
            barHeight: preferences.barHeight,
            iconScale: preferences.iconScale,
            iconPadding: preferences.iconPadding
        )
    }

    private var displayID: CGDirectDisplayID {
        let key = NSDeviceDescriptionKey("NSScreenNumber")
        return (screen.deviceDescription[key] as? NSNumber)?.uint32Value ?? 0
    }

}

struct TaskbarItemGeometry: Equatable {
    static let itemSpacing: CGFloat = 4

    let cellSize: CGFloat
    let iconSize: CGFloat

    static func calculate(
        barHeight: CGFloat,
        iconScale: CGFloat,
        iconPadding: CGFloat
    ) -> TaskbarItemGeometry {
        let cellSize = min(barHeight - 2, 40 * iconScale)
        let iconInset = cellSize * iconPadding
        return TaskbarItemGeometry(
            cellSize: cellSize,
            iconSize: max(0, cellSize - (2 * iconInset))
        )
    }
}

struct RunningIndicatorLayout: Equatable {
    let width: CGFloat
    let height: CGFloat
    let opacity: Double
    let edgePadding: CGFloat

    static func underline(
        position: TaskbarPosition,
        cellSize: CGFloat,
        isActive: Bool,
        highlightStyle: HighlightStyle,
        requestsAttention: Bool = false
    ) -> RunningIndicatorLayout {
        let length = cellSize * (requestsAttention ? 0.75 : (isActive ? 0.60 : 0.35))
        return RunningIndicatorLayout(
            width: position.isHorizontal ? length : 2,
            height: position.isHorizontal ? 2 : length,
            opacity: isActive ? 1 : 0.7,
            edgePadding: highlightStyle == .windows ? 3 : -3
        )
    }

    static func dot(highlightStyle: HighlightStyle) -> RunningIndicatorLayout {
        RunningIndicatorLayout(
            width: 4,
            height: 4,
            opacity: 0.7,
            edgePadding: highlightStyle == .windows ? 3 : -2
        )
    }
}

struct WindowPreviewLayout {
    enum Axis: Equatable {
        case horizontal
        case vertical
    }

    static func axis(for position: TaskbarPosition) -> Axis {
        position.isHorizontal ? .horizontal : .vertical
    }
}

enum WindowPreviewHoverAction: Equatable {
    case present
    case scheduleDismissal
    case dismiss
}

struct WindowPreviewHoverPolicy {
    static func action(
        hovering: Bool,
        previewsEnabled: Bool,
        hasProcess: Bool,
        hasWindows: Bool = true
    ) -> WindowPreviewHoverAction {
        guard previewsEnabled, hasProcess, hasWindows else { return .dismiss }
        return hovering ? .present : .scheduleDismissal
    }
}

struct WindowPreviewClosePolicy {
    static func remainingWindows(afterClosing closedWindow: WindowInfo, in windows: [WindowInfo]) -> [WindowInfo] {
        windows.filter { $0.id != closedWindow.id }
    }
}

struct WindowPreviewThumbnailGeometry {
    static let height: CGFloat = 100
    static let fallbackSize = CGSize(width: 176, height: height)
    static let minimumContentWidth: CGFloat = 120

    static func thumbnailSize(for sourceSize: CGSize) -> CGSize {
        guard sourceSize.width > 0, sourceSize.height > 0 else { return fallbackSize }
        let width = sourceSize.width / sourceSize.height * height
        return CGSize(
            width: width.rounded(.down),
            height: height
        )
    }

    static func contentWidth(for sourceSize: CGSize) -> CGFloat {
        max(minimumContentWidth, thumbnailSize(for: sourceSize).width)
    }

    static func horizontalInset(for sourceSize: CGSize) -> CGFloat {
        (contentWidth(for: sourceSize) - thumbnailSize(for: sourceSize).width) / 2
    }
}

enum WindowPreviewMetrics {
    static let horizontalPadding: CGFloat = 8
    static let topPadding: CGFloat = 8
    static let bottomPadding: CGFloat = 6
    static let titleHeight: CGFloat = 24
    static let titleToThumbnailSpacing: CGFloat = 3
    static let closeControlSize: CGFloat = 24
    static let emptySize = CGSize(width: 160, height: 48)
}

struct WindowPreviewContentGeometry {
    static func itemSize(for window: WindowInfo) -> CGSize {
        let thumbnailSize = WindowPreviewThumbnailGeometry.thumbnailSize(for: window.frame.size)
        return CGSize(
            width: WindowPreviewThumbnailGeometry.contentWidth(for: window.frame.size)
                + (2 * WindowPreviewMetrics.horizontalPadding),
            height: WindowPreviewMetrics.topPadding
                + WindowPreviewMetrics.titleHeight
                + WindowPreviewMetrics.titleToThumbnailSpacing
                + thumbnailSize.height
                + WindowPreviewMetrics.bottomPadding
        )
    }

    static func contentSize(windows: [WindowInfo], position: TaskbarPosition) -> CGSize {
        let sizes = windows.prefix(6).map(itemSize)
        guard !sizes.isEmpty else { return WindowPreviewMetrics.emptySize }
        if WindowPreviewLayout.axis(for: position) == .horizontal {
            return CGSize(
                width: sizes.reduce(0) { $0 + $1.width },
                height: sizes.map(\.height).max() ?? 0
            )
        }
        return CGSize(
            width: sizes.map(\.width).max() ?? 0,
            height: sizes.reduce(0) { $0 + $1.height }
        )
    }
}

private struct TaskbarAppButton: View, @MainActor Equatable {
    let item: TaskbarItem
    let previewOwnerID: WindowPreviewOwnerID
    @ObservedObject var preferences: PreferencesStore
    let apps: AppDiscoveryService
    @ObservedObject var dockBadges: DockBadgeService
    let windowActivator: WindowActivationService
    let windowsService: WindowsService
    let windowPeekController: WindowPeekController
    @ObservedObject var windowPreviewPanelController: WindowPreviewPanelController
    let taskbarJumpListController: TaskbarJumpListController
    let shortcutEditorController: ShortcutEditorController
    let recentDocuments: RecentDocumentsService
    let isTaskbarReordering: () -> Bool
    let onReorderChanged: (DragGesture.Value) -> Void
    let onReorderEnded: () -> Void
    let onHoveringApp: (Bool) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovering = false
    @State private var isBeingDragged = false
    @State private var previewWindows: [WindowInfo] = []
    @State private var attentionPulse = false
    @State private var attentionTask: Task<Void, Never>?
    @State private var transitionAnchor: TaskbarTransitionAnchorView?
    @State private var activationTask: Task<Void, Never>?
    @State private var previewPrefetchTask: Task<Void, Never>?

    static func == (lhs: TaskbarAppButton, rhs: TaskbarAppButton) -> Bool {
        lhs.item == rhs.item
            && lhs.previewOwnerID == rhs.previewOwnerID
            && lhs.preferences === rhs.preferences
            && lhs.apps === rhs.apps
            && lhs.dockBadges === rhs.dockBadges
            && lhs.windowActivator === rhs.windowActivator
            && lhs.windowsService === rhs.windowsService
            && lhs.windowPeekController === rhs.windowPeekController
            && lhs.windowPreviewPanelController === rhs.windowPreviewPanelController
            && lhs.taskbarJumpListController === rhs.taskbarJumpListController
            && lhs.shortcutEditorController === rhs.shortcutEditorController
            && lhs.recentDocuments === rhs.recentDocuments
    }

    var body: some View {
        Button {
            guard !isTaskbarReordering() else { return }
            dockBadges.acknowledge(item.bundleIdentifier)
            activationTask?.cancel()
            let requestID = windowActivator.beginActivationRequest()
            activationTask = Task { @MainActor in
                let windows: [WindowInfo]
                if let pid = item.processIdentifier {
                    windows = await windowsService.windows(forPID: pid)
                } else {
                    windows = []
                }
                guard !Task.isCancelled, !isTaskbarReordering(),
                      windowActivator.isCurrentActivationRequest(requestID) else { return }
                if !windows.isEmpty != item.hasWindows {
                    apps.requestWindowPresenceRefresh()
                }
                if TaskbarAppPrimaryClickPolicy.showsPreviewsImmediately(
                    windowCount: windows.count, previewsEnabled: preferences.windowPreviewsEnabled
                ) {
                    previewWindows = windows
                    taskbarJumpListController.dismiss()
                    windowPeekController.hideImmediately()
                    windowPreviewPanelController.pin(ownerID: previewOwnerID)
                    return
                }
                await windowActivator.activateOrMinimize(
                    item,
                    windows: windows,
                    requestID: requestID,
                    minimizeOnClick: preferences.minimizeOnTaskbarClick,
                    targetFrame: transitionAnchor?.screenFrame,
                    reduceMotion: reduceMotion,
                    disableAnimationWhenRemote: preferences.disableMinimizeAnimationDuringRemoteSession
                )
            }
        } label: {
            appIconCell
            .opacity(isBeingDragged ? 0 : 1)
            .background {
                appBackground
                    .opacity(isBeingDragged ? 0 : 1)
                    .animation(dragDecorationAnimation, value: isBeingDragged)
            }
            .overlay {
                if preferences.activeIndicator == .border && item.isActive {
                    RoundedRectangle(cornerRadius: 6)
                        .stroke(Color.accentColor, lineWidth: 1)
                        .opacity(isBeingDragged ? 0 : 1)
                        .animation(dragDecorationAnimation, value: isBeingDragged)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(TaskbarButtonStyle(contentPadding: 0, suppressPressFeedback: isBeingDragged))
        .overlay(alignment: indicatorAlignment) {
            if preferences.showRunningIndicators && !preferences.showAppLabels {
                runningIndicator
                    .scaleEffect(
                        x: preferences.position.isHorizontal && isBeingDragged ? 0 : 1,
                        y: preferences.position.isHorizontal || !isBeingDragged ? 1 : 0
                    )
                    .opacity(isBeingDragged ? 0 : 1)
                    .animation(dragDecorationAnimation, value: isBeingDragged)
                    .allowsHitTesting(false)
            }
        }
        .simultaneousGesture(reorderGesture)
        .overlay {
            TaskbarContextClickAnchor { anchorView in
                showJumpList(relativeTo: anchorView)
            }
        }
        .accessibilityLabel(item.name)
        .onChange(of: attentionState?.pulseGeneration ?? 0) { generation in
            if generation > 0 { startAttentionPulse() }
        }
        .onChange(of: attentionState != nil) { highlighted in
            if !highlighted { stopAttentionPulse() }
        }
        .onChange(of: item.hasWindows) { hasWindows in
            if !hasWindows {
                previewPrefetchTask?.cancel()
                previewPrefetchTask = nil
                previewWindows = []
                windowPreviewPanelController.dismiss(ownerID: previewOwnerID)
                windowPeekController.hideImmediately()
            }
        }
        .onDisappear {
            activationTask?.cancel()
            activationTask = nil
            previewPrefetchTask?.cancel()
            previewPrefetchTask = nil
            stopAttentionPulse()
            windowPreviewPanelController.dismiss(ownerID: previewOwnerID)
            windowPeekController.hideImmediately()
        }
        .onHover(perform: handlePreviewHover)
        .task(id: windowPreviewPanelController.activeOwnerID == previewOwnerID ? item.processIdentifier : nil) {
            guard windowPreviewPanelController.activeOwnerID == previewOwnerID,
                  item.hasWindows,
                  let pid = item.processIdentifier else { return }
            if previewWindows.isEmpty { previewWindows = windowsService.cachedWindows(forPID: pid) }
            let windows = await windowsService.windows(forPID: pid)
            guard !Task.isCancelled,
                  windowPreviewPanelController.activeOwnerID == previewOwnerID else { return }
            if windows.isEmpty {
                previewWindows = []
                windowPreviewPanelController.dismiss(ownerID: previewOwnerID)
                windowPeekController.hideImmediately()
                apps.requestWindowPresenceRefresh()
                return
            }
            if previewWindows != windows { previewWindows = windows }
        }
        .background {
            ZStack {
                TaskbarTransitionAnchor { anchor in
                    if transitionAnchor !== anchor { transitionAnchor = anchor }
                }
                if item.processIdentifier != nil {
                    WindowPreviewPanelPresenter(
                        isPresented: windowPreviewPanelController.activeOwnerID == previewOwnerID
                            && !previewWindows.isEmpty,
                        ownerID: previewOwnerID,
                        position: preferences.position,
                        contentSize: WindowPreviewContentGeometry.contentSize(
                            windows: previewWindows,
                            position: preferences.position
                        ),
                        animatesTransition: !reduceMotion,
                        controller: windowPreviewPanelController
                    ) {
                        WindowPreviewPopover(
                            windows: previewWindows,
                            position: preferences.position,
                            service: windowsService,
                            windowPeekController: windowPeekController,
                            onRefresh: { windows in
                                if previewWindows != windows { previewWindows = windows }
                            },
                            onSelect: {
                                windowActivator.raise(window: $0)
                                windowPreviewPanelController.dismiss(ownerID: previewOwnerID)
                            },
                            onClose: {
                                windowPeekController.hideImmediately()
                                closePreviewWindow($0)
                            }
                        )
                        .onHover(perform: handlePreviewPopoverHover)
                    }
                }
            }
        }
    }

    private var reorderGesture: some Gesture {
        DragGesture(minimumDistance: 5, coordinateSpace: .named(TaskbarDragCoordinateSpace.name))
            .onChanged { value in
                if !isBeingDragged { isBeingDragged = true }
                onReorderChanged(value)
            }
            .onEnded { _ in
                onReorderEnded()
                guard !reduceMotion else {
                    isBeingDragged = false
                    return
                }
                Task { @MainActor in
                    try? await Task.sleep(
                        nanoseconds: UInt64(TaskbarDragMotion.duration * 1_000_000_000)
                    )
                    isBeingDragged = false
                }
            }
    }

    private func showJumpList(relativeTo anchorView: NSView) {
        windowPreviewPanelController.dismissAll()
        windowPeekController.hideImmediately()

        activationTask?.cancel()
        windowActivator.beginActivationRequest()
        let windows = item.processIdentifier.map(windowsService.cachedWindows(forPID:)) ?? []
        let shortcuts = preferences.showShortcutsInMenu
            ? preferences.pinnedShortcuts[item.bundleIdentifier] ?? []
            : []
        let recent = preferences.showRecentInMenu
            ? recentDocuments.recentDocuments(forBundleID: item.bundleIdentifier)
            : []
        let contentSize = TaskbarJumpListMetrics.contentSize(
            shortcutCount: shortcuts.count,
            recentCount: recent.count,
            isRunning: item.isRunning
        )
        let rootView = TaskbarJumpListWindowLoader(
            pid: item.processIdentifier, service: windowsService, initialWindows: windows
        ) { windows in
            let model = TaskbarJumpListModel(
                shortcuts: shortcuts, recentDocuments: recent, isPinned: item.isPinned, windowCount: windows.count
            )
            TaskbarJumpListView(
                item: item,
                model: model,
                onOpenApp: {
                    taskbarJumpListController.dismiss()
                    windowActivator.openNewWindow(item)
                },
                onOpenShortcut: { shortcut in
                    taskbarJumpListController.dismiss()
                    if let url = shortcut.url { NSWorkspace.shared.open(url) }
                },
                onOpenRecent: { document in
                    taskbarJumpListController.dismiss()
                    recentDocuments.open(document, with: item)
                },
                onManageShortcuts: {
                    taskbarJumpListController.dismiss()
                    shortcutEditorController.present(
                        bundleID: item.bundleIdentifier,
                        appName: item.name
                    )
                },
                onShowInFinder: {
                    taskbarJumpListController.dismiss()
                    apps.showInFinder(item)
                },
                onTogglePin: {
                    taskbarJumpListController.dismiss()
                    if item.isPinned { preferences.unpin(item.bundleIdentifier) }
                    else { preferences.pin(item.bundleIdentifier) }
                },
                onClose: {
                    taskbarJumpListController.dismiss()
                    for window in windows { windowActivator.close(window: window) }
                    apps.scheduleWindowPresenceRefresh()
                },
                onQuit: {
                    taskbarJumpListController.dismiss()
                    apps.quit(item)
                }
            )
        }
        .id(UUID())
        .frame(width: contentSize.width, height: contentSize.height)

        taskbarJumpListController.show(
            rootView: AnyView(rootView),
            contentSize: contentSize,
            relativeTo: anchorView,
            position: preferences.position
        )
    }

    private func handlePreviewHover(_ hovering: Bool) {
        onHoveringApp(hovering)
        if isTaskbarReordering() {
            isHovering = false
            windowPreviewPanelController.dismiss(ownerID: previewOwnerID)
            windowPeekController.hideImmediately()
            return
        }
        if TaskbarJumpListInteractionPolicy.shouldDismissMenuOnAppHover(hovering: hovering) {
            taskbarJumpListController.dismiss()
        }
        isHovering = hovering

        switch WindowPreviewHoverPolicy.action(
            hovering: hovering,
            previewsEnabled: preferences.windowPreviewsEnabled,
            hasProcess: item.processIdentifier != nil,
            hasWindows: item.hasWindows
        ) {
        case .dismiss:
            previewPrefetchTask?.cancel()
            previewPrefetchTask = nil
            windowPreviewPanelController.dismiss(ownerID: previewOwnerID)
        case .present:
            prefetchPreviewWindowsIfNeeded()
            if windowPreviewPanelController.activeOwnerID != previewOwnerID {
                windowPeekController.hideImmediately()
            }
            windowPreviewPanelController.activate(ownerID: previewOwnerID)
        case .scheduleDismissal:
            previewPrefetchTask?.cancel()
            previewPrefetchTask = nil
            schedulePreviewClose()
        }
    }

    private func prefetchPreviewWindowsIfNeeded() {
        guard item.hasWindows, let pid = item.processIdentifier else { return }
        let cached = windowsService.cachedWindows(forPID: pid)
        if previewWindows.isEmpty, !cached.isEmpty {
            previewWindows = cached
        }
        previewPrefetchTask?.cancel()
        previewPrefetchTask = Task { @MainActor in
            let windows = await windowsService.windows(forPID: pid)
            guard !Task.isCancelled else { return }
            previewPrefetchTask = nil
            if windows.isEmpty {
                previewWindows = []
                windowPreviewPanelController.dismiss(ownerID: previewOwnerID)
                windowPeekController.hideImmediately()
                apps.requestWindowPresenceRefresh()
                return
            }
            if previewWindows != windows {
                previewWindows = windows
            }
        }
    }

    private func handlePreviewPopoverHover(_ hovering: Bool) {
        if hovering {
            windowPreviewPanelController.cancelDismissal(ownerID: previewOwnerID)
        } else {
            schedulePreviewClose()
        }
    }

    private func schedulePreviewClose() {
        windowPreviewPanelController.scheduleDismissal(ownerID: previewOwnerID) {
            windowPeekController.hide()
        }
    }

    private func closePreviewWindow(_ window: WindowInfo) {
        guard windowActivator.close(window: window) else { return }
        let remainingWindows = WindowPreviewClosePolicy.remainingWindows(
            afterClosing: window,
            in: previewWindows
        )
        guard !remainingWindows.isEmpty else {
            previewWindows = []
            windowPreviewPanelController.dismiss(ownerID: previewOwnerID)
            apps.scheduleWindowPresenceRefresh()
            return
        }
        previewWindows = remainingWindows
        windowPreviewPanelController.cancelDismissal(ownerID: previewOwnerID)
    }

    private var dragDecorationAnimation: Animation? {
        reduceMotion ? nil : TaskbarDragMotion.decoration
    }

    @ViewBuilder
    private var appBackground: some View {
        ZStack {
            if preferences.activeIndicator == .background && item.isActive {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color.accentColor.opacity(0.22))
            } else if isHovering {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color.white.opacity(0.08))
            }
            if attentionState != nil {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(attentionBackgroundColor.opacity(attentionPulse ? 0.48 : 0.36))
                    .padding(preferences.position.isHorizontal ? .horizontal : .vertical, -2)
                    .padding(preferences.position.isHorizontal ? .vertical : .horizontal, -1)
            }
        }
    }

    private var attentionBackgroundColor: Color {
        Color(red: 0.72, green: 0.31, blue: 0.40)
    }

    private var attentionAccentColor: Color {
        Color(red: 0.90, green: 0.43, blue: 0.52)
    }

    private var attentionState: TaskbarAttentionState? {
        guard preferences.showFlashingOnTaskbarApps else { return nil }
        return dockBadges.attentionStates[item.bundleIdentifier]
    }

    private func startAttentionPulse() {
        attentionTask?.cancel()
        guard !reduceMotion else {
            attentionPulse = false
            return
        }
        attentionTask = Task { @MainActor in
            for _ in 0..<2 {
                guard !Task.isCancelled else { return }
                withAnimation(.easeInOut(duration: 0.22)) { attentionPulse = true }
                try? await Task.sleep(for: .milliseconds(220))
                guard !Task.isCancelled else { return }
                withAnimation(.easeOut(duration: 0.32)) { attentionPulse = false }
                try? await Task.sleep(for: .milliseconds(320))
            }
            attentionTask = nil
        }
    }

    private func stopAttentionPulse() {
        attentionTask?.cancel()
        attentionTask = nil
        attentionPulse = false
    }

    @ViewBuilder
    private var appIconCell: some View {
        let geometry = TaskbarItemGeometry.calculate(
            barHeight: preferences.barHeight,
            iconScale: preferences.iconScale,
            iconPadding: preferences.iconPadding
        )
        let content = VStack(spacing: 1) {
            Image(nsImage: item.icon).resizable().interpolation(.high)
                .frame(width: geometry.iconSize, height: geometry.iconSize)
                .overlay(alignment: .topTrailing) {
                    if let badge = item.badge {
                        Text(badge).font(.system(size: 8, weight: .bold)).padding(3).background(Color.red).clipShape(Capsule())
                    }
                }
            if preferences.showAppLabels {
                Text(item.name).font(.system(size: 9)).lineLimit(1).frame(maxWidth: geometry.cellSize + 18)
            }
        }
        .contentShape(Rectangle())

        if preferences.highlightStyle == .windows && preferences.position.isHorizontal {
            content
                .frame(width: geometry.cellSize)
                .frame(maxHeight: .infinity)
        } else if preferences.highlightStyle == .windows {
            content
                .frame(height: geometry.cellSize)
                .frame(maxWidth: .infinity)
        } else {
            content.frame(width: geometry.cellSize, height: geometry.cellSize)
        }
    }

    @ViewBuilder
    private var runningIndicator: some View {
        if item.hasWindows {
            if preferences.activeIndicator == .underline {
                let layout = RunningIndicatorLayout.underline(
                    position: preferences.position,
                    cellSize: TaskbarItemGeometry.calculate(
                        barHeight: preferences.barHeight,
                        iconScale: preferences.iconScale,
                        iconPadding: preferences.iconPadding
                    ).cellSize,
                    isActive: item.isActive,
                    highlightStyle: preferences.highlightStyle,
                    requestsAttention: attentionState != nil
                )
                RoundedRectangle(cornerRadius: 1, style: .continuous)
                    .fill(runningIndicatorColor)
                    .frame(width: layout.width, height: layout.height)
                    .opacity(attentionState == nil ? layout.opacity : 1)
                    .padding(indicatorEdge, layout.edgePadding)
            } else if !item.isActive {
                let layout = RunningIndicatorLayout.dot(highlightStyle: preferences.highlightStyle)
                Circle()
                    .fill(runningIndicatorColor)
                    .frame(width: layout.width, height: layout.height)
                    .opacity(attentionState == nil ? layout.opacity : 1)
                    .padding(indicatorEdge, layout.edgePadding)
            }
        }
    }

    private var runningIndicatorColor: Color {
        if attentionState != nil { return attentionAccentColor }
        return item.isActive ? Color.accentColor : Color.secondary
    }

    private var indicatorAlignment: Alignment {
        switch preferences.position {
        case .bottom: .bottom
        case .top: .top
        case .left: .leading
        case .right: .trailing
        }
    }

    private var indicatorEdge: Edge.Set {
        switch preferences.position {
        case .bottom: .bottom
        case .top: .top
        case .left: .leading
        case .right: .trailing
        }
    }
}

private struct TaskbarJumpListWindowLoader<Content: View>: View {
    let pid: pid_t?
    let service: WindowsService
    let initialWindows: [WindowInfo]
    @ViewBuilder let content: ([WindowInfo]) -> Content
    @State private var windows: [WindowInfo]?

    var body: some View {
        content(windows ?? initialWindows)
            .task(id: pid) {
                guard let pid else { return }
                let refreshed = await service.windows(forPID: pid)
                guard !Task.isCancelled else { return }
                windows = refreshed
            }
    }
}

private struct WindowPreviewPopover: View {
    let windows: [WindowInfo]
    let position: TaskbarPosition
    let service: WindowsService
    let windowPeekController: WindowPeekController
    let onRefresh: ([WindowInfo]) -> Void
    let onSelect: (WindowInfo) -> Void
    let onClose: (WindowInfo) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var liveSnapshots: [CGWindowID: WindowLiveSnapshot] = [:]
    @State private var reportedFrames: [CGWindowID: CGRect] = [:]

    @ViewBuilder
    var body: some View {
        Group {
            if windows.isEmpty {
                Text("No open windows")
                    .foregroundStyle(.secondary)
                    .frame(width: WindowPreviewMetrics.emptySize.width, height: WindowPreviewMetrics.emptySize.height)
            } else if WindowPreviewLayout.axis(for: position) == .horizontal {
                HStack(alignment: .top, spacing: 0) {
                    ForEach(windows.prefix(6)) { window in
                        previewButton(for: window)
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(windows.prefix(6)) { window in
                        previewButton(for: window)
                    }
                }
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: windows.map(\.id))
        .onReceive(service.captureService.updates) { update in
            apply(update: update)
        }
        .task(id: windows.map(\.windowID)) {
            await refreshLiveSnapshots()
        }
    }

    private func previewButton(for window: WindowInfo) -> some View {
        WindowPreviewButton(
            window: window,
            liveSnapshot: liveSnapshots[window.windowID],
            service: service,
            windowPeekController: windowPeekController,
            action: { onSelect(window) },
            closeAction: { onClose(window) }
        )
    }

    private func refreshLiveSnapshots() async {
        let capturedWindows = Array(windows.prefix(6))
        let captureService = service.captureService
        let clock = ContinuousClock()
        while !Task.isCancelled {
            let deadline = clock.now.advanced(by: .nanoseconds(Int64(WindowLiveCaptureCadence.thumbnailIntervalNanoseconds)))
            let worker = Task.detached(priority: .userInitiated) {
                for window in capturedWindows {
                    guard !Task.isCancelled else { break }
                    _ = await captureService.capture(
                        for: window,
                        imageOptions: [.boundsIgnoreFraming, .nominalResolution]
                    )
                }
            }
            await withTaskCancellationHandler {
                await worker.value
            } onCancel: {
                worker.cancel()
            }
            guard !Task.isCancelled else { return }

            for window in capturedWindows {
                if let update = captureService.cachedUpdate(for: window) { apply(update: update) }
            }

            if clock.now < deadline {
                try? await clock.sleep(until: deadline)
            }
        }
    }

    private func apply(update: WindowCaptureUpdate) {
        let windowID = update.snapshot.windowID
        guard windows.prefix(6).contains(where: { $0.windowID == windowID && $0.ownerPID == update.ownerPID }),
              liveSnapshots[windowID]?.image !== update.snapshot.image else { return }
        let visibleWindowIDs = Set(windows.prefix(6).map(\.windowID))
        var updatedSnapshots = liveSnapshots.filter { visibleWindowIDs.contains($0.key) }
        updatedSnapshots[windowID] = update.snapshot
        liveSnapshots = updatedSnapshots
        let frames = updatedSnapshots.mapValues(\.frame)
        if frames != reportedFrames {
            reportedFrames = frames
            let refreshedWindows = windows.map { window in
                guard let frame = frames[window.windowID], frame != window.frame else { return window }
                return WindowInfo(
                    windowID: window.windowID, title: window.title, ownerPID: window.ownerPID,
                    frame: frame, isMinimized: window.isMinimized
                )
            }
            if refreshedWindows != windows { onRefresh(refreshedWindows) }
        }
    }
}

private struct WindowPreviewButton: View {
    let window: WindowInfo
    let liveSnapshot: WindowLiveSnapshot?
    let service: WindowsService
    let windowPeekController: WindowPeekController
    let action: () -> Void
    let closeAction: () -> Void
    @State private var isHovering = false
    @State private var isCloseHovering = false

    private var thumbnailSize: CGSize {
        WindowPreviewThumbnailGeometry.thumbnailSize(for: displayedWindow.frame.size)
    }

    private var contentWidth: CGFloat {
        WindowPreviewThumbnailGeometry.contentWidth(for: displayedWindow.frame.size)
    }

    private var displayedWindow: WindowInfo {
        guard let liveSnapshot else { return window }
        return WindowInfo(
            windowID: window.windowID,
            title: window.title,
            ownerPID: window.ownerPID,
            frame: liveSnapshot.frame,
            isMinimized: window.isMinimized
        )
    }

    var body: some View {
        ZStack {
            Button {
                windowPeekController.hideImmediately()
                action()
            } label: {
                VStack(alignment: .leading, spacing: WindowPreviewMetrics.titleToThumbnailSpacing) {
                    HStack(spacing: 6) {
                        appIcon
                        Text(window.title)
                            .lineLimit(1)
                            .help(window.title)
                        Spacer(minLength: 0)
                        Color.clear.frame(
                            width: WindowPreviewMetrics.closeControlSize,
                            height: WindowPreviewMetrics.titleHeight
                        )
                    }
                    thumbnail
                        .padding(
                            .horizontal,
                            WindowPreviewThumbnailGeometry.horizontalInset(for: displayedWindow.frame.size)
                        )
                }
                .frame(width: contentWidth, alignment: .topLeading)
                .padding(.horizontal, WindowPreviewMetrics.horizontalPadding)
                .padding(.top, WindowPreviewMetrics.topPadding)
                .padding(.bottom, WindowPreviewMetrics.bottomPadding)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .overlay(alignment: .topTrailing) {
            if isHovering {
                Button(action: closeAction) {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .medium))
                        .frame(
                            width: WindowPreviewMetrics.closeControlSize,
                            height: WindowPreviewMetrics.closeControlSize
                        )
                        .background {
                            RoundedRectangle(cornerRadius: 3, style: .continuous)
                                .fill(isCloseHovering ? Color.red.opacity(0.85) : Color.clear)
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.trailing, WindowPreviewMetrics.horizontalPadding)
                .padding(.top, WindowPreviewMetrics.topPadding)
                .onHover { isCloseHovering = $0 }
                .help("Close")
            }
        }
        .background(Color.white.opacity(isHovering ? 0.055 : 0))
        .contentShape(Rectangle())
        .onHover { hovering in
            isHovering = hovering
            if !hovering { isCloseHovering = false }
            if hovering {
                windowPeekController.show(window: displayedWindow)
            } else {
                windowPeekController.scheduleHide()
            }
        }
        .onDisappear {
            if isHovering { windowPeekController.hideImmediately() }
        }
    }

    private var appIcon: some View {
        Group {
            if let icon = NSRunningApplication(processIdentifier: window.ownerPID)?.icon {
                Image(nsImage: icon).resizable().scaledToFit()
            } else {
                Image(systemName: "macwindow").resizable().scaledToFit()
            }
        }
        .frame(width: 14, height: 14)
    }

    @ViewBuilder
    private var thumbnail: some View {
        Group {
            if let liveSnapshot {
                Image(decorative: liveSnapshot.image, scale: 1, orientation: .up)
                    .resizable()
                    .scaledToFit()
            } else if let image = service.cachedThumbnail(for: window) {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFit()
            } else {
                ZStack {
                    Color.primary.opacity(0.06)
                    Image(systemName: "macwindow")
                        .font(.system(size: 24, weight: .light))
                        .foregroundStyle(.secondary)
                }
                .accessibilityLabel("Preview unavailable")
            }
        }
        .frame(width: thumbnailSize.width, height: thumbnailSize.height)
        .clipShape(RoundedRectangle(cornerRadius: 3))
    }
}

struct TaskbarButtonMotion {
    static let pressedScale: CGFloat = 0.82
    static let pressDuration: TimeInterval = 0.06
    static let releaseDuration: TimeInterval = 0.08

    static func animation(isPressed: Bool) -> Animation {
        .easeOut(duration: isPressed ? pressDuration : releaseDuration)
    }
}

private struct TaskbarButtonStyle: ButtonStyle {
    var contentPadding: CGFloat = 3
    var suppressPressFeedback = false

    func makeBody(configuration: Configuration) -> some View {
        let isPressed = configuration.isPressed && !suppressPressFeedback
        configuration.label
            .scaleEffect(isPressed ? TaskbarButtonMotion.pressedScale : 1)
            .padding(contentPadding)
            .background(isPressed ? Color.primary.opacity(0.15) : .clear)
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .animation(TaskbarButtonMotion.animation(isPressed: isPressed), value: isPressed)
    }
}
