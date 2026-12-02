import AppKit
import Carbon
import CoreBluetooth
import CoreLocation
import SwiftUI

enum AppPermission: String, CaseIterable {
    case accessibility = "Accessibility"
    case screenRecording = "Screen Recording"
    case inputMonitoring = "Input Monitoring"
    case automation = "Automation"
    case location = "Location Services"
    case bluetooth = "Bluetooth"
    case calendars = "Calendars"

    var purpose: LocalizedStringKey {
        switch self {
        case .accessibility: "Switch and manage app windows."
        case .screenRecording: "Show window previews in the taskbar and Alt+Tab."
        case .inputMonitoring: "Detect keyboard shortcuts and identify modifier keys."
        case .automation: "Send power and lock commands to System Events."
        case .location: "Show the current and nearby Wi-Fi networks."
        case .bluetooth: "Show paired devices and manage connections."
        case .calendars: "Read and edit events in the taskbar calendar."
        }
    }

    @MainActor func openSettings() {
        let anchor = switch self {
        case .accessibility: "Privacy_Accessibility"
        case .screenRecording: "Privacy_ScreenCapture"
        case .inputMonitoring: "Privacy_ListenEvent"
        case .automation: "Privacy_Automation"
        case .location: "Privacy_LocationServices"
        case .bluetooth: "Privacy_Bluetooth"
        case .calendars: "Privacy_Calendars"
        }
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)") {
            NSWorkspace.shared.open(url)
        }
    }
}

private enum PermissionStatus: String {
    case granted = "Granted"
    case required = "Access required"
    case restricted = "Restricted"
    case unknown = "Unable to check"
}

@MainActor
private final class AboutPermissionAccess: ObservableObject {
    @Published private(set) var statuses: [AppPermission: PermissionStatus] = [:]
    @Published private(set) var requesting = false
    private let location = CLLocationManager()
    private lazy var bluetooth = BluetoothService()
    nonisolated private static let systemEventsID = "com.apple.systemevents"

    func refresh() async {
        let permissions = PermissionsService.shared
        permissions.refresh()
        statuses[.accessibility] = permissions.accessibilityTrusted ? .granted : .required
        statuses[.screenRecording] = permissions.screenRecordingGranted ? .granted : .required
        statuses[.inputMonitoring] = CGPreflightListenEventAccess() ? .granted : .required
        statuses[.bluetooth] = switch CBManager.authorization {
        case .allowedAlways: .granted
        case .notDetermined, .denied: .required
        case .restricted: .restricted
        @unknown default: .unknown
        }
        statuses[.location] = switch location.authorizationStatus {
        case .authorizedAlways: .granted
        case .notDetermined, .denied: .required
        case .restricted: .restricted
        @unknown default: .unknown
        }
        statuses[.calendars] = switch SystemCalendarService.currentAuthorizationState {
        case .fullAccess: .granted
        case .notDetermined, .denied, .writeOnly: .required
        case .restricted: .restricted
        }
        let result = await Self.systemEventsPermission(ask: false)
        guard !Task.isCancelled else { return }
        statuses[.automation] = switch result {
        case noErr: .granted
        case OSStatus(errAEEventWouldRequireUserConsent), OSStatus(errAEEventNotPermitted): .required
        default: .unknown
        }
    }

    func getAccess(_ permission: AppPermission) async {
        guard !requesting, let status = statuses[permission], status != .granted else { return }
        requesting = true
        defer { requesting = false }
        if status != .restricted {
            switch permission {
            case .accessibility: PermissionsService.shared.promptForAccessibility()
            case .screenRecording: PermissionsService.shared.requestScreenRecording()
            case .inputMonitoring: _ = CGRequestListenEventAccess()
            case .automation: await requestSystemEventsPermission()
            case .location:
                if location.authorizationStatus == .notDetermined { location.requestWhenInUseAuthorization() }
            case .bluetooth:
                if CBManager.authorization == .notDetermined { bluetooth.requestAccess() }
            case .calendars:
                let status = SystemCalendarService.currentAuthorizationState
                if status == .notDetermined || status == .writeOnly {
                    _ = try? await SystemCalendarService.requestCalendarAuthorization()
                }
            }
        }
        permission.openSettings()
    }

    private func requestSystemEventsPermission() async {
        let result = await Self.systemEventsPermission(ask: true)
        guard result == procNotFound,
              let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: Self.systemEventsID) else { return }
        // The permission API requires a running target. Only launch it on an explicit request.
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        configuration.addsToRecentItems = false
        if (try? await NSWorkspace.shared.openApplication(at: url, configuration: configuration)) != nil {
            _ = await Self.systemEventsPermission(ask: true)
        }
    }

    @concurrent private static func systemEventsPermission(ask: Bool) async -> OSStatus {
        let target = NSAppleEventDescriptor(bundleIdentifier: systemEventsID)
        return AEDeterminePermissionToAutomateTarget(target.aeDesc, typeWildCard, typeWildCard, ask)
    }
}

struct AboutPermissionsView: View {
    let isWindowVisible: Bool
    @StateObject private var access = AboutPermissionAccess()
    @State private var refreshRevision = 0

    var body: some View {
        SettingsSection("Permissions") {
            ForEach(AppPermission.allCases, id: \.self) { permission in
                if permission != .accessibility { Divider() }
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(LocalizedStringKey(permission.rawValue))
                        Text(permission.purpose).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if let status = access.statuses[permission] {
                        let statusLabel = permission == .inputMonitoring && status == .granted
                            ? "Input listening available" : status.rawValue
                        Text(LocalizedStringKey(statusLabel))
                            .font(.callout)
                            .foregroundStyle(status == .granted ? Color.green : Color.secondary)
                        if status != .granted {
                            Button(LocalizedStringKey(status == .restricted ? "Open System Settings" : "Get Access")) {
                                Task { await access.getAccess(permission) }
                            }
                            .disabled(access.requesting)
                        }
                    } else {
                        ProgressView().controlSize(.small)
                    }
                }
            }
        }
        .task(id: isWindowVisible ? refreshRevision : nil) {
            if isWindowVisible { await access.refresh() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if isWindowVisible { refreshRevision += 1 }
        }
    }
}
