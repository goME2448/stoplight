import AppKit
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

// The session's name, as Claude Code shows it: it re-appends an {"type":"ai-title"} line
// to the transcript every few turns, and /rename writes a custom title, which wins.
// Cached per transcript modification time, since it is read on every menu open.
var titleCache: [String: (modified: Double, title: String?)] = [:]

func sessionTitle(_ s: Session) -> String? {
    guard let path = s.transcript,
          let attrs = try? FileManager.default.attributesOfItem(atPath: path),
          let modified = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970,
          let size = (attrs[.size] as? NSNumber)?.uint64Value else { return nil }
    if let hit = titleCache[path], hit.modified == modified { return hit.title }
    func scan(from offset: UInt64) -> String? {
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }
        try? handle.seek(toOffset: offset)
        guard let data = try? handle.readToEnd(), let text = String(data: data, encoding: .utf8) else { return nil }
        var ai: String?, custom: String?
        for line in text.split(separator: "\n") where line.contains("-title\"") {
            guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else { continue }
            if let t = obj["customTitle"] as? String { custom = t }
            if let t = obj["aiTitle"] as? String { ai = t }
        }
        return custom ?? ai
    }
    // The tail almost always holds a recent title line; fall back to the whole file once.
    let title = (size > 262_144 ? scan(from: size - 262_144) : nil) ?? scan(from: 0)
    titleCache[path] = (modified, title)
    return title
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

func lightsImage(_ lights: [Light]) -> NSImage {
    let d: CGFloat = 8, gap: CGFloat = 5, height: CGFloat = 18
    if lights.isEmpty {
        // A hollow ring keeps the item visible, so "nothing running" never looks like "app quit".
        return NSImage(size: NSSize(width: d, height: height), flipped: false) { _ in
            NSColor.secondaryLabelColor.setStroke()
            let ring = NSBezierPath(ovalIn: NSRect(x: 0.75, y: (height - d) / 2 + 0.75, width: d - 1.5, height: d - 1.5))
            ring.lineWidth = 1.5
            ring.stroke()
            return true
        }
    }
    let width = CGFloat(lights.count) * d + CGFloat(lights.count - 1) * gap
    return NSImage(size: NSSize(width: width, height: height), flipped: false) { _ in
        for (i, light) in lights.enumerated() {
            light.color.setFill()
            NSBezierPath(ovalIn: NSRect(x: CGFloat(i) * (d + gap), y: (height - d) / 2, width: d, height: d)).fill()
        }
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

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    var lastSignature = ""

    func applicationDidFinishLaunching(_ note: Notification) {
        try? FileManager.default.createDirectory(at: sessionsDir, withIntermediateDirectories: true)
        let menu = NSMenu()
        menu.delegate = self
        item.menu = menu
        refresh()
        // .common so the lights keep updating while the menu is held open.
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.refresh() }
        RunLoop.main.add(timer, forMode: .common)
    }

    func refresh() {
        let sessions = loadSessions()
        let signature = sessions.map { "\($0.session_id):\($0.state)" }.joined(separator: ",")
        guard signature != lastSignature else { return }
        lastSignature = signature
        item.button?.image = lightsImage(sessions.map { Light($0.state) })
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
            row.image = dot(Light(s.state).color, diameter: 10)
            row.attributedTitle = rowTitle(s)
            menu.addItem(row)
        }
        menu.addItem(.separator())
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
    let lights: [Light] = [.yourTurn, .needsYou, .working, .working]
    let rowHeight: CGFloat = 24, width: CGFloat = 120, scale: CGFloat = 2
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(width * scale), pixelsHigh: Int(rowHeight * 4 * scale),
                               bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    rep.size = NSSize(width: width, height: rowHeight * 4)
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    for (i, (name, bg)) in [(NSAppearance.Name.aqua, NSColor(white: 0.93, alpha: 1)),
                            (.darkAqua, NSColor(white: 0.16, alpha: 1))].enumerated() {
        NSAppearance(named: name)!.performAsCurrentDrawingAppearance {
            for (j, set) in [lights, []].enumerated() {
                let y = CGFloat(3 - (i * 2 + j)) * rowHeight
                bg.setFill()
                NSRect(x: 0, y: y, width: width, height: rowHeight).fill()
                lightsImage(set).draw(at: NSPoint(x: 10, y: y + 3), from: .zero, operation: .sourceOver, fraction: 1)
            }
        }
    }
    try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[2]))
    for s in loadSessions() { print(rowTitle(s).string.replacingOccurrences(of: "\n", with: "\n    "), "\n") }
    exit(0)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
