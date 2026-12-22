import AppKit
import Carbon.HIToolbox
import ServiceManagement

// One file per live Claude Code session, written by hook/stoplight-hook.sh.
let sessionsDir = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent(".claude/stoplight/sessions")

struct Session: Decodable {
    let session_id: String
    var state: String       // ready | working | needs | done, plus "stopped" (set here, see wasInterrupted)
    let detail: String?     // why it needs you, for state == needs
    let cwd: String
    let tty: String         // "ttys001", how we find the Terminal tab
    let pid: Int32          // the claude process, to drop sessions that died silently
    let started: Double
    let updated: Double
    let prompt: String?     // latest prompt, so sessions in the same folder are tell-apart-able
    let transcript: String?
}

// Esc fires no hook at all (Stop is documented to skip user interrupts), so a busy
// light would stay gray forever. Claude does write "[Request interrupted by user...]"
// as the last message in the transcript, so read the tail and look for it.
func wasInterrupted(_ s: Session) -> Bool {
    guard let path = s.transcript,
          let attrs = try? FileManager.default.attributesOfItem(atPath: path),
          let modified = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970,
          let size = (attrs[.size] as? NSNumber)?.uint64Value,
          // Only writes after our last state change count; otherwise a fresh prompt
          // could be read against the previous turn's interrupt line.
          modified > s.updated,
          let handle = FileHandle(forReadingAtPath: path) else { return false }
    defer { try? handle.close() }
    try? handle.seek(toOffset: size > 65_536 ? size - 65_536 : 0)
    guard let data = try? handle.readToEnd(), let text = String(data: data, encoding: .utf8) else { return false }
    // Bookkeeping lines (file snapshots and the like) trail the interrupt, so skip to
    // the last real message.
    for line in text.split(separator: "\n").reversed() {
        guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
              let type = obj["type"] as? String, type == "user" || type == "assistant" else { continue }
        return type == "user" && line.contains("[Request interrupted by user")
    }
    return false
}

// The session's name and /color, as Claude Code shows them: it re-appends an
// {"type":"ai-title"} line to the transcript every few turns, /rename writes a custom
// title (which wins), and /color writes {"type":"agent-color","agentColor":"blue"}.
// Cached per transcript modification time, since it is read on every refresh.
struct Meta { var title: String?; var color: String? }
var metaCache: [String: (modified: Double, meta: Meta)] = [:]

func sessionMeta(_ s: Session) -> Meta {
    guard let path = s.transcript,
          let attrs = try? FileManager.default.attributesOfItem(atPath: path),
          let modified = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970,
          let size = (attrs[.size] as? NSNumber)?.uint64Value else { return Meta() }
    if let hit = metaCache[path], hit.modified == modified { return hit.meta }
    func scan(from offset: UInt64) -> Meta {
        guard let handle = FileHandle(forReadingAtPath: path) else { return Meta() }
        defer { try? handle.close() }
        try? handle.seek(toOffset: offset)
        guard let data = try? handle.readToEnd(), let text = String(data: data, encoding: .utf8) else { return Meta() }
        var ai: String?, custom: String?, color: String?
        for line in text.split(separator: "\n") where line.contains("-title\"") || line.contains("\"agent-color\"") {
            guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else { continue }
            if let t = obj["customTitle"] as? String { custom = t }
            if let t = obj["aiTitle"] as? String { ai = t }
            if let c = obj["agentColor"] as? String { color = c }
        }
        return Meta(title: custom ?? ai, color: color)
    }
    // The tail almost always holds recent metadata lines; fall back to the whole file.
    var meta = size > 262_144 ? scan(from: size - 262_144) : scan(from: 0)
    if size > 262_144 && (meta.title == nil || meta.color == nil) {
        let full = scan(from: 0)
        meta = Meta(title: meta.title ?? full.title, color: meta.color ?? full.color)
    }
    metaCache[path] = (modified, meta)
    return meta
}

func sessionTitle(_ s: Session) -> String? { sessionMeta(s).title }

// /color's names mapped to the menu bar's palette; "default" and anything unknown
// fall back to green.
func sessionColor(_ name: String?) -> NSColor? {
    switch name {
    case "red": return .systemRed
    case "blue": return .systemBlue
    case "green": return .systemGreen
    case "yellow": return .systemYellow
    case "purple": return .systemPurple
    case "orange": return .systemOrange
    case "pink": return .systemPink
    case "cyan": return .systemTeal
    default: return nil
    }
}

// The whole palette. Read from the user's side: green = your turn, yellow = stuck on you, gray = busy.
enum Light {
    case yourTurn, needsYou, working

