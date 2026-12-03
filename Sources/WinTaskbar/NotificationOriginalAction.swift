import AppKit
import ApplicationServices

enum SystemNotificationOpenResult: Sendable {
    enum Failure: String, Sendable {
        case cancelled, accessibilityDenied, missingTarget, identityChanged, incompleteSnapshot
        case actionsUnreadable, pressUnsupported, pressRejected, windowsUnreadable, identifierNotUnique
    }

    // AX success means the system accepted the action, not that another app completed routing.
    case handedOff
    case unavailable(Failure, axError: Int32? = nil)
}

// Shared by the capture worker and the isolated PoC. AX references never leave their owner.
struct NotificationOriginalAction {
    let element: AXUIElement
    let processID: Int32
    let identifier: String
    let content: SystemNotificationContent
    private let bannerOwner: AXUIElement?

    static func find(in snapshot: NotificationAXSnapshot, content: SystemNotificationContent, processID: Int32) -> NotificationOriginalAction? {
        guard !snapshot.incomplete, let tree = snapshot.tree else { return nil }
        var matches: [NotificationAXNode] = []
        func visit(_ node: NotificationAXNode) {
            if node.role == "AXGroup", node.subrole != "AXNotificationCenterAlertStack",
               content.sourceID == "\(processID):\(node.identity)",
               node.notifications(processID: processID) == [content] { matches.append(node) }
            for child in node.children { visit(child) }
        }
        visit(tree)
        guard matches.count == 1, let node = matches.first,
              let element = snapshot.elements[node.identity] else { return nil }
        let ownerID = NotificationDismissalPolicy.targetIdentity(in: tree, for: content, processID: processID)
        let owner = ownerID.flatMap { $0 == node.identity ? nil : snapshot.elements[$0] }
        return NotificationOriginalAction(element: element, processID: processID, identifier: node.identifier,
                                          content: content, bannerOwner: owner)
    }

    func press() -> SystemNotificationOpenResult {
        guard !Task.isCancelled else { return .unavailable(.cancelled) }
        guard AXIsProcessTrusted() else { return .unavailable(.accessibilityDenied) }
        let snapshot = NotificationAXSnapshot.read(element, deadline: ProcessInfo.processInfo.systemUptime + 0.5)
        guard !snapshot.incomplete else { return .unavailable(.incompleteSnapshot, axError: snapshot.firstAXError) }
        guard let current = Self.find(in: snapshot, content: content, processID: processID),
              current.element == element, current.identifier == identifier else { return .unavailable(.identityChanged) }

        let result = Self.performPress(on: element)
        guard case .unavailable(.pressUnsupported, _) = result, let bannerOwner else { return result }
        // Some banners put the text in a child and the default action on its single-card owner.
        let banner = NotificationAXSnapshot.read(bannerOwner, deadline: ProcessInfo.processInfo.systemUptime + 0.5)
        guard !banner.incomplete else { return .unavailable(.incompleteSnapshot, axError: banner.firstAXError) }
        guard let verified = Self.find(in: banner, content: content, processID: processID),
              verified.element == element, verified.identifier == identifier,
              verified.bannerOwner == bannerOwner else { return .unavailable(.identityChanged) }
        return Self.performPress(on: bannerOwner)
    }

    private static func performPress(on element: AXUIElement) -> SystemNotificationOpenResult {
        var actions: CFArray?
        let status = AXUIElementCopyActionNames(element, &actions)
        guard status == .success else { return .unavailable(.actionsUnreadable, axError: status.rawValue) }
        guard (actions as? [String] ?? []).contains(kAXPressAction) else { return .unavailable(.pressUnsupported) }
        guard !Task.isCancelled else { return .unavailable(.cancelled) }
        let pressed = AXUIElementPerformAction(element, kAXPressAction as CFString)
        switch pressed {
        case .success: return .handedOff
        case .actionUnsupported: return .unavailable(.pressUnsupported, axError: pressed.rawValue)
        case .invalidUIElement: return .unavailable(.identityChanged, axError: pressed.rawValue)
        default: return .unavailable(.pressRejected, axError: pressed.rawValue)
        }
    }
}

struct NotificationAXSnapshot {
    var tree: NotificationAXNode?
    var elements: [String: AXUIElement] = [:]
    var incomplete = false
    private(set) var firstAXError: Int32?

    static func read(_ window: AXUIElement, deadline: TimeInterval) -> NotificationAXSnapshot {
        var snapshot = NotificationAXSnapshot()
        var visited: Set<AXUIElement> = []
        func read(_ element: AXUIElement, _ key: String) -> CFTypeRef? {
            guard !Task.isCancelled, ProcessInfo.processInfo.systemUptime < deadline else {
                snapshot.incomplete = true
                return nil
            }
            var value: CFTypeRef?
            let error = AXUIElementCopyAttributeValue(element, key as CFString, &value)
            if error == .success { return value }
            if error != .attributeUnsupported && error != .noValue {
                snapshot.incomplete = true
                if snapshot.firstAXError == nil { snapshot.firstAXError = error.rawValue }
            }
            return nil
        }
        func walk(_ element: AXUIElement, depth: Int) -> NotificationAXNode? {
            guard depth <= 18, visited.count < 800, !Task.isCancelled,
                  ProcessInfo.processInfo.systemUptime < deadline else {
                snapshot.incomplete = true
                return nil
            }
            guard visited.insert(element).inserted else { return nil }
            let identity = String(CFHash(element))
            snapshot.elements[identity] = element
            let role = read(element, kAXRoleAttribute) as? String ?? ""
            let subrole = read(element, kAXSubroleAttribute) as? String ?? ""
            let identifier = read(element, kAXIdentifierAttribute) as? String ?? ""
            let value = read(element, kAXValueAttribute) as? String ?? ""
            let title = read(element, kAXTitleAttribute) as? String ?? ""
            let description = read(element, kAXDescriptionAttribute) as? String ?? ""
            let children = (read(element, kAXChildrenAttribute) as? [AXUIElement] ?? [])
                .compactMap { walk($0, depth: depth + 1) }
            return NotificationAXNode(identity: identity, role: role, subrole: subrole,
                                      identifier: identifier, value: value, title: title,
                                      description: description, children: children)
        }
        snapshot.tree = walk(window, depth: 0)
        return snapshot
    }
}
