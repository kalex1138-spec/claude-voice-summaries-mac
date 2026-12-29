// ClaudeSpeaker: reads Claude desktop replies aloud where the Claude Code Stop hook can't reach.
//   - Projects (Code tab, /epitaxy/project/...): speaks each new Claude message itself, in the
//     same voice as the Code hook, via ~/.claude/voice/voice play-file.
//   - Regular chats (claude.ai/chat/...): presses the reply's own "Read aloud" button.
//   - Local Code sessions (/epitaxy/local_...): skipped; their Stop hook already speaks.
// Follows ~/.claude/voice/mode: auto = always, open = only while Claude is the front app, off = never.
// Usage: ClaudeSpeaker            run the watcher
//        ClaudeSpeaker --dump     print what it can see (for debugging)
import AppKit
import ApplicationServices

let bundleID = "com.anthropic.claudefordesktop"
let home = FileManager.default.homeDirectoryForCurrentUser.path
let voiceDir = home + "/.claude/voice"
let logFile = voiceDir + "/speaker/speaker.log"
let messagePrefix = "Show message actions for Claude responded:"
var overlay: VoiceBar? = nil

func log(_ s: String) {
  let line = "\(ISO8601DateFormatter().string(from: Date())) \(s)\n"
  if let h = FileHandle(forWritingAtPath: logFile) { h.seekToEndOfFile(); h.write(line.data(using: .utf8)!); h.closeFile() }
  else { try? line.write(toFile: logFile, atomically: true, encoding: .utf8) }
}

func attr(_ e: AXUIElement, _ name: String) -> AnyObject? {
  var v: AnyObject?
  return AXUIElementCopyAttributeValue(e, name as CFString, &v) == .success ? v : nil
}
func str(_ e: AXUIElement, _ name: String) -> String { (attr(e, name) as? String) ?? "" }
func children(_ e: AXUIElement) -> [AXUIElement] { (attr(e, kAXChildrenAttribute) as? [AXUIElement]) ?? [] }
func parent(_ e: AXUIElement) -> AXUIElement? {
  guard let p = attr(e, kAXParentAttribute) else { return nil }
  return (p as! AXUIElement)
}
func label(_ e: AXUIElement) -> String {
  [str(e, kAXDescriptionAttribute), str(e, kAXTitleAttribute), str(e, kAXHelpAttribute)].filter { !$0.isEmpty }.joined(separator: " | ")
}

struct Scan {
  var url = ""
  var readAloud: [AXUIElement] = []      // regular chat: each reply's Read aloud button
  var messages: [AXUIElement] = []       // Projects: each Claude message's actions button
  var stopVisible = false
  var composer: AXUIElement?             // the page's message box, for placing the floating bar
  var isProject: Bool { url.contains("/epitaxy/project") }
  var isChat: Bool { url.contains("claude.ai") && !url.contains("/epitaxy") }
}

func walk(_ e: AXUIElement, _ s: inout Scan, depth: Int, budget: inout Int) {
  budget -= 1
  if budget <= 0 || depth > 60 { return }
  let role = str(e, kAXRoleAttribute)
  if role == "AXWebArea", s.url.isEmpty, let u = attr(e, "AXURL") { s.url = "\(u)" }
  if role == "AXTextArea", s.composer == nil { s.composer = e }
  if role == "AXButton" {
    let l = label(e)
    let parts = Set(l.lowercased().components(separatedBy: " | ").map { $0.trimmingCharacters(in: .whitespaces) })
    if parts.contains("read aloud") { s.readAloud.append(e) }
    if parts.contains("stop") || parts.contains("stop response") || parts.contains("stop generating") { s.stopVisible = true }
    if str(e, kAXDescriptionAttribute).hasPrefix(messagePrefix) { s.messages.append(e) }
  }
  for c in children(e) { walk(c, &s, depth: depth + 1, budget: &budget) }
}

func scanWindow(_ w: AXUIElement) -> Scan {
  var s = Scan(); var budget = 40000
  walk(w, &s, depth: 0, budget: &budget)
  return s
}

// The full text of a Projects message: every text run in the group around its actions button,
// minus the "Claude responded: ..." summary line.
func messageText(_ button: AXUIElement) -> String {
  guard let group = parent(button) else { return "" }
  var runs: [String] = []
  func collect(_ e: AXUIElement) {
    if str(e, kAXRoleAttribute) == "AXStaticText" { let v = str(e, kAXValueAttribute); if !v.isEmpty { runs.append(v) } }
    for c in children(e) { collect(c) }
  }
  collect(group)
  if let first = runs.first, first.hasPrefix("Claude responded:") { runs.removeFirst() }
  return runs.joined(separator: " ").replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression).trimmingCharacters(in: .whitespaces)
}