    init(_ state: String) {
        switch state {
        case "needs": self = .needsYou
        case "working": self = .working
        default: self = .yourTurn
        }
    }

    var color: NSColor {
        switch self {
        case .yourTurn: return .systemGreen
        case .needsYou: return .systemYellow
        case .working: return .tertiaryLabelColor
        }
    }
}

// The plan's rolling limits, saved by hook/stoplight-usage.sh from Claude Code's status line.
let usageFile = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent(".claude/stoplight/usage.json")

struct Limit: Decodable {
    let used_percentage: Double
    let resets_at: Double
}

struct Usage: Decodable {
    let five_hour: Limit?
    let seven_day: Limit?
}

// The file only refreshes while a session is open, so a window that has already rolled
// over reads as 0 rather than showing yesterday's number as if it were live.
func percent(_ l: Limit?) -> Int? {
    guard let l else { return nil }
    return Date().timeIntervalSince1970 >= l.resets_at ? 0 : Int(l.used_percentage.rounded())
}

func loadUsage() -> Usage? {
    guard let data = try? Data(contentsOf: usageFile) else { return nil }
    return try? JSONDecoder().decode(Usage.self, from: data)
}

// Full-strength text so it reads on any wallpaper; color only once a limit is worth a glance.
func usageColor(_ pct: Int) -> NSColor {
    if pct >= 80 { return .systemRed }
    if pct >= 50 { return .systemOrange }
    return .labelColor
}

func usageText(_ u: Usage?) -> NSAttributedString? {
    guard let u else { return nil }
    let out = NSMutableAttributedString()
    let label = NSFont.systemFont(ofSize: 12, weight: .regular)
    let figure = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)
    for (name, pct) in [("5h", percent(u.five_hour)), ("7d", percent(u.seven_day))] {
        guard let pct else { continue }
        if out.length > 0 { out.append(NSAttributedString(string: "   ", attributes: [.font: label])) }
        out.append(NSAttributedString(string: "\(name) ", attributes: [.font: label, .foregroundColor: NSColor.secondaryLabelColor]))
        out.append(NSAttributedString(string: "\(pct)%", attributes: [.font: figure, .foregroundColor: usageColor(pct)]))
    }
    return out.length > 0 ? out : nil
}

func resetsIn(_ t: Double) -> String {
    let f = DateFormatter()
    let date = Date(timeIntervalSince1970: t)
    f.dateFormat = Calendar.current.isDateInToday(date) ? "h:mm a" : "EEE h:mm a"
    return f.string(from: date)
}

// A session waiting on its next prompt shows its /color in place of green; yellow and
// gray still mean "needs you" and "working" whatever the session's color.
func lightColor(_ s: Session) -> NSColor {
    let light = Light(s.state)
    if light == .yourTurn, let c = sessionColor(sessionMeta(s).color) { return c }
    return light.color
}

func loadSessions() -> [Session] {
    let files = (try? FileManager.default.contentsOfDirectory(at: sessionsDir, includingPropertiesForKeys: nil)) ?? []
    var live: [Session] = []
    for url in files where url.pathExtension == "json" {
        guard let data = try? Data(contentsOf: url),
              var s = try? JSONDecoder().decode(Session.self, from: data) else { continue }
        // A closed tab or a crash never sends SessionEnd; the dead pid is the only trace.
        if kill(s.pid, 0) != 0 && errno == ESRCH {
            try? FileManager.default.removeItem(at: url)
            continue
        }
        if (s.state == "working" || s.state == "needs") && wasInterrupted(s) { s.state = "stopped" }
        live.append(s)
    }
    // Oldest first, so each light keeps its spot in the row as others come and go.
    return live.sorted { $0.started < $1.started }
}

func dot(_ color: NSColor, diameter: CGFloat) -> NSImage {
    // Drawn lazily so the semantic gray resolves against the current menu bar appearance.
    NSImage(size: NSSize(width: diameter, height: diameter), flipped: false) { rect in
        color.setFill()
        NSBezierPath(ovalIn: rect.insetBy(dx: 0.5, dy: 0.5)).fill()
        return true
    }
}

func ago(_ t: Double) -> String {
    let s = Int(Date().timeIntervalSince1970 - t)
    if s < 60 { return "just now" }
    if s < 3600 { return "\(s / 60)m ago" }
    return "\(s / 3600)h ago"
}

