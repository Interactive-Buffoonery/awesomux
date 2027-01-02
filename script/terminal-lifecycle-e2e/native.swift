import AppKit
import ApplicationServices
import CoreGraphics
import ImageIO

func consoleState() -> [String: Any] {
    var errors: [String] = []
    let session = CGSessionCopyCurrentDictionary() as? [String: Any]
    func boolean(_ key: String, allowNumber: Bool = false) -> Bool? {
        guard let value = session?[key] as? NSNumber else {
            errors.append("Missing/invalid session key: " + key)
            return nil
        }
        guard
            CFGetTypeID(value) == CFBooleanGetTypeID()
                || (allowNumber && (value == 0 || value == 1))
        else {
            errors.append("Ambiguous session key: " + key)
            return nil
        }
        return value.boolValue
    }
    if session == nil { errors.append("No Quartz GUI session") }
    let onConsole = boolean(kCGSessionOnConsoleKey as String)
    let loginDone = boolean(kCGSessionLoginDoneKey as String)
    // Observed key, not an SDK constant: 1 while locked, and absent (not 0)
    // after a manual unlock, so absence counts as unlocked only on a valid console.
    let lockValue = session?["CGSSessionScreenIsLocked"]
    var locked = lockValue == nil ? nil : boolean("CGSSessionScreenIsLocked", allowNumber: true)
    let sessionUID = session?[kCGSessionUserIDKey as String] as? NSNumber
    var console = stat()
    let consoleError = stat("/dev/console", &console)
    if consoleError != 0 { errors.append("Cannot stat /dev/console: errno \(errno)") }
    if sessionUID == nil { errors.append("Missing/invalid session user ID") }
    if onConsole == false { errors.append("Session is not on console") }
    if loginDone == false { errors.append("Session login is incomplete") }
    if locked == true { errors.append("Desktop is locked; unlock the interactive console before running") }
    if sessionUID?.uint32Value != getuid() || (consoleError == 0 && console.st_uid != getuid()) {
        errors.append("Session/console user differs from invoking user")
    }
    let validConsole =
        session != nil && onConsole == true && loginDone == true
        && sessionUID?.uint32Value == getuid() && consoleError == 0 && console.st_uid == getuid()
    if lockValue == nil && validConsole {
        locked = false
    } else if lockValue == nil {
        errors.append("Absent lock key without a valid interactive console")
    }
    return [
        "ready": errors.isEmpty, "errors": errors,
        "sessionPresent": session != nil,
        "onConsole": onConsole as Any? ?? NSNull(), "loginDone": loginDone as Any? ?? NSNull(),
        "screenLocked": locked as Any? ?? NSNull(), "lockKeyPresent": lockValue != nil,
        "lockSignal": lockValue == nil
            ? (validConsole ? "observed-key-absence-in-valid-console" : "unknown-invalid-console")
            : (locked == nil ? "invalid-present-value" : "explicit-session-value"),
        "lockRaw": lockValue.map { String(describing: $0) } ?? "missing",
        "lockCFTypeID": lockValue.map { CFGetTypeID($0 as CFTypeRef) } as Any? ?? NSNull(),
        "sessionUID": sessionUID as Any? ?? NSNull(), "invokingUID": getuid(),
        "consoleUID": consoleError == 0 ? console.st_uid as Any : NSNull(), "consoleStatError": consoleError,
    ]
}
func requireConsole() {
    let state = consoleState()
    guard state["ready"] as? Bool == true else {
        let data = try? JSONSerialization.data(withJSONObject: state, options: [.sortedKeys])
        fail("Interactive console unavailable: " + String(decoding: data ?? Data(), as: UTF8.self))
    }
}
func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(2)
}
func emit(_ value: Any) {
    guard let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]) else {
        fail("JSON encoding failed")
    }
    print(String(decoding: data, as: UTF8.self))
}
func attr(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
    return value
}
func children(_ element: AXUIElement) -> [AXUIElement] {
    attr(element, kAXChildrenAttribute) as? [AXUIElement] ?? []
}
func tree(_ element: AXUIElement, depth: Int = 0) -> [AXUIElement] {
    guard depth < 30 else { return [] }
    return [element] + children(element).flatMap { tree($0, depth: depth + 1) }
}
func string(_ element: AXUIElement, _ name: String) -> String {
    attr(element, name) as? String ?? ""
}
func terminal(_ element: AXUIElement) -> Bool {
    string(element, kAXRoleAttribute) == kAXTextAreaRole
        && string(element, kAXDescriptionAttribute).hasPrefix("Terminal output, ")
}
let args = CommandLine.arguments
let command = args.count > 1 ? args[1] : ""
if command == "probe" {
    let console = consoleState()
    emit([
        "securityPromptFrontmost": NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.apple.SecurityAgent",
        "accessibility": AXIsProcessTrusted(), "screenCapture": CGPreflightScreenCaptureAccess(),
        "console": console["ready"] as? Bool == true, "consoleState": console,
    ])
    exit(0)
}
if command == "session" {
    emit(consoleState())
    exit(0)
}
if command == "canonical-path" {
    guard args.count == 3 else { fail("canonical-path requires one path") }
    print(URL(fileURLWithPath: args[2]).resolvingSymlinksInPath().standardizedFileURL.path)
    exit(0)
}
if command == "paths" {
    emit([
        "home": FileManager.default.homeDirectoryForCurrentUser.path,
        "nsHome": NSHomeDirectory(),
        "support": FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].path,
        "environmentHome": ProcessInfo.processInfo.environment["HOME"] ?? "",
        "fixedHome": ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"] ?? "",
    ])
    exit(0)
}
guard AXIsProcessTrusted(), CGPreflightScreenCaptureAccess() else { fail("Missing AX or screen recording access") }
requireConsole()
if command == "launch" {
    struct Request: Decodable {
        let bundle: String
        let bundleID: String
        let environment: [String: String]
        let arguments: [String]
    }
    guard args.count == 4,
        let data = try? Data(contentsOf: URL(fileURLWithPath: args[2])),
        let request = try? JSONDecoder().decode(Request.self, from: data)
    else { fail("launch requires request JSON and receipt path") }
    let bundleURL = URL(fileURLWithPath: request.bundle).resolvingSymlinksInPath()
    let expectedExecutable = bundleURL.appendingPathComponent("Contents/MacOS/awesoMux").path
    guard
        !NSWorkspace.shared.runningApplications.contains(where: {
            $0.executableURL?.resolvingSymlinksInPath().path == expectedExecutable
        })
    else { fail("Copied bundle already running") }
    let configuration = NSWorkspace.OpenConfiguration()
    configuration.createsNewApplicationInstance = true
    configuration.activates = true
    configuration.addsToRecentItems = false
    configuration.promptsUserIfNeeded = false
    configuration.environment = request.environment
    configuration.arguments = request.arguments
    var receipt: [String: Any]?
    NSWorkspace.shared.openApplication(at: bundleURL, configuration: configuration) { application, error in
        guard let application else {
            receipt = ["status": "error", "reason": error?.localizedDescription ?? "No running application returned"]
            return
        }
        let identityTask = Process()
        let identityOutput = Pipe()
        identityTask.executableURL = URL(fileURLWithPath: "/bin/ps")
        identityTask.arguments = ["-p", String(application.processIdentifier), "-o", "lstart="]
        var identityEnvironment = ProcessInfo.processInfo.environment
        identityEnvironment["TZ"] = "UTC"
        identityEnvironment["LC_ALL"] = "C"
        identityTask.environment = identityEnvironment
        identityTask.standardOutput = identityOutput
        do { try identityTask.run() } catch {
            receipt = ["status": "identity-mismatch", "reason": "Cannot inspect launched process start"]
            return
        }
        let startData = identityOutput.fileHandleForReading.readDataToEndOfFile()
        identityTask.waitUntilExit()
        let processStart = String(decoding: startData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        let executableRaw = application.executableURL?.path ?? ""
        let executable = application.executableURL?.resolvingSymlinksInPath().path ?? ""
        receipt = [
            "status": executable == expectedExecutable && application.bundleIdentifier == request.bundleID && !processStart.isEmpty
                && identityTask.terminationStatus == 0 ? "launched" : "identity-mismatch",
            "pid": application.processIdentifier,
            "executable": executable,
            "executableRaw": executableRaw,
            "expectedExecutable": expectedExecutable,
            "bundleID": application.bundleIdentifier ?? "",
            "launchDate": application.launchDate?.timeIntervalSince1970 ?? 0,
            "processStart": processStart,
        ]
    }
    let deadline = ProcessInfo.processInfo.systemUptime + 10
    while receipt == nil && ProcessInfo.processInfo.systemUptime < deadline {
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05))
    }
    let result = receipt ?? ["status": "pending", "reason": "LaunchServices completion deadline"]
    do {
        let encoded = try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys])
        try encoded.write(to: URL(fileURLWithPath: args[3]), options: .atomic)
    } catch { fail("Cannot persist LaunchServices receipt: \(error)") }
    emit(result)
    exit(result["status"] as? String == "launched" ? 0 : 2)
}
guard args.count >= 3, let pid = Int32(args[2]) else { fail("Owned app PID required") }
let ax = AXUIElementCreateApplication(pid)
let timeoutError = AXUIElementSetMessagingTimeout(ax, 2)
var windowValue: CFTypeRef?
let windowsError = AXUIElementCopyAttributeValue(ax, kAXWindowsAttribute as CFString, &windowValue)
let windows = windowValue as? [AXUIElement] ?? []
let ownedCG =
    (CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID)
    as? [[String: Any]] ?? []).filter {
        ($0[kCGWindowOwnerPID as String] as? Int32) == pid
    }
