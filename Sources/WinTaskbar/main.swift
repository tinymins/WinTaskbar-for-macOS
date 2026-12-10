import AppKit
import ApplicationServices
import Carbon
import Combine
import EventKit
import Foundation

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let preferences = PreferencesStore.shared
    private let windowsService = WindowsService()
    private lazy var apps = AppDiscoveryService(windowsService: windowsService)
    private let status = SystemStatusService()
    private let externalStatusItems = ExternalStatusItemService()
    private let actions = AppActions()
    private lazy var windowActivator = WindowActivationService(windowsService: windowsService)
    private lazy var windowActivationHistory = WindowActivationHistory(windowsService: windowsService)
    private lazy var windowSwitcherController = WindowSwitcherPanelController(
        windowsService: windowsService,
        activationService: windowActivator,
        activationHistory: windowActivationHistory,
        preferences: preferences
    )
    private let recentDocuments = RecentDocumentsService()
    private lazy var dockBadges = DockBadgeService(apps: apps)
    private let powerService = PowerService()
    private let showDesktopService = ShowDesktopService()
    private lazy var activeWindowShortcutService = ActiveWindowShortcutService(preferences: preferences)
    private let systemShortcutService = SystemShortcutService()
    private let clipboardHistoryService = ClipboardHistoryService()
    private let runWindowController = RunWindowController()
    private lazy var windowFittingService = WindowFittingService(preferences: preferences)
    private lazy var windowArrangementService = WindowArrangementService(preferences: preferences)
    private let dockToggleService = DockToggleService.shared
    private let loginItemService = LoginItemService.shared
    private let permissionsService = PermissionsService.shared
    private let globalHotkeysService = GlobalHotkeysService.shared
    private lazy var fullscreenAvoidance = FullscreenAvoidanceService(preferences: preferences)
    private var cancellables = Set<AnyCancellable>()

    private var taskbarController: TaskbarWindowController?
    private var startMenuController: StartMenuController?
    private var settingsController: SettingsWindowController?
    private var onboardingController: OnboardingWindowController?
    private var screenObserver: NSObjectProtocol?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        buildApplicationMenu()
        SystemNotificationService.shared.start()
        MouseEnhancementService.shared.start(preferences: preferences)
        KarabinerIntegrationService.shared.migrateManagedConfigurationIfNeeded(preferences: preferences)

        let taskbar = TaskbarWindowController(
            preferences: preferences,
            apps: apps,
            status: status,
            externalStatusItems: externalStatusItems,
            actions: actions,
            windowActivator: windowActivator,
            windowsService: windowsService,
            recentDocuments: recentDocuments,
            dockBadges: dockBadges,
            activeWindowShortcuts: activeWindowShortcutService,
            clipboardHistory: clipboardHistoryService,
            systemShortcuts: systemShortcutService,
            fullscreenAvoidance: fullscreenAvoidance
        )
        let startMenu = StartMenuController(
            preferences: preferences,
            apps: apps,
            actions: actions,
            taskbar: taskbar
        )
        let settings = SettingsWindowController(preferences: preferences, apps: apps)

        actions.toggleStartMenuHandler = { [weak startMenu] screen in startMenu?.toggleFromStartButton(on: screen) }
        actions.closeStartMenuHandler = { [weak startMenu] in startMenu?.hide() }
        settings.onVisibilityChanged = { [weak startMenu, weak taskbar] visible in
            startMenu?.setSettingsObservationMode(visible)
            taskbar?.setSettingsObservationMode(visible)
        }
        actions.openSettingsHandler = { [weak startMenu, weak settings] page, context in
            guard let settings else { return }
            if SettingsOpeningPolicy.shouldDismissStartMenu(context: context) {
                startMenu?.hide()
            }
            settings.show(page: page)
        }
        actions.fitWindowsHandler = { [weak self] in
            guard self?.preferences.taskbarEnabled == true else { return }
            self?.windowFittingService.fitAllWindowsToFreeSpace()
        }
        globalHotkeysService.onWindowsSpaceGesture = { [weak taskbar] action in
            taskbar?.handleWindowsSpaceGesture(action)
        }
        globalHotkeysService.onAltTabGesture = { [weak self] action in
            self?.windowSwitcherController.handle(action)
        }
        windowActivationHistory.onWindowChanged = { [weak self] pid in
            self?.windowSwitcherController.refreshWindowClassification(forPID: pid)
            self?.apps.scheduleWindowPresenceRefresh()
        }
        windowActivator.onWindowStateMayChange = { [weak self] in
            self?.apps.scheduleWindowPresenceRefresh()
        }
        actions.showDesktopHandler = { [weak self] in self?.showDesktopService.toggle() }
        actions.powerHandler = { [weak self] action in self?.confirmAndPerform(action) }
        actions.showRunDialogHandler = { [weak self] in self?.runWindowController.show() }
        actions.arrangeWindowsHandler = { [weak self, weak taskbar] arrangement, requestedScreen in
            guard let self, let screen = requestedScreen ?? taskbar?.activeScreen else { return }
            self.windowArrangementService.arrange(arrangement, on: screen)
        }
        actions.minimizeAllWindowsHandler = { [weak self, weak taskbar] requestedScreen in
            guard let self, let screen = requestedScreen ?? taskbar?.activeScreen else { return }
            self.windowArrangementService.minimizeAll(on: screen)
        }
        actions.restoreAllWindowsHandler = { [weak self] in
            self?.windowArrangementService.restoreMinimized()
        }

        globalHotkeysService.onInvoke = { [weak self] configuration in
            self?.performGlobalShortcut(configuration)
        }
        let registeredShortcutConfigurations = preferences.$globalShortcutConfigurations
            .combineLatest(preferences.$customShortcutConfigurations)
            .map { builtIn, custom in
                builtIn + custom.compactMap { $0.registrationConfiguration() }
            }
        let altTabConfiguration = preferences.$altTabSwitcherEnabled
            .combineLatest(preferences.$altTabModifier)
        let taskbarShortcutsEnabled = preferences.$taskbarEnabled
            .combineLatest(preferences.$globalHotkeysEnabled)
            .map { $0 && $1 }
        Publishers.CombineLatest(
            Publishers.CombineLatest4(
                taskbarShortcutsEnabled,
                preferences.$windowsKeyMapping,
                preferences.$windowsKeyOpensStart,
                registeredShortcutConfigurations
            ),
            altTabConfiguration
        )
            .sink { [weak self] values, altTabConfiguration in
                let (enabled, mapping, opensStart, configurations) = values
                let (altTabSwitcherEnabled, altTabModifier) = altTabConfiguration
                self?.globalHotkeysService.setConfiguration(
                    enabled: enabled,
                    altTabSwitcherEnabled: altTabSwitcherEnabled,
                    altTabModifier: altTabModifier,
                    windowsKeyMapping: mapping,
                    windowsKeyOpensStart: opensStart,
                    configurations: configurations
                )
            }
            .store(in: &cancellables)
        fullscreenAvoidance.$shortcutsSuspended
            .removeDuplicates()
            .sink { [weak self] suspended in
                self?.globalHotkeysService.setSuspendedForApplication(suspended)
            }
            .store(in: &cancellables)
        fullscreenAvoidance.start()
        preferences.$externalStatusItemsEnabled
            .combineLatest(preferences.$taskbarEnabled)
            .map { $0 && $1 }
            .removeDuplicates()
            .sink { [weak self] enabled in
                self?.externalStatusItems.setEnabled(enabled)
            }
            .store(in: &cancellables)
        preferences.$taskbarEnabled
            .removeDuplicates()
            .sink { [weak self] enabled in
                self?.apps.setTracksWindowPresence(enabled)
            }
            .store(in: &cancellables)
        preferences.$position
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] position in
                guard let self, self.preferences.taskbarEnabled else { return }
                if self.dockToggleService.isDockHidden {
                    let orientation = position == .left ? "right" : position == .right ? "left" : "bottom"
                    self.dockToggleService.syncDock(orientation: orientation)
                }
                self.windowFittingService.fitAllWindowsToFreeSpace()
            }
            .store(in: &cancellables)

        taskbarController = taskbar
        startMenuController = startMenu
        settingsController = settings
        preferences.$taskbarEnabled
            .removeDuplicates()
            .sink { [weak self] enabled in self?.setTaskbarEnabled(enabled) }
            .store(in: &cancellables)
        preferences.$altTabSwitcherEnabled
            .removeDuplicates()
            .sink { [weak self] enabled in self?.setAllTabEnabled(enabled) }
            .store(in: &cancellables)
#if DEBUG
        if CommandLine.arguments.contains("--attention-demo") {
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(1))
                self?.dockBadges.runAttentionDemo()
            }
        }
        if CommandLine.arguments.contains("--run-demo") {
            runWindowController.show()
        }
        if CommandLine.arguments.contains("--settings-demo") {
            startMenu.toggle()
            settings.show()
        }
        if CommandLine.arguments.contains("--alt-tab-demo") {
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(1))
                self?.windowSwitcherController.handle(.present(reverse: false))
            }
        }
#endif
        var shouldShowOnboarding = !preferences.hasCompletedOnboarding
#if DEBUG
        shouldShowOnboarding = shouldShowOnboarding
            && !CommandLine.arguments.contains("--run-demo")
            && !CommandLine.arguments.contains("--settings-demo")
#endif
        if shouldShowOnboarding {
            let onboarding = OnboardingWindowController(preferences: preferences)
            onboardingController = onboarding
            onboarding.present()
        }

        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard self?.preferences.taskbarEnabled == true else { return }
                self?.taskbarController?.rebuildPanels()
            }
        }
    }

    private func setTaskbarEnabled(_ enabled: Bool) {
        if enabled {
            recentDocuments.start()
            clipboardHistoryService.start()
            dockBadges.start()
            windowFittingService.start()
            dockToggleService.applyConfiguredStateOnLaunch()
            taskbarController?.show()
            return
        }

        startMenuController?.hide()
        taskbarController?.hide()
        externalStatusItems.setEnabled(false)
        dockBadges.stop()
        recentDocuments.stop()
        clipboardHistoryService.stop()
        windowFittingService.stop()
        dockToggleService.restoreDockOnExit()
    }

    private func setAllTabEnabled(_ enabled: Bool) {
        if enabled {
            windowActivationHistory.start()
            Task { @MainActor [weak self] in
                await Task.yield()
                guard self?.preferences.altTabSwitcherEnabled == true else { return }
                self?.windowSwitcherController.prewarm()
            }
        } else {
            windowActivationHistory.stop()
            windowSwitcherController.deactivate()
        }
    }

    private func performGlobalShortcut(_ configuration: GlobalShortcutConfiguration) {
        switch configuration.action {
        case .toggleStartMenu:
            startMenuController?.toggle()
        case .toggleQuickLinkMenu:
            taskbarController?.toggleQuickLinkMenu()
        case .showDesktop:
            showDesktopService.toggle()
        case .openFileManager:
            openFileManager(configuration.applicationTarget)
        case .openSystemSettings:
            openApplication(bundleIdentifier: "com.apple.systempreferences")
        case .openSearch:
            if let target = configuration.applicationTarget {
                openApplication(target)
            } else {
                openApplication(bundleIdentifier: "com.apple.Spotlight")
            }
        case .openApplication:
            guard let target = configuration.applicationTarget else { return }
            openApplication(target)
        case .showRunDialog:
            runWindowController.show()
        case .lockScreen:
            powerService.perform(.lockScreen)
        case .toggleQuickSettings:
            taskbarController?.toggleQuickSettings()
        case .toggleCalendar:
            taskbarController?.toggleCalendar()
        case .toggleInputSources:
            taskbarController?.toggleInputSources()
        case .snapWindowLeft:
            activeWindowShortcutService.place(.leftHalf)
        case .snapWindowRight:
            activeWindowShortcutService.place(.rightHalf)
        case .maximizeWindow:
            activeWindowShortcutService.place(.maximized)
        case .restoreOrMinimizeWindow:
            activeWindowShortcutService.restoreOrMinimize()
        case .toggleSnapLayouts:
            taskbarController?.toggleSnapLayouts()
        case .showTaskView:
            systemShortcutService.showTaskView()
        case .moveWindowToPreviousDisplay:
            activeWindowShortcutService.moveToAdjacentDisplay(step: -1)
        case .moveWindowToNextDisplay:
            activeWindowShortcutService.moveToAdjacentDisplay(step: 1)
        case .minimizeAllWindows:
            showDesktopService.minimizeAll()
        case .restoreMinimizedWindows:
            showDesktopService.restoreMinimized()
        case .cycleTaskbarApps:
            taskbarController?.cycleTaskbarApps()
        case .focusSystemTray:
            taskbarController?.focusSystemTray()
        case .showClipboardHistory:
            taskbarController?.toggleClipboardHistory()
        case .captureScreenRegion:
            systemShortcutService.captureScreenRegion()
        case .showCharacterPalette:
            systemShortcutService.showCharacterPalette()
        case .openAccessibilitySettings:
            systemShortcutService.openAccessibilitySettings()
        case .openDisplaySettings, .openWirelessDisplaySettings:
            systemShortcutService.openDisplaySettings()
        case .minimizeOtherWindows:
            showDesktopService.toggleOtherWindows()
        case .createDesktop:
            systemShortcutService.createDesktop()
        case .switchDesktopLeft:
            systemShortcutService.switchDesktop(.left)
        case .switchDesktopRight:
            systemShortcutService.switchDesktop(.right)
        case .closeDesktop:
            systemShortcutService.closeDesktop()
        case .launchPinned:
            guard let index = configuration.pinnedIndex,
                  preferences.pinnedBundleIDs.indices.contains(index),
                  let app = apps.app(bundleIdentifier: preferences.pinnedBundleIDs[index]) else { return }
            apps.open(app)
        }
    }

    private func openFileManager(_ target: ShortcutApplicationTarget?) {
        let homeURL = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
        guard let target else {
            NSWorkspace.shared.open(homeURL)
            return
        }
        guard let applicationURL = target.resolvedURL else { return }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        NSWorkspace.shared.open(
            [homeURL],
            withApplicationAt: applicationURL,
            configuration: configuration
        )
    }

    private func openApplication(_ target: ShortcutApplicationTarget) {
        guard let url = target.resolvedURL else { return }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        NSWorkspace.shared.openApplication(at: url, configuration: configuration)
    }

    private func openApplication(bundleIdentifier: String) {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleIdentifier) else { return }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        NSWorkspace.shared.openApplication(at: url, configuration: configuration)
    }

    func applicationWillTerminate(_ notification: Notification) {
        SystemNotificationService.shared.stop()
        MouseEnhancementService.shared.stop()
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
        dockToggleService.restoreDockOnExit()
    }

    func applicationShouldHandleReopen(
        _ sender: NSApplication,
        hasVisibleWindows flag: Bool
    ) -> Bool {
        if preferences.hasCompletedOnboarding {
            settingsController?.show()
        } else {
            onboardingController?.present()
        }
        return true
    }

    @objc private func showSettings(_ sender: Any?) { settingsController?.show() }

    @objc private func showAbout(_ sender: Any?) {
        settingsController?.show(page: .about)
    }

    private func confirmAndPerform(_ action: PowerAction) {
        if !action.requiresConfirmation {
            powerService.perform(action)
            return
        }
        let alert = NSAlert()
        alert.messageText = NSLocalizedString(action.rawValue, comment: "")
        alert.informativeText = String(format: NSLocalizedString("Are you sure you want to %@?", comment: ""), NSLocalizedString(action.rawValue, comment: "").lowercased())
        alert.addButton(withTitle: NSLocalizedString(action.rawValue, comment: ""))
        alert.addButton(withTitle: NSLocalizedString("Cancel", comment: ""))
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn { powerService.perform(action) }
    }

    private func buildApplicationMenu() {
        let mainMenu = NSMenu()
        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: NSLocalizedString("About WinTaskbar", comment: ""), action: #selector(showAbout(_:)), keyEquivalent: "")
        appMenu.addItem(withTitle: NSLocalizedString("Settings…", comment: ""), action: #selector(showSettings(_:)), keyEquivalent: ",")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: NSLocalizedString("Quit WinTaskbar", comment: ""), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        mainMenu.addItem(appItem)
        NSApp.mainMenu = mainMenu
    }
}