func lightsImage(_ lights: [NSColor], usage: NSAttributedString? = nil) -> NSImage {
    let d: CGFloat = 8, gap: CGFloat = 5, height: CGFloat = 18, textGap: CGFloat = 8
    let lightsWidth = lights.isEmpty ? d : CGFloat(lights.count) * d + CGFloat(lights.count - 1) * gap
    let textSize = usage?.size() ?? .zero
    let width = lightsWidth + (usage == nil ? 0 : textGap + ceil(textSize.width))
    // Drawn lazily, so the semantic colors resolve against the current menu bar appearance.
    return NSImage(size: NSSize(width: width, height: height), flipped: false) { _ in
        if lights.isEmpty {
            // A hollow ring keeps the item visible, so "nothing running" never looks like "app quit".
            NSColor.secondaryLabelColor.setStroke()
            let ring = NSBezierPath(ovalIn: NSRect(x: 0.75, y: (height - d) / 2 + 0.75, width: d - 1.5, height: d - 1.5))
            ring.lineWidth = 1.5
            ring.stroke()
        }
        for (i, color) in lights.enumerated() {
            color.setFill()
            NSBezierPath(ovalIn: NSRect(x: CGFloat(i) * (d + gap), y: (height - d) / 2, width: d, height: d)).fill()
        }
        usage?.draw(at: NSPoint(x: lightsWidth + textGap, y: (height - textSize.height) / 2))
        return true
    }
}

func rowTitle(_ s: Session) -> NSAttributedString {
    let folder = (s.cwd as NSString).lastPathComponent
    let status: String
    switch s.state {
    case "working": status = "working"
    case "needs": status = s.detail ?? "needs you"
    case "ready": status = "ready"
    case "stopped": status = "stopped"
    default: status = "done \(ago(s.updated))"
    }
    let name = sessionTitle(s)
    let out = NSMutableAttributedString(
        string: "\(name ?? folder)  ·  \(status)",
        attributes: [.font: NSFont.menuFont(ofSize: 0)])
    // The folder drops to the second line once the session has a name.
    let snippet = s.prompt.map { $0.count > 60 ? String($0.prefix(60)) + "…" : $0 } ?? ""
    let second = [name == nil ? "" : folder, snippet].filter { !$0.isEmpty }.joined(separator: "  ·  ")
    if !second.isEmpty {
        out.append(NSAttributedString(
            string: "\n\(second)",
            attributes: [.font: NSFont.menuFont(ofSize: NSFont.smallSystemFontSize),
                         .foregroundColor: NSColor.secondaryLabelColor]))
    }
    return out
}

// Tiling patterns for Terminal's windows. Each returns one cell per window in the unit
// square (top-left origin), scaled onto a screen later.
enum Layout: Int, CaseIterable {
    case columns, rows, grid, main

    var title: String {
        switch self {
        case .columns: return "Columns"
        case .rows: return "Rows"
        case .grid: return "Grid"
        case .main: return "Main + Stack"
        }
    }

    func cells(_ n: Int) -> [CGRect] {
        guard n > 0 else { return [] }
        let f = CGFloat(n)
        switch self {
        case .columns:
            return (0..<n).map { CGRect(x: CGFloat($0) / f, y: 0, width: 1 / f, height: 1) }
        case .rows:
            return (0..<n).map { CGRect(x: 0, y: CGFloat($0) / f, width: 1, height: 1 / f) }
        case .grid:
            let cols = Int(ceil(sqrt(Double(n)))), rows = Int(ceil(Double(n) / Double(cols)))
            return (0..<n).map { i in
                let r = i / cols
                // A short last row stretches to fill the width rather than leaving a hole.
                let inRow = CGFloat(min(cols, n - r * cols))
                return CGRect(x: CGFloat(i % cols) / inRow, y: CGFloat(r) / CGFloat(rows), width: 1 / inRow, height: 1 / CGFloat(rows))
            }
        case .main:
            guard n > 1 else { return [CGRect(x: 0, y: 0, width: 1, height: 1)] }
            let rest = CGFloat(n - 1)
            return [CGRect(x: 0, y: 0, width: 0.5, height: 1)]
                + (0..<n - 1).map { CGRect(x: 0.5, y: CGFloat($0) / rest, width: 0.5, height: 1 / rest) }
        }
    }

    // The pattern itself as the menu icon, the way Windows shows its snap layouts.
    var icon: NSImage {
        let size = NSSize(width: 22, height: 14)
        let sample = cells(self == .grid ? 4 : 3)
        let image = NSImage(size: size, flipped: true) { _ in
            NSColor.black.setFill()
            for c in sample {
                let r = NSRect(x: c.minX * size.width, y: c.minY * size.height, width: c.width * size.width, height: c.height * size.height)
                NSBezierPath(roundedRect: r.insetBy(dx: 1, dy: 1), xRadius: 1.5, yRadius: 1.5).fill()
            }
            return true
        }
        image.isTemplate = true
        return image
    }
}

