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
        if let ranges = attribute(field,kAXSelectedTextRangesAttribute) {
            guard let array = ranges as? [CFTypeRef], array.count == 1 else { throw Failure.caret_not_at_end }
        }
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
        guard try signedPID() == pid, !running.isTerminated, visible(pid),
              element(app,kAXFocusedWindowAttribute) == ui.target.window,
              element(app,kAXFocusedUIElementAttribute) == field,
              flag(field,kAXFocusedAttribute) == true
        else { throw Failure.keyboard_focus }
        if element(AXUIElementCreateSystemWide(),kAXFocusedUIElementAttribute) != field {
            blockers.append(.keyboard_focus)
        }
        guard let windows = children(app,kAXWindowsAttribute), windows.contains(ui.target.window)
        else { throw Failure.launcher_windows }
        // Distinguish empty layout wrappers from real secondary controls for diagnosis.
        // Neither is permission to send through an unrecognized system dialog.
        var budget = 48
        func panelReason(_ parent: Item, depth: Int = 0) -> Failure {
            guard depth < 8, let items = children(parent,kAXChildrenAttribute),
                  items.count <= budget else { return .system_panel_unknown }
            budget -= items.count
            for child in items {
                guard owns(pid,child), element(child,kAXParentAttribute) == parent else { return .system_panel_unknown }
                switch text(child,kAXRoleAttribute) {
                case kAXGroupRole:
                    let reason = panelReason(child,depth:depth+1)
                    if reason != .empty_system_panel { return reason }
                case kAXUnknownRole where inert(child): continue
                case kAXTextAreaRole, kAXTextFieldRole: return .launcher_other_input
                case kAXProgressIndicatorRole,kAXBusyIndicatorRole: return .launcher_progress
                default: return .system_panel_with_controls
                }
            }
            return .empty_system_panel
        }
        for window in windows where window != ui.target.window {
            guard owns(pid,window), text(window,kAXRoleAttribute) == kAXWindowRole,
                  let kind = text(window,kAXSubroleAttribute) else { throw Failure.competing_window }
            guard flag(window,kAXModalAttribute) != true else { throw Failure.modal_window }
            if kind == kAXSystemDialogSubrole {
                blockers.append(panelReason(window))
                continue
            }
            guard kind != kAXDialogSubrole else { throw Failure.other_dialog }
            guard [kAXStandardWindowSubrole,kAXFloatingWindowSubrole,kAXSystemFloatingWindowSubrole].contains(kind)
            else { throw Failure.unknown_window }
            guard let items = children(window,kAXChildrenAttribute), items.isEmpty
            else { throw Failure.other_controls }
        }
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