func yPos(_ e: AXUIElement) -> Double {
  guard let v = attr(e, kAXPositionAttribute) else { return 0 }
  var p = CGPoint.zero
  AXValueGetValue(v as! AXValue, .cgPoint, &p)
  return Double(p.y)
}

func claudeApp() -> NSRunningApplication? { NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first }

func axApp(_ app: NSRunningApplication) -> AXUIElement {
  let a = AXUIElementCreateApplication(app.processIdentifier)
  // Electron only builds its web accessibility tree when asked.
  AXUIElementSetAttributeValue(a, "AXManualAccessibility" as CFString, kCFBooleanTrue)
  AXUIElementSetAttributeValue(a, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
  return a
}

func mode() -> String {
  ((try? String(contentsOfFile: voiceDir + "/mode", encoding: .utf8)) ?? "auto").trimmingCharacters(in: .whitespacesAndNewlines)
}

struct Config { var maxChars = 700; var quietStart: Int? = 23; var quietEnd: Int? = 8 }
func config() -> Config {
  var c = Config()
  if let d = FileManager.default.contents(atPath: voiceDir + "/config.json"),
     let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
    if let m = j["maxChars"] as? Int { c.maxChars = m }
    if j.keys.contains("quietStart") { c.quietStart = j["quietStart"] as? Int }
    if j.keys.contains("quietEnd") { c.quietEnd = j["quietEnd"] as? Int }
  }
  return c
}
func isQuiet(_ c: Config) -> Bool {
  guard let qs = c.quietStart, let qe = c.quietEnd else { return false }
  let h = Calendar.current.component(.hour, from: Date())
  return qs > qe ? (h >= qs || h < qe) : (h >= qs && h < qe)
}

func trimmed(_ text: String, _ max: Int) -> String {
  if text.count <= max { return text }
  let cut = String(text.prefix(max))
  let ends = [". ", "? ", "! "].compactMap { cut.range(of: $0, options: .backwards)?.upperBound }
  if let end = ends.max() { return String(cut[..<end]) + "More on screen." }
  return cut + "... More on screen."
}

func speak(_ text: String) {
  let file = voiceDir + "/last/project-latest.txt"
  try? FileManager.default.createDirectory(atPath: voiceDir + "/last", withIntermediateDirectories: true)
  try? text.write(toFile: file, atomically: true, encoding: .utf8)
  let p = Process()
  p.executableURL = URL(fileURLWithPath: "/bin/zsh")
  p.arguments = [voiceDir + "/voice", "play-file", file]
  try? p.run()
}

func hasPermission(prompt: Bool) -> Bool {
  AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: prompt] as CFDictionary)
}

if CommandLine.arguments.contains("--dump") {
  guard hasPermission(prompt: false) else { print("No Accessibility permission"); exit(2) }
  guard let app = claudeApp() else { print("Claude is not running"); exit(1) }
  let a = axApp(app); Thread.sleep(forTimeInterval: 1.5)
  for w in (attr(a, kAXWindowsAttribute) as? [AXUIElement]) ?? [] {
    let s = scanWindow(w)
    print("WINDOW url=\(s.url) project=\(s.isProject) chat=\(s.isChat) readAloud=\(s.readAloud.count) messages=\(s.messages.count) stop=\(s.stopVisible)")
    for msg in s.messages { print("  y=\(parent(msg).map(yPos) ?? -1) \(str(msg, kAXDescriptionAttribute).dropFirst(messagePrefix.count).prefix(70)) | body \(messageText(msg).count) chars: \(messageText(msg).prefix(160))") }
  }
  exit(0)
}

// Per conversation: messages already seen, and whether a chat was streaming.
var seenIDs: [String: Set<String>] = [:]
var pending: [String: String] = [:]     // a new Projects message, held one scan to make sure it stopped changing
var wasStreaming: [String: Bool] = [:]
var readAloudCount: [String: Int] = [:]