// Terminal's windows on the current Space, front to back, in the top-left-origin global
// coordinates AppleScript's `bounds` also uses. The window server is asked rather than
// Terminal because Terminal's own list includes minimized windows and other Spaces, and
// the window number here is the same `id` Terminal's dictionary addresses a window by.
func terminalWindows() -> [(id: Int, frame: CGRect)] {
    guard let pid = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.Terminal").first?.processIdentifier,
          let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return [] }
    return list.compactMap { w in
        guard (w[kCGWindowOwnerPID as String] as? Int).map(pid_t.init) == pid,
              w[kCGWindowLayer as String] as? Int == 0,
              let id = w[kCGWindowNumber as String] as? Int,
              let bounds = w[kCGWindowBounds as String] as? NSDictionary,
              let frame = CGRect(dictionaryRepresentation: bounds) else { return nil }
        return (id, frame)
    }
}

// Terminal's window numbers: the ones showing on the current Space, and every one it
// has (minimized and other Spaces included). The watcher needs both, because a window
// that stopped showing may have been closed, minimized, or merely left on another Space.
func terminalWindowIDs() -> (showing: Set<Int>, all: Set<Int>) {
    guard let pid = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.Terminal").first?.processIdentifier,
          let list = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return ([], []) }
    var showing = Set<Int>(), all = Set<Int>()
    for w in list {
        guard (w[kCGWindowOwnerPID as String] as? Int).map(pid_t.init) == pid,
              w[kCGWindowLayer as String] as? Int == 0,
              let id = w[kCGWindowNumber as String] as? Int else { continue }
        all.insert(id)
        if w[kCGWindowIsOnscreen as String] as? Bool == true { showing.insert(id) }
    }
    return (showing, all)
}

// The windows Terminal itself says are minimized. Only Terminal can tell a minimized
// window from one on another Space; the window server reports both as not showing.
func minimizedTerminalWindows() -> Set<Int> {
    // `tell application` would launch a Terminal that is not running.
    guard !NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.Terminal").isEmpty else { return [] }
    var error: NSDictionary?
    let source = "tell application \"Terminal\" to get id of every window whose miniaturized is true"
    guard let list = NSAppleScript(source: source)?.executeAndReturnError(&error), error == nil,
          list.numberOfItems > 0 else { return [] }
    return Set((1...list.numberOfItems).compactMap { list.atIndex($0).map { Int($0.int32Value) } })
}

// Each screen's area between the menu bar and the Dock, in the same top-left-origin
// coordinates as terminalWindows().
func usableScreens() -> [CGRect] {
    guard let primary = NSScreen.screens.first else { return [] }
    return NSScreen.screens.map { s in
        let v = s.visibleFrame
        return CGRect(x: v.minX, y: primary.frame.height - v.maxY, width: v.width, height: v.height)
    }
}

// Whether a window takes up its whole screen. Terminal rounds its size to whole rows and
// columns, hence the slack.
func fills(_ frame: CGRect, _ screen: CGRect) -> Bool {
    frame.width > screen.width - 24 && frame.height > screen.height - 24
}

// The largest distance between matching edges of two frames.
func drift(_ a: CGRect, _ b: CGRect) -> CGFloat {
    max(abs(a.minX - b.minX), abs(a.minY - b.minY), abs(a.maxX - b.maxX), abs(a.maxY - b.maxY))
}

// `try` because the window server also lists the odd Terminal window that its
// dictionary does not (a sheet, a window closed since we looked).
func moveScript(_ moves: [(id: Int, frame: CGRect)]) -> String? {
    guard !moves.isEmpty else { return nil }
    let lines = moves.map { m in
        "try\nset bounds of window id \(m.id) to {\(Int(m.frame.minX)), \(Int(m.frame.minY)), \(Int(m.frame.maxX)), \(Int(m.frame.maxY))}\nend try"
    }
    return "tell application \"Terminal\"\n\(lines.joined(separator: "\n"))\nend tell"
}

