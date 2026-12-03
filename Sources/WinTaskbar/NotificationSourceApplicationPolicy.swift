import Foundation

// Captured notifications expose a display name, not a reliable bundle identifier or deep link.
enum NotificationSourceApplicationPolicy {
    struct Candidate {
        let url: URL
        let names: [String]
        var bundleIdentifier: String?
        var processIdentifier: pid_t?
    }

    static func applicationURL(named name: String, candidates: [Candidate]) -> URL? {
        let source = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !source.isEmpty else { return nil }
        let matches = candidates.filter { candidate in
            candidate.names.contains { $0.localizedCaseInsensitiveCompare(source) == .orderedSame }
        }
        if let bundleID = matches.first?.bundleIdentifier,
           matches.allSatisfy({ $0.bundleIdentifier == bundleID }) {
            // Another installed copy may advertise the name that the running copy used.
            let running = candidates.filter { $0.bundleIdentifier == bundleID && $0.processIdentifier != nil }
            if !running.isEmpty { return running.count == 1 ? running[0].url.standardizedFileURL : nil }
        }
        let urls = Set(matches.map { $0.url.standardizedFileURL })
        return urls.count == 1 ? urls.first : nil
    }
}
