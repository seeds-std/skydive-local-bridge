import AppKit
import ApplicationServices
import Carbon.HIToolbox
import Security

struct ReturnBlocked: Error {
    let reasons: [Failure]
}

struct Mac: Desktop {
    typealias Item = AXUIElement
    static let bundle = "com.openai.sky.dive"
    static let requirement = """
        anchor apple generic and identifier "\(bundle)" and
        certificate 1[field.1.2.840.113635.100.6.2.6] exists and
        certificate leaf[field.1.2.840.113635.100.6.1.13] exists and
        certificate leaf[subject.OU] = "2DC432GLL2"
        """
    var trusted: Bool { AXIsProcessTrusted() }

    func signedPID() throws -> pid_t {
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: Self.bundle)
        guard let app = running.first else { throw Failure.not_running }
        guard running.count == 1 else { throw Failure.multiple_instances }
        let pid = app.processIdentifier
        var requirement: SecRequirement?
        var code: SecCode?
        let attributes = [kSecGuestAttributePid as String: NSNumber(value: pid)] as CFDictionary
        guard pid > 0, app.bundleIdentifier == Self.bundle,
              SecRequirementCreateWithString(Self.requirement as CFString, [], &requirement) == 0,
              let requirement,
              SecCodeCopyGuestWithAttributes(nil, attributes, [], &code) == 0, let code,
              SecCodeCheckValidity(code, .noNetworkAccess, requirement) == 0,
              !app.isTerminated else { throw Failure.unverified_app }
        return pid
    }

    func frontmost(_ pid: pid_t) -> Bool {
        guard let front = NSWorkspace.shared.frontmostApplication else { return false }
        return front.processIdentifier == pid && front.bundleIdentifier == Self.bundle
            && !front.isHidden && !front.isTerminated
    }

    func application(_ pid: pid_t) -> Item { AXUIElementCreateApplication(pid) }
    func owns(_ pid: pid_t, _ item: Item) -> Bool {
        var owner: pid_t = 0
        return AXUIElementGetPid(item, &owner) == .success && owner == pid
    }

    func attribute(_ item: Item, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(item, name as CFString, &value) == .success
        else { return nil }
        return value
    }

    func element(_ item: Item, _ name: String) -> Item? {
        guard let value = attribute(item, name), CFGetTypeID(value) == AXUIElementGetTypeID()
        else { return nil }
        return (value as! AXUIElement)
    }
    func text(_ item: Item, _ name: String) -> String? {
        attribute(item, name) as? String
    }
    func flag(_ item: Item, _ name: String) -> Bool? {
        guard let value = attribute(item, name), CFGetTypeID(value) == CFBooleanGetTypeID()
        else { return nil }
        return value as? Bool
    }
    func writable(_ item: Item) -> Bool {
        var result = DarwinBoolean(false)
        return AXUIElementIsAttributeSettable(item, kAXValueAttribute as CFString, &result) == .success
            && result.boolValue
    }
    func characterCount(_ item: Item) -> Int? {
        guard let n = attribute(item, kAXNumberOfCharactersAttribute),
              CFGetTypeID(n) == CFNumberGetTypeID() else { return nil }
        return n as? Int
    }
    func setValue(_ item: Item, _ value: String) -> Bool {
        AXUIElementSetAttributeValue(item, kAXValueAttribute as CFString, value as CFString) == .success
    }

    func processStamp(_ pid: pid_t) throws -> ProcessStamp {
        guard pid > 0, let app = NSRunningApplication(processIdentifier: pid),
              app.bundleIdentifier == Self.bundle, !app.isTerminated,
              let launched = app.launchDate, launched.timeIntervalSince1970.isFinite
        else { throw Failure.process_changed }
        return ProcessStamp(pid: pid, launched: launched)
    }

    // Only for explicit --activate. Never prompt, launch, unhide or select an input source.
    func checkActivationSession(since: Double) throws {
        guard trusted else { throw Failure.no_accessibility }
        if #available(macOS 27.3, *) {
            let options = [kAXTrustedCheckOptionTargetBundleIdentifier as String:Self.bundle,
                           kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String:false] as CFDictionary
            guard AXIsProcessTrustedWithOptions(options) else { throw Failure.no_accessibility }
        }
        var bits = SessionAttributeBits(rawValue:0)
        guard Thread.isMainThread, SessionGetInfo(callerSecuritySession,nil,&bits) == errSecSuccess,
              bits.contains(.sessionHasGraphicAccess), !bits.contains(.sessionIsRemote),
              let session = CGSessionCopyCurrentDictionary() as? [String:Any],
              (session[kCGSessionUserIDKey as String] as? NSNumber)?.uint32Value == getuid(),
              session[kCGSessionOnConsoleKey as String] as? Bool == true,
              session[kCGSessionLoginDoneKey as String] as? Bool == true,
              CGDisplayIsActive(CGMainDisplayID()) != 0, CGDisplayIsAsleep(CGMainDisplayID()) == 0
        else { throw Failure.session_unavailable }
        // Additional veto when supplied by the session dictionary. Absence is
        // never used as authorization to edit or as proof of keyboard focus.
        if let lock = session["CGSSessionScreenIsLocked"], (lock as? Bool) != false {
            throw Failure.session_unavailable
        }
        let elapsed = ProcessInfo.processInfo.systemUptime - since
        let events: [CGEventType] = [.keyDown,.keyUp,.flagsChanged,.mouseMoved,.scrollWheel,
            .leftMouseDown,.rightMouseDown,.otherMouseDown,.leftMouseUp,.rightMouseUp,.otherMouseUp,
            .leftMouseDragged,.rightMouseDragged,.otherMouseDragged]
        guard elapsed >= 0, !inputBlockers().contains(.user_active),
              !CGEventSource.buttonState(.combinedSessionState,button:.center),
              events.allSatisfy({
                  let idle = CGEventSource.secondsSinceLastEventType(.combinedSessionState,eventType:$0)
                  return idle.isFinite && idle > 15 + elapsed
              }) else { throw Failure.user_active }
    }

    func requestActivation(_ process: ProcessStamp, since: Double) throws {
        guard let app = NSRunningApplication(processIdentifier:process.pid),
              app.bundleIdentifier == Self.bundle, !app.isTerminated, !app.isHidden,
              app.launchDate == process.launched, try signedPID() == process.pid
        else { throw Failure.process_changed }
        let wasFront = app.isActive
        try checkActivationSession(since:since)
        let deadline = ProcessInfo.processInfo.systemUptime + 0.65
        guard app.activate(options:[]) else { throw Failure.activation_failed }
        // NSRunningApplication caches active state until the next run-loop turn.
        while !wasFront && !app.isActive && ProcessInfo.processInfo.systemUptime < deadline {
            RunLoop.current.run(until:Date(timeIntervalSinceNow:0.025))
            try checkActivationSession(since:since)
            guard !app.isTerminated, !app.isHidden, app.launchDate == process.launched
            else { throw Failure.process_changed }
        }
        guard app.isActive, frontmost(process.pid), ProcessInfo.processInfo.systemUptime <= deadline
        else { throw Failure.activation_failed }
    }

    func systemAppMatches(_ pid: pid_t) -> Bool {
        element(AXUIElementCreateSystemWide(),kAXFocusedApplicationAttribute) == application(pid)
    }

    func inputBlockers() -> [Failure] {
        // Accept only a plain keyboard layout, not an input method or conversion mode.
        var blockers: [Failure] = []
        if let input = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
              let ptr = TISGetInputSourceProperty(input,kTISPropertyInputSourceType),
              CFEqual(Unmanaged<CFString>.fromOpaque(ptr).takeUnretainedValue(),kTISTypeKeyboardLayout) {
            // A keyboard layout does not provide an IME conversion session.
        } else { blockers.append(.input_method) }
        let flags: CGEventFlags = [.maskCommand,.maskControl,.maskAlternate,.maskShift,.maskSecondaryFn,.maskAlphaShift]
        let events: [CGEventType] = [.keyDown,.keyUp,.flagsChanged,.leftMouseDown,.rightMouseDown,
                                     .otherMouseDown,.leftMouseDragged,.scrollWheel,.mouseMoved]
        if !CGEventSource.flagsState(.combinedSessionState).intersection(flags).isEmpty ||
           CGEventSource.buttonState(.combinedSessionState,button:.left) ||
           CGEventSource.buttonState(.combinedSessionState,button:.right) ||
           events.contains(where: { CGEventSource.secondsSinceLastEventType(.combinedSessionState,eventType:$0) <= 1 })
        { blockers.append(.user_active) }
        return blockers
    }

    // Return is a separately selected transport. Never activate an app or move focus here.
    func prepareReturn(_ ui: Launcher<Item>, request: String, process: ProcessStamp) throws -> () -> Void {
        let pid = ui.target.pid
        let app = application(pid)
        let field = ui.target.field
        guard pid > 0, let running = NSRunningApplication(processIdentifier: pid),
              try processStamp(pid) == process,
              let source = CGEventSource(stateID: .privateState),
              let down = CGEvent(keyboardEventSource:source,virtualKey:CGKeyCode(kVK_Return),keyDown:true),
              let up = CGEvent(keyboardEventSource:source,virtualKey:CGKeyCode(kVK_Return),keyDown:false)
        else { throw Failure.process_changed }
        down.flags = []
        up.flags = []
        var caret = CFRange()
        guard let raw = attribute(field,kAXSelectedTextRangeAttribute),
              CFGetTypeID(raw) == AXValueGetTypeID(),
              AXValueGetValue(raw as! AXValue,.cfRange,&caret),
              caret.location == request.utf16.count, caret.length == 0
        else { throw Failure.caret_not_at_end }
        var ranges: CFTypeRef?
        switch AXUIElementCopyAttributeValue(field,kAXSelectedTextRangesAttribute as CFString,&ranges) {
        case .attributeUnsupported: break
        case .success:
            var single = CFRange()
            guard let array = ranges as? [CFTypeRef], array.count == 1,
                  CFGetTypeID(array[0]) == AXValueGetTypeID(),
                  AXValueGetValue(array[0] as! AXValue,.cfRange,&single),
                  single.location == caret.location, single.length == 0 else { throw Failure.caret_not_at_end }
        default: throw Failure.caret_not_at_end
        }
        var blockers = inputBlockers()
        guard try signedPID() == pid, !running.isTerminated, visible(pid),
              element(app,kAXFocusedWindowAttribute) == ui.target.window,
              element(app,kAXFocusedUIElementAttribute) == field,
              flag(field,kAXFocusedAttribute) == true
        else { throw Failure.keyboard_focus }
        if !frontmost(pid) || systemFocus() != field { blockers.append(.keyboard_focus) }
        guard blockers.isEmpty else { throw ReturnBlocked(reasons:blockers) }
        try validateField(self,ui,request)
        return {
            down.postToPid(pid)
            up.postToPid(pid)
        }
    }
}

// No lock file or saved state. Keep this descriptor until this one-shot process exits.
func lockExecutable() throws {
    guard let path = Bundle.main.executableURL?.path,
          open(path, O_RDONLY | O_NONBLOCK | O_EXLOCK | O_CLOEXEC) >= 0 else { throw Failure.busy }
}