// The cell a pattern gives every visible Terminal window, each screen's windows on
// their own screen. Windows keep their rough spatial order so switching patterns does
// not shuffle them; Main + Stack gives the big cell to the frontmost. A refit passes
// `keepMain`, which leaves the main cell with the window already in it (the leftmost):
// minimizing changes which window is frontmost, and that must not reshuffle the rest.
// A window filling its screen is ordered by its slot in `slots`: its own corner is the
// main window's, and would win it the main cell.
func arrangement(_ layout: Layout, keepMain: Bool = false, slots: [Int: CGRect] = [:]) -> [(id: Int, frame: CGRect)] {
    let screens = usableScreens()
    guard !screens.isEmpty else { return [] }
    var groups = [[(id: Int, frame: CGRect)]](repeating: [], count: screens.count)
    for var w in terminalWindows() {
        let center = CGPoint(x: w.frame.midX, y: w.frame.midY)
        let i = screens.firstIndex { $0.contains(center) } ?? 0
        if fills(w.frame, screens[i]), let slot = slots[w.id] { w.frame = slot }
        groups[i].append(w)
    }
    var moves: [(id: Int, frame: CGRect)] = []
    for (screen, var wins) in zip(screens, groups) where !wins.isEmpty {
        let byColumn: ((id: Int, frame: CGRect), (id: Int, frame: CGRect)) -> Bool = {
            ($0.frame.minX, $0.frame.minY) < ($1.frame.minX, $1.frame.minY)
        }
        let byRow: ((id: Int, frame: CGRect), (id: Int, frame: CGRect)) -> Bool = {
            ($0.frame.minY, $0.frame.minX) < ($1.frame.minY, $1.frame.minX)
        }
        switch layout {
        case .columns: wins.sort(by: byColumn)
        case .rows, .grid: wins.sort(by: byRow)
        case .main:
            let m = keepMain ? wins.indices.min { byColumn(wins[$0], wins[$1]) } ?? 0 : 0
            let main = wins.remove(at: m)
            wins = [main] + wins.sorted(by: byRow)
        }
        for (w, c) in zip(wins, layout.cells(wins.count)) {
            let l = Int(screen.minX + c.minX * screen.width), t = Int(screen.minY + c.minY * screen.height)
            let r = Int(screen.minX + c.maxX * screen.width), b = Int(screen.minY + c.maxY * screen.height)
            moves.append((w.id, CGRect(x: l, y: t, width: r - l, height: b - t)))
        }
    }
    return moves
}

func arrangeScript(_ layout: Layout, keepMain: Bool = false, slots: [Int: CGRect] = [:]) -> String? {
    moveScript(arrangement(layout, keepMain: keepMain, slots: slots))
}

// Which neighbor the frontmost Terminal window trades places with.
enum Direction: Int, CaseIterable {
    case left, right, up, down

    var title: String { "Swap " + "\(self)".capitalized }

    var keyCode: Int {
        switch self {
        case .left: return kVK_LeftArrow
        case .right: return kVK_RightArrow
        case .up: return kVK_UpArrow
        case .down: return kVK_DownArrow
        }
    }

    var menuKey: String {
        let key: Int
        switch self {
        case .left: key = NSLeftArrowFunctionKey
        case .right: key = NSRightArrowFunctionKey
        case .up: key = NSUpArrowFunctionKey
        case .down: key = NSDownArrowFunctionKey
        }
        return String(UnicodeScalar(key)!)
    }
}

