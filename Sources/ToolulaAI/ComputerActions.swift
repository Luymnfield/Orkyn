import AppKit
import ApplicationServices
import Carbon.HIToolbox
import ScreenCaptureKit

/// The action set of Claude's own computer tool: pixel coordinates of the latest screenshot, mouse, keyboard, scroll and zoom.
/// Every action checks what it would really reach, so a window that appears in between is not clicked by mistake.
@MainActor
final class ComputerActions {
    struct Failure: LocalizedError { let errorDescription: String?; init(_ text: String) { errorDescription = text } }
    struct Shot { var frame: CGRect; var size: CGSize; var display: CGDirectDisplayID }
    /// A process that owns the pixel or the keyboard focus.
    struct Target: Equatable { let pid: pid_t; let id: String; let name: String }
    enum Scope { case screen, app(Target), systemKeys(String) }

    typealias Ask = @MainActor (Scope) async throws -> Void
    private let ask: Ask
    private(set) var shot: Shot?
    private var cc: ComputerControl { .shared }

    init(ask: @escaping Ask) { self.ask = ask }

    // MARK: Coordinates and keys

    static func size(for frame: CGSize, limit: CGFloat = 1440) -> CGSize {
        let scale = min(1, limit / max(frame.width, frame.height, 1))
        return CGSize(width: (frame.width * scale).rounded(), height: (frame.height * scale).rounded())
    }

    static func screenPoint(_ p: CGPoint, in shot: Shot) -> CGPoint? {
        guard p.x >= 0, p.y >= 0, p.x <= shot.size.width, p.y <= shot.size.height else { return nil }
        // Stay inside the frame: its far edge already belongs to the next display.
        return CGPoint(x: min(shot.frame.minX + p.x / shot.size.width * shot.frame.width, shot.frame.maxX - 1),
                       y: min(shot.frame.minY + p.y / shot.size.height * shot.frame.height, shot.frame.maxY - 1))
    }

    static func number(_ value: Any?) -> Double? { (value as? NSNumber)?.doubleValue ?? (value as? String).flatMap(Double.init) }

    static func point(_ value: Any?) -> CGPoint? {
        guard let list = value as? [Any], list.count == 2, let x = number(list[0]), let y = number(list[1]) else { return nil }
        return CGPoint(x: x, y: y)
    }

    private static let modifiers: [String: CGEventFlags] = [
        "cmd": .maskCommand, "command": .maskCommand, "super": .maskCommand, "meta": .maskCommand, "win": .maskCommand,
        "shift": .maskShift, "alt": .maskAlternate, "option": .maskAlternate, "opt": .maskAlternate,
        "ctrl": .maskControl, "control": .maskControl, "fn": .maskSecondaryFn,
    ]