if command == "diagnose" {
    func record(_ element: AXUIElement) -> [String: Any] {
        var owner: pid_t = 0
        let ownerError = AXUIElementGetPid(element, &owner)
        var attributes: [String: Any] = [:]
        for name in [
            kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, kAXModalAttribute,
            kAXPositionAttribute, kAXSizeAttribute, kAXDescriptionAttribute, kAXValueAttribute,
        ] {
            var value: CFTypeRef?
            let error = AXUIElementCopyAttributeValue(element, name as CFString, &value)
            var entry: [String: Any] = ["error": error.rawValue]
            if let value {
                entry["value"] = String(describing: value)
                entry["cfTypeID"] = CFGetTypeID(value)
            }
            attributes[name] = entry
        }
        return [
            "pid": owner, "pidError": ownerError.rawValue,
            "cfTypeID": CFGetTypeID(element),
            "cfType": String(describing: CFCopyTypeIDDescription(CFGetTypeID(element))),
            "equalsApplicationRoot": CFEqual(element, ax), "attributes": attributes,
        ]
    }
    var result: [String: Any] = [
        "pid": pid, "messagingTimeoutError": timeoutError.rawValue,
        "windowsError": windowsError.rawValue, "application": record(ax),
        "windowElements": windows.map(record), "ownedCGWindows": ownedCG,
    ]
    var modalContents: [[String: Any]] = []
    for candidate in windows {
        var owner: pid_t = 0
        guard AXUIElementGetPid(candidate, &owner) == .success, owner == pid,
            string(candidate, kAXRoleAttribute) == kAXWindowRole,
            (attr(candidate, kAXModalAttribute) as? Bool) == true
        else { continue }
        var nodes: [[String: Any]] = []
        var truncated = false
        func visit(_ element: AXUIElement, depth: Int) {
            var elementOwner: pid_t = 0
            guard AXUIElementGetPid(element, &elementOwner) == .success, elementOwner == pid else { return }
            guard depth < 20, nodes.count < 128 else { truncated = true; return }
            nodes.append(record(element))
            for child in children(element) { visit(child, depth: depth + 1) }
        }
        visit(candidate, depth: 0)
        modalContents.append(["elements": nodes, "truncated": truncated])
    }
    result["modalContents"] = modalContents
    if let windowValue {
        result["windowsCFTypeID"] = CFGetTypeID(windowValue)
        result["windowsRaw"] = String(describing: windowValue)
    }
    emit(result)
    exit(0)
}
var runningApp = NSRunningApplication(processIdentifier: pid)
if command == "snapshot" {
    let deadline = ProcessInfo.processInfo.systemUptime + 0.5
    while runningApp?.isTerminated != false, ProcessInfo.processInfo.systemUptime < deadline {
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.025))
        runningApp = NSRunningApplication(processIdentifier: pid)
    }
}
guard let app = runningApp, !app.isTerminated else {
    fail("Owned app PID unavailable")
}
func ownedWindow(_ element: AXUIElement) -> Bool {
    var owner: pid_t = 0
    return AXUIElementGetPid(element, &owner) == .success && owner == pid
        && string(element, kAXRoleAttribute) == kAXWindowRole && !CFEqual(element, ax)
}
func matchingCGWindows(
    _ inventory: [[String: Any]], pid: pid_t, bounds: CGRect, modalEvidence: Bool
) -> [[String: Any]] {
    func valid(_ rect: CGRect) -> Bool {
        [rect.origin.x, rect.origin.y, rect.size.width, rect.size.height, rect.maxX, rect.maxY].allSatisfy(\.isFinite)
            && rect.size.width > 0 && rect.size.height > 0
    }
    guard valid(bounds) else { return [] }
    func rectangle(_ entry: [String: Any]) -> CGRect? {
        guard let raw = entry[kCGWindowBounds as String] as? NSDictionary,
            let rect = CGRect(dictionaryRepresentation: raw), valid(rect)
        else { return nil }
        return rect
    }
    func exact(_ entry: [String: Any]) -> Bool {
        guard let rect = rectangle(entry) else { return false }
        return abs(rect.minX - bounds.minX) < 2 && abs(rect.minY - bounds.minY) < 2
            && abs(rect.width - bounds.width) < 2 && abs(rect.height - bounds.height) < 2
    }
    let owned = inventory.filter { ($0[kCGWindowOwnerPID as String] as? Int32) == pid }
    let visible = owned.filter {
        ($0[kCGWindowIsOnscreen as String] as? Bool) == true
            && (modalEvidence || ($0[kCGWindowLayer as String] as? Int) == 0)
    }
    let matches = visible.filter(exact)
    guard modalEvidence, matches.isEmpty else { return matches }
    let anchors = owned.filter(exact)
    guard anchors.count == 1, let layer = anchors[0][kCGWindowLayer as String] as? Int else { return [] }
    // An alert's exact CG anchor can capture black; its rendered surface has uniform padding.
    return visible.filter { entry in
        guard (entry[kCGWindowLayer as String] as? Int) == layer,
            let rect = rectangle(entry), rect.contains(bounds)
        else { return false }
        let margins = [bounds.minX - rect.minX, bounds.minY - rect.minY,
                       rect.maxX - bounds.maxX, rect.maxY - bounds.maxY]
        return margins.allSatisfy { $0.isFinite && $0 > 0 }
            && margins.max()! - margins.min()! < 2
    }
}
// One content window is the shared invariant. Attached alerts may be separate AX windows.
let mainWindows = windows.filter {
    ownedWindow($0) && string($0, kAXSubroleAttribute) == kAXStandardWindowSubrole
        && (attr($0, kAXModalAttribute) as? Bool) != true
}
func cgID(_ element: AXUIElement, modalEvidence: Bool = false) -> UInt32 {
    guard ownedWindow(element) else { fail("Expected actual AXWindow with exact owned PID") }
    if modalEvidence {
        guard (attr(element, kAXModalAttribute) as? Bool) == true,
            string(element, kAXSubroleAttribute) == kAXDialogSubrole
        else { fail("Expected owned modal AXDialog for evidence") }
    }
    func bounds() -> CGRect {
        guard ownedWindow(element), let rawPosition = attr(element, kAXPositionAttribute),
            let rawSize = attr(element, kAXSizeAttribute),
            CFGetTypeID(rawPosition) == AXValueGetTypeID(), CFGetTypeID(rawSize) == AXValueGetTypeID()
        else { fail("AX window bounds unavailable") }
        var position = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(rawPosition as! AXValue, .cgPoint, &position),
            AXValueGetValue(rawSize as! AXValue, .cgSize, &size)
        else { fail("AX window bounds invalid") }
        return CGRect(origin: position, size: size)
    }
    let deadline = ProcessInfo.processInfo.systemUptime + 2
    repeat {
        requireConsole()
        let before = bounds()
        guard
            let inventory = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]]
        else { fail("CG window inventory unavailable") }
        let matches = matchingCGWindows(inventory, pid: pid, bounds: before, modalEvidence: modalEvidence)
        guard matches.count <= 1 else { fail("Ambiguous owned AX/CG window correspondence") }
        if let match = matches.first, bounds() == before {
            guard let id = match[kCGWindowNumber as String] as? UInt32 else { fail("Owned CG window ID invalid") }
            return id
        }
        if ProcessInfo.processInfo.systemUptime >= deadline { break }
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05))
    } while ProcessInfo.processInfo.systemUptime < deadline
    fail("Exact owned AX/CG window correspondence unavailable")
}
func typeText(_ text: String) {
    // postToPid avoids arbitrary global keystrokes. No clipboard or paste pathway.
    for unit in text.utf16 {
        var character = unit
        let key: CGKeyCode = unit == 13 ? 36 : 0
        guard let down = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: true),
            let up = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: false)
        else { fail("Cannot create keyboard event") }
        if unit != 13 {
            down.keyboardSetUnicodeString(stringLength: 1, unicodeString: &character)
            up.keyboardSetUnicodeString(stringLength: 1, unicodeString: &character)
        }
        requireConsole()
        down.postToPid(pid)
        up.postToPid(pid)
    }
}
if command == "issue-input" || command == "issue-input-ready" {
    requireConsole()
    let inputReady: Bool = {
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
            let rawFocus = attr(ax, kAXFocusedUIElementAttribute), CFGetTypeID(rawFocus) == AXUIElementGetTypeID()
        else { return false }
        let focus = rawFocus as! AXUIElement
        var owner: pid_t = 0
        return AXUIElementGetPid(focus, &owner) == .success && owner == pid
            && string(focus, kAXRoleAttribute) == kAXTextFieldRole
            && [kAXPlaceholderValueAttribute, kAXDescriptionAttribute, kAXTitleAttribute].contains {
                string(focus, $0) == "Issue number or URL"
            }
    }()
    if command == "issue-input-ready" {
        emit(["ready": inputReady])
        exit(0)
    }
    guard args.count == 5, inputReady else { fail("Expected the focused, owned issue URL field") }
    typeText(args[4] + "\r")
    emit(["typed": true])
    exit(0)
}
if command == "palette-query" {
    requireConsole()
    guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
        let focus = attr(ax, kAXFocusedUIElementAttribute),
        CFGetTypeID(focus) == AXUIElementGetTypeID()
    else { fail("Missing owned palette focus") }
    let field = focus as! AXUIElement
    guard string(field, kAXRoleAttribute) == kAXTextFieldRole,
        windows.contains(where: { panel in
            ownedWindow(panel) && string(panel, kAXTitleAttribute) == "Command Palette"
                && tree(panel).contains(where: { CFEqual($0, field) })
        })
    else { fail("Expected focus in the owned command palette search field") }
    let query = ">dump"
    guard string(field, kAXValueAttribute).isEmpty else { fail("Expected an empty palette search") }
    if AXUIElementSetAttributeValue(field, kAXSelectedTextAttribute as CFString, query as CFString) != .success {
        typeText(query)
    }
    emit(["query": query])
    exit(0)
}
guard mainWindows.count <= 1 else { fail("Ambiguous owned standard AX windows") }
guard mainWindows.count == 1 else { fail("Expected one owned standard AX/CG window") }
let window = mainWindows[0]
let windowID = cgID(window)
if args.count > 3, command != "snapshot", let expected = UInt32(args[3]), expected != windowID {
    fail("Owned window ID changed")
}
func inputAdmission(_ expectedTitle: String, expectedEcho: String? = nil) -> [String: Any] {
    var result: [String: Any] = [
        "ready": false, "windowID": windowID,
        "frontmost": NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
        "frontmostPID": NSWorkspace.shared.frontmostApplication?.processIdentifier ?? -1,
    ]
    var focused: CFTypeRef?
    let focusedError = AXUIElementCopyAttributeValue(ax, kAXFocusedUIElementAttribute as CFString, &focused)
    result["focusedError"] = focusedError.rawValue
    guard focusedError == .success, let focused else { return result }
    result["focusedCFTypeID"] = CFGetTypeID(focused)
    guard CFGetTypeID(focused) == AXUIElementGetTypeID() else { return result }
    let target = focused as! AXUIElement
    var owner: pid_t = 0
    let ownerError = AXUIElementGetPid(target, &owner)
    result["pid"] = owner
    result["pidError"] = ownerError.rawValue
    guard ownerError == .success, owner == pid else { return result }
    let isTerminal = terminal(target)
    let description = string(target, kAXDescriptionAttribute)
    result["terminal"] = isTerminal
    result["description"] = description
    let prefix = "Terminal output, "
    let observedTitle = String(description.dropFirst(prefix.count))
    let canonicalTitle = URL(fileURLWithPath: observedTitle).resolvingSymlinksInPath().path
    result["canonicalTitle"] = canonicalTitle
    result["expectedTitle"] = expectedTitle
    let identityMatches = description.hasPrefix(prefix + "/") && expectedTitle.hasPrefix("/")
        && canonicalTitle == URL(fileURLWithPath: expectedTitle).resolvingSymlinksInPath().path
    var targetWindow: CFTypeRef?
    let windowError = AXUIElementCopyAttributeValue(target, kAXWindowAttribute as CFString, &targetWindow)
    var relationship: [String: Any] = ["error": windowError.rawValue, "equalsOwnedWindow": false]
    if let targetWindow {
        relationship["cfTypeID"] = CFGetTypeID(targetWindow)
        if CFGetTypeID(targetWindow) == AXUIElementGetTypeID() {
            let related = targetWindow as! AXUIElement
            var relatedOwner: pid_t = 0
            let relatedError = AXUIElementGetPid(related, &relatedOwner)
            relationship["pid"] = relatedOwner
            relationship["pidError"] = relatedError.rawValue
            if relatedError == .success, relatedOwner == pid {
                relationship["equalsOwnedWindow"] = CFEqual(related, window)
                relationship["equalsApplicationRoot"] = CFEqual(related, ax)
                relationship["role"] = string(related, kAXRoleAttribute)
                relationship["subrole"] = string(related, kAXSubroleAttribute)
            }
        }
    }
    result["targetWindow"] = relationship
    result["ready"] = result["frontmost"] as? Bool == true && isTerminal
        && identityMatches
        && windowError == .success && relationship["equalsOwnedWindow"] as? Bool == true
    if let expectedEcho, result["ready"] as? Bool == true {
        let display = string(target, kAXValueAttribute).replacingOccurrences(of: "\n", with: "")
        result["echoMatched"] = display.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix(expectedEcho)
    }
    return result
}