// The AppleScript that swaps the frontmost Terminal window with its neighbor in one
// direction. They trade whole frames, not just positions, so it holds in every pattern
// (the main cell of Main + Stack included) and for windows nobody tiled. The neighbor is
// the nearest window lying that way, one sharing the row or column winning over a
// diagonal one; the next Arrange keeps the result because it sorts by position.
func swapScript(_ dir: Direction) -> String? {
    let wins = terminalWindows()
    guard let me = wins.first else { return nil }
    let horizontal = dir == .left || dir == .right
    let sign: CGFloat = dir == .right || dir == .down ? 1 : -1
    let ranked = wins.dropFirst().compactMap { w -> (rank: (Int, CGFloat, CGFloat), win: (id: Int, frame: CGRect))? in
        let dx = w.frame.midX - me.frame.midX, dy = w.frame.midY - me.frame.midY
        let along = (horizontal ? dx : dy) * sign
        guard along > 1 else { return nil }
        let overlap = horizontal
            ? min(w.frame.maxY, me.frame.maxY) - max(w.frame.minY, me.frame.minY)
            : min(w.frame.maxX, me.frame.maxX) - max(w.frame.minX, me.frame.minX)
        return ((overlap > 0 ? 0 : 1, along, abs(horizontal ? dy : dx)), w)
    }
    guard let other = ranked.min(by: { $0.rank < $1.rank })?.win else { return nil }
    func bounds(_ r: CGRect) -> String { "{\(Int(r.minX)), \(Int(r.minY)), \(Int(r.maxX)), \(Int(r.maxY))}" }
    return """
    tell application "Terminal"
    set bounds of window id \(me.id) to \(bounds(other.frame))
    set bounds of window id \(other.id) to \(bounds(me.frame))
    end tell
    """
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    var lastSignature = ""
    var swapKeys: [EventHotKeyRef] = []

    // The pattern last chosen from the menu, which a refit reapplies.
    var layout: Layout? {
        get { (UserDefaults.standard.object(forKey: "layout") as? Int).flatMap(Layout.init) }
        set { UserDefaults.standard.set(newValue?.rawValue, forKey: "layout") }
    }
    var keepArranged: Bool {
        get { UserDefaults.standard.object(forKey: "keepArranged") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "keepArranged") }
    }
    // What the watcher last acted on, last saw, and knows to be minimized.
    var showing = Set<Int>(), known = Set<Int>(), lastSeen = Set<Int>(), minimized = Set<Int>()

    // Refits the chosen pattern when a Terminal window is minimized, restored, closed or
    // opened on the current Space. A Space switch also changes what is showing, and must
    // not tile the windows found there, so every change is traced to its cause first:
    // a window that left is closed (gone entirely) or minimized (Terminal says so), one
    // that arrived is new (never known) or restored (was minimized); anything else moved
    // between Spaces and is ignored.
    func watchWindows() {
        let now = terminalWindowIDs()
        // Act a tick after the set settles: mid-animation a minimizing window has left
        // the screen before Terminal reports it minimized.
        defer { lastSeen = now.showing }
        guard now.showing == lastSeen, now.showing != showing else { return }
        let gone = showing.subtracting(now.showing), came = now.showing.subtracting(showing)
        var refit = false
        if !gone.isEmpty {
            let nowMinimized = minimizedTerminalWindows()
            for id in gone {
                if !now.all.contains(id) { refit = true }
                else if nowMinimized.contains(id) { minimized.insert(id); refit = true }
            }
        }
        for id in came where !known.contains(id) || minimized.remove(id) != nil { refit = true }
        minimized.formIntersection(now.all)
        showing = now.showing
        known = now.all
        guard refit, keepArranged, let layout, let source = arrangeScript(layout, keepMain: true, slots: slots) else { return }
        var error: NSDictionary?
        NSAppleScript(source: source)?.executeAndReturnError(&error)
        if let error { NSLog("Stoplight: refit failed: \(error)") }
    }

    // Each window's last settled frame that did not fill its screen, and every frame as
    // of the previous tick.
    var slots: [Int: CGRect] = [:], lastFrames: [Int: CGRect] = [:]
    // Frames a nudge was already tried on, so a window that cannot sit exactly on its
    // cell is not nudged forever.
    var nudged: [Int: CGRect] = [:]

    // Puts a window back in its slot when it grows to fill a screen it shares. macOS
    // remembers a window that was once filled (a title bar double-click does it) and can
    // fill it again whenever the Dock changes size, long after it was tiled elsewhere.
    // Its slot decides which cell is its own, because a filled window has the main
    // window's top-left corner and sorting by that could swap the two.
    // A window a few points off its cell is nudged back onto it, whatever moved it; one
    // dragged further than that was meant to be.
    func holdSlots() {
        let wins = terminalWindows()
        let frames = Dictionary(wins.map { ($0.id, $0.frame) }, uniquingKeysWith: { a, _ in a })
        defer { lastFrames = frames }
        // Slots outlive a change in what is showing, because a fill can land in the middle
        // of one; `known` still holds minimized windows and the ones on other Spaces.
        slots = slots.filter { known.contains($0.key) }
        let screens = usableScreens()
        let cells = layout.map { arrangement($0, keepMain: true, slots: slots) } ?? []
        var moves: [(id: Int, frame: CGRect)] = []
        // Only settled frames count: the fill is animated.
        for (id, frame) in frames where lastFrames[id] == frame {
            guard let screen = screens.first(where: { $0.contains(CGPoint(x: frame.midX, y: frame.midY)) }) else { continue }
            guard fills(frame, screen) else {
                slots[id] = frame
                if let cell = cells.first(where: { $0.id == id })?.frame, nudged[id] != frame,
                   (2.5...24).contains(drift(frame, cell)) {
                    nudged[id] = frame
                    moves.append((id, cell))
                }
                continue
            }
            // A window alone on its screen is meant to fill it.
            let shared = frames.contains { $0.key != id && lastFrames[$0.key] == $0.value && screen.contains(CGPoint(x: $0.value.midX, y: $0.value.midY)) }
            // Back to its cell in the pattern as it is now, not to the slot itself: minimizing
            // a window resizes the Dock, so a fill often lands just as the cells change.
            guard shared, slots[id] != nil, let cell = cells.first(where: { $0.id == id })?.frame else { continue }
            moves.append((id, cell))
        }
        guard keepArranged, layout != nil, let source = moveScript(moves) else { return }
        var error: NSDictionary?
        NSAppleScript(source: source)?.executeAndReturnError(&error)
        if let error { NSLog("Stoplight: restore failed: \(error)") }
    }

    func applicationDidFinishLaunching(_ note: Notification) {
        (showing, known) = terminalWindowIDs()
        lastSeen = showing
        minimized = minimizedTerminalWindows()
        let watcher = Timer(timeInterval: 0.4, repeats: true) { [weak self] _ in
            self?.watchWindows()
            self?.holdSlots()
        }
        RunLoop.main.add(watcher, forMode: .common)

        try? FileManager.default.createDirectory(at: sessionsDir, withIntermediateDirectories: true)
        let menu = NSMenu()
        menu.delegate = self
        item.menu = menu
        refresh()
        // .common so the lights keep updating while the menu is held open.
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.refresh() }
        RunLoop.main.add(timer, forMode: .common)

        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            var id = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
                              MemoryLayout<EventHotKeyID>.size, nil, &id)
            if let dir = Direction(rawValue: Int(id.id)) {
                DispatchQueue.main.async { (NSApp.delegate as? AppDelegate)?.swap(dir) }
            }
            return noErr
        }, 1, &spec, nil, nil)
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] _ in self?.syncSwapKeys() }
        syncSwapKeys()
    }

    // Control-Option-arrows are ours only while Terminal is in front; a global hot key
    // swallows its chord, and every other app should keep it.
    func syncSwapKeys() {
        let wanted = NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.apple.Terminal"
        guard wanted == swapKeys.isEmpty else { return }
        if wanted {
            for dir in Direction.allCases {
                var ref: EventHotKeyRef?
                RegisterEventHotKey(UInt32(dir.keyCode), UInt32(controlKey | optionKey),
                                    EventHotKeyID(signature: OSType(0x53544C54), id: UInt32(dir.rawValue)),
                                    GetApplicationEventTarget(), 0, &ref)
                if let ref { swapKeys.append(ref) }
            }
        } else {
            swapKeys.forEach { UnregisterEventHotKey($0) }
            swapKeys = []
        }
    }

    func swap(_ dir: Direction) {
        guard let source = swapScript(dir) else { return }
        var error: NSDictionary?
        NSAppleScript(source: source)?.executeAndReturnError(&error)
        if let error { NSLog("Stoplight: swap failed: \(error)") }
    }

    @objc func swapWindow(_ sender: NSMenuItem) {
        if let dir = Direction(rawValue: sender.tag) { swap(dir) }
    }

    func refresh() {
        let sessions = loadSessions()
        let usage = usageText(loadUsage())
        let colors = sessions.map(lightColor)
        let signature = zip(sessions, colors).map { "\($0.session_id):\($0.state):\($1)" }.joined(separator: ",") + "|" + (usage?.string ?? "")
        guard signature != lastSignature else { return }
        lastSignature = signature
        item.button?.image = lightsImage(colors, usage: usage)
        item.button?.toolTip = sessions.isEmpty ? "No Claude Code sessions" : nil
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let sessions = loadSessions()
        if sessions.isEmpty {
            let empty = NSMenuItem(title: "No Claude Code sessions", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            menu.addItem(empty)
        }
        for s in sessions {
            let row = NSMenuItem(title: "", action: #selector(focusSession(_:)), keyEquivalent: "")
            row.target = self
            row.representedObject = s.tty
            row.image = dot(lightColor(s), diameter: 10)
            row.attributedTitle = rowTitle(s)
            menu.addItem(row)
        }
        if let u = loadUsage() {
            menu.addItem(.separator())
            for (label, limit) in [("5-hour limit", u.five_hour), ("7-day limit", u.seven_day)] {
                guard let limit, let pct = percent(limit) else { continue }
                let reset = pct == 0 && Date().timeIntervalSince1970 >= limit.resets_at
                    ? "reset" : "resets \(resetsIn(limit.resets_at))"
                let row = NSMenuItem(title: "", action: nil, keyEquivalent: "")
                row.attributedTitle = NSAttributedString(
                    string: "\(label)  ·  \(pct)% used  ·  \(reset)",
                    attributes: [.font: NSFont.menuFont(ofSize: 0), .foregroundColor: usageColor(pct)])
                row.isEnabled = false
                menu.addItem(row)
            }
        }
        menu.addItem(.separator())
        let arrange = NSMenuItem(title: "Arrange Terminal Windows", action: nil, keyEquivalent: "")
        arrange.submenu = NSMenu()
        for layout in Layout.allCases {
            let row = NSMenuItem(title: layout.title, action: #selector(arrangeWindows(_:)), keyEquivalent: "")
            row.target = self
            row.tag = layout.rawValue
            row.image = layout.icon
            row.state = layout == self.layout ? .on : .off
            arrange.submenu?.addItem(row)
        }
        let keep = NSMenuItem(title: "Keep Arranged", action: #selector(toggleKeepArranged), keyEquivalent: "")
        keep.target = self
        keep.state = keepArranged ? .on : .off
        arrange.submenu?.addItem(keep)
        arrange.submenu?.addItem(.separator())
        for dir in Direction.allCases {
            let row = NSMenuItem(title: dir.title, action: #selector(swapWindow(_:)), keyEquivalent: dir.menuKey)
            row.keyEquivalentModifierMask = [.control, .option]
            row.target = self
            row.tag = dir.rawValue
            arrange.submenu?.addItem(row)
        }
        menu.addItem(arrange)
        let login = NSMenuItem(title: "Open at Login", action: #selector(toggleLogin), keyEquivalent: "")
        login.target = self
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(login)
        menu.addItem(NSMenuItem(title: "Quit Stoplight", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
    }

    @objc func focusSession(_ sender: NSMenuItem) {
        guard let tty = sender.representedObject as? String else { return }
        // Terminal's dictionary exposes each tab's tty, which is the one stable link
        // between a claude process and the tab it is drawing into.
        let source = """
        tell application "Terminal"
            repeat with w in windows
                repeat with t in tabs of w
                    if tty of t is "/dev/\(tty)" then
                        set miniaturized of w to false
                        set selected of t to true
                        set index of w to 1
                        activate
                        return
                    end if
                end repeat
            end repeat
        end tell
        """
        var error: NSDictionary?
        NSAppleScript(source: source)?.executeAndReturnError(&error)
        if let error { NSLog("Stoplight: focus failed: \(error)") }
    }

    @objc func arrangeWindows(_ sender: NSMenuItem) {
        guard let layout = Layout(rawValue: sender.tag) else { return }
        self.layout = layout
        guard let source = arrangeScript(layout) else { return }
        var error: NSDictionary?
        NSAppleScript(source: source)?.executeAndReturnError(&error)
        if let error { NSLog("Stoplight: arrange failed: \(error)") }
    }

    @objc func toggleKeepArranged() { keepArranged.toggle() }

    @objc func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            NSLog("Stoplight: login item change failed: \(error)")
        }
    }
}

// `Stoplight --snapshot out.png` draws the lights on light and dark menu bars at 2x and
// prints the live menu rows, for checking both without screen-recording permission.
if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--snapshot" {
    let lights: [NSColor] = [Light.yourTurn.color, .systemBlue, Light.needsYou.color, Light.working.color]
    let rowHeight: CGFloat = 24, width: CGFloat = 220, scale: CGFloat = 2
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(width * scale), pixelsHigh: Int(rowHeight * 4 * scale),
                               bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    rep.size = NSSize(width: width, height: rowHeight * 4)
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    for (i, (name, bg)) in [(NSAppearance.Name.aqua, NSColor(white: 0.93, alpha: 1)),
                            (.darkAqua, NSColor(white: 0.16, alpha: 1))].enumerated() {
        NSAppearance(named: name)!.performAsCurrentDrawingAppearance {
            // Row one: calm usage; row two: no sessions, one limit orange and one red.
            let samples = [Usage(five_hour: Limit(used_percentage: 19, resets_at: 4e9), seven_day: Limit(used_percentage: 7, resets_at: 4e9)),
                           Usage(five_hour: Limit(used_percentage: 91, resets_at: 4e9), seven_day: Limit(used_percentage: 62, resets_at: 4e9))]
            for (j, set) in [lights, []].enumerated() {
                let y = CGFloat(3 - (i * 2 + j)) * rowHeight
                bg.setFill()
                NSRect(x: 0, y: y, width: width, height: rowHeight).fill()
                lightsImage(set, usage: usageText(samples[j])).draw(at: NSPoint(x: 10, y: y + 3), from: .zero, operation: .sourceOver, fraction: 1)
            }
        }
    }
    try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[2]))
    if let u = loadUsage() { print("usage:", usageText(u)?.string ?? "none", "\n") }
    for s in loadSessions() { print("[\(sessionMeta(s).color ?? "no color")]", rowTitle(s).string.replacingOccurrences(of: "\n", with: "\n    "), "\n") }
    exit(0)
}

// `Stoplight --arrange grid` prints the script a pattern would run, without running it.
if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--arrange" {
    let layout = Layout.allCases.first { "\($0)" == CommandLine.arguments[2] }
    print(layout.flatMap { arrangeScript($0) } ?? "nothing to arrange")
    exit(0)
}

// `Stoplight --swap right` prints the script that shortcut would run, without running it.
if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--swap" {
    let dir = Direction.allCases.first { "\($0)" == CommandLine.arguments[2] }
    print(dir.flatMap(swapScript) ?? "nothing to swap with")
    exit(0)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
