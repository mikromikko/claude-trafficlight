import AppKit

// Menu bar traffic lights for Claude Code sessions. Reads per-session state
// files written by hook.py into ~/.claude/session-status/.

let stateDirURL = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent(".claude/session-status", isDirectory: true)
let terminalBundleID = "com.mitchellh.ghostty"

enum State: String, CaseIterable, Decodable {
    case green, yellow, red  // declaration order = menu bar title order

    var color: NSColor {
        switch self {
        case .green: return .systemGreen
        case .yellow: return .systemYellow
        case .red: return .systemRed
        }
    }

    var label: String {
        switch self {
        case .green: return "working"
        case .yellow: return "blocked"
        case .red: return "done"
        }
    }

    // Most actionable first: blocked needs you now, done awaits review, working can wait.
    var menuPriority: Int {
        switch self {
        case .yellow: return 0
        case .red: return 1
        case .green: return 2
        }
    }
}

struct Session: Decodable {
    let state: State
    let cwd: String
    let tabCwd: String?  // the launching shell's cwd = the Ghostty tab's cwd
    let topic: String?   // session topic; Claude Code puts it in the tab title
    let pid: pid_t
    let updatedAt: Date

    var projectName: String {
        cwd.isEmpty ? "unknown" : (cwd as NSString).lastPathComponent
    }

    // Topic distinguishes parallel sessions in the same repo; fall back to
    // the repo folder before the first topic exists.
    var displayName: String {
        let name = topic?.isEmpty == false ? topic! : projectName
        return String(name.prefix(48))
    }
}

// One Ghostty tab, as reported by its AppleScript API.
struct TabInfo {
    let windowId: String
    let tabId: String
    let name: String
    let workingDirs: [String]
}