func submitCommand(_ text: String, prompt: String, title: String) -> [String: Any] {
    guard !text.isEmpty, !text.contains(where: { $0.isNewline }) else { fail("Expected a single command") }
    var remaining = text[...]
    var echo = prompt
    while true {
        let deadline = ProcessInfo.processInfo.systemUptime + 3
        while true {
            var state = inputAdmission(title, expectedEcho: echo)
            state["submitted"] = false
            state["charactersPosted"] = text.count - remaining.count
            guard state["ready"] as? Bool == true else {
                state["reason"] = "Lost the intended terminal during command entry"
                return state
            }
            if state["echoMatched"] as? Bool == true { break }
            if ProcessInfo.processInfo.systemUptime >= deadline {
                state["reason"] = "Terminal did not echo the expected input. Return withheld."
                return state
            }
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.025))
        }
        var chunk = remaining.prefix(24)
        while chunk.last?.isWhitespace == true && chunk.count < remaining.count {
            chunk = remaining.prefix(chunk.count + 1)
        }
        let foreground = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? -1
        guard foreground == pid else {
            return ["submitted": false, "frontmost": false, "frontmostPID": foreground,
                "charactersPosted": text.count - remaining.count]
        }
        if remaining.isEmpty {
            typeText("\r")
            return ["submitted": true, "frontmost": foreground == pid, "frontmostPID": foreground,
                "charactersPosted": text.count]
        }
        typeText(String(chunk))
        if echo == prompt { echo += " " }
        echo += chunk
        remaining = remaining.dropFirst(chunk.count)
    }
}
let elements = windows.flatMap { tree($0) }
if command == "document-query" {
    requireConsole()
    guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
        let focus = attr(ax, kAXFocusedUIElementAttribute),
        let field = tree(window).first(where: { CFEqual($0, focus) }),
        string(field, kAXRoleAttribute) == kAXTextFieldRole,
        string(field, kAXDescriptionAttribute) == "Find"
    else { fail("Expected focus in the owned document Find field") }
    typeText("findmarker")
    emit(["typed": true])
    exit(0)
}
if command == "palette-result" || command == "open-scrollback" {
    let panels = windows.filter { ownedWindow($0) && string($0, kAXTitleAttribute) == "Command Palette" }
    guard panels.count == 1, let panel = panels.first,
        let focus = attr(ax, kAXFocusedUIElementAttribute), CFGetTypeID(focus) == AXUIElementGetTypeID(),
        tree(panel).contains(where: { CFEqual($0, focus) })
    else { fail("Palette lost focus") }
    if command == "open-scrollback" {
        requireConsole()
        let targets = tree(panel).filter { string($0, kAXDescriptionAttribute).hasPrefix("Action: Show Scrollback,") }
        guard targets.count == 1, let target = targets.first,
            string(focus as! AXUIElement, kAXValueAttribute) == ">dump",
            NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
        else { fail("Expected one filtered Show Scrollback result") }
        var actions: CFArray?
        if AXUIElementCopyActionNames(target, &actions) == .success,
            (actions as? [String])?.contains(kAXPressAction) == true
        {
            guard AXUIElementPerformAction(target, kAXPressAction as CFString) == .success
            else { fail("Could not press Show Scrollback") }
        } else {
            // SwiftUI may expose the row as AXUnknown without a press action.
            typeText("\r")
        }
        let deadline = ProcessInfo.processInfo.systemUptime + 3
        while let current = attr(ax, kAXFocusedUIElementAttribute), CFEqual(current, focus) {
            guard ProcessInfo.processInfo.systemUptime < deadline else { fail("Palette did not relinquish focus") }
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05))
        }
        emit(["opened": true])
        exit(0)
    }
    let rows = tree(panel).map { element in
        ["role": string(element, kAXRoleAttribute), "title": string(element, kAXTitleAttribute),
            "description": string(element, kAXDescriptionAttribute), "value": string(element, kAXValueAttribute)]
    }
    emit(["query": string(focus as! AXUIElement, kAXValueAttribute), "rows": rows])
    exit(0)
}
if command == "scrollback-state" {
    requireConsole()
    guard args.count == 5, ["small", "large"].contains(args[4]) else { fail("Expected scrollback fixture") }
    let marker = "SCROLLBACK_" + args[4]
    let sheets = elements.filter { string($0, kAXRoleAttribute) == kAXSheetRole }
    guard let sheet = sheets.first, let focus = attr(ax, kAXFocusedUIElementAttribute),
        let rawPosition = attr(sheet, kAXPositionAttribute), let rawSize = attr(sheet, kAXSizeAttribute),
        CFGetTypeID(rawPosition) == AXValueGetTypeID(), CFGetTypeID(rawSize) == AXValueGetTypeID()
    else {
        emit(["ready": false])
        exit(0)
    }
    var point = CGPoint.zero
    var size = CGSize.zero
    guard AXValueGetValue(rawPosition as! AXValue, .cgPoint, &point),
        AXValueGetValue(rawSize as! AXValue, .cgSize, &size)
    else { fail("Invalid sheet bounds") }
    // Ask the window server for the visible stack above this specific owner.
    // The all-windows inventory also contains hidden windows and other spaces.
    guard let aboveOwner = CGWindowListCopyWindowInfo(
        [.optionOnScreenAboveWindow, .excludeDesktopElements], windowID
    ) as? [[String: Any]] else { fail("Window order unavailable") }
    let matches = matchingCGWindows(aboveOwner, pid: pid, bounds: CGRect(origin: point, size: size), modalEvidence: false)
    let above = matches.count == 1
    let content = tree(sheet)
    let focused = content.contains { CFEqual($0, focus) }
    let loaded = above && focused && content.contains { element in
        guard string(element, kAXRoleAttribute) == kAXTextAreaRole,
            let count = attr(element, kAXNumberOfCharactersAttribute) as? Int, count > 0
        else { return false }
        // The fixture writes its marker last. Keep each AX request bounded.
        let length = min(count, 4096)
        var tail = CFRange(location: count - length, length: length)
        guard let range = AXValueCreate(.cfRange, &tail) else { return false }
        var value: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(
            element, kAXStringForRangeParameterizedAttribute as CFString, range, &value
        ) == .success else { return false }
        return (value as? String)?.contains(marker) == true
    }
    emit(["ready": above && focused && loaded, "aboveOwner": above, "focused": focused, "loaded": loaded])
    exit(0)
}
if command == "dump" {
    emit(elements.map { element in
        ["role": string(element, kAXRoleAttribute), "title": string(element, kAXTitleAttribute), "value": string(element, kAXValueAttribute), "description": string(element, kAXDescriptionAttribute)]
    })
    exit(0)
}
if command == "pull-request-scroll" {
    requireConsole()
    guard (5...6).contains(args.count),
        NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
        let focused = attr(ax, kAXFocusedWindowAttribute), CFEqual(focused, window)
    else { fail("Expected the focused test window and a PR scroll area label") }
    let scope = args[4]
    guard scope == "Unified diff" || (scope.hasPrefix("PR #") && Int(scope.dropFirst(4)) != nil)
    else { fail("Expected a PR reader or Changes scroll area") }
    let matches = tree(window).filter { element in
        string(element, kAXRoleAttribute) == kAXScrollAreaRole
            && [kAXTitleAttribute, kAXDescriptionAttribute].contains { string(element, $0) == scope }
    }
    guard matches.count == 1, let area = matches.first,
        let rawBar = attr(area, kAXVerticalScrollBarAttribute), CFGetTypeID(rawBar) == AXUIElementGetTypeID(),
        let position = attr(rawBar as! AXUIElement, kAXValueAttribute) as? Double
    else {
        if args.count == 6 { fail("Exact PR scroll bar unavailable") }
        emit([String: Double]())
        exit(0)
    }
    if args.count == 6 {
        guard args[5] == "0.3",
            AXUIElementSetAttributeValue(rawBar as! AXUIElement, kAXValueAttribute as CFString, NSNumber(value: 0.3)) == .success
        else { fail("Could not set the PR fixture scroll offset") }
    }
    emit(["position": position])
    exit(0)
}
if command == "open-annotation-composer" {
    requireConsole()
    guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
        let focus = attr(ax, kAXFocusedUIElementAttribute), CFGetTypeID(focus) == AXUIElementGetTypeID()
    else { fail("Missing owned document focus") }
    let document = focus as! AXUIElement
    guard tree(window).contains(where: { CFEqual($0, document) }),
        string(document, kAXDescriptionAttribute) == "Companion.md, document content",
        string(document, kAXValueAttribute).hasPrefix("Companion document")
    else { fail("Expected the companion document") }
    func bounds(_ location: Int, length: Int) -> CGRect {
        var range = CFRange(location: location, length: length)
        var value: CFTypeRef?
        var rect = CGRect.zero
        guard let parameter = AXValueCreate(.cfRange, &range),
            AXUIElementCopyParameterizedAttributeValue(document, kAXBoundsForRangeParameterizedAttribute as CFString, parameter, &value) == .success,
            let value, CFGetTypeID(value) == AXValueGetTypeID(),
            AXValueGetValue(value as! AXValue, .cgRect, &rect),
            !rect.isEmpty
        else { fail("Cannot locate the annotation fixture text") }
        return rect
    }
    let word = bounds(0, length: "Companion".utf16.count)
    let line = bounds(0, length: "Companion document".utf16.count)
    guard line.contains(word) else { fail("Unexpected annotation fixture bounds") }
    let start = CGPoint(x: word.minX + 1, y: word.midY)
    let end = CGPoint(x: word.maxX - 1, y: word.midY)
    for point in [start, end] {
        var hit: AXUIElement?
        var owner: pid_t = 0
        guard AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(point.x), Float(point.y), &hit) == .success,
            let hit, AXUIElementGetPid(hit, &owner) == .success, owner == pid
        else { fail("Annotation fixture is covered by another app") }
    }
    for (type, point) in [(CGEventType.leftMouseDown, start), (.leftMouseDragged, end), (.leftMouseUp, end)] {
        guard let event = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point, mouseButton: .left)
        else { fail("Cannot create document selection event") }
        event.post(tap: .cghidEventTap)
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.15))
    }
    emit(["selected": string(document, kAXSelectedTextAttribute)])
    exit(0)
}
if command == "annotation-draft" {
    requireConsole()
    guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
        let focus = attr(ax, kAXFocusedUIElementAttribute), CFGetTypeID(focus) == AXUIElementGetTypeID()
    else { fail("Missing owned annotation focus") }
    let note = focus as! AXUIElement
    guard string(note, kAXRoleAttribute) == kAXTextAreaRole,
        string(note, kAXDescriptionAttribute) == "Annotation note",
        string(note, kAXValueAttribute).isEmpty
    else { fail("Expected the empty annotation composer") }
    typeText("Unsent companion annotation")
    emit(["typed": true])
    exit(0)
}
if command == "resize" {
    requireConsole()
    guard args.count == 5, let width = Int(args[4]), [776, 1200].contains(width),
        NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
        let focused = attr(ax, kAXFocusedWindowAttribute), CFEqual(focused, window)
    else { fail("Expected focused test window and fixture width") }
    var size = CGSize(width: CGFloat(width), height: 700)
    guard let value = AXValueCreate(.cgSize, &size),
        AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, value) == .success
    else { fail("Could not resize owned test window") }
    emit(["requestedWidth": width])
    exit(0)
}
if command == "dismiss-details" {
    requireConsole()
    func showsDetails() -> Bool {
        tree(window).contains { string($0, kAXDescriptionAttribute).hasPrefix("Git branch ") }
    }
    guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid, showsDetails()
    else { fail("Expected the owned path bar foldout") }
    for down in [true, false] {
        guard let event = CGEvent(keyboardEventSource: nil, virtualKey: 53, keyDown: down)
        else { fail("Cannot create Escape event") }
        event.flags = []
        event.postToPid(pid)
    }
    // Keep the sender alive until AppKit has received the asynchronous event.
    let deadline = ProcessInfo.processInfo.systemUptime + 3
    while showsDetails() {
        guard ProcessInfo.processInfo.systemUptime < deadline else { fail("Escape did not dismiss details") }
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05))
    }
    emit(["dismissed": true])
    exit(0)
}
if command == "key" {
    guard args.count == 5, let code = UInt16(args[4]), [UInt16(36), UInt16(53), UInt16(125)].contains(code), NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { fail("Owned keyboard target unavailable") }
    requireConsole()
    for down in [true, false] {
        guard let event = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down) else { fail("Cannot create keyboard event") }
        event.postToPid(pid)
    }
    emit(["keyCode":code])
    exit(0)
}
if command == "press" {
    guard args.count == 5 else { fail("press requires exact title") }
    let matches = elements.filter { string($0, kAXRoleAttribute) == kAXButtonRole && (string($0, kAXTitleAttribute) == args[4] || string($0, kAXDescriptionAttribute) == args[4]) }
    guard matches.count == 1, let target = matches.first, (attr(target, kAXEnabledAttribute) as? Bool) == true else { fail("Exact enabled button unavailable") }
    requireConsole()
    guard AXUIElementPerformAction(target, kAXPressAction as CFString) == .success else { fail("Button press failed") }
    emit(["pressed":args[4]])
    exit(0)
}
if command == "snapshot" {
    let focused = attr(ax, kAXFocusedUIElementAttribute)
    let focusedElement = focused.flatMap { CFGetTypeID($0) == AXUIElementGetTypeID() ? ($0 as! AXUIElement) : nil }
    let focusedWindow = attr(ax, kAXFocusedWindowAttribute)
    let ownedFocusedWindow =
        focusedWindow.map {
            CFGetTypeID($0) == AXUIElementGetTypeID() && CFEqual($0, window)
        } ?? false
    func buttonRecords(_ nodes: [AXUIElement]) -> [[String: String]] {
        nodes.filter { string($0, kAXRoleAttribute) == kAXButtonRole }.map {
            ["title": string($0, kAXTitleAttribute), "description": string($0, kAXDescriptionAttribute)]
        }
    }
    let modals = windows.filter { (attr($0, kAXModalAttribute) as? Bool) == true }
    let modalElements = modals.flatMap { tree($0) }
    let terminalLabels = elements.filter(terminal).map { string($0, kAXDescriptionAttribute) }
    let result: [String: Any] = [
        "pid": pid, "windowID": windowID,
        "frontmost": NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
        "frontmostPID": NSWorkspace.shared.frontmostApplication?.processIdentifier ?? -1,
        "ownedWindowFocused": ownedFocusedWindow,
        "focusedTerminal": focusedElement.map(terminal) ?? false,
        "focusedDescription": focusedElement.map { string($0, kAXDescriptionAttribute) } ?? "",
        "focusedValue": focusedElement.map { string($0, kAXValueAttribute) } ?? "",
        "terminals": terminalLabels,
        "oneAgent": elements.contains {
            string($0, kAXRoleAttribute) == kAXStaticTextRole && string($0, kAXValueAttribute) == "1 agent"
        },
        "emptyAgents": elements.contains {
            string($0, kAXRoleAttribute) == kAXStaticTextRole && string($0, kAXValueAttribute) == "No agents to show"
        },
        "modalCount": modals.count,
        "modalButtons": buttonRecords(modalElements),
        "buttons": buttonRecords(elements),
    ]
    emit(result)
} else if command == "activate" {
    requireConsole()
    var result: [String: Any] = [
        "pid": pid, "windowID": windowID, "activationPolicy": app.activationPolicy.rawValue,
        "finishedLaunching": app.isFinishedLaunching, "terminated": app.isTerminated,
        "frontmostBefore": NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
    ]
    // No AXRaise: an unlocked run accepted activation but returned
    // attributeUnsupported for it, so callers verify the resulting focus instead.
    let requested = app.activate(options: [])
    result["activationRequested"] = requested
    emit(result)
} else if command == "menu" {
    func requireMenuFocus() {
        requireConsole()
        let foreground = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? -1
        guard foreground == pid else {
            emit(["frontmost": false, "frontmostPID": foreground])
            exit(0)
        }
    }
    guard args.count == 6, let bar = attr(ax, kAXMenuBarAttribute) else { fail("menu requires window ID, menu and item") }
    let menuBar = bar as! AXUIElement
    let menus = children(menuBar).filter { (string($0, kAXTitleAttribute) == args[4] || string($0, kAXDescriptionAttribute) == args[4]) }
    guard menus.count == 1 else { fail("Exact menu unavailable") }
    requireMenuFocus()
    guard AXUIElementPerformAction(menus[0], kAXPressAction as CFString) == .success else { fail("Cannot open exact menu") }
    let deadline = ProcessInfo.processInfo.systemUptime + 2
    var target: AXUIElement?
    var inventory: [[String: Any]] = []
    repeat {
        let items = tree(menus[0]).filter { string($0, kAXRoleAttribute) == kAXMenuItemRole }
        inventory = items.map { ["title": string($0, kAXTitleAttribute), "enabled": (attr($0, kAXEnabledAttribute) as? Bool) == true] }
        let matches = items.filter { string($0, kAXTitleAttribute) == args[5] }
        guard matches.count <= 1 else { fail("Ambiguous exact menu item") }
        if let item = matches.first, (attr(item, kAXEnabledAttribute) as? Bool) == true {
            target = item
            break
        }
        if ProcessInfo.processInfo.systemUptime >= deadline { break }
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05))
    } while ProcessInfo.processInfo.systemUptime < deadline
    guard let target else {
        let data = try? JSONSerialization.data(withJSONObject: inventory, options: [.sortedKeys])
        fail("Exact enabled menu item unavailable: " + String(decoding: data ?? Data(), as: UTF8.self))
    }
    requireMenuFocus()
    guard AXUIElementPerformAction(target, kAXPressAction as CFString) == .success else { fail("Menu press failed") }
    emit(["frontmost": true, "pressed": args[5]])
} else if command == "cancel" {
    let buttons = windows.filter { (attr($0, kAXModalAttribute) as? Bool) == true }.flatMap { tree($0) }.filter {
        string($0, kAXRoleAttribute) == kAXButtonRole
            && (string($0, kAXTitleAttribute) == "Cancel" || string($0, kAXDescriptionAttribute) == "Cancel")
    }
    guard buttons.count == 1 else {
        fail("Exact Cancel button unavailable")
    }
    requireConsole()
    guard AXUIElementPerformAction(buttons[0], kAXPressAction as CFString) == .success else { fail("Cancel press failed") }
    emit(["cancelled": true])
} else if command == "input-ready" {
    guard args.count == 5 else { fail("input-ready requires window ID and terminal title") }
    emit(inputAdmission(args[4]))
} else if command == "type" {
    guard args.count == 7 else { fail("type requires window ID, terminal title, prompt and text") }
    emit(submitCommand(args[6], prompt: args[5], title: args[4]))
} else if command == "screenshot" {
    guard args.count == 5 else { fail("screenshot requires window ID and output PNG") }
    let task = Process()
    task.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
    let modalWindows = windows.filter { (attr($0, kAXModalAttribute) as? Bool) == true }
    guard modalWindows.count <= 1 else { fail("Multiple owned modal windows") }
    let captureID = modalWindows.first.map { cgID($0, modalEvidence: true) } ?? windowID
    guard modalWindows.isEmpty || captureID != windowID else { fail("Modal capture resolved to main window") }
    task.arguments = ["-x", "-l", String(captureID), args[4]]
    do { try task.run(); task.waitUntilExit() } catch { fail("screencapture launch failed: \(error)") }
    guard task.terminationStatus == 0,
        let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: args[4]) as CFURL, nil),
        CGImageSourceGetType(source) as String? == "public.png",
        let image = CGImageSourceCreateImageAtIndex(source, 0, nil), image.width > 100, image.height > 100
    else {
        fail("Window capture did not produce a decodable PNG")
    }
    emit(["windowID": captureID, "mainWindowID": windowID, "width": image.width, "height": image.height, "path": args[4]])
} else {
    fail("Unknown helper command")
}