func watchOnce() {
  autoreleasepool {
    guard let app = claudeApp() else { DispatchQueue.main.async { overlay?.update(composer: nil) }; return }
    let m = mode()
    let maySpeak = m == "auto" || (m == "open" && app.isActive)
    let a = axApp(app)
    var barTarget: AXUIElement? = nil
    for (i, w) in ((attr(a, kAXWindowsAttribute) as? [AXUIElement]) ?? []).enumerated() {
      let s = scanWindow(w)
      let key = "\(i)|\(s.url)"
      if (s.isProject || s.isChat), barTarget == nil { barTarget = s.composer }
      if !maySpeak { seenIDs[key] = nil; readAloudCount[key] = nil; continue }  // muted: start fresh when unmuted
      if s.isProject {
        // The feed's on-screen order isn't reliable, so track which messages we've already seen.
        let ids = s.messages.map { str($0, kAXDescriptionAttribute) }
        guard var known = seenIDs[key] else { seenIDs[key] = Set(ids); continue }  // first look: don't replay old messages
        let fresh = zip(ids, s.messages).filter { !known.contains($0.0) }
        if fresh.isEmpty { pending[key] = nil; continue }
        if fresh.count > 1 {                      // several at once = earlier messages loading, not a new reply
          known.formUnion(ids); seenIDs[key] = known; pending[key] = nil
          log("skipped \(fresh.count) messages that loaded at once in \(s.url)")
          continue
        }
        let (id, el) = fresh[0]
        let text = messageText(el)
        let sig = id + "#" + String(text.count)
        if pending[key] == sig && !s.stopVisible {  // same new message two scans in a row, so it's done
          known.insert(id); seenIDs[key] = known; pending[key] = nil
          let cfg = config()
          if isQuiet(cfg) { log("quiet hours, skipped project message"); continue }
          speak(trimmed(text, cfg.maxChars))
          log("spoke project message in \(s.url): \(id.dropFirst(messagePrefix.count).prefix(80))")
        } else {
          pending[key] = sig
        }
      } else if s.isChat {
        let count = s.readAloud.count
        defer { readAloudCount[key] = count; wasStreaming[key] = s.stopVisible }
        guard let before = readAloudCount[key] else { continue }
        let finished = (wasStreaming[key] == true && !s.stopVisible) || (count > before && !s.stopVisible)
        if finished, let last = s.readAloud.last, !isQuiet(config()) {
          let r = AXUIElementPerformAction(last, kAXPressAction as CFString)
          log("pressed Read aloud in \(s.url) result=\(r.rawValue)")
        }
      }
    }
    let target = barTarget
    DispatchQueue.main.async { overlay?.update(composer: target) }
  }
}

// MARK: menu bar controls (the same modes as the Voice bar in Claude Code chats)

func runVoice(_ args: [String]) {
  let p = Process()
  p.executableURL = URL(fileURLWithPath: "/bin/zsh")
  p.arguments = [voiceDir + "/voice"] + args
  try? p.run()
}