@main
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        decoder.dateDecodingStrategy = .secondsSince1970
        return decoder
    }()

    private static let ageFormatter: DateComponentsFormatter = {
        let formatter = DateComponentsFormatter()
        formatter.allowedUnits = [.day, .hour, .minute]
        formatter.unitsStyle = .abbreviated
        formatter.maximumUnitCount = 2
        return formatter
    }()

    private var statusItem: NSStatusItem!
    private var dirWatcher: DispatchSourceFileSystemObject?
    private var sessions: [Session] = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        try? FileManager.default.createDirectory(
            at: stateDirURL, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
        watchStateDir()
        // Fallback for pruning dead sessions; file events drive instant updates.
        let timer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            self?.refresh()
        }
        timer.tolerance = 3
        refresh()
    }

    private func watchStateDir() {
        let fd = open(stateDirURL.path, O_EVTONLY)
        guard fd >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd, eventMask: .write, queue: .main)
        source.setEventHandler { [weak self] in self?.refresh() }
        source.setCancelHandler { close(fd) }
        source.resume()
        dirWatcher = source
    }

    private func refresh() {
        sessions = Self.loadSessions()
        updateTitle()
    }

    private static let maxStateFileSize = 4096
    private static let staleAfter: TimeInterval = 24 * 60 * 60

    private static func loadSessions() -> [Session] {
        let fm = FileManager.default
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .fileSizeKey]
        guard let urls = try? fm.contentsOfDirectory(
            at: stateDirURL, includingPropertiesForKeys: Array(keys))
        else { return [] }
        var result: [Session] = []
        for url in urls where url.pathExtension == "json" {
            // Only small regular files: a FIFO or huge file here would hang
            // or bloat the main thread.
            guard let meta = try? url.resourceValues(forKeys: keys),
                meta.isRegularFile == true,
                let size = meta.fileSize, size <= maxStateFileSize
            else { continue }
            guard let data = try? Data(contentsOf: url),
                let session = try? decoder.decode(Session.self, from: data)
            else {
                // Not something hook.py wrote; drop it instead of re-reading forever.
                try? fm.removeItem(at: url)
                continue
            }
            // Prune dead sessions (killed terminal) and forgotten entries whose
            // pid was recycled or is unkillable (e.g. pid 1 outside demo mode).
            let dead = kill(session.pid, 0) != 0 && errno == ESRCH
            let stale = Date().timeIntervalSince(session.updatedAt) > staleAfter
            if dead || stale {
                try? fm.removeItem(at: url)
                continue
            }
            result.append(session)
        }
        return result
    }

    private static func dot(_ color: NSColor) -> NSAttributedString {
        NSAttributedString(string: "\u{25CF}", attributes: [.foregroundColor: color])
    }

    private func updateTitle() {
        var counts: [State: Int] = [:]
        for session in sessions {
            counts[session.state, default: 0] += 1
        }
        let title = NSMutableAttributedString()
        for state in State.allCases {
            guard let count = counts[state] else { continue }
            if title.length > 0 {
                title.append(NSAttributedString(string: " "))
            }
            title.append(Self.dot(state.color))
            title.append(NSAttributedString(string: "\(count)"))
        }
        if title.length == 0 {
            title.append(Self.dot(.disabledControlTextColor))
        }
        statusItem.button?.attributedTitle = title
    }

    // MARK: - NSMenuDelegate

    func menuNeedsUpdate(_ menu: NSMenu) {
        refresh()
        menu.removeAllItems()
        // No sessions: skip the Apple Event round-trip (and any Automation
        // prompt) for an empty menu.
        let tabs = sessions.isEmpty ? [] : Self.fetchTabs()
        let resolved = Self.resolveTabs(for: sessions, in: tabs)
        let sorted = sessions.sorted {
            ($0.state.menuPriority, $0.displayName) < ($1.state.menuPriority, $1.displayName)
        }
        for session in sorted {
            let tab = resolved[session.pid]
            let item = NSMenuItem(title: "", action: #selector(jumpToSession(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = (session, tab)
            // Show what the Ghostty tab shows (manual renames included).
            let name = tab.map { String(Self.stripStatusPrefix($0.name).prefix(48)) }
                ?? session.displayName
            let text = NSMutableAttributedString(attributedString: Self.dot(session.state.color))
            text.append(NSAttributedString(
                string: " \(name) \u{2014} \(session.state.label) \(Self.age(of: session))"))
            item.attributedTitle = text
            menu.addItem(item)
        }
        if sessions.isEmpty {
            let item = NSMenuItem(title: "No Claude sessions", action: nil, keyEquivalent: "")
            item.isEnabled = false
            menu.addItem(item)
        }
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(
            title: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
    }

    private static func age(of session: Session) -> String {
        let interval = Date().timeIntervalSince(session.updatedAt)
        if interval < 60 { return "now" }
        return ageFormatter.string(from: interval) ?? ""
    }

    // Interpolated into AppleScript source: escape so hostile values cannot
    // inject script.
    private static func appleScriptEscape(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }

    private static func runAppleScript(_ source: String) -> NSAppleEventDescriptor? {
        var error: NSDictionary?
        let result = NSAppleScript(source: source)?.executeAndReturnError(&error)
        if let error {
            NSLog("AppleScript: %@", error)
            return nil
        }
        return result
    }

    private static func listItems(_ descriptor: NSAppleEventDescriptor?) -> [NSAppleEventDescriptor] {
        guard let descriptor else { return [] }
        guard descriptor.descriptorType == typeAEList else { return [descriptor] }
        guard descriptor.numberOfItems > 0 else { return [] }
        return (1...descriptor.numberOfItems).compactMap { descriptor.atIndex($0) }
    }

    // Snapshot of all Ghostty tabs. Bulk "every" queries cost one Apple Event
    // per property instead of one per tab -- the difference between a laggy
    // and an instant menu. Skipped (empty) when Ghostty is not running, so
    // the AppleScript "tell" cannot launch it as a side effect.
    private static func fetchTabs() -> [TabInfo] {
        guard !NSRunningApplication
            .runningApplications(withBundleIdentifier: terminalBundleID).isEmpty
        else { return [] }
        let source = """
            tell application "Ghostty"
                return {id of every window, id of every tab of every window, \
            name of every tab of every window, \
            working directory of every terminal of every tab of every window}
            end tell
            """
        guard let result = runAppleScript(source), result.numberOfItems == 4 else { return [] }
        let windowIds = listItems(result.atIndex(1))
        let tabIdLists = listItems(result.atIndex(2))
        let nameLists = listItems(result.atIndex(3))
        let wdLists = listItems(result.atIndex(4))
        var tabs: [TabInfo] = []
        for (w, windowId) in windowIds.enumerated() {
            guard w < tabIdLists.count, w < nameLists.count else { break }
            let tabIds = listItems(tabIdLists[w])
            let names = listItems(nameLists[w])
            let tabWds = w < wdLists.count ? listItems(wdLists[w]) : []
            for (t, tabId) in tabIds.enumerated() {
                guard t < names.count else { break }
                let wds = t < tabWds.count ? listItems(tabWds[t]) : []
                tabs.append(TabInfo(
                    windowId: windowId.stringValue ?? "",
                    tabId: tabId.stringValue ?? "",
                    name: names[t].stringValue ?? "",
                    workingDirs: wds.compactMap { $0.stringValue }))
            }
        }
        return tabs
    }

    // Match sessions to tabs in rounds, each requiring a UNIQUE hit among
    // still-unclaimed tabs: exact title (so topic "fix tests" cannot steal
    // the "fix tests 2" tab), then title-contains-topic, then launching-shell
    // cwd (identifies manually renamed tabs). Ambiguous sessions stay nil --
    // a fallback activate beats jumping to the wrong session.
    private static func resolveTabs(
        for sessions: [Session], in tabs: [TabInfo]
    ) -> [pid_t: TabInfo] {
        var claimed = Set<String>()
        var result: [pid_t: TabInfo] = [:]

        func round(_ matches: (Session, TabInfo) -> Bool) {
            for session in sessions where result[session.pid] == nil {
                let hits = tabs.filter {
                    !claimed.contains($0.tabId) && matches(session, $0)
                }
                guard hits.count == 1 else { continue }
                result[session.pid] = hits[0]
                claimed.insert(hits[0].tabId)
            }
        }

        round { session, tab in
            guard let topic = session.topic, !topic.isEmpty else { return false }
            return stripStatusPrefix(tab.name) == topic
        }
        round { session, tab in
            guard let topic = session.topic, !topic.isEmpty else { return false }
            return tab.name.contains(topic)
        }
        round { session, tab in
            guard let tabCwd = session.tabCwd, !tabCwd.isEmpty else { return false }
            return tab.workingDirs.contains(tabCwd)
        }
        return result
    }

    // Claude Code prefixes the tab title with a status glyph (a braille
    // spinner frame while busy, U+2733 when idle); drop it for display.
    private static func stripStatusPrefix(_ name: String) -> String {
        var rest = Substring(name)
        if let scalar = rest.unicodeScalars.first,
            scalar.value == 0x2733 || (0x2800...0x28FF).contains(scalar.value) {
            rest = rest.dropFirst()
            while rest.first == " " { rest = rest.dropFirst() }
        }
        return String(rest)
    }

    // Select the session's Ghostty tab (1.3+ AppleScript API; sees background
    // tabs too). Preferred: the tab id resolved when the menu opened. Then:
    // title containing the session topic, the launching shell's cwd, and as a
    // last resort just activating Ghostty. Needs a one-time Automation grant.
    @objc private func jumpToSession(_ sender: NSMenuItem) {
        guard let (session, tab) = sender.representedObject as? (Session, TabInfo?) else { return }
        var passes: [String] = []
        if let tab {
            passes.append("""
                try
                    select tab (tab id "\(Self.appleScriptEscape(tab.tabId))" of window id "\(Self.appleScriptEscape(tab.windowId))")
                    activate window (window id "\(Self.appleScriptEscape(tab.windowId))")
                    activate
                    return
                end try
            """)
        }
        if let topic = session.topic, !topic.isEmpty {
            passes.append("""
                repeat with w in windows
                    repeat with t in tabs of w
                        if name of t contains "\(Self.appleScriptEscape(topic))" then
                            select tab t
                            activate window w
                            activate
                            return
                        end if
                    end repeat
                end repeat
            """)
        }
        if let tabCwd = session.tabCwd, !tabCwd.isEmpty {
            passes.append("""
                repeat with w in windows
                    repeat with t in tabs of w
                        repeat with s in terminals of t
                            if working directory of s is "\(Self.appleScriptEscape(tabCwd))" then
                                select tab t
                                activate window w
                                activate
                                return
                            end if
                        end repeat
                    end repeat
                end repeat
            """)
        }
        let source = """
            tell application "Ghostty"
            \(passes.joined(separator: "\n"))
                activate
            end tell
            """
        _ = Self.runAppleScript(source)
    }
}