    /// Accepts "cmd+s" as well as X11 names such as "Return" and "Page_Down".
    static func chord(_ text: String) -> (code: Int?, flags: CGEventFlags)? {
        var flags: CGEventFlags = [], code: Int?
        for part in text.lowercased().split(separator: "+").map({ $0.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "_", with: "") }) {
            if let flag = modifiers[part] { flags.insert(flag); continue }
            guard code == nil else { return nil }
            switch part {
            case "plus": code = kVK_ANSI_Equal; flags.insert(.maskShift)
            case "minus": code = kVK_ANSI_Minus
            case "`", "grave": code = kVK_ANSI_Grave
            case "'", "apostrophe": code = kVK_ANSI_Quote
            case "\\", "backslash": code = kVK_ANSI_Backslash
            case "next": code = kVK_PageDown
            case "prior": code = kVK_PageUp
            default:
                guard let known = ComputerControl.keyCodes[part] else { return nil }
                code = known
            }
        }
        return code == nil && flags.isEmpty ? nil : (code, flags)
    }

    /// Shortcuts that leave the approved app, such as Spotlight, switching apps, logging out and quitting.
    static func isSystemWide(_ chord: (code: Int?, flags: CGEventFlags)) -> Bool {
        guard let code = chord.code else { return false }
        let cmd = chord.flags.contains(.maskCommand), ctrl = chord.flags.contains(.maskControl)
        if cmd, [kVK_Space, kVK_Tab, kVK_ANSI_Q, kVK_Escape].contains(code) { return true }
        return ctrl && [kVK_Space, kVK_UpArrow, kVK_DownArrow, kVK_LeftArrow, kVK_RightArrow, kVK_F2, kVK_F3].contains(code)
    }

    // MARK: Targets

    static func target(_ pid: pid_t) -> Target {
        if let app = NSRunningApplication(processIdentifier: pid) {
            let name = app.localizedName ?? app.bundleIdentifier ?? "?"
            return Target(pid: pid, id: app.bundleIdentifier ?? name, name: name)
        }
        var buffer = [CChar](repeating: 0, count: 256)
        proc_name(pid, &buffer, UInt32(buffer.count))
        let name = String(cString: buffer)
        return Target(pid: pid, id: name.isEmpty ? "pid" : name, name: name.isEmpty ? "pid \(pid)" : name)
    }

    private static func pid(at p: CGPoint) -> pid_t? {
        if let element = ComputerControl.elementAt(p) {
            var pid: pid_t = 0
            if AXUIElementGetPid(element, &pid) == .success, pid > 0 { return pid }
        }
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        for window in windows where (window[kCGWindowLayer as String] as? Int) == 0 {
            guard let raw = window[kCGWindowBounds as String] as? NSDictionary, let bounds = CGRect(dictionaryRepresentation: raw), bounds.contains(p),
                  let owner = window[kCGWindowOwnerPID as String] as? Int else { continue }
            return pid_t(owner)
        }
        return nil
    }

    /// The window below Orkyn's own at this point.
    private static func behind(_ p: CGPoint) -> NSRunningApplication? {
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        for window in windows where (window[kCGWindowLayer as String] as? Int) == 0 {
            guard let raw = window[kCGWindowBounds as String] as? NSDictionary, let bounds = CGRect(dictionaryRepresentation: raw), bounds.contains(p),
                  let owner = window[kCGWindowOwnerPID as String] as? Int, pid_t(owner) != getpid() else { continue }
            return NSRunningApplication(processIdentifier: pid_t(owner))
        }
        return nil
    }

    /// Screenshots leave Orkyn out, so its window can cover what the agent aims at. Bring the other app forward first.
    private func reach(_ p: CGPoint) async throws {
        guard cc.axTrusted else { throw needAccess() }
        if Self.pid(at: p) == getpid() {
            Self.behind(p)?.activate()
            try await Task.sleep(for: .milliseconds(250))
            if Self.pid(at: p) == getpid() { NSApplication.shared.hide(nil); try await Task.sleep(for: .milliseconds(250)) }
        }
        guard let pid = Self.pid(at: p) else { throw Failure("Nothing that can be controlled is at this position.") }
        try await allow(Self.target(pid))
        // Answering the request brought Orkyn forward again.
        if Self.pid(at: p) != pid {
            NSRunningApplication(processIdentifier: pid)?.activate()
            try await Task.sleep(for: .milliseconds(300))
            guard Self.pid(at: p) == pid else { throw Failure("The screen changed. Take a new screenshot.") }
        }
    }

    private func allow(_ target: Target) async throws {
        guard target.pid != getpid() else { throw Failure("Orkyn itself cannot be controlled. Open the target app with open_app first.") }
        guard !cc.isProtected(target.id) else { throw Failure("\(target.name) is protected and cannot be controlled. Ask the user to do this step.") }
        try await ask(.app(target))
        cc.begin(target.name, String(localized: "操作"))
    }

    private func focus() -> Target? {
        if let element = ComputerControl.attr(AXUIElementCreateSystemWide(), kAXFocusedUIElementAttribute) {
            var pid: pid_t = 0
            if AXUIElementGetPid(element as! AXUIElement, &pid) == .success, pid > 0 { return Self.target(pid) }
        }
        return NSWorkspace.shared.frontmostApplication.map { Self.target($0.processIdentifier) }
    }

    /// The app that would receive the keys. After an approval in Orkyn's window, focus goes back to the app used before.
    private var last: pid_t?
    private func keyboard() async throws {
        guard cc.axTrusted else { throw needAccess() }
        if focus()?.pid == getpid(), let last, let app = NSRunningApplication(processIdentifier: last) {
            app.activate()
            try await Task.sleep(for: .milliseconds(250))
        }
        guard let target = focus() else { throw Failure("No app has the keyboard focus.") }
        try await allow(target)
        if focus()?.pid != target.pid {
            NSRunningApplication(processIdentifier: target.pid)?.activate()
            try await Task.sleep(for: .milliseconds(300))
            guard focus()?.pid == target.pid else { throw Failure("The keyboard focus changed. Take a new screenshot.") }
        }
        last = target.pid
        if let element = ComputerControl.attr(AXUIElementCreateSystemWide(), kAXFocusedUIElementAttribute),
           ComputerControl.str(element as! AXUIElement, kAXSubroleAttribute) == "AXSecureTextField" {
            throw Failure("This is a password field. The user must type it.")
        }
    }

    private func needAccess() -> Failure {
        cc.requestAccessibility()
        return Failure("macOS has not granted Orkyn the Accessibility permission. Ask the user to allow Orkyn in System Settings > Privacy & Security > Accessibility, then try again.")
    }

    // MARK: Actions

    /// Returns text and, for screenshot and zoom, a JPEG.
    func perform(_ a: [String: Any]) async throws -> (String, Data?) {
        try Task.checkCancellation()
        let action = a["action"] as? String ?? "", text = a["text"] as? String
        switch action {
        case "screenshot":
            return try await capture(display: Self.number(a["display"]).map { Int($0) })
        case "zoom":
            guard let region = a["region"] as? [Any], region.count == 4, let shot,
                  let from = Self.point(Array(region[0...1])).flatMap({ Self.screenPoint($0, in: shot) }),
                  let to = Self.point(Array(region[2...3])).flatMap({ Self.screenPoint($0, in: shot) }), to.x - from.x > 4, to.y - from.y > 4 else {
                throw Failure("zoom needs region [x0, y0, x1, y1] inside the latest screenshot.")
            }
            return try await capture(region: CGRect(x: from.x, y: from.y, width: to.x - from.x, height: to.y - from.y))
        case "left_click", "right_click", "middle_click", "double_click", "triple_click":
            let p = try place(a["coordinate"])
            var flags: CGEventFlags = []
            if let text, !text.isEmpty {
                guard let held = Self.chord(text), held.code == nil else { throw Failure("text may only hold modifier keys here, such as shift or cmd.") }
                flags = held.flags
            }
            try await reach(p)
            let button: CGMouseButton = action == "right_click" ? .right : action == "middle_click" ? .center : .left
            await click(p, button, count: action == "double_click" ? 2 : action == "triple_click" ? 3 : 1, flags)
            last = Self.pid(at: p).flatMap { $0 == getpid() ? nil : $0 } ?? last
        case "mouse_move":
            let p = try place(a["coordinate"])
            try await reach(p)
            post(.mouseMoved, p, .left)
        case "left_mouse_down", "left_mouse_up":
            let p = try a["coordinate"].map { try place($0) } ?? CGEvent(source: nil)?.location ?? .zero
            // Always allow letting go of the button.
            if action == "left_mouse_down" { try await reach(p) }
            post(action == "left_mouse_down" ? .leftMouseDown : .leftMouseUp, p, .left)
        case "left_click_drag":
            let from = try place(a["start_coordinate"]), to = try place(a["coordinate"])
            try await reach(to)
            try await reach(from)
            await drag(from, to)
        case "scroll":
            let p = try place(a["coordinate"])
            guard let direction = a["scroll_direction"] as? String, ["up", "down", "left", "right"].contains(direction) else {
                throw Failure("scroll_direction must be up, down, left or right.")
            }
            try await reach(p)
            post(.mouseMoved, p, .left)
            let amount = Int32(min(100, max(1, Self.number(a["scroll_amount"]) ?? 3))), sign: Int32 = direction == "up" || direction == "left" ? 1 : -1
            let vertical = direction == "up" || direction == "down"
            for _ in 0..<amount {
                CGEvent(scrollWheelEvent2Source: Self.source, units: .line, wheelCount: 2, wheel1: vertical ? sign : 0, wheel2: vertical ? 0 : sign, wheel3: 0)?
                    .post(tap: .cghidEventTap)
                await pause(12)
            }
        case "type":
            guard let text, !text.isEmpty else { throw Failure("type needs text.") }
            try await keyboard()
            try await type(text)
        case "key", "hold_key":
            guard let text, let chord = Self.chord(text), let code = chord.code else { throw Failure("Unknown key: \(text ?? ""). Use names such as return, cmd+s or Page_Down.") }
            if Self.isSystemWide(chord) { try await ask(.systemKeys(text)) }
            try await keyboard()
            if action == "hold_key" {
                key(code, chord.flags, down: true)
                await pause(Int(min(30, max(0, Self.number(a["duration"]) ?? 1)) * 1000))
                key(code, chord.flags, down: false)
            } else {
                for _ in 0..<Int(min(100, max(1, Self.number(a["repeat"]) ?? 1))) {
                    try Task.checkCancellation()
                    key(code, chord.flags, down: true)
                    key(code, chord.flags, down: false)
                    await pause(15)
                }
            }
        case "wait":
            try await Task.sleep(for: .seconds(min(60, max(0, Self.number(a["duration"]) ?? 1))))
            return ("Waited.", nil)
        case "cursor_position":
            guard let shot, let p = CGEvent(source: nil)?.location else { throw Failure("Take a screenshot first.") }
            return ("x=\(Int((p.x - shot.frame.minX) / shot.frame.width * shot.size.width)), y=\(Int((p.y - shot.frame.minY) / shot.frame.height * shot.size.height))", nil)
        default:
            throw Failure("Unknown action: \(action)")
        }
        // Give the app a moment to react before the next step looks at it.
        await pause(120)
        return ("Done: \(action)", nil)
    }

    private func place(_ value: Any?) throws -> CGPoint {
        guard let shot else { throw Failure("Take a screenshot first. Coordinates are pixels of the latest screenshot.") }
        guard let p = Self.point(value), let point = Self.screenPoint(p, in: shot) else {
            throw Failure("The coordinate must be [x, y] inside the latest screenshot (\(Int(shot.size.width))x\(Int(shot.size.height))).")
        }
        return point
    }

    // MARK: Screen

    private func capture(display index: Int? = nil, region: CGRect? = nil) async throws -> (String, Data?) {
        try await ask(.screen)
        cc.refreshPermissions()
        guard cc.screenAllowed else {
            cc.requestScreen()
            throw Failure("macOS has not granted Orkyn the Screen Recording permission. Ask the user to allow Orkyn in System Settings > Privacy & Security > Screen Recording and to reopen Orkyn.")
        }
        cc.begin(String(localized: "屏幕"), String(localized: "截图"))
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let displays = content.displays.sorted { ($0.displayID == CGMainDisplayID() ? 0 : 1, $0.displayID) < ($1.displayID == CGMainDisplayID() ? 0 : 1, $1.displayID) }
        let chosen = region != nil ? displays.first { $0.displayID == shot?.display } : index.map { displays.indices.contains($0) ? displays[$0] : nil } ?? displays.first
        guard let display = chosen else { throw Failure("No such display. There are \(displays.count), counted from 0.") }
        // Password managers never appear, and Orkyn does not cover what the agent works on.
        let hidden = content.applications.filter { $0.processID == getpid() || cc.isProtected($0.bundleIdentifier) }
        let config = SCStreamConfiguration()
        var area = display.frame
        if let region {
            area = region
            config.sourceRect = CGRect(x: region.minX - display.frame.minX, y: region.minY - display.frame.minY, width: region.width, height: region.height)
        }
        // A zoom enlarges up to the display's real pixels.
        let size = region == nil ? Self.size(for: area.size) : Self.size(for: CGSize(width: area.width * 3, height: area.height * 3), limit: 1280)
        config.width = Int(size.width); config.height = Int(size.height)
        config.showsCursor = region == nil
        let image = try await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(display: display, excludingApplications: hidden, exceptingWindows: []), configuration: config)
        guard let data = NSBitmapImageRep(cgImage: image).representation(using: .jpeg, properties: [.compressionFactor: 0.8]) else { throw Failure("The screenshot could not be saved.") }
        if region != nil { return ("Zoomed view. Coordinates still refer to the latest full screenshot.", data) }
        shot = Shot(frame: display.frame, size: size, display: display.displayID)
        let front = NSWorkspace.shared.frontmostApplication?.localizedName ?? ""
        return ("Screenshot \(Int(size.width))x\(Int(size.height)), display \(displays.firstIndex { $0.displayID == display.displayID } ?? 0) of \(displays.count). Frontmost app: \(front)", data)
    }

    // MARK: Events

    private static let source = CGEventSource(stateID: .hidSystemState)

    /// Not interrupted by cancellation, so a pressed button or key is always released.
    private func pause(_ ms: Int) async {
        await withCheckedContinuation { done in DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(ms)) { done.resume() } }
    }

    private func post(_ type: CGEventType, _ p: CGPoint, _ button: CGMouseButton, count: Int = 1, _ flags: CGEventFlags = []) {
        guard let event = CGEvent(mouseEventSource: Self.source, mouseType: type, mouseCursorPosition: p, mouseButton: button) else { return }
        if type != .mouseMoved { event.setIntegerValueField(.mouseEventClickState, value: Int64(count)) }
        event.flags = flags
        event.post(tap: .cghidEventTap)
    }

    private func click(_ p: CGPoint, _ button: CGMouseButton, count: Int, _ flags: CGEventFlags) async {
        let down: CGEventType = button == .right ? .rightMouseDown : button == .center ? .otherMouseDown : .leftMouseDown
        let up: CGEventType = button == .right ? .rightMouseUp : button == .center ? .otherMouseUp : .leftMouseUp
        post(.mouseMoved, p, .left)
        await pause(30)
        for n in 1...count {
            post(down, p, button, count: n, flags)
            await pause(20)
            post(up, p, button, count: n, flags)
            await pause(30)
        }
    }

    private func drag(_ from: CGPoint, _ to: CGPoint) async {
        post(.mouseMoved, from, .left)
        await pause(40)
        post(.leftMouseDown, from, .left)
        await pause(80)
        let steps = max(8, min(40, Int(hypot(to.x - from.x, to.y - from.y) / 20)))
        for n in 1...steps {
            let t = CGFloat(n) / CGFloat(steps)
            post(.leftMouseDragged, CGPoint(x: from.x + (to.x - from.x) * t, y: from.y + (to.y - from.y) * t), .left)
            await pause(12)
        }
        await pause(80)
        post(.leftMouseUp, to, .left)
    }

    private func key(_ code: Int, _ flags: CGEventFlags, down: Bool) {
        let event = CGEvent(keyboardEventSource: Self.source, virtualKey: CGKeyCode(code), keyDown: down)
        event?.flags = flags
        event?.post(tap: .cghidEventTap)
    }

    /// Splits text into short pieces without cutting a character in half. A newline is its own piece.
    static func pieces(_ text: String) -> [String] {
        var out: [String] = [], piece = ""
        for character in text.replacingOccurrences(of: "\r\n", with: "\n") {
            if character == "\n" || piece.utf16.count + character.utf16.count > 16 {
                if !piece.isEmpty { out.append(piece) }
                piece = ""
            }
            if character == "\n" { out.append("\n") } else { piece.append(character) }
        }
        return piece.isEmpty ? out : out + [piece]
    }

    private func type(_ text: String) async throws {
        let owner = focus()?.pid
        for (n, piece) in Self.pieces(text).enumerated() {
            try Task.checkCancellation()
            // Long text takes a while. Stop if another window takes the keyboard meanwhile.
            if n % 8 == 7, focus()?.pid != owner { throw Failure("The keyboard focus changed while typing. Take a new screenshot.") }
            if piece == "\n" {
                key(kVK_Return, [], down: true); key(kVK_Return, [], down: false)
            } else {
                let units = Array(piece.utf16)
                for down in [true, false] {
                    let event = CGEvent(keyboardEventSource: Self.source, virtualKey: 0, keyDown: down)
                    event?.flags = []
                    event?.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
                    event?.post(tap: .cghidEventTap)
                }
            }
            await pause(8)
        }
    }
}