@MainActor
func runSelfTest() async -> Int32 {
    guard NotificationParserSelfTest.run(), NotificationAlertSelfTest.run(), NotificationDismissalSelfTest.run() else { return 1 }
    let tooltipPanel = NSPanel(
        contentRect: .zero,
        styleMask: .borderless,
        backing: .buffered,
        defer: false
    )
    WindowsTrayTooltipPanelPolicy.keepVisibleWhileApplicationIsInactive(tooltipPanel)
    let tooltipContent = NSView()
    let tooltipSurface = WindowsTrayTooltipSurfaceStyle.makeSurface(contentView: tooltipContent)
    let tooltipLabels = WindowsTrayTooltipContentStyle.makeLabels(
        for: "Thursday, August 27, 2026\n\nThu 14:35:49 (Local time)"
    )
    let tooltipScreen = CGRect(x: 0, y: 0, width: 1_200, height: 800)
    let tooltipSize = CGSize(width: 240, height: 55)
    let bottomTaskbar = CGRect(x: 0, y: 0, width: 1_200, height: 48)
    let topTaskbar = CGRect(x: 0, y: 752, width: 1_200, height: 48)
    let leftTaskbar = CGRect(x: 0, y: 0, width: 48, height: 800)
    let rightTaskbar = CGRect(x: 1_152, y: 0, width: 48, height: 800)
    let bottomTooltipFrame = WindowsTrayTooltipGeometry.frame(
        size: tooltipSize,
        anchor: CGRect(x: 1_060, y: 4, width: 80, height: 40),
        taskbarFrame: bottomTaskbar,
        position: .bottom,
        screen: tooltipScreen
    )
    let topTooltipFrame = WindowsTrayTooltipGeometry.frame(
        size: tooltipSize,
        anchor: CGRect(x: 1_060, y: 756, width: 80, height: 40),
        taskbarFrame: topTaskbar,
        position: .top,
        screen: tooltipScreen
    )
    let leftTooltipFrame = WindowsTrayTooltipGeometry.frame(
        size: tooltipSize,
        anchor: CGRect(x: 4, y: 756, width: 40, height: 40),
        taskbarFrame: leftTaskbar,
        position: .left,
        screen: tooltipScreen
    )
    let rightTooltipFrame = WindowsTrayTooltipGeometry.frame(
        size: tooltipSize,
        anchor: CGRect(x: 1_156, y: 756, width: 40, height: 40),
        taskbarFrame: rightTaskbar,
        position: .right,
        screen: tooltipScreen
    )
    let tooltipLineHeight = ceil(
        WindowsTrayTooltipMetrics.font.ascender
            - WindowsTrayTooltipMetrics.font.descender
            + WindowsTrayTooltipMetrics.font.leading
    )

    func cleanSelfTestDefaults(suiteName: String, defaults: UserDefaults) {
        defaults.removePersistentDomain(forName: suiteName)
        CFPreferencesAppSynchronize(suiteName as CFString)
        let plistURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Preferences/\(suiteName).plist")
        try? FileManager.default.removeItem(at: plistURL)
    }

    let suiteName = "io.github.tinymins.WinTaskbar.SelfTest"
    guard let defaults = UserDefaults(suiteName: suiteName) else {
        fputs("SELF-TEST FAILED: cannot create temporary defaults\n", stderr)
        return 1
    }
    cleanSelfTestDefaults(suiteName: suiteName, defaults: defaults)
    defer { cleanSelfTestDefaults(suiteName: suiteName, defaults: defaults) }

    let preferences = PreferencesStore(defaults: defaults)
    var trayLayout = ExternalStatusItemLayout(orderedIDs: ["one", "two"])
    trayLayout.reconcile(discoveredIDs: ["two", "three", "three"])
    trayLayout.setHidden(true, itemID: "two")
    trayLayout.move(itemID: "three", relativeTo: "one", after: false, hidden: true)
    trayLayout.move(itemID: "two", relativeTo: "one", after: true, hidden: false)
    var unifiedTrayLayout = ExternalStatusItemLayout(
        orderedIDs: ["external-one"] + SystemTrayItemID.allCases.map(\.rawValue)
    )
    unifiedTrayLayout.reconcile(
        discoveredIDs: ["external-two"],
        beforeIDs: Set(SystemTrayItemID.allCases.map(\.rawValue))
    )
    unifiedTrayLayout.move(
        itemID: SystemTrayItemID.inputSource.rawValue,
        relativeTo: SystemTrayItemID.wifi.rawValue,
        after: false,
        hidden: false
    )
    let trayLayoutStore = ExternalStatusItemLayoutStore(defaults: defaults)
    trayLayoutStore.save(trayLayout)
    let restoredTrayLayout = trayLayoutStore.load()
    let unchangedTrayImage = ExternalStatusItemImageFingerprint.make(
        width: 1,
        height: 1,
        rgbaBytes: [0, 0, 0, 255]
    )
    let changedTrayImage = ExternalStatusItemImageFingerprint.make(
        width: 1,
        height: 1,
        rgbaBytes: [255, 255, 255, 255]
    )
    var batchPosition = CGPoint(x: 100, y: 2)
    var batchSize = CGSize(width: 24, height: 24)
    var unsupportedAttribute = AXError.attributeUnsupported
    let batchPositionValue = AXValueCreate(.cgPoint, &batchPosition)!
    let batchSizeValue = AXValueCreate(.cgSize, &batchSize)!
    let batchErrorValue = AXValueCreate(.axError, &unsupportedAttribute)!
    let batchAttributes: [Any] = [
        batchPositionValue, batchSizeValue, kAXMenuBarItemRole,
        NSNull(), batchErrorValue, "Fallback label", "Title"
    ]
    let parsedBatch = ExternalStatusItemAttributes(values: batchAttributes)
    guard parsedBatch?.frame == CGRect(origin: batchPosition, size: batchSize),
          parsedBatch?.role == kAXMenuBarItemRole,
          parsedBatch?.identifier == nil,
          parsedBatch?.label == "Fallback label",
          ExternalStatusItemAttributes(values: []) == nil,
          ExternalStatusItemAttributes(values: [batchErrorValue] + Array(batchAttributes.dropFirst())) == nil,
          ExternalStatusItemAttributes(values: [batchPositionValue, batchPositionValue] + Array(batchAttributes.dropFirst(2))) == nil else {
        fputs("SELF-TEST FAILED: batched tray attributes must tolerate optional errors and reject invalid geometry\n", stderr)
        return 1
    }

    func traySourceImage(
        bytes: [UInt8], width: Int = 2, height: Int = 1,
        colorSpace: CGColorSpace = CGColorSpace(name: CGColorSpace.sRGB)!,
        alpha: CGImageAlphaInfo = .premultipliedLast
    ) -> CGImage {
        CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: width * 4, space: colorSpace,
            bitmapInfo: CGBitmapInfo(rawValue: alpha.rawValue),
            provider: CGDataProvider(data: Data(bytes) as CFData)!, decode: nil,
            shouldInterpolate: false, intent: .defaultIntent
        )!
    }
    let sourcePixels: [UInt8] = [30, 60, 90, 255, 0, 0, 0, 0]
    let originalSource = ExternalStatusItemImageSource(traySourceImage(bytes: sourcePixels))!
    let repeatedSource = ExternalStatusItemImageSource(traySourceImage(bytes: sourcePixels))!
    let changedPixelSource = ExternalStatusItemImageSource(traySourceImage(bytes: [31] + sourcePixels.dropFirst()))!
    let resizedSource = ExternalStatusItemImageSource(traySourceImage(bytes: sourcePixels, width: 1, height: 2))!
    let changedColorSource = ExternalStatusItemImageSource(traySourceImage(
        bytes: sourcePixels, colorSpace: CGColorSpace(name: CGColorSpace.displayP3)!
    ))!
    let changedAlphaSource = ExternalStatusItemImageSource(traySourceImage(bytes: sourcePixels, alpha: .premultipliedFirst))!
    guard originalSource.matches(repeatedSource),
          !originalSource.matches(changedPixelSource),
          !originalSource.matches(resizedSource),
          !originalSource.matches(changedColorSource),
          !originalSource.matches(changedAlphaSource) else {
        fputs("SELF-TEST FAILED: tray capture reuse must detect pixel, geometry, color space, and format changes\n", stderr)
        return 1
    }

    var staticTrayCadence = ExternalStatusItemCaptureCadence()
    var animatedTrayCadence = ExternalStatusItemCaptureCadence()
    var failedTrayCadence = ExternalStatusItemCaptureCadence()
    var squareTrayCadence = ExternalStatusItemCaptureCadence()
    let wideTrayFrame = CGRect(x: 0, y: 0, width: 100, height: 24)
    let squareTrayFrame = CGRect(x: 0, y: 0, width: 24, height: 24)
    var staticCaptures = 0
    var animatedCaptures = 0
    var failedCaptures = 0
    var squareCaptures = 0
    while staticTrayCadence.nextCaptureTime < 10 {
        staticCaptures += 1
        staticTrayCadence.record(
            fingerprint: unchangedTrayImage, at: staticTrayCadence.nextCaptureTime, sourceFrame: wideTrayFrame
        )
    }
    while animatedTrayCadence.nextCaptureTime < 10 {
        animatedCaptures += 1
        animatedTrayCadence.record(
            fingerprint: UInt64(animatedCaptures), at: animatedTrayCadence.nextCaptureTime, sourceFrame: wideTrayFrame
        )
    }
    while failedTrayCadence.nextCaptureTime < 10 {
        failedCaptures += 1
        failedTrayCadence.record(
            fingerprint: nil, at: failedTrayCadence.nextCaptureTime, sourceFrame: wideTrayFrame
        )
    }
    while squareTrayCadence.nextCaptureTime < 10 {
        squareCaptures += 1
        squareTrayCadence.record(
            fingerprint: UInt64(squareCaptures), at: squareTrayCadence.nextCaptureTime, sourceFrame: squareTrayFrame
        )
    }
    guard staticCaptures <= 15,
          animatedCaptures >= 240,
          failedCaptures <= 15,
          squareCaptures == 5 else {
        fputs("SELF-TEST FAILED: static or failed tray captures must back off without slowing animation\n", stderr)
        return 1
    }
    staticTrayCadence.record(fingerprint: changedTrayImage, at: 10, sourceFrame: wideTrayFrame)
    guard abs(staticTrayCadence.nextCaptureTime - 10.04) < 0.000_001 else {
        fputs("SELF-TEST FAILED: a changed tray image must restore live capture cadence\n", stderr)
        return 1
    }
    let unchangedTrayPresentation = ExternalStatusItemRefreshState(
        id: "com.example.StatusApp|status-item",
        processIdentifier: 101,
        accessibilityLabel: "Status App",
        sourceFrame: CGRect(x: 100, y: 2, width: 24, height: 24),
        captureWindowID: 301,
        captureFrame: CGRect(x: 95, y: 2, width: 34, height: 24),
        imageFingerprint: unchangedTrayImage,
        fallbackPath: nil
    )
    let changedTrayPresentation = ExternalStatusItemRefreshState(
        id: unchangedTrayPresentation.id,
        processIdentifier: unchangedTrayPresentation.processIdentifier,
        accessibilityLabel: unchangedTrayPresentation.accessibilityLabel,
        sourceFrame: unchangedTrayPresentation.sourceFrame,
        captureWindowID: unchangedTrayPresentation.captureWindowID,
        captureFrame: unchangedTrayPresentation.captureFrame,
        imageFingerprint: changedTrayImage,
        fallbackPath: nil
    )
    let compositeTraySourceFrame = CGRect(x: 973, y: 4, width: 150, height: 22)
    let compositeTrayControlBounds = CGRect(x: 0, y: 0, width: 134, height: 40)
    let compositeTrayContentSize = CGSize(width: 120, height: 18)
    let compositeTrayCenterPoint = ExternalStatusItemClickMapper.sourcePoint(
        activationLocation: CGPoint(x: 67, y: 20),
        controlBounds: compositeTrayControlBounds,
        renderedContentSize: compositeTrayContentSize,
        sourceFrame: compositeTraySourceFrame
    )
    let popupTestScreen = CGRect(x: 0, y: 0, width: 1440, height: 900)
    let popupTestSize = CGSize(width: 200, height: 150)
    guard SettingsPage.allCases.map(\.rawValue) == [
        "General",
        "Appearance",
        "Start Menu",
        "Taskbar",
        "System Tray",
        "Notifications",
        "Date & time",
        "Fullscreen & Apps",
        "Input Adaptation",
        "Mouse Enhancement",
        "Hotkeys",
        "Shortcut Mappings",
        "About"
    ],
          SettingsOpeningPolicy.shouldDismissStartMenu(context: .startMenu),
          !SettingsOpeningPolicy.shouldDismissStartMenu(context: .standard),
          TransientSurfaceDismissalPolicy.shouldDismissForOutsideInteraction(
              keepsVisibleForSettings: false
          ),
          !TransientSurfaceDismissalPolicy.shouldDismissForOutsideInteraction(
              keepsVisibleForSettings: true
          ),
          preferences.position == .bottom,
          !preferences.autoHideTaskbar,
          preferences.showBadgesOnTaskbarApps,
          preferences.showFlashingOnTaskbarApps,
          preferences.barHeight == 48,
          preferences.iconScale == 1,
          preferences.iconPadding == 0.06,
          preferences.highlightStyle == .mac,
          preferences.transparencyEnabled,
          preferences.panelOpacity == 1,
          preferences.panelBlurRadius == 20,
          preferences.trayClockEnabled,
          preferences.trayClockShowsSeconds,
          !preferences.externalStatusItemsEnabled,
          preferences.dateTimeCalendarKind == .gregorian,
          preferences.dateTimeFirstDayOfWeek == .sunday,
          preferences.dateTimeShortDatePattern == "M/d/yyyy",
          preferences.dateTimeLongDateStyle == .windowsFull,
          preferences.dateTimeFormatConfiguration.longDatePattern == "EEEE, MMMM d, yyyy",
          !preferences.dateTimeFormatConfiguration.longDateIncludesLunar,
          preferences.dateTimeShortTimePattern == "HH:mm",
          preferences.dateTimeLongTimePattern == "HH:mm:ss",
          preferences.additionalClocks == AdditionalClockConfiguration.defaults,
          ExternalStatusItemPolicy.shouldInclude(
              processIdentifier: 101,
              bundleIdentifier: "com.example.StatusApp",
              role: kAXMenuBarItemRole as String,
              frame: CGRect(x: 100, y: 2, width: 24, height: 24),
              ownProcessIdentifier: 202
          ),
          !ExternalStatusItemPolicy.shouldInclude(
              processIdentifier: 101,
              bundleIdentifier: "com.apple.controlcenter",
              role: kAXMenuBarItemRole as String,
              frame: CGRect(x: 100, y: 2, width: 24, height: 24),
              ownProcessIdentifier: 202
          ),
          ExternalStatusItemPolicy.shouldInspectApplication(
              processIdentifier: 101,
              bundleIdentifier: "com.example.StatusApp",
              ownProcessIdentifier: 202
          ),
          !ExternalStatusItemPolicy.shouldInspectApplication(
              processIdentifier: 101,
              bundleIdentifier: "com.apple.WebKit.WebContent",
              ownProcessIdentifier: 202
          ),
          !ExternalStatusItemPolicy.shouldInspectApplication(
              processIdentifier: 202,
              bundleIdentifier: "com.example.StatusApp",
              ownProcessIdentifier: 202
          ),
          trayLayout.orderedIDs == ["three", "one", "two"],
          trayLayout.hiddenIDs == ["three"],
          unifiedTrayLayout.orderedIDs == [
              "external-one",
              "external-two",
              SystemTrayItemID.inputSource.rawValue,
              SystemTrayItemID.wifi.rawValue,
              SystemTrayItemID.volume.rawValue,
              SystemTrayItemID.battery.rawValue,
          ],
          restoredTrayLayout == trayLayout,
          ExternalStatusItemIdentity.make(
              ownerIdentifier: "com.example.StatusApp",
              accessibilityIdentifier: "status-item",
              childIndex: 0
          ) == ExternalStatusItemIdentity.make(
              ownerIdentifier: "com.example.StatusApp",
              accessibilityIdentifier: "status-item",
              childIndex: 4
          ),
          ExternalStatusItemIdentity.make(
              ownerIdentifier: "com.example.StatusApp",
              accessibilityIdentifier: nil,
              childIndex: 0
          ) != ExternalStatusItemIdentity.make(
              ownerIdentifier: "com.example.StatusApp",
              accessibilityIdentifier: nil,
              childIndex: 1
          ),
          unchangedTrayImage == ExternalStatusItemImageFingerprint.make(
              width: 1,
              height: 1,
              rgbaBytes: [0, 0, 0, 255]
          ),
          unchangedTrayImage != changedTrayImage,
          [unchangedTrayPresentation] != [changedTrayPresentation],
          ExternalStatusItemLiveCapturePolicy.framesPerSecond == 25,
          ExternalStatusItemLiveCapturePolicy.interval == 0.04,
          ExternalStatusItemLiveCapturePolicy.shouldRefresh(
              sourceFrame: compositeTraySourceFrame
          ),
          !ExternalStatusItemLiveCapturePolicy.shouldRefresh(
              sourceFrame: CGRect(x: 100, y: 2, width: 24, height: 24)
          ),
          compositeTrayCenterPoint == CGPoint(x: 1048, y: 15),
          ExternalStatusItemPopupPlacement.cocoaOrigin(
              anchor: CGRect(x: 100, y: 10, width: 32, height: 40),
              popupSize: popupTestSize,
              screenFrame: popupTestScreen,
              position: .bottom
          ) == CGPoint(x: 16, y: 58),
          ExternalStatusItemPopupPlacement.cocoaOrigin(
              anchor: CGRect(x: 100, y: 850, width: 32, height: 40),
              popupSize: popupTestSize,
              screenFrame: popupTestScreen,
              position: .top
          ) == CGPoint(x: 16, y: 692),
          ExternalStatusItemPopupPlacement.cocoaOrigin(
              anchor: CGRect(x: 10, y: 400, width: 32, height: 40),
              popupSize: popupTestSize,
              screenFrame: popupTestScreen,
              position: .left
          ) == CGPoint(x: 50, y: 345),
          ExternalStatusItemPopupPlacement.cocoaOrigin(
              anchor: CGRect(x: 1398, y: 400, width: 32, height: 40),
              popupSize: popupTestSize,
              screenFrame: popupTestScreen,
              position: .right
          ) == CGPoint(x: 1190, y: 345),
          ExternalStatusItemClickMapper.sourcePoint(
              activationLocation: CGPoint(x: 6, y: 20),
              controlBounds: compositeTrayControlBounds,
              renderedContentSize: compositeTrayContentSize,
              sourceFrame: compositeTraySourceFrame
          ) == nil,
          ExternalStatusItemClickMapper.sourcePoint(
              activationLocation: CGPoint(x: 16, y: 16),
              controlBounds: CGRect(x: 0, y: 0, width: 32, height: 40),
              renderedContentSize: CGSize(width: 18, height: 18),
              sourceFrame: CGRect(x: 100, y: 2, width: 24, height: 24)
          ) == nil,
          ExternalStatusOverflowMetrics.contentSize(itemCount: 11) == CGSize(width: 208, height: 128),
          !ExternalStatusOverflowVisibilityPolicy.shouldShowButton(hiddenItemCount: 0, isDragging: false),
          ExternalStatusOverflowVisibilityPolicy.shouldShowButton(hiddenItemCount: 1, isDragging: false),
          ExternalStatusOverflowVisibilityPolicy.shouldShowButton(hiddenItemCount: 0, isDragging: true),
          ExternalStatusItemsView.controlWidth(for: NSImage(size: NSSize(width: 18, height: 18))) == 32,
          ExternalStatusItemsView.controlWidth(for: NSImage(size: NSSize(width: 90, height: 18))) == 104,
          ExternalStatusItemsView.controlWidth(for: NSImage(size: NSSize(width: 180, height: 18))) == 134,
          ExternalStatusItemsView.controlWidth(
              for: NSImage(size: NSSize(width: 90, height: 18)),
              horizontal: false
          ) == 32,
          ClockTrayView.controlWidth(time: "14:35:55", date: "8/27/2026") < 80,
          WindowsTrayIconMetrics.clockRowHeight == 18,
          WindowsTrayIconMetrics.showDesktopVisibleThickness < WindowsTrayIconMetrics.showDesktopHitThickness,
          WindowsTrayIconMetrics.showDesktopIndicatorLength < WindowsTrayIconMetrics.controlHeight,
          WindowsTrayIconMetrics.pressedFillOpacity > WindowsTrayIconMetrics.hoverFillOpacity,
          WindowsTrayIconControl.trackingAreaOptions.contains(.inVisibleRect),
          WindowsTrayIconControl.trackingAreaOptions.contains(.mouseMoved),
          WindowsTrayIconMetrics.tooltipGap == StartMenuGeometry.taskbarGap,
          !tooltipPanel.hidesOnDeactivate,
          tooltipSurface.material == .popover,
          tooltipSurface.blendingMode == .behindWindow,
          tooltipSurface.state == .active,
          tooltipSurface.layer?.cornerRadius == WindowsTrayTooltipSurfaceStyle.cornerRadius,
          tooltipSurface.layer?.borderWidth == WindowsTrayTooltipSurfaceStyle.borderWidth,
          tooltipContent.superview === tooltipSurface,
          !tooltipContent.translatesAutoresizingMaskIntoConstraints,
          tooltipLabels.map(\.stringValue)
              == ["Thursday, August 27, 2026", "", "Thu 14:35:49 (Local time)"],
          tooltipLabels.allSatisfy({ $0.textColor == .labelColor }),
          tooltipLabels.allSatisfy({ $0.font == WindowsTrayTooltipMetrics.font }),
          WindowsTrayTooltipMetrics.horizontalPadding == 12,
          WindowsTrayTooltipMetrics.verticalPadding == 8,
          bottomTooltipFrame.minY - bottomTaskbar.maxY == WindowsTrayIconMetrics.tooltipGap,
          topTaskbar.minY - topTooltipFrame.maxY == WindowsTrayIconMetrics.tooltipGap,
          leftTooltipFrame.minX - leftTaskbar.maxX == WindowsTrayIconMetrics.tooltipGap,
          rightTaskbar.minX - rightTooltipFrame.maxX == WindowsTrayIconMetrics.tooltipGap,
          bottomTooltipFrame.maxX == tooltipScreen.maxX - WindowsTrayTooltipGeometry.screenInset,
          leftTooltipFrame.maxY == tooltipScreen.maxY - WindowsTrayTooltipGeometry.screenInset,
          WindowsTrayTooltipMetrics.size(for: "QQ音乐").height
              == tooltipLineHeight + 2 * WindowsTrayTooltipMetrics.verticalPadding,
          WindowsTrayTooltipMetrics.size(
              for: "Thursday, August 27, 2026\n\nThu 14:35:49 (Local time)"
          ).height > 32,
          preferences.menuButtonPlacement == .standard,
          preferences.altTabModifier == .option,
          preferences.windowsKeyMapping == .control,
          preferences.windowsKeyOpensStart,
          preferences.globalShortcutConfigurations.count == 43,
          preferences.customShortcutConfigurations.isEmpty,
          preferences.globalShortcutConfigurations.first(where: {
              $0.id == GlobalShortcutCatalog.fileManagerID
          })?.isEnabled == true,
          preferences.globalShortcutConfigurations.first(where: {
              $0.id == GlobalShortcutCatalog.quickLinkMenuID
          })?.action == .toggleQuickLinkMenu,
          preferences.globalShortcutConfigurations.first(where: {
              $0.id == GlobalShortcutCatalog.quickLinkMenuID
          })?.isEnabled == true,
          preferences.globalShortcutConfigurations.first(where: {
              $0.id == GlobalShortcutCatalog.showDesktopID
          })?.usesWindowsKey == true,
          preferences.globalShortcutConfigurations.first(where: {
              $0.id == GlobalShortcutCatalog.runID
          })?.action == .showRunDialog,
          preferences.globalShortcutConfigurations.first(where: {
              $0.id == GlobalShortcutCatalog.snapLayoutsID
          })?.isEnabled == true,
          Set(preferences.globalShortcutConfigurations.map(\.id)).count == 43,
          GlobalHotkeysService.duplicateIssues(
              configurations: preferences.globalShortcutConfigurations,
              mapping: preferences.windowsKeyMapping
          ).isEmpty,
          Set(GlobalShortcutAction.allCases).subtracting(
              preferences.globalShortcutConfigurations.map(\.action)
          ) == [.openApplication] else {
        fputs("SELF-TEST FAILED: default values mismatch\n", stderr)
        return 1
    }
    guard let fileManagerShortcut = preferences.globalShortcutConfigurations.first(where: {
        $0.id == GlobalShortcutCatalog.fileManagerID
    }),
    fileManagerShortcut.displayValue(mapping: .option) == "Win+E",
    fileManagerShortcut.resolvedShortcut(mapping: .option).modifiers == UInt32(optionKey),
    fileManagerShortcut.resolvedShortcut(mapping: .command).modifiers == UInt32(cmdKey) else {
        fputs("SELF-TEST FAILED: Windows shortcut mapping mismatch\n", stderr)
        return 1
    }
    let keyboardMappingDevice = KarabinerKeyboardDevice(
        id: "self-test-keyboard",
        name: "Self-test keyboard",
        manufacturer: nil,
        vendorID: nil,
        productID: nil,
        locationID: nil,
        deviceAddress: nil,
        isBuiltIn: false
    )
    let keyboardMapping = KeyboardMappingProfile(
        device: keyboardMappingDevice,
        assignments: [
            KeyboardModifierAssignment(side: .left, role: .control, physicalKey: "fn"),
            KeyboardModifierAssignment(side: .left, role: .function, physicalKey: "left_control"),
            KeyboardModifierAssignment(side: .left, role: .windows, physicalKey: "left_option"),
            KeyboardModifierAssignment(side: .left, role: .alt, physicalKey: "left_command"),
            KeyboardModifierAssignment(side: .right, role: .windows, physicalKey: "right_option"),
            KeyboardModifierAssignment(side: .right, role: .alt, physicalKey: "right_command")
        ]
    )
    let legacyKeyboardDevice = KarabinerKeyboardDevice(
        id: "1452:591:34672640",
        name: "F108Pro Dongle",
        manufacturer: nil,
        vendorID: 1452,
        productID: 591,
        locationID: 34672640,
        deviceAddress: nil,
        isBuiltIn: false
    )
    let reconnectedKeyboardDevice = KarabinerKeyboardDevice(
        id: "1452:591:1118208",
        name: "F108Pro Dongle",
        manufacturer: nil,
        vendorID: 1452,
        productID: 591,
        locationID: 1118208,
        deviceAddress: nil,
        isBuiltIn: false
    )
    let legacyMapping = KeyboardMappingProfile(
        device: legacyKeyboardDevice,
        assignments: [
            KeyboardModifierAssignment(side: .left, role: .windows, physicalKey: "left_option")
        ]
    )
    let latestMapping = KeyboardMappingProfile(
        device: reconnectedKeyboardDevice,
        assignments: [
            KeyboardModifierAssignment(side: .left, role: .windows, physicalKey: "left_command")
        ]
    )
    let coalescedMappings = KeyboardMappingProfile.coalescingLegacyDeviceIdentities([
        legacyMapping,
        latestMapping
    ])
    let stableCondition = reconnectedKeyboardDevice.withStableIdentity().conditionIdentifier
    guard legacyKeyboardDevice.stableIdentifier == "1452:591",
          reconnectedKeyboardDevice.stableIdentifier == "1452:591",
          coalescedMappings.count == 1,
          coalescedMappings[0].device.id == "1452:591",
          coalescedMappings[0].device.locationID == nil,
          coalescedMappings[0].assignments == latestMapping.assignments,
          stableCondition["vendor_id"] as? Int == 1452,
          stableCondition["product_id"] as? Int == 591,
          stableCondition["location_id"] == nil else {
        fputs("SELF-TEST FAILED: reconnecting a keyboard changed its persistent identity\n", stderr)
        return 1
    }
    for previousMapping in WindowsKeyMapping.selectableCases {
        for updatedMapping in WindowsKeyMapping.selectableCases {
            let migratedMapping = keyboardMapping.preservingLogicalOutputs(
                from: previousMapping,
                to: updatedMapping
            )
            let preservesLogicalOutputs = keyboardMapping.assignments.allSatisfy { previousAssignment in
                guard let updatedAssignment = migratedMapping.assignments.first(where: {
                    $0.side == previousAssignment.side && $0.physicalKey == previousAssignment.physicalKey
                }) else { return false }
                return previousAssignment.role.localOutput(
                    for: previousAssignment.side,
                    windowsKeyMapping: previousMapping
                ) == updatedAssignment.role.localOutput(
                    for: updatedAssignment.side,
                    windowsKeyMapping: updatedMapping
                )
            }
            guard preservesLogicalOutputs else {
                fputs("SELF-TEST FAILED: keyboard mapping migration changed a physical key's logical output\n", stderr)
                return 1
            }
        }
    }
    let controlToOptionMapping = keyboardMapping.preservingLogicalOutputs(from: .control, to: .option)
    guard controlToOptionMapping.assignment(side: .left, role: .windows)?.physicalKey == "left_command",
          controlToOptionMapping.assignment(side: .left, role: .alt)?.physicalKey == "left_option" else {
        fputs("SELF-TEST FAILED: Control-to-Option Windows key migration did not preserve the recorded layout\n", stderr)
        return 1
    }
    guard controlToOptionMapping.physicalKeys(
        for: .control,
        windowsKeyMapping: .option
    ) == ["left_option", "right_option"],
    controlToOptionMapping.physicalKeys(
        for: .option,
        windowsKeyMapping: .option
    ) == ["left_command", "right_command"] else {
        fputs("SELF-TEST FAILED: physical keys for Alt+Tab modifier did not follow the mapped logical output\n", stderr)
        return 1
    }
    guard AltTabModifier.followingWindowsKeyboardLayout(.control) == .option,
          AltTabModifier.followingWindowsKeyboardLayout(.command) == .option,
          AltTabModifier.followingWindowsKeyboardLayout(.option) == .control else {
        fputs("SELF-TEST FAILED: AllTab modifier did not follow the Windows keyboard layout\n", stderr)
        return 1
    }
    preferences.windowsKeyMapping = .option
    preferences.altTabModifier = .option
    preferences.migrateAllTabModifierForWindowsKeyboardLayoutIfNeeded()
    guard preferences.altTabModifier == .control else {
        fputs("SELF-TEST FAILED: legacy AllTab modifier was not migrated to the recorded Alt key\n", stderr)
        return 1
    }
    preferences.altTabModifier = .command
    preferences.migrateAllTabModifierForWindowsKeyboardLayoutIfNeeded()
    guard preferences.altTabModifier == .command else {
        fputs("SELF-TEST FAILED: AllTab layout migration overwrote a manual modifier\n", stderr)
        return 1
    }
    preferences.windowsKeyMapping = .control
    preferences.altTabModifier = .option
    var duplicateShortcuts = preferences.globalShortcutConfigurations
    duplicateShortcuts[1].shortcut = duplicateShortcuts[0].shortcut
    duplicateShortcuts[1].usesWindowsKey = duplicateShortcuts[0].usesWindowsKey
    let duplicateIssues = GlobalHotkeysService.duplicateIssues(
        configurations: duplicateShortcuts,
        mapping: preferences.windowsKeyMapping
    )
    guard duplicateIssues[duplicateShortcuts[0].id]?.contains(duplicateShortcuts[1].title) == true,
          duplicateIssues[duplicateShortcuts[1].id]?.contains(duplicateShortcuts[0].title) == true else {
        fputs("SELF-TEST FAILED: duplicate global shortcut was not detected\n", stderr)
        return 1
    }
    var customShortcut = CustomShortcutConfiguration.makeNew()
    guard customShortcut.registrationConfiguration() == nil else {
        fputs("SELF-TEST FAILED: incomplete custom shortcut was registered\n", stderr)
        return 1
    }
    customShortcut.shortcut = HotkeyShortcut(
        keyCode: 0,
        modifiers: UInt32(controlKey | optionKey),
        keyLabel: "A"
    )
    customShortcut.action = .openApplication
    guard let customRegistration = customShortcut.registrationConfiguration(),
          customRegistration.validationIssue == "Choose an application" else {
        fputs("SELF-TEST FAILED: custom shortcut extra validation mismatch\n", stderr)
        return 1
    }
    customShortcut.shortcut = fileManagerShortcut.resolvedShortcut(mapping: .option)
    guard let conflictingCustomRegistration = customShortcut.registrationConfiguration() else {
        fputs("SELF-TEST FAILED: custom shortcut registration conversion mismatch\n", stderr)
        return 1
    }
    let customConflictIssues = GlobalHotkeysService.duplicateIssues(
        configurations: preferences.globalShortcutConfigurations + [conflictingCustomRegistration],
        mapping: .option
    )
    guard customConflictIssues[fileManagerShortcut.id]?.contains(conflictingCustomRegistration.title) == true,
          customConflictIssues[customShortcut.id]?.contains(fileManagerShortcut.title) == true else {
        fputs("SELF-TEST FAILED: custom shortcut conflict was not reported on both bindings\n", stderr)
        return 1
    }

    guard !PowerAction.lockScreen.requiresConfirmation,
          PowerAction.sleep.requiresConfirmation,
          PowerAction.logOut.requiresConfirmation,
          PowerAction.restart.requiresConfirmation,
          PowerAction.shutDown.requiresConfirmation else {
        fputs("SELF-TEST FAILED: power confirmation policy mismatch\n", stderr)
        return 1
    }

    let placementArea = CGRect(x: 10, y: 20, width: 1000, height: 700)
    let taskViewApplicationURL = NSWorkspace.shared.urlForApplication(
        withBundleIdentifier: SystemShortcutService.taskViewBundleIdentifier
    )
    guard WindowPlacementGeometry.frame(for: .leftHalf, in: placementArea)
            == CGRect(x: 10, y: 20, width: 500, height: 700),
          WindowPlacementGeometry.frame(for: .topRight, in: placementArea)
            == CGRect(x: 510, y: 370, width: 500, height: 350),
          (taskViewApplicationURL.flatMap { Bundle(url: $0)?.bundleIdentifier })
            == SystemShortcutService.taskViewBundleIdentifier,
          ClipboardHistoryService.recording(" second ", in: ["first", "second"])
            == ["second", "first"],
          ClipboardHistoryService.recording("", in: ["first"]) == ["first"] else {
        fputs("SELF-TEST FAILED: Windows shortcut service policy mismatch\n", stderr)
        return 1
    }

    guard InputSourcePresentation.abbreviation(languageCode: "en-US", fallbackName: "ABC") == "ENG",
          InputSourcePresentation.abbreviation(languageCode: "zh-Hans", fallbackName: "Pinyin") == "中",
          InputSourcePresentation.abbreviation(languageCode: nil, fallbackName: "ABC") == "ABC",
          InputSourceTrayPresentation.fontSize(for: "ENG") == 12,
          InputSourceTrayPresentation.fontSize(for: "中") == 15,
          InputSourceCycling.nextID(sourceIDs: [], currentID: "missing") == nil,
          InputSourceCycling.nextID(sourceIDs: ["abc", "pinyin"], currentID: "missing") == "abc",
          InputSourceCycling.nextID(sourceIDs: ["abc", "pinyin"], currentID: "abc") == "pinyin",
          InputSourceCycling.nextID(sourceIDs: ["abc", "pinyin"], currentID: "pinyin") == "abc",
          InputSourceCycling.previousID(sourceIDs: [], currentID: "missing") == nil,
          InputSourceCycling.previousID(sourceIDs: ["abc", "pinyin"], currentID: "missing") == "pinyin",
          InputSourceCycling.previousID(sourceIDs: ["abc", "pinyin"], currentID: "abc") == "pinyin",
          InputSourceCycling.previousID(sourceIDs: ["abc", "pinyin"], currentID: "pinyin") == "abc",
          InputSourcePanelMetrics.contentSize(inputSourceCount: 2) == CGSize(width: 360, height: 215),
          InputSourcePanelMetrics.contentSize(inputSourceCount: 8)
            == InputSourcePanelMetrics.contentSize(inputSourceCount: 5),
          InputSourcePanelGeometry.frame(
              screenFrame: CGRect(x: 0, y: 0, width: 1200, height: 800),
              visibleFrame: CGRect(x: 0, y: 0, width: 1200, height: 775),
              position: .bottom,
              barHeight: 48,
              contentSize: CGSize(width: 360, height: 215)
          ) == CGRect(x: 828, y: 56, width: 360, height: 215),
          InputSourcePanelGeometry.frame(
              screenFrame: CGRect(x: 0, y: 0, width: 1200, height: 800),
              visibleFrame: CGRect(x: 0, y: 0, width: 1200, height: 775),
              position: .top,
              barHeight: 48,
              contentSize: CGSize(width: 360, height: 215)
          ) == CGRect(x: 828, y: 504, width: 360, height: 215),
          InputSourcePanelGeometry.frame(
              screenFrame: CGRect(x: 0, y: 0, width: 1200, height: 800),
              visibleFrame: CGRect(x: 0, y: 0, width: 1200, height: 775),
              position: .left,
              barHeight: 48,
              contentSize: CGSize(width: 360, height: 215)
          ) == CGRect(x: 56, y: 12, width: 360, height: 215),
          InputSourcePanelGeometry.frame(
              screenFrame: CGRect(x: 0, y: 0, width: 1200, height: 800),
              visibleFrame: CGRect(x: 0, y: 0, width: 1200, height: 775),
              position: .right,
              barHeight: 48,
              contentSize: CGSize(width: 360, height: 215)
          ) == CGRect(x: 784, y: 12, width: 360, height: 215) else {
        fputs("SELF-TEST FAILED: input source presentation mismatch\n", stderr)
        return 1
    }

    let clockReferenceDate = Date(timeIntervalSince1970: 1_787_835_075)
    let clockReferenceTimeZone = TimeZone(secondsFromGMT: 0)!
    guard ClockTrayPresentation.time(
        clockReferenceDate,
        showsSeconds: true,
        configuration: preferences.dateTimeFormatConfiguration,
        timeZone: clockReferenceTimeZone
    ) == "12:51:15",
    ClockTrayPresentation.time(
        clockReferenceDate,
        showsSeconds: false,
        configuration: preferences.dateTimeFormatConfiguration,
        timeZone: clockReferenceTimeZone
    ) == "12:51",
    ClockTrayPresentation.date(
        clockReferenceDate,
        configuration: preferences.dateTimeFormatConfiguration,
        timeZone: clockReferenceTimeZone
    ) == "8/27/2026",
    AdditionalClockPresentation.relativeDay(
        for: Date(timeIntervalSince1970: 3_600),
        targetTimeZone: TimeZone(secondsFromGMT: -21_600)!,
        localTimeZone: clockReferenceTimeZone
    ) == .yesterday else {
        fputs("SELF-TEST FAILED: Windows tray clock presentation mismatch\n", stderr)
        return 1
    }

    var dateFormatReferenceComponents = DateComponents()
    dateFormatReferenceComponents.calendar = Calendar(identifier: .gregorian)
    dateFormatReferenceComponents.timeZone = clockReferenceTimeZone
    dateFormatReferenceComponents.year = 2026
    dateFormatReferenceComponents.month = 7
    dateFormatReferenceComponents.day = 1
    let dateFormatReferenceDate = dateFormatReferenceComponents.date!
    let lunarDateConfiguration = DateTimeFormatConfiguration(
        calendarKind: .gregorian,
        firstDayOfWeek: .sunday,
        shortDatePattern: "yyyy/M/d",
        longDatePattern: "yyyy年M月d日",
        longDateIncludesLunar: true,
        shortTimePattern: "HH:mm",
        longTimePattern: "HH:mm:ss",
        amSymbol: "AM",
        pmSymbol: "PM"
    )
    let lunarDateExample = DateTimeFormatter.longDateString(
        from: dateFormatReferenceDate,
        configuration: lunarDateConfiguration,
        timeZone: clockReferenceTimeZone
    )
    guard DateTimeFormatCatalog.shortDatePatterns.contains("yyyy/M/d"),
          DateTimeFormatCatalog.shortDatePatterns.contains("yyyy/MM/dd"),
          DateTimeFormatter.string(
              from: dateFormatReferenceDate,
              pattern: "yyyy/M/d",
              configuration: preferences.dateTimeFormatConfiguration,
              timeZone: clockReferenceTimeZone
          ) == "2026/7/1",
          DateTimeFormatter.string(
              from: dateFormatReferenceDate,
              pattern: "yyyy/MM/dd",
              configuration: preferences.dateTimeFormatConfiguration,
              timeZone: clockReferenceTimeZone
          ) == "2026/07/01",
          DateTimeFormatter.string(
              from: dateFormatReferenceDate,
              pattern: "yyyy年M月d日",
              configuration: preferences.dateTimeFormatConfiguration,
              timeZone: clockReferenceTimeZone
          ) == "2026年7月1日",
          DateTimeFormatter.string(
              from: dateFormatReferenceDate,
              pattern: "yyyy年MM月dd日",
              configuration: preferences.dateTimeFormatConfiguration,
              timeZone: clockReferenceTimeZone
          ) == "2026年07月01日",
          lunarDateExample.hasPrefix("2026年7月1日"),
          lunarDateExample.contains("农历") else {
        fputs("SELF-TEST FAILED: date format catalog mismatch\n", stderr)
        return 1
    }

    let symbolConfiguration = DateTimeFormatConfiguration(
        calendarKind: .gregorian, firstDayOfWeek: .sunday,
        shortDatePattern: "yyyy/M/d", longDatePattern: "yyyy年M月d日", longDateIncludesLunar: true,
        shortTimePattern: "h:mm a", longTimePattern: "h:mm:ss a", amSymbol: "上午", pmSymbol: "下午"
    )
    let dateCacheChecks: [(Date, DateTimeFormatConfiguration, TimeZone, String)] = [
        (dateFormatReferenceDate, lunarDateConfiguration, clockReferenceTimeZone, "2026/7/1"),
        (dateFormatReferenceDate.addingTimeInterval(86_399), lunarDateConfiguration, clockReferenceTimeZone, "2026/7/1"),
        (dateFormatReferenceDate.addingTimeInterval(86_400), lunarDateConfiguration, clockReferenceTimeZone, "2026/7/2"),
        (dateFormatReferenceDate, lunarDateConfiguration, TimeZone(secondsFromGMT: -28_800)!, "2026/6/30"),
        (dateFormatReferenceDate, preferences.dateTimeFormatConfiguration, clockReferenceTimeZone, "7/1/2026")
    ]
    for (date, configuration, zone, expected) in dateCacheChecks {
        guard ClockTrayPresentation.date(date, configuration: configuration, timeZone: zone) == expected else {
            fputs("SELF-TEST FAILED: clock date cache leaked across date, format or timezone changes\n", stderr)
            return 1
        }
    }
    for (configuration, expected) in [(lunarDateConfiguration, "AM"), (symbolConfiguration, "上午"), (lunarDateConfiguration, "AM")] {
        guard DateTimeFormatter.string(from: dateFormatReferenceDate, pattern: "a", configuration: configuration, timeZone: clockReferenceTimeZone) == expected else {
            fputs("SELF-TEST FAILED: formatter cache leaked AM/PM symbols\n", stderr)
            return 1
        }
    }
    let clockWidthFont = NSFont.monospacedDigitSystemFont(ofSize: WindowsTrayIconMetrics.clockFontSize, weight: .regular)
    for clockText in ["00:00:00", "11:11:11", "23:59:59", "1:11 AM", "11:11 PM", "上午 11:11", "1\u{FE0F}:11"] {
        let expectedWidth = max(WindowsTrayIconMetrics.squareControlWidth,
            ceil((clockText as NSString).size(withAttributes: [.font: clockWidthFont]).width)
                + 2 * WindowsTrayIconMetrics.horizontalContentPadding)
        guard ClockTrayView.controlWidth(time: clockText, date: nil) == expectedWidth else {
            fputs("SELF-TEST FAILED: cached clock width changed glyph measurement\n", stderr)
            return 1
        }
    }

    guard BatteryPresentationState.resolve(level: 82, isCharging: false, isLowPowerModeEnabled: false) == .normal,
          BatteryPresentationState.resolve(level: 82, isCharging: true, isLowPowerModeEnabled: false) == .charging,
          BatteryPresentationState.resolve(level: 20, isCharging: false, isLowPowerModeEnabled: false) == .saver,
          BatteryPresentationState.resolve(level: 82, isCharging: false, isLowPowerModeEnabled: true) == .saver,
          BatteryPresentationState.resolve(level: 6, isCharging: false, isLowPowerModeEnabled: false) == .critical,
          VolumeAdjustmentPolicy.shouldUnmute(targetVolume: 0.5),
          VolumeAdjustmentPolicy.shouldUnmute(targetVolume: 1),
          !VolumeAdjustmentPolicy.shouldUnmute(targetVolume: 0),
          !VolumeAdjustmentPolicy.shouldUnmute(targetVolume: -0.1),
          QuickSettingsPanelMetrics.contentSize == CGSize(width: 360, height: 335),
          QuickSettingsPanelMetrics.settingsGridHeight == 213,
          QuickSettingsPanelMetrics.settingsPageCount == 2,
          QuickSettingsPanelMetrics.tileSize == CGSize(width: 96, height: 47),
          QuickSettingsPanelMetrics.splitSegmentWidth == 47.5,
          QuickSettingsPanelMetrics.splitDividerOpacity == 0.08,
          QuickSettingsPanelMetrics.volumeHeight == 72,
          QuickSettingsPanelMetrics.footerHeight == 48,
          QuickSettingsPanelMetrics.footerLeadingPadding == 24,
          QuickSettingsPanelMetrics.footerTrailingPadding == 16,
          QuickSettingsPanelMetrics.detailHeaderHeight == 52,
          QuickSettingsPanelMetrics.detailContentHeight == 233,
          QuickSettingsPanelMetrics.detailBackButtonSize == 40,
          QuickSettingsPanelMetrics.detailBackButtonCornerRadius == 4,
          QuickSettingsPanelMetrics.accessibilityRowHeight == 55,
          QuickSettingsPanelMetrics.accessibilityIconColumnWidth == 22,
          QuickSettingsPanelMetrics.accessibilityStatusColumnWidth == 24,
          QuickSettingsPanelMetrics.accessibilityToggleSize == CGSize(width: 40, height: 20),
          QuickSettingsPanelOpeningPolicy.shouldPresent(isVisible: false),
          !QuickSettingsPanelOpeningPolicy.shouldPresent(isVisible: true),
          WindowsVolumeSliderMetrics.trackHeight == 4,
          WindowsVolumeSliderMetrics.thumbDiameter == 20,
          WindowsVolumeSliderMetrics.normalIndicatorDiameter == 10,
          WindowsVolumeSliderMetrics.pressedIndicatorDiameter == 8,
          WindowsVolumeSliderGeometry.thumbCenter(value: 0, width: 200) == 10,
          WindowsVolumeSliderGeometry.thumbCenter(value: 0.5, width: 200) == 100,
          WindowsVolumeSliderGeometry.thumbCenter(value: 1, width: 200) == 190,
          WindowsVolumeSliderGeometry.value(at: 0, width: 200) == 0,
          WindowsVolumeSliderGeometry.value(at: 100, width: 200) == 0.5,
          WindowsVolumeSliderGeometry.value(at: 200, width: 200) == 1,
          QuickSettingsPageNavigation.targetPage(currentPage: 0, deltaY: -1, pageCount: 2) == 1,
          QuickSettingsPageNavigation.targetPage(currentPage: 1, deltaY: -1, pageCount: 2) == 1,
          QuickSettingsPageNavigation.targetPage(currentPage: 1, deltaY: 1, pageCount: 2) == 0,
          QuickSettingsPageNavigation.targetPage(currentPage: 0, deltaY: 1, pageCount: 2) == 0,
          WiFiScanIssue.locationAuthorizationRequired != .locationPermissionDenied,
          WiFiScanIssue.locationPermissionDenied != .scanFailed,
          WiFiConnectionPresentation.resolve(poweredOn: false, ssid: nil, hasLocationAccess: false) == .off,
          WiFiConnectionPresentation.resolve(poweredOn: true, ssid: nil, hasLocationAccess: false) == .locationAccessRequired,
          WiFiConnectionPresentation.resolve(poweredOn: true, ssid: nil, hasLocationAccess: true) == .notConnected,
          WiFiConnectionPresentation.resolve(poweredOn: true, ssid: "Office", hasLocationAccess: false) == .connected("Office"),
          QuickSettingsPanelGeometry.frame(
              screenFrame: CGRect(x: 0, y: 0, width: 1200, height: 800),
              visibleFrame: CGRect(x: 0, y: 0, width: 1200, height: 775),
              position: .bottom,
              barHeight: 48
          ) == CGRect(x: 828, y: 56, width: 360, height: 335),
          QuickSettingsPanelGeometry.frame(
              screenFrame: CGRect(x: 0, y: 0, width: 1200, height: 800),
              visibleFrame: CGRect(x: 0, y: 0, width: 1200, height: 775),
              position: .top,
              barHeight: 48
          ) == CGRect(x: 828, y: 384, width: 360, height: 335),
          QuickSettingsPanelGeometry.frame(
              screenFrame: CGRect(x: 0, y: 0, width: 1200, height: 800),
              visibleFrame: CGRect(x: 0, y: 0, width: 1200, height: 775),
              position: .left,
              barHeight: 48
          ) == CGRect(x: 56, y: 12, width: 360, height: 335),
          QuickSettingsPanelGeometry.frame(
              screenFrame: CGRect(x: 0, y: 0, width: 1200, height: 800),
              visibleFrame: CGRect(x: 0, y: 0, width: 1200, height: 775),
              position: .right,
              barHeight: 48
          ) == CGRect(x: 784, y: 12, width: 360, height: 335) else {
        fputs("SELF-TEST FAILED: quick settings presentation mismatch\n", stderr)
        return 1
    }

    guard DockExitPolicy.shouldRestoreDock(configuration: DockConfiguration(
        autohide: true,
        autohideDelay: 1000,
        autohideTimeModifier: 0
    )),
    !DockExitPolicy.shouldRestoreDock(configuration: DockConfiguration(
        autohide: false,
        autohideDelay: 1000,
        autohideTimeModifier: 0
    )),
    !DockExitPolicy.shouldRestoreDock(configuration: DockConfiguration(
        autohide: true,
        autohideDelay: nil,
        autohideTimeModifier: nil
    )) else {
        fputs("SELF-TEST FAILED: Dock exit policy mismatch\n", stderr)
        return 1
    }

    defaults.set(true, forKey: "wintaskbar.dockHidden")
    guard DockToggleService(defaults: defaults).isDockHidden else {
        fputs("SELF-TEST FAILED: Dock launch preference was not restored\n", stderr)
        return 1
    }
    defaults.set(false, forKey: "wintaskbar.dockHidden")
    guard !DockToggleService(defaults: defaults).isDockHidden else {
        fputs("SELF-TEST FAILED: disabled Dock launch preference was ignored\n", stderr)
        return 1
    }

    let rightMenuFrame = StartMenuGeometry.frame(
        screenFrame: NSRect(x: 0, y: 0, width: 1200, height: 800),
        visibleFrame: NSRect(x: 0, y: 0, width: 1200, height: 775),
        position: .right,
        barHeight: 52,
        heightMode: .standard,
        oppositeEnd: false
    )
    guard rightMenuFrame == NSRect(x: 740, y: 308, width: 400, height: 480) else {
        fputs("SELF-TEST FAILED: start menu corner anchoring mismatch\n", stderr)
        return 1
    }

    let bottomMenuFrame = StartMenuGeometry.frame(
        screenFrame: NSRect(x: 0, y: 0, width: 1200, height: 800),
        visibleFrame: NSRect(x: 0, y: 0, width: 1200, height: 775),
        position: .bottom,
        barHeight: 52,
        heightMode: .standard,
        oppositeEnd: false
    )
    let bottomContextFrame = StartMenuGeometry.anchoredFrame(
        screenFrame: NSRect(x: 0, y: 0, width: 1200, height: 800),
        visibleFrame: NSRect(x: 0, y: 0, width: 1200, height: 775),
        position: .bottom,
        barHeight: 52,
        contentSize: StartButtonContextMenuMetrics.rootSize,
        oppositeEnd: false
    )
    guard bottomMenuFrame.origin == CGPoint(x: 12, y: 60),
          bottomContextFrame.origin == bottomMenuFrame.origin,
          StartButtonPowerMenuGeometry.frame(
              parentFrame: bottomContextFrame,
              contentSize: StartButtonContextMenuMetrics.powerSize,
              screenFrame: NSRect(x: 0, y: 0, width: 1200, height: 800)
          ).origin == CGPoint(x: 260, y: 60) else {
        fputs("SELF-TEST FAILED: start surface spacing mismatch\n", stderr)
        return 1
    }

    guard StartMenuMotion.dismissedFrame(from: bottomMenuFrame, position: .bottom).origin
        == CGPoint(x: 12, y: 44),
        StartMenuMotion.dismissedFrame(from: bottomMenuFrame, position: .top).origin
        == CGPoint(x: 12, y: 76),
        StartMenuMotion.dismissedFrame(from: bottomMenuFrame, position: .left).origin
        == CGPoint(x: -4, y: 60),
        StartMenuMotion.dismissedFrame(from: bottomMenuFrame, position: .right).origin
        == CGPoint(x: 28, y: 60),
        StartMenuMotion.entranceDuration == 0.25,
        StartMenuMotion.exitDuration == 0.167,
        StartMenuMotion.fadeDuration == 0.083 else {
        fputs("SELF-TEST FAILED: start menu motion mismatch\n", stderr)
        return 1
    }

    guard RunningIndicatorLayout.underline(
        position: .bottom,
        cellSize: 40,
        isActive: true,
        highlightStyle: .windows
    ) == RunningIndicatorLayout(width: 24, height: 2, opacity: 1, edgePadding: 3),
    RunningIndicatorLayout.underline(
        position: .left,
        cellSize: 40,
        isActive: false,
        highlightStyle: .mac
    ) == RunningIndicatorLayout(width: 2, height: 14, opacity: 0.7, edgePadding: -3),
    RunningIndicatorLayout.underline(
        position: .bottom,
        cellSize: 40,
        isActive: false,
        highlightStyle: .windows,
        requestsAttention: true
    ) == RunningIndicatorLayout(width: 30, height: 2, opacity: 0.7, edgePadding: 3),
    RunningIndicatorLayout.dot(highlightStyle: .windows)
        == RunningIndicatorLayout(width: 4, height: 4, opacity: 0.7, edgePadding: 3),
    RunningIndicatorLayout.dot(highlightStyle: .mac)
        == RunningIndicatorLayout(width: 4, height: 4, opacity: 0.7, edgePadding: -2) else {
        fputs("SELF-TEST FAILED: running indicator geometry mismatch\n", stderr)
        return 1
    }

    guard TaskbarItemGeometry.calculate(
        barHeight: 48,
        iconScale: 1,
        iconPadding: 0.06
    ) == TaskbarItemGeometry(cellSize: 40, iconSize: 35.2) else {
        fputs("SELF-TEST FAILED: taskbar item geometry mismatch\n", stderr)
        return 1
    }

    let fittingScreen = WindowFittingScreenBox(
        frame: CGRect(x: 0, y: 0, width: 1200, height: 800),
        visibleFrame: CGRect(x: 0, y: 0, width: 1200, height: 775)
    )
    guard WindowFittingGeometry.freeRect(
        on: fittingScreen,
        position: .bottom,
        barHeight: 48
    ) == CGRect(x: 0, y: 51, width: 1200, height: 724),
    WindowFittingGeometry.freeRect(
        on: fittingScreen,
        position: .top,
        barHeight: 48
    ) == CGRect(x: 0, y: 0, width: 1200, height: 724),
    WindowFittingGeometry.freeRect(
        on: fittingScreen,
        position: .left,
        barHeight: 48
    ) == CGRect(x: 51, y: 0, width: 1149, height: 775),
    WindowFittingGeometry.freeRect(
        on: fittingScreen,
        position: .right,
        barHeight: 48
    ) == CGRect(x: 0, y: 0, width: 1149, height: 775),
    WindowFittingGeometry.freeRect(
        on: fittingScreen,
        position: .bottom,
        barHeight: 0
    ) == fittingScreen.visibleFrame,
    WindowFittingGeometry.clampedRect(
        CGRect(x: 100, y: 20, width: 600, height: 500),
        on: fittingScreen,
        position: .bottom,
        barHeight: 48
    ) == CGRect(x: 100, y: 51, width: 600, height: 500),
    WindowFittingGeometry.clampedRect(
        CGRect(x: 100, y: 300, width: 600, height: 500),
        on: fittingScreen,
        position: .top,
        barHeight: 48
    ) == CGRect(x: 100, y: 224, width: 600, height: 500),
    WindowFittingGeometry.clampedRect(
        CGRect(x: 20, y: 100, width: 600, height: 500),
        on: fittingScreen,
        position: .left,
        barHeight: 48
    ) == CGRect(x: 51, y: 100, width: 600, height: 500),
    WindowFittingGeometry.clampedRect(
        CGRect(x: 900, y: 100, width: 300, height: 400),
        on: fittingScreen,
        position: .right,
        barHeight: 48
    ) == CGRect(x: 849, y: 100, width: 300, height: 400),
    WindowFittingGeometry.clampedRect(
        CGRect(x: 100, y: -100, width: 600, height: 900),
        on: fittingScreen,
        position: .bottom,
        barHeight: 48
    ) == CGRect(x: 100, y: 51, width: 600, height: 724),
    WindowFittingGeometry.clampedRect(
        CGRect(x: 100, y: 100, width: 600, height: 500),
        on: fittingScreen,
        position: .bottom,
        barHeight: 48
    ) == nil,
    WindowFittingGeometry.reservationTarget(
        for: fittingScreen.visibleFrame,
        on: fittingScreen,
        position: .bottom,
        barHeight: 48
    ) == CGRect(x: 0, y: 51, width: 1200, height: 724),
    WindowFittingGeometry.reservationTarget(
        for: fittingScreen.visibleFrame,
        on: fittingScreen,
        position: .top,
        barHeight: 48
    ) == CGRect(x: 0, y: 0, width: 1200, height: 724),
    WindowFittingGeometry.reservationTarget(
        for: fittingScreen.visibleFrame,
        on: fittingScreen,
        position: .left,
        barHeight: 48
    ) == CGRect(x: 51, y: 0, width: 1149, height: 775),
    WindowFittingGeometry.reservationTarget(
        for: fittingScreen.visibleFrame,
        on: fittingScreen,
        position: .right,
        barHeight: 48
    ) == CGRect(x: 0, y: 0, width: 1149, height: 775),
    WindowFittingGeometry.reservationTarget(
        for: CGRect(x: 0, y: 0, width: 600, height: 387.5),
        on: fittingScreen,
        position: .bottom,
        barHeight: 48
    ) == CGRect(x: 0, y: 51, width: 600, height: 336.5),
    WindowFittingGeometry.reservationTarget(
        for: fittingScreen.frame,
        on: fittingScreen,
        position: .bottom,
        barHeight: 48
    ) == nil,
    WindowFittingGeometry.reservationTarget(
        for: fittingScreen.visibleFrame,
        on: fittingScreen,
        position: .bottom,
        barHeight: 0
    ) == nil,
    WindowFittingGeometry.reservationTarget(
        for: CGRect(x: 100, y: 0, width: 600, height: 500),
        on: fittingScreen,
        position: .bottom,
        barHeight: 48
    ) == nil,
    WindowFittingGeometry.cocoaFrame(
        axPosition: CGPoint(x: 80, y: 120),
        size: CGSize(width: 600, height: 400),
        primaryHeight: 800
    ) == CGRect(x: 80, y: 280, width: 600, height: 400),
    WindowFittingGeometry.axPosition(
        cocoaFrame: CGRect(x: 80, y: 280, width: 600, height: 400),
        primaryHeight: 800
    ) == CGPoint(x: 80, y: 120),
    WindowFittingGeometry.isFullScreen(fittingScreen.frame, in: [fittingScreen]),
    !WindowFittingGeometry.isFullScreen(
        fittingScreen.frame.offsetBy(dx: 0, dy: -10),
        in: [fittingScreen]
    ) else {
        fputs("SELF-TEST FAILED: window fitting geometry mismatch\n", stderr)
        return 1
    }

    let leftFittingScreen = WindowFittingScreenBox(
        frame: CGRect(x: -1200, y: 0, width: 1200, height: 800),
        visibleFrame: CGRect(x: -1200, y: 0, width: 1200, height: 775)
    )
    guard WindowFittingGeometry.reservationTarget(
        for: leftFittingScreen.visibleFrame,
        on: leftFittingScreen,
        position: .bottom,
        barHeight: 48
    ) == CGRect(x: -1200, y: 51, width: 1200, height: 724) else {
        fputs("SELF-TEST FAILED: multi-display window reservation mismatch\n", stderr)
        return 1
    }

    let originalWindowFrame = CGRect(x: 140, y: 120, width: 720, height: 520)
    let reservedWindowFrame = CGRect(x: 0, y: 51, width: 1200, height: 724)
    let reservationState = WindowReservationState(
        originalFrame: originalWindowFrame,
        systemFrame: fittingScreen.visibleFrame,
        reservedFrame: reservedWindowFrame
    )
    let startupReservationState = WindowReservationState(
        originalFrame: nil,
        systemFrame: fittingScreen.visibleFrame,
        reservedFrame: reservedWindowFrame
    )
    guard WindowReservationPolicy.action(
        current: fittingScreen.visibleFrame,
        previous: originalWindowFrame,
        managed: nil,
        screen: fittingScreen,
        position: .bottom,
        barHeight: 48
    ) == .reserve(reservationState),
    WindowReservationPolicy.action(
        current: fittingScreen.visibleFrame,
        previous: fittingScreen.visibleFrame,
        managed: nil,
        screen: fittingScreen,
        position: .bottom,
        barHeight: 48
    ) == .reserve(startupReservationState),
    WindowReservationPolicy.action(
        current: reservedWindowFrame,
        previous: reservedWindowFrame,
        managed: reservationState,
        screen: fittingScreen,
        position: .bottom,
        barHeight: 48
    ) == .none,
    WindowReservationPolicy.action(
        current: fittingScreen.visibleFrame,
        previous: reservedWindowFrame,
        managed: reservationState,
        screen: fittingScreen,
        position: .bottom,
        barHeight: 48
    ) == .restore(originalWindowFrame),
    WindowReservationPolicy.action(
        current: originalWindowFrame,
        previous: reservedWindowFrame,
        managed: reservationState,
        screen: fittingScreen,
        position: .bottom,
        barHeight: 48
    ) == .release else {
        fputs("SELF-TEST FAILED: window reservation state mismatch\n", stderr)
        return 1
    }

    guard TaskbarPanel.desktopCollectionBehavior.contains(.canJoinAllSpaces),
          TaskbarPanel.desktopCollectionBehavior.contains(.stationary),
          !TaskbarPanel.desktopCollectionBehavior.contains(.fullScreenAuxiliary) else {
        fputs("SELF-TEST FAILED: taskbar full-screen policy mismatch\n", stderr)
        return 1
    }

    let shownBottomTaskbar = CGRect(x: 0, y: 0, width: 1200, height: 48)
    let shownTopTaskbar = CGRect(x: 0, y: 727, width: 1200, height: 48)
    let shownLeftTaskbar = CGRect(x: 0, y: 0, width: 48, height: 800)
    let shownRightTaskbar = CGRect(x: 1152, y: 0, width: 48, height: 800)
    guard TaskbarAutoHideGeometry.hiddenFrame(
        from: shownBottomTaskbar,
        position: .bottom
    ) == CGRect(x: 0, y: -48, width: 1200, height: 48),
    TaskbarAutoHideGeometry.hiddenFrame(
        from: shownTopTaskbar,
        position: .top
    ) == CGRect(x: 0, y: 775, width: 1200, height: 48),
    TaskbarAutoHideGeometry.hiddenFrame(
        from: shownLeftTaskbar,
        position: .left
    ) == CGRect(x: -48, y: 0, width: 48, height: 800),
    TaskbarAutoHideGeometry.hiddenFrame(
        from: shownRightTaskbar,
        position: .right
    ) == CGRect(x: 1200, y: 0, width: 48, height: 800),
    TaskbarAutoHideGeometry.revealZone(
        screenFrame: fittingScreen.frame,
        visibleFrame: fittingScreen.visibleFrame,
        position: .bottom
    ) == CGRect(x: 0, y: 0, width: 1200, height: 2),
    TaskbarAutoHideGeometry.revealZone(
        screenFrame: fittingScreen.frame,
        visibleFrame: fittingScreen.visibleFrame,
        position: .top
    ) == CGRect(x: 0, y: 773, width: 1200, height: 2),
    TaskbarAutoHideGeometry.revealZone(
        screenFrame: fittingScreen.frame,
        visibleFrame: fittingScreen.visibleFrame,
        position: .left
    ) == CGRect(x: 0, y: 0, width: 2, height: 800),
    TaskbarAutoHideGeometry.revealZone(
        screenFrame: fittingScreen.frame,
        visibleFrame: fittingScreen.visibleFrame,
        position: .right
    ) == CGRect(x: 1198, y: 0, width: 2, height: 800),
    TaskbarAutoHidePolicy.shouldHide(
        isEnabled: true,
        pointerIsInsideTaskbar: false,
        hasVisibleSurface: false,
        hasPendingAttention: false,
        isMouseButtonPressed: false
    ),
    !TaskbarAutoHidePolicy.shouldHide(
        isEnabled: true,
        pointerIsInsideTaskbar: true,
        hasVisibleSurface: false,
        hasPendingAttention: false,
        isMouseButtonPressed: false
    ),
    !TaskbarAutoHidePolicy.shouldHide(
        isEnabled: true,
        pointerIsInsideTaskbar: false,
        hasVisibleSurface: true,
        hasPendingAttention: false,
        isMouseButtonPressed: false
    ),
    !TaskbarAutoHidePolicy.shouldHide(
        isEnabled: true,
        pointerIsInsideTaskbar: false,
        hasVisibleSurface: false,
        hasPendingAttention: true,
        isMouseButtonPressed: false
    ),
    !TaskbarAutoHidePolicy.shouldHide(
        isEnabled: true,
        pointerIsInsideTaskbar: false,
        hasVisibleSurface: false,
        hasPendingAttention: false,
        isMouseButtonPressed: true
    ) else {
        fputs("SELF-TEST FAILED: taskbar auto-hide geometry or policy mismatch\n", stderr)
        return 1
    }

    let previewScreen = CGRect(x: 0, y: 0, width: 1200, height: 800)
    let previewSize = CGSize(width: 340, height: 130)
    let firstPreviewOwner = WindowPreviewOwnerID(displayID: 1, bundleIdentifier: "com.example.first")
    let secondPreviewOwner = WindowPreviewOwnerID(displayID: 1, bundleIdentifier: "com.example.second")
    let immediatePreviewController = WindowPreviewPanelController()
    immediatePreviewController.pin(ownerID: firstPreviewOwner)
    immediatePreviewController.activate(ownerID: secondPreviewOwner)
    var pinnedPreviewDismissed = false
    immediatePreviewController.scheduleDismissal(ownerID: firstPreviewOwner) {
        pinnedPreviewDismissed = true
    }
    guard immediatePreviewController.activeOwnerID == firstPreviewOwner,
          immediatePreviewController.isPinned,
          !pinnedPreviewDismissed else {
        fputs("SELF-TEST FAILED: pinned window preview activation mismatch\n", stderr)
        return 1
    }
    immediatePreviewController.pin(ownerID: secondPreviewOwner)
    guard immediatePreviewController.activeOwnerID == secondPreviewOwner,
          immediatePreviewController.isPinned else {
        fputs("SELF-TEST FAILED: pinned window preview replacement mismatch\n", stderr)
        return 1
    }
    immediatePreviewController.dismissAll()
    guard immediatePreviewController.activeOwnerID == nil,
          !immediatePreviewController.isPinned else {
        fputs("SELF-TEST FAILED: pinned window preview dismissal mismatch\n", stderr)
        return 1
    }
    let landscapePreviewWindow = WindowInfo(
        windowID: 1,
        title: "Landscape",
        ownerPID: 1,
        frame: CGRect(x: 0, y: 0, width: 1920, height: 1080),
        isMinimized: false
    )
    let portraitPreviewWindow = WindowInfo(
        windowID: 2,
        title: "Portrait",
        ownerPID: 1,
        frame: CGRect(x: 0, y: 0, width: 1080, height: 1920),
        isMinimized: false
    )
    let minimizedPreviewWindow = WindowInfo(
        windowID: 3,
        title: "Minimized",
        ownerPID: 1,
        frame: CGRect(x: 100, y: 100, width: 900, height: 600),
        isMinimized: true
    )
    let jumpListScreen = CGRect(x: 0, y: 0, width: 1200, height: 800)
    let jumpListSize = TaskbarJumpListMetrics.contentSize(
        shortcutCount: 0,
        recentCount: 0,
        isRunning: false
    )
    let jumpListShortcuts = (0..<9).map {
        PinnedShortcut(id: "shortcut-\($0)", name: "Shortcut \($0)", target: "/tmp/shortcut-\($0)")
    }
    let jumpListRecent = (0..<7).map {
        RecentDocument(
            url: URL(fileURLWithPath: "/tmp/recent-\($0)", isDirectory: true),
            label: "Recent \($0)"
        )
    }
    let jumpListModel = TaskbarJumpListModel(
        shortcuts: jumpListShortcuts,
        recentDocuments: jumpListRecent,
        isPinned: true,
        windowCount: 2
    )
    let recentHistory = RecentDocumentsHistory.recording(
        bundleID: "test.app",
        folder: "file:///tmp/new/",
        in: ["test.app": ["file:///tmp/old/", "file:///tmp/new/"]],
        limit: 10
    )
    defaults.set(["test.app": ["file:///tmp/project/"]], forKey: "winbar.recentProjects")
    let recentDocuments = RecentDocumentsService(defaults: defaults)
    var taskbarItemOrder = TaskbarItemOrder()
    let initialTaskbarOrder = taskbarItemOrder.reconcile(
        pinnedBundleIDs: ["finder"],
        runningBundleIDs: ["finder", "safari", "terminal"]
    )
    let pinnedInPlaceTaskbarOrder = taskbarItemOrder.reconcile(
        pinnedBundleIDs: ["finder", "terminal"],
        runningBundleIDs: ["finder", "safari", "terminal"]
    )
    let unpinnedExitTaskbarOrder = taskbarItemOrder.reconcile(
        pinnedBundleIDs: ["finder", "terminal"],
        runningBundleIDs: ["finder", "terminal"]
    )
    let pinnedExitTaskbarOrder = taskbarItemOrder.reconcile(
        pinnedBundleIDs: ["finder", "terminal"],
        runningBundleIDs: ["finder"]
    )
    let movedTaskbarItem = taskbarItemOrder.move("terminal", relativeTo: "finder", after: false)
    let liveReorderedTaskbarOrder = taskbarItemOrder.bundleIDs
    var previewSelection = WindowPreviewSelection()
    previewSelection.activate(firstPreviewOwner)
    previewSelection.activate(secondPreviewOwner)
    let staleDismissalChangedSelection = previewSelection.dismiss(firstPreviewOwner)
    var previewUpdateSequence = WindowPreviewPanelUpdateSequence()
    let stalePreviewUpdate = previewUpdateSequence.schedule()
    let currentPreviewUpdate = previewUpdateSequence.schedule()
    let remainingPreviewWindows = WindowPreviewClosePolicy.remainingWindows(
        afterClosing: landscapePreviewWindow,
        in: [landscapePreviewWindow, portraitPreviewWindow]
    )
    let previewCurrentFrame = CGRect(x: 350, y: 54, width: 340, height: 130)
    let previewResizedFrame = CGRect(x: 420, y: 54, width: 200, height: 130)
    guard WindowPreviewLayout.axis(for: .top) == .horizontal,
          WindowPreviewLayout.axis(for: .bottom) == .horizontal,
          WindowPreviewLayout.axis(for: .left) == .vertical,
          WindowPreviewLayout.axis(for: .right) == .vertical,
          !staleDismissalChangedSelection,
          previewSelection.activeOwnerID == secondPreviewOwner,
          previewSelection.dismiss(secondPreviewOwner),
          previewSelection.activeOwnerID == nil,
          WindowPreviewPanelTransitionPolicy.shouldAnimate(
              isVisible: true,
              displayedOwnerID: firstPreviewOwner,
              targetOwnerID: secondPreviewOwner,
              currentFrame: previewCurrentFrame,
              targetFrame: previewCurrentFrame
          ),
          !WindowPreviewPanelTransitionPolicy.shouldAnimate(
              isVisible: true,
              displayedOwnerID: secondPreviewOwner,
              targetOwnerID: secondPreviewOwner,
              currentFrame: previewCurrentFrame,
              targetFrame: previewCurrentFrame
          ),
          WindowPreviewPanelTransitionPolicy.shouldAnimate(
              isVisible: true,
              displayedOwnerID: secondPreviewOwner,
              targetOwnerID: secondPreviewOwner,
              currentFrame: previewCurrentFrame,
              targetFrame: previewResizedFrame
          ),
          !WindowPreviewPanelTransitionPolicy.shouldAnimate(
              isVisible: false,
              displayedOwnerID: firstPreviewOwner,
              targetOwnerID: secondPreviewOwner,
              currentFrame: previewCurrentFrame,
              targetFrame: previewResizedFrame
          ),
          remainingPreviewWindows == [portraitPreviewWindow],
          WindowPreviewClosePolicy.remainingWindows(
              afterClosing: portraitPreviewWindow,
              in: [portraitPreviewWindow]
          ).isEmpty,
          !previewUpdateSequence.isCurrent(stalePreviewUpdate),
          previewUpdateSequence.isCurrent(currentPreviewUpdate),
          WindowPreviewHostingPolicy.sizingOptions.isEmpty,
          WindowPreviewPanelMotion.duration == 0.28,
          WindowPreviewPanelMotion.firstControlPoint == CGPoint(x: 0.8, y: 0),
          WindowPreviewPanelMotion.secondControlPoint == CGPoint(x: 0.2, y: 1),
          TaskbarButtonMotion.pressedScale == 0.82,
          TaskbarButtonMotion.pressDuration == 0.06,
          TaskbarButtonMotion.releaseDuration == 0.08,
          jumpListSize == CGSize(width: 292, height: 195),
          TaskbarJumpListMetrics.contentSize(shortcutCount: 0, recentCount: 0, isRunning: true)
              == CGSize(width: 292, height: 238),
          TaskbarJumpListMetrics.contentSize(shortcutCount: 1, recentCount: 0, isRunning: false)
              == CGSize(width: 292, height: 260),
          TaskbarJumpListMetrics.contentSize(shortcutCount: 9, recentCount: 0, isRunning: false)
              == CGSize(width: 292, height: 498),
          TaskbarJumpListMetrics.contentSize(shortcutCount: 9, recentCount: 7, isRunning: false)
              == CGSize(width: 292, height: 733),
          jumpListModel.displayedShortcuts.count == 8,
          jumpListModel.displayedRecentDocuments.count == 6,
          jumpListModel.closeTitle == "Close all windows",
          jumpListModel.canClose,
          TaskbarJumpListModel(shortcuts: [], recentDocuments: [], isPinned: false, windowCount: 0).closeTitle == "Close",
          !TaskbarJumpListModel(shortcuts: [], recentDocuments: [], isPinned: false, windowCount: 0).canClose,
          TaskbarJumpListModel(shortcuts: [], recentDocuments: [], isPinned: false, windowCount: 1).closeTitle == "Close window",
          recentHistory["test.app"] == ["file:///tmp/new/", "file:///tmp/old/"],
          recentDocuments.recentDocuments(forBundleID: "test.app").map(\.label) == ["project"],
          initialTaskbarOrder == ["finder", "safari", "terminal"],
          pinnedInPlaceTaskbarOrder == ["finder", "safari", "terminal"],
          unpinnedExitTaskbarOrder == ["finder", "terminal"],
          pinnedExitTaskbarOrder == ["finder", "terminal"],
          movedTaskbarItem,
          liveReorderedTaskbarOrder == ["terminal", "finder"],
          TaskbarDragMotion.duration == 0.167,
          TaskbarDragMotion.reorderFirstControlPoint == CGPoint(x: 0.55, y: 0.55),
          TaskbarDragMotion.reorderSecondControlPoint == CGPoint(x: 0, y: 1),
          TaskbarDragReorderPolicy.iconCenter(
              pointerLocation: CGPoint(x: 100, y: 20),
              grabOffset: CGSize(width: 12, height: -4),
              horizontal: true,
              fixedCrossAxisPosition: 24
          ) == CGPoint(x: 112, y: 24),
          TaskbarDragReorderPolicy.iconCenter(
              pointerLocation: CGPoint(x: 100, y: 20),
              grabOffset: CGSize(width: 12, height: -4),
              horizontal: false,
              fixedCrossAxisPosition: 36
          ) == CGPoint(x: 36, y: 16),
          RecentDocumentsService.documentURL(from: "file:///tmp/project/")
              == URL(string: "file:///tmp/project/"),
          RecentDocumentsService.documentURL(from: "https://example.com/project/") == nil,
          TaskbarJumpListGeometry.frame(
              anchorFrame: CGRect(x: 500, y: 0, width: 40, height: 48),
              contentSize: jumpListSize,
              position: .bottom,
              screenFrame: jumpListScreen
          ) == CGRect(x: 374, y: 56, width: 292, height: 195),
          TaskbarJumpListGeometry.frame(
              anchorFrame: CGRect(x: 500, y: 752, width: 40, height: 48),
              contentSize: jumpListSize,
              position: .top,
              screenFrame: jumpListScreen
          ) == CGRect(x: 374, y: 549, width: 292, height: 195),
          TaskbarJumpListGeometry.frame(
              anchorFrame: CGRect(x: 0, y: 300, width: 48, height: 40),
              contentSize: jumpListSize,
              position: .left,
              screenFrame: jumpListScreen
          ) == CGRect(x: 56, y: 222.5, width: 292, height: 195),
          TaskbarJumpListGeometry.frame(
              anchorFrame: CGRect(x: 1152, y: 300, width: 48, height: 40),
              contentSize: jumpListSize,
              position: .right,
              screenFrame: jumpListScreen
          ) == CGRect(x: 852, y: 222.5, width: 292, height: 195),
          TaskbarJumpListGeometry.frame(
              anchorFrame: CGRect(x: 0, y: 0, width: 40, height: 48),
              contentSize: jumpListSize,
              position: .bottom,
              screenFrame: jumpListScreen
          ).minX == 8,
          TaskbarContextMenuMetrics.rootSize == CGSize(width: 164, height: 268),
          TaskbarContextMenuMetrics.rootRowCount
              == CGFloat(TaskbarContextMenuSection.allCases.count + 4),
          TaskbarContextMenuSection.allCases.map(\.title) == [
              "Terminal", "Go To", "Apps", "Windows"
          ],
          TaskbarContextMenuSection.goTo.submenuTitles(terminals: []) == [
              "Folder", "Go to Folder…", "Connect to Server…", "Run…", "Settings"
          ],
          TaskbarContextMenuSection.windows.submenuDividerCount == 1,
          TaskbarContextNestedSection.folders.titles.count == 15,
          TaskbarContextNestedSection.folders.dividerCount == 2,
          TaskbarContextNestedSection.settings.titles.count == 8,
          TaskbarContextMenuGeometry.rootFrame(
              clickPoint: CGPoint(x: 700, y: 24),
              taskbarFrame: CGRect(x: 0, y: 0, width: 1200, height: 48),
              contentSize: TaskbarContextMenuMetrics.rootSize,
              position: .bottom,
              screenFrame: jumpListScreen
          ) == CGRect(x: 618, y: 56, width: 164, height: 268),
          TaskbarContextMenuGeometry.rootFrame(
              clickPoint: CGPoint(x: 700, y: 776),
              taskbarFrame: CGRect(x: 0, y: 752, width: 1200, height: 48),
              contentSize: TaskbarContextMenuMetrics.rootSize,
              position: .top,
              screenFrame: jumpListScreen
          ) == CGRect(x: 618, y: 476, width: 164, height: 268),
          TaskbarContextMenuGeometry.rootFrame(
              clickPoint: CGPoint(x: 24, y: 400),
              taskbarFrame: CGRect(x: 0, y: 0, width: 48, height: 800),
              contentSize: TaskbarContextMenuMetrics.rootSize,
              position: .left,
              screenFrame: jumpListScreen
          ) == CGRect(x: 56, y: 266, width: 164, height: 268),
          TaskbarContextMenuGeometry.rootFrame(
              clickPoint: CGPoint(x: 1176, y: 400),
              taskbarFrame: CGRect(x: 1152, y: 0, width: 48, height: 800),
              contentSize: TaskbarContextMenuMetrics.rootSize,
              position: .right,
              screenFrame: jumpListScreen
          ) == CGRect(x: 980, y: 266, width: 164, height: 268),
          TaskbarContextMenuGeometry.submenuFrame(
              parentFrame: CGRect(x: 618, y: 56, width: 164, height: 268),
              rowIndex: 0,
              contentSize: TaskbarContextMenuMetrics.submenuSize(titles: ["Terminal", "Console"]),
              screenFrame: jumpListScreen
          ) == CGRect(x: 787, y: 269, width: 164, height: 70),
          TaskbarContextMenuGeometry.submenuFrame(
              parentFrame: CGRect(x: 1028, y: 56, width: 164, height: 268),
              rowIndex: 0,
              contentSize: TaskbarContextMenuMetrics.submenuSize(titles: ["Terminal", "Console"]),
              screenFrame: jumpListScreen
          ) == CGRect(x: 859, y: 269, width: 164, height: 70),
          TaskbarContextMenuMetrics.submenuSize(
              titles: ["Connect to Server…"],
              hasTrailingChevron: true
          ).width > 164,
          TaskbarContextMenuMetrics.submenuSize(
              titles: [String(repeating: "W", count: 80)]
          ).width == 220,
          TaskbarSubmenuPointerIntent.isMovingTowardSubmenu(
              previous: CGPoint(x: 740, y: 250),
              current: CGPoint(x: 760, y: 245),
              submenuFrame: CGRect(x: 787, y: 150, width: 180, height: 300)
          ),
          !TaskbarSubmenuPointerIntent.isMovingTowardSubmenu(
              previous: CGPoint(x: 760, y: 245),
              current: CGPoint(x: 740, y: 240),
              submenuFrame: CGRect(x: 787, y: 150, width: 180, height: 300)
          ),
          WindowArrangementGeometry.frames(
              for: .sideBySide,
              count: 2,
              in: CGRect(x: 0, y: 48, width: 1200, height: 752)
          ) == [
              CGRect(x: 0, y: 48, width: 600, height: 752),
              CGRect(x: 600, y: 48, width: 600, height: 752),
          ],
          WindowArrangementGeometry.frames(
              for: .stacked,
              count: 2,
              in: CGRect(x: 0, y: 48, width: 1200, height: 752)
          ) == [
              CGRect(x: 0, y: 424, width: 1200, height: 376),
              CGRect(x: 0, y: 48, width: 1200, height: 376),
          ],
          TaskbarJumpListInteractionPolicy.shouldDismissMenuOnAppHover(hovering: true),
          !TaskbarJumpListInteractionPolicy.shouldDismissMenuOnAppHover(hovering: false),
          ShortcutEditorMetrics.contentSize(shortcutCount: 0) == CGSize(width: 540, height: 206),
          ShortcutEditorMetrics.contentSize(shortcutCount: 1) == CGSize(width: 540, height: 360),
          ShortcutEditorValidation.canAdd(name: "Project", target: "/tmp/project"),
          !ShortcutEditorValidation.canAdd(name: "   ", target: "/tmp/project"),
          !ShortcutEditorValidation.canAdd(name: "Project", target: "\n"),
          TaskbarAppClickPolicy.action(
              windows: [],
              isApplicationActive: true,
              isSingleWindowFocused: false
          ) == .activateApplication,
          TaskbarAppClickPolicy.action(
              windows: [landscapePreviewWindow, portraitPreviewWindow],
              isApplicationActive: true,
              isSingleWindowFocused: true
          ) == .doNothing,
          TaskbarAppPrimaryClickPolicy.showsPreviewsImmediately(windowCount: 2, previewsEnabled: true),
          !TaskbarAppPrimaryClickPolicy.showsPreviewsImmediately(windowCount: 1, previewsEnabled: true),
          !TaskbarAppPrimaryClickPolicy.showsPreviewsImmediately(windowCount: 2, previewsEnabled: false),
          TaskbarAppClickPolicy.action(
              windows: [minimizedPreviewWindow],
              isApplicationActive: false,
              isSingleWindowFocused: false
          ) == .restoreWindow,
          TaskbarAppClickPolicy.action(
              windows: [landscapePreviewWindow],
              isApplicationActive: true,
              isSingleWindowFocused: true
          ) == .minimizeWindow,
          TaskbarAppClickPolicy.action(
              windows: [landscapePreviewWindow],
              isApplicationActive: true,
              isSingleWindowFocused: false
          ) == .bringWindowToFront,
          TaskbarAppClickPolicy.action(
              windows: [landscapePreviewWindow],
              isApplicationActive: false,
              isSingleWindowFocused: true
          ) == .bringWindowToFront,
          WindowPreviewHoverPolicy.action(
              hovering: true,
              previewsEnabled: true,
              hasProcess: true
          ) == .present,
          WindowPreviewHoverPolicy.action(
              hovering: false,
              previewsEnabled: true,
              hasProcess: true
          ) == .scheduleDismissal,
          WindowPreviewHoverPolicy.action(
              hovering: true,
              previewsEnabled: false,
              hasProcess: true
          ) == .dismiss,
          WindowPreviewHoverPolicy.action(
              hovering: true,
              previewsEnabled: true,
              hasProcess: false
          ) == .dismiss,
          WindowPreviewThumbnailGeometry.thumbnailSize(
              for: CGSize(width: 1920, height: 1080)
          ) == CGSize(width: 177, height: 100),
          WindowPreviewThumbnailGeometry.thumbnailSize(
              for: CGSize(width: 1200, height: 900)
          ) == CGSize(width: 133, height: 100),
          WindowPreviewThumbnailGeometry.thumbnailSize(
              for: CGSize(width: 1080, height: 1920)
          ) == CGSize(width: 56, height: 100),
          WindowPreviewThumbnailGeometry.thumbnailSize(
              for: CGSize(width: 3200, height: 900)
          ) == CGSize(width: 355, height: 100),
          WindowPreviewThumbnailGeometry.contentWidth(
              for: CGSize(width: 1080, height: 1920)
          ) == 120,
          WindowPreviewThumbnailGeometry.horizontalInset(
              for: CGSize(width: 1080, height: 1920)
          ) == 32,
          WindowPreviewThumbnailGeometry.horizontalInset(
              for: CGSize(width: 1920, height: 1080)
          ) == 0,
          WindowPreviewContentGeometry.itemSize(for: landscapePreviewWindow) == CGSize(width: 193, height: 141),
          WindowPreviewContentGeometry.itemSize(for: portraitPreviewWindow) == CGSize(width: 136, height: 141),
          WindowPreviewContentGeometry.contentSize(
              windows: [landscapePreviewWindow, portraitPreviewWindow],
              position: .bottom
          ) == CGSize(width: 329, height: 141),
          WindowPreviewContentGeometry.contentSize(
              windows: [landscapePreviewWindow, portraitPreviewWindow],
              position: .left
          ) == CGSize(width: 193, height: 282),
          WindowPreviewContentGeometry.contentSize(windows: [], position: .bottom)
              == WindowPreviewMetrics.emptySize,
          WindowPreviewPanelGeometry.frame(
              anchorFrame: CGRect(x: 500, y: 0, width: 40, height: 48),
              contentSize: previewSize,
              position: .bottom,
              screenFrame: previewScreen
          ) == CGRect(x: 350, y: 54, width: 340, height: 130),
          WindowPreviewPanelGeometry.frame(
              anchorFrame: CGRect(x: 500, y: 752, width: 40, height: 48),
              contentSize: previewSize,
              position: .top,
              screenFrame: previewScreen
          ) == CGRect(x: 350, y: 616, width: 340, height: 130),
          WindowPreviewPanelGeometry.frame(
              anchorFrame: CGRect(x: 0, y: 300, width: 48, height: 40),
              contentSize: previewSize,
              position: .left,
              screenFrame: previewScreen
          ) == CGRect(x: 54, y: 255, width: 340, height: 130),
          WindowPreviewPanelGeometry.frame(
              anchorFrame: CGRect(x: 1152, y: 300, width: 48, height: 40),
              contentSize: previewSize,
              position: .right,
              screenFrame: previewScreen
          ) == CGRect(x: 806, y: 255, width: 340, height: 130),
          WindowPreviewPanelGeometry.frame(
              anchorFrame: CGRect(x: 0, y: 0, width: 40, height: 48),
              contentSize: previewSize,
              position: .bottom,
              screenFrame: previewScreen
          ).minX == 8 else {
        fputs("SELF-TEST FAILED: window preview placement mismatch\n", stderr)
        return 1
    }

    guard preferences.minimizeOnTaskbarClick else {
        fputs("SELF-TEST FAILED: taskbar click minimization default mismatch\n", stderr)
        return 1
    }
    for minimizeOnClick in [false, true] {
        guard TaskbarAppClickPolicy.action(
            windows: [landscapePreviewWindow],
            isApplicationActive: true,
            isSingleWindowFocused: true,
            minimizeOnClick: minimizeOnClick
        ) == (minimizeOnClick ? .minimizeWindow : .doNothing),
        TaskbarAppClickPolicy.action(
            windows: [minimizedPreviewWindow],
            isApplicationActive: false,
            isSingleWindowFocused: false,
            minimizeOnClick: minimizeOnClick
        ) == .restoreWindow,
        TaskbarAppClickPolicy.action(
            windows: [landscapePreviewWindow],
            isApplicationActive: false,
            isSingleWindowFocused: false,
            minimizeOnClick: minimizeOnClick
        ) == .bringWindowToFront,
        TaskbarAppClickPolicy.action(
            windows: [],
            isApplicationActive: false,
            isSingleWindowFocused: false,
            minimizeOnClick: minimizeOnClick
        ) == .activateApplication,
        TaskbarAppClickPolicy.action(
            windows: [landscapePreviewWindow, portraitPreviewWindow],
            isApplicationActive: true,
            isSingleWindowFocused: true,
            minimizeOnClick: minimizeOnClick
        ) == .doNothing else {
            fputs("SELF-TEST FAILED: configurable taskbar click minimization mismatch\n", stderr)
            return 1
        }
    }

    let minimizeTarget = CGRect(x: 100, y: 20, width: 40, height: 40)
    let minimizeDestination = WindowMinimizeTransitionMotion.destinationFrame(for: minimizeTarget)
    guard WindowMinimizeTransitionMotion.duration == 0.167,
          abs(minimizeDestination.minX - 105.6) < 0.001,
          abs(minimizeDestination.minY - 25.6) < 0.001,
          abs(minimizeDestination.width - 28.8) < 0.001,
          abs(minimizeDestination.height - 28.8) < 0.001,
          WindowMinimizeTransitionMotion.appKitFrame(
              fromQuartzFrame: CGRect(x: 80, y: 100, width: 900, height: 600),
              primaryScreenTop: 1080
          ) == CGRect(x: 80, y: 380, width: 900, height: 600) else {
        fputs("SELF-TEST FAILED: window minimize transition geometry mismatch\n", stderr)
        return 1
    }

    guard preferences.disableMinimizeAnimationDuringRemoteSession,
          RemoteSessionDetector.isActive(
              isOnConsole: false,
              runningBundleIdentifiers: []
          ),
          RemoteSessionDetector.isActive(
              isOnConsole: true,
              runningBundleIdentifiers: [RemoteSessionDetector.screenSharingAgentBundleIdentifier]
          ),
          !RemoteSessionDetector.isActive(
              isOnConsole: true,
              runningBundleIdentifiers: ["com.apple.RemoteDesktopAgent"]
          ) else {
        fputs("SELF-TEST FAILED: remote session detection mismatch\n", stderr)
        return 1
    }

    var calendar = Calendar(identifier: .gregorian)
    calendar.locale = Locale(identifier: "en_US")
    calendar.timeZone = TimeZone(secondsFromGMT: 0)!
    calendar.firstWeekday = 1
    let february2024 = calendar.date(from: DateComponents(year: 2024, month: 2, day: 15))!
    let calendarDays = ClockCalendarGrid.days(displayedMonth: february2024, calendar: calendar)
    guard calendarDays.count == 42,
          calendarDays.filter(\.isInDisplayedMonth).count == 29,
          calendarDays.first?.day == 28,
          calendarDays.first?.isInDisplayedMonth == false,
          calendarDays[4].day == 1,
          calendarDays[4].isInDisplayedMonth,
          calendarDays.last?.day == 9,
          ClockCalendarGrid.weekdaySymbols(calendar: calendar) == ["S", "M", "T", "W", "T", "F", "S"],
          ClockCalendarMetrics.headerHeight + 1 + ClockCalendarMetrics.calendarHeight + 1
              + ClockCalendarMetrics.focusHeight == ClockCalendarMetrics.expandedHeight else {
        fputs("SELF-TEST FAILED: clock calendar grid mismatch\n", stderr)
        return 1
    }

    let rollingCalendarState = ClockCalendarState(now: february2024)
    let initialVisibleStartDate = rollingCalendarState.visibleStartDate
    for _ in 0..<260 { rollingCalendarState.scrollWeeks(by: -1) }
    let expectedFiveYearStartDate = ClockCalendarState.calendar.date(
        byAdding: .day,
        value: -(260 * 7),
        to: initialVisibleStartDate
    )!
    guard ClockCalendarState.calendar.isDate(
        rollingCalendarState.visibleStartDate,
        inSameDayAs: expectedFiveYearStartDate
    ), rollingCalendarState.renderedDays.count == 56 else {
        fputs("SELF-TEST FAILED: clock calendar week scrolling range mismatch\n", stderr)
        return 1
    }

    let virtualCalendarState = ClockCalendarState(now: february2024)
    let virtualStartDate = virtualCalendarState.visibleStartDate
    virtualCalendarState.scrollCalendar(by: -15)
    guard virtualCalendarState.visibleStartDate == virtualStartDate,
          virtualCalendarState.gridOffset == -57 else {
        fputs("SELF-TEST FAILED: clock calendar pixel scrolling mismatch\n", stderr)
        return 1
    }
    virtualCalendarState.scrollCalendar(by: -30)
    let expectedVirtualStartDate = ClockCalendarState.calendar.date(
        byAdding: .day,
        value: 7,
        to: virtualStartDate
    )!
    guard ClockCalendarState.calendar.isDate(
        virtualCalendarState.visibleStartDate,
        inSameDayAs: expectedVirtualStartDate
    ), virtualCalendarState.gridOffset == -45,
       virtualCalendarState.renderedDays.count == 56,
       Set(virtualCalendarState.renderedDays.map(\.id)).count == 56 else {
        fputs("SELF-TEST FAILED: clock calendar virtual recycling mismatch\n", stderr)
        return 1
    }
    virtualCalendarState.scheduleCalendarScrollSettling()
    try? await Task.sleep(nanoseconds: 220_000_000)
    guard virtualCalendarState.gridOffset == -42 else {
        fputs("SELF-TEST FAILED: clock calendar scroll settling mismatch\n", stderr)
        return 1
    }

    let wheelCalendarState = ClockCalendarState(now: february2024)
    let wheelStartDate = wheelCalendarState.visibleStartDate
    for _ in 0..<5 { wheelCalendarState.scrollCalendarByWheel(direction: -1) }
    try? await Task.sleep(nanoseconds: 350_000_000)
    let expectedWheelStartDate = ClockCalendarState.calendar.date(
        byAdding: .day,
        value: 35,
        to: wheelStartDate
    )!
    guard ClockCalendarState.calendar.isDate(
        wheelCalendarState.visibleStartDate,
        inSameDayAs: expectedWheelStartDate
    ), wheelCalendarState.gridOffset == -42 else {
        fputs("SELF-TEST FAILED: clock calendar wheel target mismatch\n", stderr)
        return 1
    }

    let resetCalendarState = ClockCalendarState(now: february2024)
    resetCalendarState.scrollWeeks(by: -260)
    let resetDate = calendar.date(from: DateComponents(year: 2024, month: 9, day: 17))!
    resetCalendarState.resetToToday(now: resetDate)
    let resetMonth = ClockCalendarState.calendar.dateInterval(of: .month, for: resetDate)!.start
    let resetVisibleStart = ClockCalendarGrid.startDate(
        displayedMonth: resetMonth,
        calendar: ClockCalendarState.calendar
    )!
    guard ClockCalendarState.calendar.isDate(resetCalendarState.selectedDate, inSameDayAs: resetDate),
          ClockCalendarState.calendar.isDate(resetCalendarState.displayedMonth, inSameDayAs: resetMonth),
          ClockCalendarState.calendar.isDate(resetCalendarState.visibleStartDate, inSameDayAs: resetVisibleStart),
          resetCalendarState.gridOffset == -42,
          resetCalendarState.renderedDays.count == 56 else {
        fputs("SELF-TEST FAILED: clock calendar reset-to-today mismatch\n", stderr)
        return 1
    }

    let selectionCalendarState = ClockCalendarState(now: february2024)
    let selectionMonth = selectionCalendarState.displayedMonth
    let selectionVisibleStart = selectionCalendarState.visibleStartDate
    let selectionRenderedStart = selectionCalendarState.renderedStartDate
    let adjacentMonthDate = selectionCalendarState.renderedDays.first { day in
        !day.isInDisplayedMonth
    }!.date
    selectionCalendarState.select(adjacentMonthDate)
    guard ClockCalendarState.calendar.isDate(
        selectionCalendarState.selectedDate,
        inSameDayAs: adjacentMonthDate
    ), selectionCalendarState.displayedMonth == selectionMonth,
       selectionCalendarState.visibleStartDate == selectionVisibleStart,
       selectionCalendarState.renderedStartDate == selectionRenderedStart,
       selectionCalendarState.gridOffset == -42 else {
        fputs("SELF-TEST FAILED: selecting an adjacent-month date changed the calendar page\n", stderr)
        return 1
    }

    let shanghaiTimeZone = TimeZone(identifier: "Asia/Shanghai")!
    let lunarNewYear = ClockCalendarLunarCalendar.lunarDate(
        for: calendar.date(from: DateComponents(year: 2024, month: 2, day: 10))!,
        timeZone: shanghaiTimeZone
    )
    let leapMonth = ClockCalendarLunarCalendar.lunarDate(
        for: calendar.date(from: DateComponents(year: 2023, month: 3, day: 22))!,
        timeZone: shanghaiTimeZone
    )
    guard lunarNewYear == ClockCalendarLunarDate(month: 1, day: 1, isLeapMonth: false),
          lunarNewYear.compactLabel == "正月",
          lunarNewYear.fullLabel == "农历正月初一",
          leapMonth == ClockCalendarLunarDate(month: 2, day: 1, isLeapMonth: true),
          leapMonth.compactLabel == "闰二月" else {
        fputs("SELF-TEST FAILED: Chinese lunar calendar conversion mismatch\n", stderr)
        return 1
    }

    var chinaCalendar = Calendar(identifier: .gregorian)
    chinaCalendar.locale = Locale(identifier: "zh_CN")
    chinaCalendar.timeZone = TimeZone(identifier: "Asia/Shanghai") ?? .current
    func calendarAnnotation(year: Int = 2026, month: Int, day: Int) -> ClockCalendarAnnotation {
        let date = chinaCalendar.date(from: DateComponents(year: year, month: month, day: day, hour: 12))!
        let lunar = ClockCalendarLunarCalendar.lunarDate(for: date, timeZone: chinaCalendar.timeZone)
        return ClockCalendarAnnotationStore.annotation(for: date, lunarDate: lunar, calendar: chinaCalendar)
    }
    let armyDay = calendarAnnotation(month: 8, day: 1)
    let startOfAutumn = calendarAnnotation(month: 8, day: 7)
    let qixi = calendarAnnotation(month: 8, day: 19)
    let newYearMakeupDay = calendarAnnotation(month: 1, day: 4)
    let laborDayHoliday = calendarAnnotation(month: 5, day: 4)
    let midnightBoundaryJingzhe = calendarAnnotation(year: 2014, month: 3, day: 6)
    let midnightBoundaryChunfen = calendarAnnotation(year: 2051, month: 3, day: 20)
    guard armyDay.secondaryLabel == "建军节",
          armyDay.secondaryLabelKind == .festival,
          armyDay.isRestDay,
          startOfAutumn.secondaryLabel == "立秋",
          startOfAutumn.secondaryLabelKind == .solarTerm,
          qixi.secondaryLabel == "七夕节",
          qixi.secondaryLabelKind == .festival,
          newYearMakeupDay.workState == .makeupWorkday(name: "元旦"),
          newYearMakeupDay.isWeekend,
          !newYearMakeupDay.isRestDay,
          laborDayHoliday.workState == .holiday(name: "劳动节"),
          laborDayHoliday.isRestDay,
          midnightBoundaryJingzhe.secondaryLabel == "惊蛰",
          midnightBoundaryChunfen.secondaryLabel == "春分" else {
        fputs("SELF-TEST FAILED: Chinese calendar annotation mismatch\n", stderr)
        return 1
    }

    let eventStart = chinaCalendar.date(from: DateComponents(
        year: 2026, month: 8, day: 26, hour: 23, minute: 30
    ))!
    let eventEnd = chinaCalendar.date(from: DateComponents(
        year: 2026, month: 8, day: 27, hour: 0, minute: 30
    ))!
    let groupedEvent = SystemCalendarEvent(
        identity: SystemCalendarEventIdentity(
            eventIdentifier: "event",
            calendarItemIdentifier: "item",
            occurrenceStartDate: eventStart
        ),
        title: "Overnight",
        startDate: eventStart,
        endDate: eventEnd,
        isAllDay: false,
        location: nil,
        notes: nil,
        url: nil,
        timeZoneIdentifier: chinaCalendar.timeZone.identifier,
        recurrenceOption: .never,
        alertOption: .none,
        calendarID: "calendar",
        calendarTitle: "Test",
        calendarColor: .accent,
        isEditable: true,
        isRecurring: false
    )
    let groupedInterval = DateInterval(
        start: chinaCalendar.startOfDay(for: eventStart),
        end: chinaCalendar.date(byAdding: .day, value: 2, to: chinaCalendar.startOfDay(for: eventStart))!
    )
    let groupedEvents = SystemCalendarEventGrouping.group(
        [groupedEvent],
        in: groupedInterval,
        calendar: chinaCalendar
    )
    let firstEventDay = ClockCalendarDateKey(year: 2026, month: 8, day: 26)
    let secondEventDay = ClockCalendarDateKey(year: 2026, month: 8, day: 27)
    guard groupedEvents[firstEventDay]?.first?.title == "Overnight",
          groupedEvents[secondEventDay]?.first?.title == "Overnight" else {
        fputs("SELF-TEST FAILED: system calendar event day grouping mismatch\n", stderr)
        return 1
    }

    let weeklyRule = EKRecurrenceRule(recurrenceWith: .weekly, interval: 1, end: nil)
    let fifteenMinuteAlarm = EKAlarm(relativeOffset: -15 * 60)
    let eventDraft = SystemCalendarEventDraft(
        startDate: eventStart,
        endDate: eventEnd,
        calendarID: "calendar",
        timeZoneIdentifier: chinaCalendar.timeZone.identifier
    )
    guard SystemCalendarRecurrenceOption.option(for: [weeklyRule]) == .weekly,
          SystemCalendarRecurrenceOption.monthly.eventKitRule?.frequency == .monthly,
          SystemCalendarAlertOption.option(for: [fifteenMinuteAlarm]) == .fifteenMinutesBefore,
          SystemCalendarAlertOption.oneDayBefore.relativeOffset == -86_400,
          eventDraft.recurrenceOption == .never,
          eventDraft.alertOption == .fifteenMinutesBefore,
          !eventDraft.isRecurring,
          SystemCalendarService.normalizedEventURL("example.com/event")?.absoluteString
              == "https://example.com/event",
          SystemCalendarService.normalizedEventURL("mailto:calendar@example.com")?.scheme == "mailto",
          SystemCalendarService.normalizedEventURL("not a url") == nil else {
        fputs("SELF-TEST FAILED: system calendar event metadata mismatch\n", stderr)
        return 1
    }

    var calendarTransitionSequence = ClockCalendarPanelTransitionSequence()
    let firstCalendarPresentation = calendarTransitionSequence.begin()
    let calendarDismissal = calendarTransitionSequence.begin()
    let secondCalendarPresentation = calendarTransitionSequence.begin()
    guard !calendarTransitionSequence.isCurrent(firstCalendarPresentation),
          !calendarTransitionSequence.isCurrent(calendarDismissal),
          calendarTransitionSequence.isCurrent(secondCalendarPresentation) else {
        fputs("SELF-TEST FAILED: clock calendar transition sequence mismatch\n", stderr)
        return 1
    }

    guard ClockCalendarDismissalPolicy.shouldDismissForFocusLoss(
        isEditingCalendarEvent: false,
        isRequestingCalendarAccess: false
    ),
    !ClockCalendarDismissalPolicy.shouldDismissForFocusLoss(
        isEditingCalendarEvent: true,
        isRequestingCalendarAccess: false
    ),
    !ClockCalendarDismissalPolicy.shouldDismissForFocusLoss(
        isEditingCalendarEvent: false,
        isRequestingCalendarAccess: true
    ),
    !ClockCalendarDismissalPolicy.shouldDismissForFocusLoss(
        isEditingCalendarEvent: true,
        isRequestingCalendarAccess: true
    ) else {
        fputs("SELF-TEST FAILED: clock calendar focus-loss dismissal policy mismatch\n", stderr)
        return 1
    }

    let thirdPreviewOwner = WindowPreviewOwnerID(displayID: 1, bundleIdentifier: "com.example.third")
    var previewHoverIntent = WindowPreviewHoverIntent()
    guard WindowPreviewHoverIntent.initialDelayNanoseconds == 400_000_000,
          WindowPreviewHoverIntent.switchDelayNanoseconds == 180_000_000,
          previewHoverIntent.hover(
              activeOwnerID: nil,
              candidateOwnerID: firstPreviewOwner
          ) == .scheduleInitial,
          previewHoverIntent.pendingOwnerID == firstPreviewOwner,
          previewHoverIntent.resolve(firstPreviewOwner),
          previewHoverIntent.hover(
              activeOwnerID: firstPreviewOwner,
              candidateOwnerID: firstPreviewOwner
          ) == .keepCurrent,
          previewHoverIntent.hover(
              activeOwnerID: firstPreviewOwner,
              candidateOwnerID: secondPreviewOwner
          ) == .scheduleSwitch,
          previewHoverIntent.pendingOwnerID == secondPreviewOwner,
          previewHoverIntent.hover(
              activeOwnerID: firstPreviewOwner,
              candidateOwnerID: thirdPreviewOwner
          ) == .scheduleSwitch,
          !previewHoverIntent.resolve(secondPreviewOwner),
          previewHoverIntent.resolve(thirdPreviewOwner),
          previewHoverIntent.pendingOwnerID == nil else {
        fputs("SELF-TEST FAILED: window preview hover intent mismatch\n", stderr)
        return 1
    }
    _ = previewHoverIntent.hover(
        activeOwnerID: firstPreviewOwner,
        candidateOwnerID: secondPreviewOwner
    )
    previewHoverIntent.cancel(secondPreviewOwner)
    guard !previewHoverIntent.resolve(secondPreviewOwner) else {
        fputs("SELF-TEST FAILED: cancelled window preview switch resolved\n", stderr)
        return 1
    }

    let minimizedWindowFrame = CGRect(x: 40, y: 80, width: 900, height: 600)
    guard !WindowPreviewWindowPolicy.listOptions.contains(.optionOnScreenOnly),
          WindowPreviewWindowPolicy.shouldInclude(
              windowID: 101,
              isOnScreen: true,
              accessibilityWindows: [101: false]
          ),
          WindowPreviewWindowPolicy.shouldInclude(
              windowID: 101,
              isOnScreen: false,
              accessibilityWindows: [101: true]
          ),
          !WindowPreviewWindowPolicy.shouldInclude(
              windowID: 101,
              isOnScreen: false,
              accessibilityWindows: [101: false]
          ),
          !WindowPreviewWindowPolicy.shouldInclude(
              windowID: 202,
              isOnScreen: false,
              accessibilityWindows: [101: true]
          ),
          !WindowPreviewWindowPolicy.shouldInclude(
              windowID: 202,
              isOnScreen: true,
              accessibilityWindows: [101: false]
          ),
          !WindowPreviewWindowPolicy.shouldInclude(
              windowID: 101,
              isOnScreen: true,
              accessibilityWindows: [:]
          ),
          WindowPreviewWindowPolicy.shouldInclude(
              windowID: 101,
              isOnScreen: true,
              accessibilityWindows: nil
          ),
          !WindowPreviewWindowPolicy.shouldInclude(
              windowID: 101,
              isOnScreen: false,
              accessibilityWindows: nil
          ) else {
        fputs("SELF-TEST FAILED: minimized window preview policy mismatch\n", stderr)
        return 1
    }

    guard WindowPreviewWindowPolicy.shouldInclude(
              windowID: 303,
              isOnScreen: false,
              accessibilityWindows: [303: false],
              fullScreenWindowIDs: [303]
          ),
          !WindowPreviewWindowPolicy.shouldInclude(
              windowID: 404,
              isOnScreen: false,
              accessibilityWindows: [404: false],
              fullScreenWindowIDs: [303]
          ) else {
        fputs("SELF-TEST FAILED: fullscreen window preview policy mismatch\n", stderr)
        return 1
    }

    guard WindowPreviewWindowPolicy.shouldIncludeInSwitcher(
              windowID: 303, isOnScreen: false,
              accessibilityWindows: [303: false], classifiedWindowIDs: [303],
              isOnOtherSpace: true
          ),
          WindowPreviewWindowPolicy.shouldIncludeInSwitcher(
              windowID: 404, isOnScreen: true,
              accessibilityWindows: nil, classifiedWindowIDs: []
          ),
          !WindowPreviewWindowPolicy.shouldIncludeInSwitcher(
              windowID: 405, isOnScreen: true, hasWindowTitle: false,
              accessibilityWindows: nil, classifiedWindowIDs: []
          ),
          !WindowPreviewWindowPolicy.shouldIncludeInSwitcher(
              windowID: 404, isOnScreen: false,
              accessibilityWindows: nil, classifiedWindowIDs: []
          ),
          !WindowPreviewWindowPolicy.shouldIncludeInSwitcher(
              windowID: 404, isOnScreen: true,
              accessibilityWindows: [303: false], classifiedWindowIDs: [404]
          ) else {
        fputs("SELF-TEST FAILED: cross-Space Alt-Tab eligibility mismatch\n", stderr)
        return 1
    }

    var crossSpaceEligibility = WindowSwitcherEligibilityCache()
    crossSpaceEligibility.record(AccessibilityWindowSnapshot(
        states: [303: false, 404: false],
        classifiedWindowIDs: [303, 404, 505],
        fullScreenWindowIDs: []
    ), forPID: 1)
    crossSpaceEligibility.record(AccessibilityWindowSnapshot(
        states: [303: false],
        classifiedWindowIDs: [303],
        fullScreenWindowIDs: []
    ), forPID: 1)
    guard crossSpaceEligibility.contains(404, forPID: 1),
          !crossSpaceEligibility.contains(505, forPID: 1),
          WindowPreviewWindowPolicy.shouldIncludeInSwitcher(
              windowID: 404, isOnScreen: false,
              accessibilityWindows: [303: false], classifiedWindowIDs: [303],
              wasPreviouslyEligible: crossSpaceEligibility.contains(404, forPID: 1),
              isOnOtherSpace: true
          ) else {
        fputs("SELF-TEST FAILED: cross-Space eligible window history mismatch\n", stderr)
        return 1
    }
    crossSpaceEligibility.reconcile(observedWindowIDsByPID: [1: [303, 505]])
    guard !crossSpaceEligibility.contains(404, forPID: 1) else {
        fputs("SELF-TEST FAILED: closed cross-Space window retained\n", stderr)
        return 1
    }

    guard WindowPreviewWindowPolicy.shouldIncludeAccessibilityWindow(
              role: kAXWindowRole,
              subrole: kAXStandardWindowSubrole
          ),
          WindowPreviewWindowPolicy.shouldIncludeAccessibilityWindow(
              role: kAXWindowRole,
              subrole: kAXDialogSubrole
          ),
          WindowPreviewWindowPolicy.shouldIncludeAccessibilityWindow(
              role: kAXWindowRole,
              subrole: nil
          ),
          !WindowPreviewWindowPolicy.shouldIncludeAccessibilityWindow(
              role: kAXWindowRole,
              subrole: kAXSystemDialogSubrole
          ),
          !WindowPreviewWindowPolicy.shouldIncludeAccessibilityWindow(
              role: kAXWindowRole,
              subrole: kAXFloatingWindowSubrole
          ),
          !WindowPreviewWindowPolicy.shouldIncludeAccessibilityWindow(
              role: kAXScrollAreaRole,
              subrole: nil
          ) else {
        fputs("SELF-TEST FAILED: accessibility window role policy mismatch\n", stderr)
        return 1
    }

    let refreshPlan = WindowSwitcherRefreshPlan.make(
        windowIDs: [101, 202, 303],
        excludedThumbnailWindowIDs: [101, 303],
        cachedCapabilityWindowIDs: [101, 202]
    )
    guard refreshPlan.thumbnailWindowIDs == [202],
          refreshPlan.capabilityWindowIDs == [303] else {
        fputs("SELF-TEST FAILED: excluded Alt-Tab windows scheduled for refresh\n", stderr)
        return 1
    }

    let identityWindow = WindowInfo(
        windowID: 202, title: "ChatGPT", ownerPID: 42,
        frame: minimizedWindowFrame, isMinimized: false
    )
    let overlappingWindows = [101, 202, 303, 404].map { id in
        WindowIdentityCandidate(windowID: CGWindowID(id), title: "ChatGPT", frame: minimizedWindowFrame)
    }
    let unidentifiedWindow = WindowIdentityCandidate(
        windowID: nil, title: "ChatGPT", frame: minimizedWindowFrame
    )
    guard WindowIdentityPolicy.matchingIndex(for: identityWindow, in: overlappingWindows) == 1,
          WindowIdentityPolicy.matchingIndex(for: identityWindow, in: overlappingWindows.reversed()) == 2,
          WindowIdentityPolicy.matchingIndex(for: identityWindow, in: [overlappingWindows[0]]) == nil,
          WindowIdentityPolicy.matchingIndex(for: identityWindow, in: [unidentifiedWindow]) == 0,
          WindowIdentityPolicy.matchingIndex(
              for: identityWindow, in: [unidentifiedWindow, unidentifiedWindow]
          ) == nil,
          WindowIdentityPolicy.matchingIndex(for: identityWindow, in: [
              WindowIdentityCandidate(windowID: nil, title: "ChatGPT", frame: .zero),
          ]) == nil,
          WindowIdentityPolicy.matchingIndex(for: identityWindow, in: [
              WindowIdentityCandidate(windowID: nil, title: "Other", frame: minimizedWindowFrame),
          ]) == nil,
          WindowIdentityPolicy.matchingIndex(for: identityWindow, in: [
              WindowIdentityCandidate(windowID: 202, title: "Renamed", frame: .zero),
          ]) == 0,
          overlappingWindows.allSatisfy({ candidate in
              WindowPreviewWindowPolicy.shouldInclude(
                  windowID: candidate.windowID ?? 0, isOnScreen: true,
                  accessibilityWindows: [101: false, 202: false, 303: false, 404: false]
              )
          }) else {
        fputs("SELF-TEST FAILED: exact window identity and overlapping window policy mismatch\n", stderr)
        return 1
    }

    var windowAppearanceOrder = WindowAppearanceOrder()
    guard windowAppearanceOrder.reconcile(observedWindowIDs: [303, 202, 101], forPID: 41) == [101, 202, 303],
          windowAppearanceOrder.reconcile(observedWindowIDs: [101], forPID: 42) == [101],
          windowAppearanceOrder.reconcile(observedWindowIDs: [202, 101], forPID: 42) == [101, 202],
          windowAppearanceOrder.reconcile(observedWindowIDs: [202, 303, 101], forPID: 42) == [101, 202, 303],
          windowAppearanceOrder.reconcile(observedWindowIDs: [303, 202], forPID: 42) == [202, 303],
          windowAppearanceOrder.reconcile(observedWindowIDs: [], forPID: 42).isEmpty else {
        fputs("SELF-TEST FAILED: window appearance order mismatch\n", stderr)
        return 1
    }

    let boundedCache = WindowThumbnailCache(maxEntries: 2)
    let boundedFirst = NSImage(size: NSSize(width: 100, height: 100))
    let boundedSecond = NSImage(size: NSSize(width: 120, height: 100))
    let boundedThird = NSImage(size: NSSize(width: 140, height: 100))
    boundedCache.store(boundedFirst, for: 1)
    boundedCache.store(boundedSecond, for: 2)
    _ = boundedCache.cachedImage(for: 1)
    boundedCache.store(boundedThird, for: 3)
    guard boundedCache.cachedImage(for: 2) == nil,
          boundedCache.cachedImage(for: 1) === boundedFirst,
          boundedCache.cachedImage(for: 3) === boundedThird else {
        fputs("SELF-TEST FAILED: window thumbnail cache LRU eviction mismatch\n", stderr)
        return 1
    }

    if let oversizedContext = CGContext(
        data: nil,
        width: 1920,
        height: 1080,
        bitsPerComponent: 8,
        bytesPerRow: 1920 * 4,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ), let oversizedImage = oversizedContext.makeImage() {
        let downsampled = WindowThumbnailDownsampler.downsampleIfNeeded(
            oversizedImage,
            maxPixelDimension: 720
        )
        guard downsampled.width == 720,
              downsampled.height == 405,
              WindowThumbnailDownsampler.downsampleIfNeeded(downsampled, maxPixelDimension: 720) === downsampled else {
            fputs("SELF-TEST FAILED: window thumbnail downsampling mismatch\n", stderr)
            return 1
        }
    } else {
        fputs("SELF-TEST FAILED: cannot allocate test CGImage for downsampler\n", stderr)
        return 1
    }

    var captureBackoff = WindowCaptureFailureBackoff<CGWindowID>()
    guard !captureBackoff.shouldSkip(101, now: 10) else {
        fputs("SELF-TEST FAILED: unexpected initial capture backoff\n", stderr)
        return 1
    }
    captureBackoff.recordFailure(101, now: 10)
    guard captureBackoff.shouldSkip(101, now: 10.4),
          !captureBackoff.shouldSkip(101, now: 10.6) else {
        fputs("SELF-TEST FAILED: first capture failure backoff interval mismatch\n", stderr)
        return 1
    }
    captureBackoff.recordFailure(101, now: 11)
    guard captureBackoff.shouldSkip(101, now: 11.9),
          !captureBackoff.shouldSkip(101, now: 12.1) else {
        fputs("SELF-TEST FAILED: exponential capture failure backoff mismatch\n", stderr)
        return 1
    }
    captureBackoff.recordSuccess(101)
    guard !captureBackoff.shouldSkip(101, now: 11.1) else {
        fputs("SELF-TEST FAILED: capture failure backoff did not clear on success\n", stderr)
        return 1
    }

    var defaultMouseEnhancement = MouseEnhancementPreferences()
    defaultMouseEnhancement.enabled = true
    defaultMouseEnhancement.smoothScrolling = true
    defaultMouseEnhancement.middleClickAutoScroll = true
    let baseFilterMask = MouseEnhancementTapPolicy.baseFilterMask(
        configuration: defaultMouseEnhancement,
        verticalReversalBlocked: false,
        horizontalReversalBlocked: false
    )
    let leftClickBit = CGEventMask(1) << CGEventType.leftMouseDown.rawValue
    let rightClickBit = CGEventMask(1) << CGEventType.rightMouseDown.rawValue
    let keyDownBit = CGEventMask(1) << CGEventType.keyDown.rawValue
    let otherMouseUpBit = CGEventMask(1) << CGEventType.otherMouseUp.rawValue
    let scrollWheelBit = CGEventMask(1) << CGEventType.scrollWheel.rawValue
    let otherMouseDownBit = CGEventMask(1) << CGEventType.otherMouseDown.rawValue
    guard (baseFilterMask & leftClickBit) == 0,
          (baseFilterMask & rightClickBit) == 0,
          (baseFilterMask & keyDownBit) == 0,
          (baseFilterMask & otherMouseUpBit) == 0,
          baseFilterMask == (scrollWheelBit | otherMouseDownBit),
          MouseEnhancementTapPolicy.transientFilterMask(autoScrollActive: false, swallowMiddleUp: false) == 0,
          MouseEnhancementTapPolicy.transientFilterMask(autoScrollActive: true, swallowMiddleUp: true)
              == (keyDownBit | otherMouseUpBit),
          (MouseEnhancementTapPolicy.passiveListenMask(baseFilterMask: baseFilterMask, autoScrollActive: false)
              & (leftClickBit | rightClickBit)) == (leftClickBit | rightClickBit) else {
        fputs("SELF-TEST FAILED: mouse enhancement tap mask isolation mismatch\n", stderr)
        return 1
    }

    var timeoutGuard = EventTapTimeoutGuard()
    guard !timeoutGuard.tripped,
          timeoutGuard.recordDisable(type: .tapDisabledByTimeout, at: 100, hasPermission: true) == .recreateTap,
          !timeoutGuard.tripped,
          timeoutGuard.recordDisable(type: .tapDisabledByTimeout, at: 105, hasPermission: true) == .tripCircuitBreaker,
          timeoutGuard.tripped else {
        fputs("SELF-TEST FAILED: event tap timeout circuit breaker did not trip on repeated timeout\n", stderr)
        return 1
    }
    timeoutGuard.reset()
    guard !timeoutGuard.tripped,
          timeoutGuard.recordDisable(type: .tapDisabledByTimeout, at: 100, hasPermission: true) == .recreateTap,
          timeoutGuard.recordDisable(type: .tapDisabledByTimeout, at: 120, hasPermission: true) == .recreateTap,
          !timeoutGuard.tripped,
          timeoutGuard.recordDisable(type: .tapDisabledByUserInput, at: 121, hasPermission: true) == .tripCircuitBreaker,
          timeoutGuard.tripped else {
        fputs("SELF-TEST FAILED: event tap timeout window expiry or user-disable handling mismatch\n", stderr)
        return 1
    }
    timeoutGuard.reset()
    guard timeoutGuard.recordDisable(type: .tapDisabledByTimeout, at: 130, hasPermission: false) == .tripCircuitBreaker,
          timeoutGuard.tripped else {
        fputs("SELF-TEST FAILED: event tap timeout guard allowed recovery without permission\n", stderr)
        return 1
    }

    let thumbnailCache = WindowThumbnailCache()
    let capturedThumbnail = NSImage(size: NSSize(width: 320, height: 180))
    let refreshedThumbnail = NSImage(size: NSSize(width: 640, height: 360))
    var thumbnailCaptureCount = 0
    guard thumbnailCache.cachedImage(for: 101) == nil,
          thumbnailCache.image(for: 101, capture: {
        thumbnailCaptureCount += 1
        return capturedThumbnail
    }) === capturedThumbnail,
          thumbnailCache.cachedImage(for: 101) === capturedThumbnail,
          thumbnailCache.image(for: 101, capture: {
              thumbnailCaptureCount += 1
              return refreshedThumbnail
          }) === capturedThumbnail,
          thumbnailCaptureCount == 1,
          thumbnailCache.refreshImage(for: 101, capture: {
              thumbnailCaptureCount += 1
              return refreshedThumbnail
          }) === refreshedThumbnail,
          thumbnailCaptureCount == 2,
          thumbnailCache.image(for: 202, capture: { nil }) == nil,
          thumbnailCache.cachedImage(for: 202) == nil else {
        fputs("SELF-TEST FAILED: window thumbnail cache mismatch\n", stderr)
        return 1
    }

    guard WindowPeekGeometry.localFrame(
        windowFrame: CGRect(x: 2000, y: 100, width: 800, height: 600),
        displayBounds: CGRect(x: 1920, y: 0, width: 1920, height: 1080)
    ) == CGRect(x: 80, y: 380, width: 800, height: 600),
    WindowPeekGeometry.localFrame(
        windowFrame: CGRect(x: 120, y: -800, width: 900, height: 500),
        displayBounds: CGRect(x: 0, y: -900, width: 1440, height: 900)
    ) == CGRect(x: 120, y: 300, width: 900, height: 500) else {
        fputs("SELF-TEST FAILED: window peek display conversion mismatch\n", stderr)
        return 1
    }

    var peekHoverSession = WindowPeekHoverSession()
    let firstPeekWindowID: CGWindowID = 101
    let secondPeekWindowID: CGWindowID = 202
    guard WindowPeekHoverSession.initialDelayNanoseconds == 300_000_000,
          peekHoverSession.hover(windowID: firstPeekWindowID) == .delay,
          !peekHoverSession.activatePending(windowID: secondPeekWindowID),
          peekHoverSession.activatePending(windowID: firstPeekWindowID),
          peekHoverSession.isActive,
          peekHoverSession.hover(windowID: secondPeekWindowID) == .present else {
        fputs("SELF-TEST FAILED: initial window peek hover session mismatch\n", stderr)
        return 1
    }
    peekHoverSession.end()
    guard !peekHoverSession.isActive,
          peekHoverSession.hover(windowID: secondPeekWindowID) == .delay else {
        fputs("SELF-TEST FAILED: window peek hover session did not reset\n", stderr)
        return 1
    }
    peekHoverSession.cancelPending()
    guard !peekHoverSession.activatePending(windowID: secondPeekWindowID) else {
        fputs("SELF-TEST FAILED: cancelled window peek hover activated\n", stderr)
        return 1
    }

    var peekRefreshSession = WindowPeekRefreshSession()
    let firstPeekGeneration = peekRefreshSession.begin(windowID: firstPeekWindowID)
    let secondPeekGeneration = peekRefreshSession.begin(windowID: secondPeekWindowID)
    guard WindowLiveCaptureCadence.thumbnailIntervalNanoseconds == 25_000_000,
          WindowPeekRefreshSession.intervalNanoseconds == 20_000_000,
          !peekRefreshSession.isCurrent(
              windowID: firstPeekWindowID,
              generation: firstPeekGeneration
          ),
          peekRefreshSession.isCurrent(
              windowID: secondPeekWindowID,
              generation: secondPeekGeneration
          ) else {
        fputs("SELF-TEST FAILED: live window capture cadence or peek generation mismatch\n", stderr)
        return 1
    }
    peekRefreshSession.end()
    guard !peekRefreshSession.isCurrent(
        windowID: secondPeekWindowID,
        generation: secondPeekGeneration
    ) else {
        fputs("SELF-TEST FAILED: ended window peek accepted a stale frame\n", stderr)
        return 1
    }

    var optionGesture = WindowsKeyGestureState()
    guard !optionGesture.flagsChanged(to: [.option]),
          optionGesture.flagsChanged(to: []) else {
        fputs("SELF-TEST FAILED: Option-only release did not trigger\n", stderr)
        return 1
    }
    optionGesture = WindowsKeyGestureState()
    guard !optionGesture.flagsChanged(to: [.capsLock, .option]),
          optionGesture.flagsChanged(to: [.capsLock]) else {
        fputs("SELF-TEST FAILED: Caps Lock blocked Option-only release\n", stderr)
        return 1
    }
    optionGesture = WindowsKeyGestureState()
    _ = optionGesture.handle(eventType: .flagsChanged, modifierFlags: [.option])
    _ = optionGesture.handle(eventType: .keyDown)
    guard !optionGesture.flagsChanged(to: []) else {
        fputs("SELF-TEST FAILED: Option key combination triggered\n", stderr)
        return 1
    }
    optionGesture = WindowsKeyGestureState()
    guard !optionGesture.flagsChanged(to: [.command]),
          !optionGesture.flagsChanged(to: [.command, .option]),
          !optionGesture.flagsChanged(to: [.command]) else {
        fputs("SELF-TEST FAILED: pre-held modifier combination triggered\n", stderr)
        return 1
    }
    optionGesture = WindowsKeyGestureState()
    guard !optionGesture.flagsChanged(to: [.option]),
          !optionGesture.flagsChanged(to: [.option, .shift]),
          !optionGesture.flagsChanged(to: [.shift]) else {
        fputs("SELF-TEST FAILED: modifier added after Option triggered\n", stderr)
        return 1
    }
    optionGesture = WindowsKeyGestureState()
    guard !optionGesture.flagsChanged(to: [.option]),
          !optionGesture.flagsChanged(to: [.option]),
          !optionGesture.flagsChanged(to: []) else {
        fputs("SELF-TEST FAILED: dual Option gesture triggered\n", stderr)
        return 1
    }
    var commandGesture = WindowsKeyGestureState(windowsModifier: .command)
    guard !commandGesture.flagsChanged(to: [.command]),
          commandGesture.flagsChanged(to: []),
          !commandGesture.flagsChanged(to: [.option]),
          !commandGesture.flagsChanged(to: [.option, .command]),
          !commandGesture.flagsChanged(to: [.option]) else {
        fputs("SELF-TEST FAILED: configurable Windows modifier gesture mismatch\n", stderr)
        return 1
    }

    let forwardWindowsSpaceShortcut = HotkeyShortcut(
        keyCode: 49,
        modifiers: UInt32(optionKey),
        keyLabel: "Space"
    )
    let reverseWindowsSpaceShortcut = GlobalHotkeysService.reverseWindowsSpaceShortcut(
        for: forwardWindowsSpaceShortcut
    )
    var quickWindowsSpaceGesture = WindowsSpaceGestureState()
    var quickReverseWindowsSpaceGesture = WindowsSpaceGestureState()
    var heldWindowsSpaceGesture = WindowsSpaceGestureState()
    var interruptedWindowsSpaceGesture = WindowsSpaceGestureState()
    var forwardAltTabGesture = AltTabGestureState()
    var controlAltTabGesture = AltTabGestureState(altModifier: .control)
    var commandAltTabGesture = AltTabGestureState(altModifier: .command)
    var cancelledAltTabGesture = AltTabGestureState()
    var remappedAltTabGesture = AltTabGestureState()
    var windowActivationOrder = WindowActivationOrder()
    let shortcutDefaults = GlobalShortcutCatalog.defaults(
        legacyShortcuts: GlobalShortcutCatalog.defaultLegacyShortcuts
    )
    let optionAltTabConflicts = GlobalHotkeysService.altTabConflicts(
        configurations: shortcutDefaults,
        mapping: .option,
        altTabModifier: .option
    )
    let commandAltTabConflicts = GlobalHotkeysService.altTabConflicts(
        configurations: shortcutDefaults,
        mapping: .command,
        altTabModifier: .option
    )
    let commandModifierAltTabConflicts = GlobalHotkeysService.altTabConflicts(
        configurations: shortcutDefaults,
        mapping: .command,
        altTabModifier: .command
    )
    var customizedTaskView = shortcutDefaults.first {
        $0.id == GlobalShortcutCatalog.taskViewID
    }!
    customizedTaskView.shortcut = HotkeyShortcut(
        keyCode: 48,
        modifiers: UInt32(controlKey),
        keyLabel: "⇥"
    )
    customizedTaskView.usesWindowsKey = false
    let controlAltTabConflicts = GlobalHotkeysService.altTabConflicts(
        configurations: [customizedTaskView],
        mapping: .option,
        altTabModifier: .control
    )
    let capturedControlTab = HotkeyShortcut(
        keyCode: 48,
        modifiers: UInt32(controlKey),
        keyLabel: "⇥"
    )
    guard WindowSwitcherApplicationPolicy.shouldInclude(
        activationPolicy: .regular,
        isTerminated: false
    ),
          WindowSwitcherApplicationPolicy.shouldInclude(
              activationPolicy: .accessory,
              isTerminated: false
          ),
          !WindowSwitcherApplicationPolicy.shouldInclude(
              activationPolicy: .prohibited,
              isTerminated: false
          ),
          !WindowSwitcherApplicationPolicy.shouldInclude(
              activationPolicy: .regular,
              isTerminated: true
          ) else {
        fputs("SELF-TEST FAILED: Alt+Tab application inclusion policy mismatch\n", stderr)
        return 1
    }
    guard let reverseWindowsSpaceShortcut,
          reverseWindowsSpaceShortcut.keyCode == forwardWindowsSpaceShortcut.keyCode,
          reverseWindowsSpaceShortcut.modifiers == UInt32(optionKey | shiftKey),
          GlobalHotkeysService.reverseWindowsSpaceShortcut(for: reverseWindowsSpaceShortcut) == nil,
          WindowsSpaceGestureState.presentationDelayMilliseconds == 300,
          quickWindowsSpaceGesture.press() == nil,
          quickWindowsSpaceGesture.flagsChanged(to: [.option]) == nil,
          quickWindowsSpaceGesture.flagsChanged(to: []) == .advance,
          quickWindowsSpaceGesture.presentationDelayElapsed() == nil,
          quickReverseWindowsSpaceGesture.press(reverse: true) == nil,
          quickReverseWindowsSpaceGesture.flagsChanged(to: []) == .retreat,
          heldWindowsSpaceGesture.press() == nil,
          heldWindowsSpaceGesture.presentationDelayElapsed() == .present,
          heldWindowsSpaceGesture.press() == .advance,
          heldWindowsSpaceGesture.press(reverse: true) == .retreat,
          heldWindowsSpaceGesture.flagsChanged(to: []) == .dismiss,
          heldWindowsSpaceGesture.flagsChanged(to: []) == nil,
          heldWindowsSpaceGesture.press() == nil,
          heldWindowsSpaceGesture.reset() == nil,
          interruptedWindowsSpaceGesture.press() == nil,
          interruptedWindowsSpaceGesture.presentationDelayElapsed() == .present,
          interruptedWindowsSpaceGesture.reset() == .dismiss,
          forwardAltTabGesture.press(reverse: false) == .present(reverse: false),
          forwardAltTabGesture.flagsChanged(to: [.option]) == nil,
          forwardAltTabGesture.press(reverse: false) == .advance,
          forwardAltTabGesture.press(reverse: true) == .retreat,
          forwardAltTabGesture.flagsChanged(to: []) == .commit,
          forwardAltTabGesture.cancel() == nil,
          controlAltTabGesture.press(reverse: false) == .present(reverse: false),
          controlAltTabGesture.flagsChanged(to: [.control]) == nil,
          controlAltTabGesture.press(reverse: false) == .advance,
          controlAltTabGesture.flagsChanged(to: []) == .commit,
          commandAltTabGesture.press(reverse: false) == .present(reverse: false),
          commandAltTabGesture.flagsChanged(to: [.command]) == nil,
          commandAltTabGesture.flagsChanged(to: []) == .commit,
          cancelledAltTabGesture.press(reverse: true) == .present(reverse: true),
          cancelledAltTabGesture.cancel() == .cancel,
          remappedAltTabGesture.press(
              reverse: false,
              physicalModifierFlags: [.command]
          ) == .present(reverse: false),
          remappedAltTabGesture.polledFlagsChanged(
              hidFlags: [.command],
              combinedFlags: [.option]
          ) == nil,
          remappedAltTabGesture.polledFlagsChanged(
              hidFlags: [],
              combinedFlags: [.option]
          ) == .commit,
          optionAltTabConflicts[GlobalShortcutCatalog.taskViewID]
            == "Conflicts with Alt+Tab Window Switcher",
          commandAltTabConflicts[GlobalShortcutCatalog.taskViewID] == nil,
          commandModifierAltTabConflicts[GlobalShortcutCatalog.taskViewID]
            == "Conflicts with Alt+Tab Window Switcher",
          controlAltTabConflicts[GlobalShortcutCatalog.taskViewID]
            == "Conflicts with Alt+Tab Window Switcher",
          AltTabModifier.control.carbonModifier == UInt32(controlKey),
          AltTabModifier.control.eventModifier == .control,
          AltTabModifier.option.shortcutLabel == "Option (Alt)+Tab",
          AltTabModifier.command.carbonModifier == UInt32(cmdKey),
          AltTabModifier.command.eventModifier == .command,
          AltTabModifier.command.shortcutLabel == "Command+Tab",
          GlobalShortcutCatalog.usesDefaultTrigger(
            shortcutDefaults.first { $0.id == GlobalShortcutCatalog.taskViewID }!
          ),
          !GlobalShortcutCatalog.usesDefaultTrigger(customizedTaskView),
          GlobalHotkeysService.registrationIssue(for: OSStatus(eventHotKeyExistsErr))
            == "Already in use by another application",
          GlobalHotkeysService.shouldRetryRegistration(
            registrationIssues: [customizedTaskView.id: "Already in use by another application"],
            altTabIssue: nil
          ),
          !GlobalHotkeysService.shouldRetryRegistration(
            registrationIssues: [customizedTaskView.id: "Conflicts with Task View"],
            altTabIssue: nil
          ),
          GlobalHotkeysService.shortcutCaptureAction(
            eventType: .keyDown,
            keyCode: 48,
            modifiers: UInt32(controlKey),
            keyLabel: "⇥"
          ) == .capture(capturedControlTab),
          GlobalHotkeysService.shortcutCaptureAction(
            eventType: .keyDown,
            keyCode: 48,
            modifiers: UInt32(optionKey),
            keyLabel: "⇥"
          ) == .capture(HotkeyShortcut(
            keyCode: 48,
            modifiers: UInt32(optionKey),
            keyLabel: "⇥"
          )),
          GlobalHotkeysService.shortcutCaptureAction(
            eventType: .keyUp,
            keyCode: 48,
            modifiers: UInt32(controlKey),
            keyLabel: "⇥"
          ) == .suppress,
          windowActivationOrder.reconcile(
              availableWindowIDs: [202, 101, 303],
              liveWindowIDs: [101, 202, 303]
          ) == [202, 101, 303] else {
        fputs("SELF-TEST FAILED: held-key switcher gesture or initial MRU order mismatch\n", stderr)
        return 1
    }
    windowActivationOrder.record(101)
    let switcherScreenFrame = CGRect(x: 0, y: 0, width: 1_920, height: 1_055)
    let landscapeWindowFrame = CGRect(x: 0, y: 0, width: 1_920, height: 1_080)
    let singleRowSwitcherLayout = WindowSwitcherLayout.metrics(
        windowFrames: Array(repeating: landscapeWindowFrame, count: 4),
        screenFrame: switcherScreenFrame
    )
    let crowdedSwitcherLayout = WindowSwitcherLayout.metrics(
        windowFrames: Array(repeating: landscapeWindowFrame, count: 20),
        screenFrame: switcherScreenFrame
    )
    let overflowingSwitcherLayout = WindowSwitcherLayout.metrics(
        windowFrames: Array(repeating: landscapeWindowFrame, count: 80),
        screenFrame: switcherScreenFrame
    )
    let switcherVisibleFrame = CGRect(x: 100, y: 50, width: 1_200, height: 800)
    guard windowActivationOrder.reconcile(
        availableWindowIDs: [202, 101, 303],
        liveWindowIDs: [101, 202, 303]
    ) == [101, 202, 303],
    windowActivationOrder.reconcile(
        availableWindowIDs: [404, 202, 303],
        liveWindowIDs: [202, 303, 404]
    ) == [202, 303, 404],
    WindowSwitcherSelection.indexAfterRemoving(
        removedIndex: 0,
        selectedIndex: 2,
        remainingCount: 2
    ) == 1,
    WindowSwitcherSelection.indexAfterRemoving(
        removedIndex: 1,
        selectedIndex: 1,
        remainingCount: 2
    ) == 1,
    WindowSwitcherSelection.indexAfterRemoving(
        removedIndex: 0,
        selectedIndex: 0,
        remainingCount: 0
    ) == 0,
    !WindowSwitcherDismissalPolicy.shouldDismissForMouseDown(
        panelFrame: CGRect(x: 100, y: 100, width: 400, height: 240),
        mouseLocation: CGPoint(x: 300, y: 220)
    ),
    WindowSwitcherDismissalPolicy.shouldDismissForMouseDown(
        panelFrame: CGRect(x: 100, y: 100, width: 400, height: 240),
        mouseLocation: CGPoint(x: 99, y: 220)
    ),
    WindowSwitcherLayout.tileHeight == 196,
    WindowSwitcherLayout.tileWidth(
        for: CGRect(x: 0, y: 0, width: 1_920, height: 1_080)
    ) == 277,
    WindowSwitcherLayout.tileWidth(
        for: CGRect(x: 0, y: 0, width: 1_024, height: 768)
    ) == 208,
    WindowSwitcherLayout.tileWidth(
        for: CGRect(x: 0, y: 0, width: 768, height: 1_024)
    ) == WindowSwitcherLayout.minimumTileWidth,
    WindowSwitcherLayout.tileWidth(
        for: CGRect(x: 0, y: 0, width: 3_440, height: 1_440)
    ) == WindowSwitcherLayout.maximumTileWidth,
    WindowSwitcherLayout.compactControlStripWidth == 78,
    WindowSwitcherLayout.compactControlStripWidth
        <= WindowSwitcherLayout.minimumTileWidth * 0.49,
    WindowSwitcherLayout.scrollIndicatorWidth == 3,
    WindowSwitcherLayout.rowIndices(
        itemWidths: [277, 208, 320],
        maximumWidth: 500
    ) == [[0, 1], [2]],
    WindowSwitcherLayout.workArea(
        visibleFrame: switcherVisibleFrame,
        taskbarPosition: .bottom,
        taskbarThickness: 48,
        reservesTaskbar: true
    ) == CGRect(x: 100, y: 98, width: 1_200, height: 752),
    WindowSwitcherLayout.workArea(
        visibleFrame: switcherVisibleFrame,
        taskbarPosition: .top,
        taskbarThickness: 48,
        reservesTaskbar: true
    ) == CGRect(x: 100, y: 50, width: 1_200, height: 752),
    WindowSwitcherLayout.workArea(
        visibleFrame: switcherVisibleFrame,
        taskbarPosition: .left,
        taskbarThickness: 48,
        reservesTaskbar: true
    ) == CGRect(x: 148, y: 50, width: 1_152, height: 800),
    WindowSwitcherLayout.workArea(
        visibleFrame: switcherVisibleFrame,
        taskbarPosition: .right,
        taskbarThickness: 48,
        reservesTaskbar: true
    ) == CGRect(x: 100, y: 50, width: 1_152, height: 800),
    WindowSwitcherLayout.workArea(
        visibleFrame: switcherVisibleFrame,
        taskbarPosition: .bottom,
        taskbarThickness: 48,
        reservesTaskbar: false
    ) == switcherVisibleFrame,
    singleRowSwitcherLayout.rows.count == 1,
    singleRowSwitcherLayout.previewHeight > WindowSwitcherLayout.previewHeight,
    crowdedSwitcherLayout.previewHeight < WindowSwitcherLayout.previewHeight,
    crowdedSwitcherLayout.panelSize.height
        <= switcherScreenFrame.height * WindowSwitcherLayout.maximumPanelHeightRatio,
    overflowingSwitcherLayout.previewHeight == WindowSwitcherLayout.minimumPreviewHeight,
    overflowingSwitcherLayout.rows.count > WindowSwitcherLayout.maximumFullyVisibleRows,
    overflowingSwitcherLayout.panelSize.height
        == switcherScreenFrame.height * WindowSwitcherLayout.maximumPanelHeightRatio else {
        fputs("SELF-TEST FAILED: Alt+Tab MRU or adaptive flow geometry mismatch\n", stderr)
        return 1
    }

    guard TaskbarAttentionPolicy.shouldRequest(previous: nil, current: "1"),
          TaskbarAttentionPolicy.shouldRequest(previous: "1", current: "2"),
          !TaskbarAttentionPolicy.shouldRequest(previous: "2", current: "1"),
          !TaskbarAttentionPolicy.shouldRequest(previous: "2", current: "2"),
          TaskbarAttentionPolicy.shouldRequest(previous: "new", current: "urgent"),
          !TaskbarAttentionPolicy.shouldRequest(previous: "new", current: "new"),
          !TaskbarAttentionPolicy.shouldRequest(previous: "1", current: nil) else {
        fputs("SELF-TEST FAILED: taskbar attention policy mismatch\n", stderr)
        return 1
    }

    let previewStart = Date(timeIntervalSinceReferenceDate: 1_000)
    let visiblePreviewSchedule = SettingsPreviewTimelineSchedule(isVisible: true, interval: 1)
    let hiddenPreviewSchedule = SettingsPreviewTimelineSchedule(isVisible: false, interval: 1)
    let resumedPreviewStart = previewStart.addingTimeInterval(60)
    guard Array(visiblePreviewSchedule.entries(from: previewStart, mode: .normal).prefix(3))
            == [previewStart, previewStart.addingTimeInterval(1), previewStart.addingTimeInterval(2)],
          Array(hiddenPreviewSchedule.entries(from: previewStart, mode: .normal)).isEmpty,
          Array(hiddenPreviewSchedule.entries(from: previewStart, mode: .lowFrequency)).isEmpty,
          visiblePreviewSchedule.entries(from: resumedPreviewStart, mode: .normal).first(where: { _ in true })
            == resumedPreviewStart,
          Array(SettingsPreviewTimelineSchedule(isVisible: true, interval: 30)
            .entries(from: previewStart, mode: .normal).prefix(2))
            == [previewStart, previewStart.addingTimeInterval(30)] else {
        fputs("SELF-TEST FAILED: settings preview must stop scheduling while hidden and resume at the current time\n", stderr)
        return 1
    }

    var badgeQueryApp = DiscoveredApp(
        name: "Chat", bundleIdentifier: "com.example.chat", url: URL(fileURLWithPath: "/Applications/Chat.app"),
        category: nil, isRunning: true, isActive: false, processIdentifier: 123
    )
    let originalBadgeTargets = DockBadgeQueryTarget.snapshot([badgeQueryApp])
    badgeQueryApp.processIdentifier = 456
    let restartedBadgeTargets = DockBadgeQueryTarget.snapshot([badgeQueryApp])
    badgeQueryApp.processIdentifier = nil
    guard originalBadgeTargets != restartedBadgeTargets,
          restartedBadgeTargets.first?.bundleIdentifier == "com.example.chat",
          restartedBadgeTargets.flatMap(\.arguments)
            == ["info", "-only", "CFBundleIdentifier,StatusLabel", "-app", "456"],
          DockBadgeQueryTarget.snapshot([badgeQueryApp]).isEmpty else {
        fputs("SELF-TEST FAILED: badge queries must use the current PID and retain returned bundle identity checks\n", stderr)
        return 1
    }

    let badgeBatch = """
    "CFBundleIdentifier"="com.example.chat"
    "StatusLabel"={ "label"="461" }
    "CFBundleIdentifier"="com.example.mail"
    "StatusLabel"={ "label"="2" }
    "CFBundleIdentifier"="com.example.empty"
    "StatusLabel"=[ NULL ]
    "CFBundleIdentifier"="com.example.zero"
    "StatusLabel"={ "label"="0" }
    "CFBundleIdentifier"="com.example.unrequested"
    "StatusLabel"={ "label"="99" }
    """
    let badgeBundleIDs: Set<String> = [
        "com.example.chat", "com.example.mail", "com.example.empty", "com.example.zero"
    ]
    guard DockBadgeService.parseLSAppInfoBatchOutput(badgeBatch, bundleIDs: badgeBundleIDs)
            == ["com.example.chat": "461", "com.example.mail": "2"],
          DockBadgeService.parseLSAppInfoBatchOutput(badgeBatch, bundleIDs: ["com.example.empty"]) == [:],
          DockBadgeService.parseLSAppInfoBatchOutput(badgeBatch, bundleIDs: ["com.example.zero"]) == [:],
          DockBadgeService.parseLSAppInfoBatchOutput(badgeBatch, bundleIDs: ["com.example.exited"]) == nil,
          DockBadgeService.parseLSAppInfoBatchOutput("", bundleIDs: badgeBundleIDs) == nil,
          DockBadgeService.parseLSAppInfoBatchOutput(
            "\"StatusLabel\"={ \"label\"=\"99\" }", bundleIDs: badgeBundleIDs
          ) == nil,
          DockBadgeService.parseLSAppInfoBatchOutput(
            "\"CFBundleIdentifier\"=\"com.example.chat\"\n\"StatusLabel\"=invalid", bundleIDs: badgeBundleIDs
          ) == nil else {
        fputs("SELF-TEST FAILED: batched dock badges lost application identity or availability\n", stderr)
        return 1
    }

    var attentionTracker = TaskbarAttentionTracker()
    attentionTracker.apply(["chat": "4"], activeBundleID: nil)
    guard attentionTracker.states.isEmpty else {
        fputs("SELF-TEST FAILED: initial badge snapshot requested attention\n", stderr)
        return 1
    }
    attentionTracker.apply(["chat": "5"], activeBundleID: nil)
    guard attentionTracker.states["chat"]?.pulseGeneration == 1 else {
        fputs("SELF-TEST FAILED: badge increase did not request attention\n", stderr)
        return 1
    }
    attentionTracker.apply(["chat": "5"], activeBundleID: nil)
    attentionTracker.apply(["chat": "3"], activeBundleID: nil)
    guard attentionTracker.states["chat"]?.pulseGeneration == 1 else {
        fputs("SELF-TEST FAILED: unchanged or decreased badge retriggered attention\n", stderr)
        return 1
    }
    attentionTracker.acknowledge("chat")
    attentionTracker.apply(["chat": "6"], activeBundleID: "chat")
    guard attentionTracker.states.isEmpty else {
        fputs("SELF-TEST FAILED: active app retained attention\n", stderr)
        return 1
    }
    attentionTracker.apply(["chat": "7"], activeBundleID: nil)
    guard attentionTracker.states["chat"]?.pulseGeneration == 1 else {
        fputs("SELF-TEST FAILED: post-acknowledgement increase did not request attention\n", stderr)
        return 1
    }
    attentionTracker.apply([:], activeBundleID: nil)
    guard attentionTracker.states["chat"]?.pulseGeneration == 1 else {
        fputs("SELF-TEST FAILED: cleared badge removed unacknowledged attention\n", stderr)
        return 1
    }
    attentionTracker.apply([:], activeBundleID: "chat")
    guard attentionTracker.states["chat"]?.pulseGeneration == 1 else {
        fputs("SELF-TEST FAILED: polling cleared unacknowledged attention\n", stderr)
        return 1
    }
    attentionTracker.acknowledge("chat")
    guard attentionTracker.states.isEmpty else {
        fputs("SELF-TEST FAILED: explicit app activation retained attention\n", stderr)
        return 1
    }
    attentionTracker.apply(["chat": "1"], activeBundleID: nil)
    attentionTracker.retainRunning([])
    guard attentionTracker.states.isEmpty else {
        fputs("SELF-TEST FAILED: terminated app retained attention\n", stderr)
        return 1
    }

    let legacySuiteName = "io.github.tinymins.WinTaskbar.SelfTest.LegacyGeometry"
    guard let legacyDefaults = UserDefaults(suiteName: legacySuiteName) else {
        fputs("SELF-TEST FAILED: cannot create legacy geometry defaults\n", stderr)
        return 1
    }
    cleanSelfTestDefaults(suiteName: legacySuiteName, defaults: legacyDefaults)
    defer { cleanSelfTestDefaults(suiteName: legacySuiteName, defaults: legacyDefaults) }
    legacyDefaults.set(52.0, forKey: "wintaskbar.barHeight")
    legacyDefaults.set(36.0, forKey: "wintaskbar.iconScale")
    legacyDefaults.set(5.0, forKey: "wintaskbar.iconPadding")
    let migratedPreferences = PreferencesStore(defaults: legacyDefaults)
    guard migratedPreferences.barHeight == 48,
          migratedPreferences.iconScale == 1,
          migratedPreferences.iconPadding == 0.06,
          legacyDefaults.double(forKey: "wintaskbar.iconScale") == 1,
          legacyDefaults.double(forKey: "wintaskbar.iconPadding") == 0.06 else {
        fputs("SELF-TEST FAILED: recovered geometry migration mismatch\n", stderr)
        return 1
    }

    let legacyHotkeySuiteName = "io.github.tinymins.WinTaskbar.SelfTest.LegacyHotkeys"
    guard let legacyHotkeyDefaults = UserDefaults(suiteName: legacyHotkeySuiteName) else {
        fputs("SELF-TEST FAILED: cannot create legacy hotkey defaults\n", stderr)
        return 1
    }
    cleanSelfTestDefaults(suiteName: legacyHotkeySuiteName, defaults: legacyHotkeyDefaults)
    defer { cleanSelfTestDefaults(suiteName: legacyHotkeySuiteName, defaults: legacyHotkeyDefaults) }
    var legacyHotkeys = GlobalShortcutCatalog.defaultLegacyShortcuts
    legacyHotkeys[0] = HotkeyShortcut(keyCode: 0, modifiers: UInt32(cmdKey), keyLabel: "A")
    legacyHotkeyDefaults.set(try? JSONEncoder().encode(legacyHotkeys), forKey: "wintaskbar.hotkeyShortcuts")
    let migratedHotkeyPreferences = PreferencesStore(defaults: legacyHotkeyDefaults)
    guard migratedHotkeyPreferences.globalShortcutConfigurations.first?.shortcut.keyLabel == "A",
          migratedHotkeyPreferences.globalShortcutConfigurations.contains(where: {
              $0.id == GlobalShortcutCatalog.fileManagerID && $0.isEnabled
          }),
          migratedHotkeyPreferences.globalShortcutConfigurations.contains(where: {
              $0.id == GlobalShortcutCatalog.quickLinkMenuID
          }) else {
        fputs("SELF-TEST FAILED: legacy hotkey migration mismatch\n", stderr)
        return 1
    }

    var storedShortcutConfigurations = GlobalShortcutCatalog.defaults(
        legacyShortcuts: GlobalShortcutCatalog.defaultLegacyShortcuts
    )
    guard let storedShowDesktopIndex = storedShortcutConfigurations.firstIndex(where: {
        $0.id == GlobalShortcutCatalog.showDesktopID
    }),
    let storedPinnedIndex = storedShortcutConfigurations.firstIndex(where: { $0.id == "pinned-1" }),
    let storedRunIndex = storedShortcutConfigurations.firstIndex(where: {
        $0.id == GlobalShortcutCatalog.runID
    }) else {
        fputs("SELF-TEST FAILED: Windows shortcut migration fixture mismatch\n", stderr)
        return 1
    }
    storedShortcutConfigurations[storedShowDesktopIndex].shortcut = GlobalShortcutCatalog.defaultLegacyShortcuts[1]
    storedShortcutConfigurations[storedShowDesktopIndex].usesWindowsKey = false
    storedShortcutConfigurations[storedShowDesktopIndex].action = .toggleCalendar
    storedShortcutConfigurations[storedPinnedIndex].shortcut = GlobalShortcutCatalog.defaultLegacyShortcuts[2]
    storedShortcutConfigurations[storedPinnedIndex].usesWindowsKey = false
    storedShortcutConfigurations[storedRunIndex].action = .openApplication
    let mergedShortcutConfigurations = GlobalShortcutCatalog.merged(
        stored: storedShortcutConfigurations,
        legacyShortcuts: GlobalShortcutCatalog.defaultLegacyShortcuts
    )
    guard mergedShortcutConfigurations[storedShowDesktopIndex].usesWindowsKey,
          mergedShortcutConfigurations[storedShowDesktopIndex].action == .showDesktop,
          mergedShortcutConfigurations[storedPinnedIndex].usesWindowsKey,
          mergedShortcutConfigurations[storedRunIndex].action == .showRunDialog else {
        fputs("SELF-TEST FAILED: Windows shortcut trigger migration mismatch\n", stderr)
        return 1
    }

    preferences.position = .left
    preferences.autoHideTaskbar = true
    preferences.showBadgesOnTaskbarApps = false
    preferences.showFlashingOnTaskbarApps = false
    preferences.barHeight = 64
    preferences.trayWifiEnabled = false
    preferences.minimizeOnTaskbarClick = false
    preferences.disableMinimizeAnimationDuringRemoteSession = false
    preferences.externalStatusItemsEnabled = true
    preferences.trayClockShowsSeconds = false
    preferences.dateTimeFirstDayOfWeek = .monday
    preferences.dateTimeShortDatePattern = "yyyy-MM-dd"
    preferences.dateTimeLongDateStyle = .custom
    preferences.dateTimeCustomLongDatePattern = "yyyy.MM.dd"
    preferences.dateTimeCustomLongDateIncludesLunar = true
    preferences.additionalClocks[0] = AdditionalClockConfiguration(
        slot: 1,
        isEnabled: true,
        timeZoneIdentifier: "America/Chicago",
        displayName: "Chicago"
    )
    preferences.pinnedBundleIDs = ["one", "two", "three"]
    preferences.reorderPinned("three", relativeTo: "one", after: false)
    let reorderedPinnedBundleIDs = preferences.pinnedBundleIDs
    preferences.alignPinnedOrder(to: ["two", "three", "one"])
    preferences.appFolders = [AppFolder(name: "Work", bundleIDs: ["one"])]
    preferences.globalShortcutConfigurations[0].shortcut = HotkeyShortcut(
        keyCode: 0,
        modifiers: UInt32(cmdKey),
        keyLabel: "A"
    )
    preferences.altTabModifier = .control
    customShortcut.action = .showDesktop
    preferences.customShortcutConfigurations = [customShortcut]
    guard defaults.string(forKey: "wintaskbar.position") == "Left",
          defaults.bool(forKey: "wintaskbar.autoHideTaskbar"),
          defaults.bool(forKey: "wintaskbar.showBadgesOnTaskbarApps") == false,
          defaults.bool(forKey: "wintaskbar.showFlashingOnTaskbarApps") == false,
          defaults.double(forKey: "wintaskbar.barHeight") == 64,
          defaults.bool(forKey: "wintaskbar.feature.trayWifi") == false,
          defaults.object(forKey: "wintaskbar.minimizeOnTaskbarClick") as? Bool == false,
          !PreferencesStore(defaults: defaults).minimizeOnTaskbarClick,
          defaults.bool(forKey: "wintaskbar.disableMinimizeAnimationDuringRemoteSession") == false,
          PreferencesStore(defaults: defaults).externalStatusItemsEnabled,
          !PreferencesStore(defaults: defaults).trayClockShowsSeconds,
          PreferencesStore(defaults: defaults).dateTimeFirstDayOfWeek == .monday,
          PreferencesStore(defaults: defaults).dateTimeShortDatePattern == "yyyy-MM-dd",
          PreferencesStore(defaults: defaults).dateTimeLongDateStyle == .custom,
          PreferencesStore(defaults: defaults).dateTimeFormatConfiguration.longDatePattern == "yyyy.MM.dd",
          PreferencesStore(defaults: defaults).dateTimeFormatConfiguration.longDateIncludesLunar,
          PreferencesStore(defaults: defaults).additionalClocks[0].displayName == "Chicago",
          reorderedPinnedBundleIDs == ["three", "one", "two"],
          preferences.pinnedBundleIDs == ["two", "three", "one"],
          PreferencesStore(defaults: defaults).appFolders.first?.bundleIDs == ["one"],
          PreferencesStore(defaults: defaults).globalShortcutConfigurations.first?.shortcut.keyLabel == "A",
          PreferencesStore(defaults: defaults).customShortcutConfigurations.first?.action == .showDesktop,
          PreferencesStore(defaults: defaults).altTabModifier == .control,
          DockBadgeService.parseStatusLabel("124 notifications") == "124",
          DockBadgeService.parseLSAppInfoOutput("\"StatusLabel\"={ \"label\"=\"124 notifications\" }") == "124",
          DockBadgeService.parseLSAppInfoOutput("\"StatusLabel\"=[ NULL ]") == nil else {
        fputs("SELF-TEST FAILED: preference keys did not persist\n", stderr)
        return 1
    }

    preferences.reset()
    guard preferences.minimizeOnTaskbarClick,
          PreferencesStore(defaults: defaults).minimizeOnTaskbarClick else {
        fputs("SELF-TEST FAILED: taskbar click minimization reset mismatch\n", stderr)
        return 1
    }

    let testAppURL = URL(fileURLWithPath: "/System/Applications/App Store.app")
    guard let itemProvider = NSItemProvider(contentsOf: testAppURL),
          FileURLDropLoader.matchingProviders(in: [itemProvider]).count == 1,
          let loadedURL = await FileURLDropLoader.loadFileURL(from: itemProvider),
          loadedURL.standardizedFileURL.path == testAppURL.standardizedFileURL.path else {
        fputs("SELF-TEST FAILED: app URL drag provider did not round-trip\n", stderr)
        return 1
    }
    print("SELF-TEST PASSED: defaults, taskbar and window fitting geometry, configurable Windows key gesture, global shortcut migration, attention, preference persistence, and app URL drag provider")
    return 0
}

if CommandLine.arguments.contains("--notification-self-test") {
    exit((NotificationParserSelfTest.run() && NotificationAlertSelfTest.run() && NotificationDismissalSelfTest.run()) ? 0 : 1)
} else if CommandLine.arguments.contains("--self-test") {
    let application = NSApplication.shared
    Task { @MainActor in exit(await runSelfTest()) }
    application.run()
} else {
    let application = NSApplication.shared
    let delegate = AppDelegate()
    application.delegate = delegate
    application.run()
}