func newestSummary() -> String? {
  let dir = voiceDir + "/last"
  let files = (try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []
  return files.filter { $0.hasSuffix(".txt") }
    .map { dir + "/" + $0 }
    .max { a, b in
      let da = (try? FileManager.default.attributesOfItem(atPath: a)[.modificationDate] as? Date) ?? .distantPast
      let db = (try? FileManager.default.attributesOfItem(atPath: b)[.modificationDate] as? Date) ?? .distantPast
      return da < db
    }
}

final class MenuController: NSObject, NSMenuDelegate {
  let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
  let menu = NSMenu()
  let labels: [(String, String)] = [("auto", "Auto"), ("open", "On open"), ("off", "Off")]

  override init() {
    super.init()
    menu.delegate = self
    item.menu = menu
    refreshIcon()
  }

  func refreshIcon() {
    let m = mode()
    let name = m == "off" ? "speaker.slash" : "speaker.wave.2"
    let img = NSImage(systemSymbolName: name, accessibilityDescription: "Claude voice: \(m)")
    img?.isTemplate = true
    item.button?.image = img
    item.button?.toolTip = "Claude voice: " + (labels.first { $0.0 == m }?.1 ?? m)
  }

  func menuNeedsUpdate(_ menu: NSMenu) {
    menu.removeAllItems()
    let current = mode()
    let title = NSMenuItem(title: "Claude voice", action: nil, keyEquivalent: ""); title.isEnabled = false
    menu.addItem(title)
    for (key, name) in labels {
      let mi = NSMenuItem(title: name, action: #selector(pick(_:)), keyEquivalent: "")
      mi.target = self; mi.representedObject = key; mi.state = key == current ? .on : .off
      menu.addItem(mi)
    }
    menu.addItem(.separator())
    let play = NSMenuItem(title: "Play last", action: #selector(playLast), keyEquivalent: ""); play.target = self
    let stop = NSMenuItem(title: "Stop", action: #selector(stopSpeech), keyEquivalent: ""); stop.target = self
    menu.addItem(play); menu.addItem(stop)
    if !hasPermission(prompt: false) {
      menu.addItem(.separator())
      let grant = NSMenuItem(title: "Allow Accessibility so Projects can be read…", action: #selector(openSettings), keyEquivalent: "")
      grant.target = self; menu.addItem(grant)
    }
    menu.addItem(.separator())
    let quit = NSMenuItem(title: "Quit Claude Speaker", action: #selector(quit), keyEquivalent: ""); quit.target = self
    menu.addItem(quit)
  }

  @objc func pick(_ sender: NSMenuItem) {
    guard let key = sender.representedObject as? String else { return }
    runVoice([key])
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { self.refreshIcon() }
  }
  @objc func playLast() { if let f = newestSummary() { runVoice(["play-file", f]) } }
  @objc func stopSpeech() { runVoice(["stop"]) }
  @objc func openSettings() {
    _ = hasPermission(prompt: true)
    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
  }
  @objc func quit() { NSApp.terminate(nil) }
}

// MARK: floating Voice bar for Projects and regular chats, which can't show the Claude Code one

func axPoint(_ e: AXUIElement, _ name: String) -> CGPoint? {
  guard let v = attr(e, name) else { return nil }
  var p = CGPoint.zero; AXValueGetValue(v as! AXValue, .cgPoint, &p); return p
}
func axSize(_ e: AXUIElement) -> CGSize? {
  guard let v = attr(e, kAXSizeAttribute) else { return nil }
  var z = CGSize.zero; AXValueGetValue(v as! AXValue, .cgSize, &z); return z
}

final class VoiceBar: NSObject {
  let panel: NSPanel
  let modes = NSSegmentedControl(labels: ["Auto", "On open", "Off"], trackingMode: .selectOne, target: nil, action: nil)
  var composer: AXUIElement?
  let keys = ["auto", "open", "off"]

  override init() {
    panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 360, height: 34),
                    styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
    super.init()
    panel.level = .floating
    panel.isOpaque = false
    panel.backgroundColor = .clear
    panel.hasShadow = true
    panel.hidesOnDeactivate = false
    panel.becomesKeyOnlyIfNeeded = true
    panel.collectionBehavior = [.fullScreenAuxiliary, .transient, .ignoresCycle]

    let bg = NSVisualEffectView()
    bg.material = .hudWindow; bg.state = .active; bg.blendingMode = .behindWindow
    bg.wantsLayer = true; bg.layer?.cornerRadius = 10; bg.layer?.masksToBounds = true

    let title = NSTextField(labelWithString: "Voice:")
    title.textColor = .secondaryLabelColor; title.font = .systemFont(ofSize: 12)
    modes.target = self; modes.action = #selector(pick); modes.controlSize = .small
    modes.segmentStyle = .rounded
    let play = NSButton(title: "▶ Play last", target: self, action: #selector(playLast))
    let stop = NSButton(title: "■ Stop", target: self, action: #selector(stopSpeech))
    for b in [play, stop] { b.bezelStyle = .rounded; b.controlSize = .small; b.font = .systemFont(ofSize: 11) }

    let row = NSStackView(views: [title, modes, play, stop])
    row.orientation = .horizontal; row.spacing = 8; row.edgeInsets = NSEdgeInsets(top: 5, left: 10, bottom: 5, right: 8)
    row.translatesAutoresizingMaskIntoConstraints = false
    bg.addSubview(row)
    NSLayoutConstraint.activate([row.leadingAnchor.constraint(equalTo: bg.leadingAnchor), row.trailingAnchor.constraint(equalTo: bg.trailingAnchor),
                                 row.topAnchor.constraint(equalTo: bg.topAnchor), row.bottomAnchor.constraint(equalTo: bg.bottomAnchor)])
    panel.contentView = bg
    panel.setContentSize(row.fittingSize)

    Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in self?.reposition() }
  }

  func update(composer: AXUIElement?) { self.composer = composer; reposition() }

  func reposition() {
    guard let c = composer, let app = claudeApp(), app.isActive,
          let p = axPoint(c, kAXPositionAttribute), let z = axSize(c), z.width > 0,
          let screen = NSScreen.screens.first else { panel.orderOut(nil); return }
    modes.selectedSegment = keys.firstIndex(of: mode()) ?? 0
    // Sit just above the message box, lined up with its left edge. AX uses top-left screen coordinates.
    let size = panel.frame.size
    let topY = p.y - 26 - size.height
    let origin = NSPoint(x: p.x - 14, y: screen.frame.height - topY - size.height)
    if panel.frame.origin != origin { panel.setFrameOrigin(origin) }
    if !panel.isVisible { panel.orderFrontRegardless() }
  }

  @objc func pick() { let k = keys[max(0, modes.selectedSegment)]; runVoice([k]); controller.refreshIcon() }
  @objc func playLast() { if let f = newestSummary() { runVoice(["play-file", f]) } }
  @objc func stopSpeech() { runVoice(["stop"]) }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let controller = MenuController()
overlay = VoiceBar()
// The mode can change from the Voice bar or the terminal too; keep the icon in step.
Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { _ in controller.refreshIcon() }

if !hasPermission(prompt: true) { log("waiting for Accessibility permission") }
log("started")
Thread.detachNewThread {
  while true {
    if hasPermission(prompt: false) { watchOnce() }
    Thread.sleep(forTimeInterval: 1.5)
  }
}
app.run()
