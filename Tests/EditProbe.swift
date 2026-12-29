#if EDIT_PROBE
import AppKit
import ApplicationServices
import Carbon.HIToolbox

// Separate diagnostic build only. The normal executable has no path to edit a nonempty field.
enum ProbeStop: String, Error {
    case process_continuity, focus_changed, user_active, selection_unavailable, caret_not_at_end
    case unsupported_edit, selection_changed, edit_unconfirmed
}

func verifyAndEdit(_ mac: Mac, _ initial: Launcher<Mac.Item>, _ request: String, _ ticket: Ticket,
                   checkOnly: Bool = false) throws {
    let pid = initial.target.pid
    let field = initial.target.field
    let app = mac.application(pid)
    let length = request.utf16.count
    guard let folder = Bundle.main.executableURL?.deletingLastPathComponent(),
          let created = try? folder.appendingPathComponent("bridge-receipts/tickets.json")
            .resourceValues(forKeys: [.creationDateKey]).creationDate,
          let launch = NSRunningApplication(processIdentifier: pid)?.launchDate, launch < created,
          digest(request) == ticket.hash, request.hasPrefix(ticket.tag) else { throw ProbeStop.process_continuity }

    func verify(_ expected: String, location: Int, count: Int) throws -> Launcher<Mac.Item> {
        guard try Store.current().baseline(excluding: ticket.id) == ticket.base else { throw Failure.store_changed }
        let ui = try launcher(mac,pid:pid,filled:true,waiting:true)
        guard ui.group == initial.group, ui.target == initial.target,
              mac.flag(field,kAXFocusedAttribute) == true,
              mac.element(app,kAXFocusedUIElementAttribute) == field,
              mac.element(app,kAXFocusedWindowAttribute) == initial.target.window
        else { throw ProbeStop.focus_changed }
        try validateField(mac,ui,expected)
        var range = CFRange()
        guard let raw = mac.attribute(field,kAXSelectedTextRangeAttribute),
              CFGetTypeID(raw) == AXValueGetTypeID(),
              AXValueGetValue(raw as! AXValue,.cfRange,&range)
        else { throw ProbeStop.selection_unavailable }
        guard range.location == location, range.length == count else {
            throw expected == request ? ProbeStop.caret_not_at_end : ProbeStop.selection_changed
        }
        if let ranges = mac.attribute(field,kAXSelectedTextRangesAttribute) {
            guard let array = ranges as? [CFTypeRef], array.count == 1 else { throw ProbeStop.selection_changed }
        }
        if count > 0 {
            let selected = expected == request ? "." : " "
            guard mac.text(field,kAXSelectedTextAttribute) == selected else { throw ProbeStop.selection_changed }
        }
        let events: [CGEventType] = [.keyDown,.keyUp,.leftMouseDown,.rightMouseDown,.otherMouseDown,
                                     .leftMouseDragged,.scrollWheel,.mouseMoved]
        guard CGEventSource.flagsState(.hidSystemState).intersection([.maskCommand,.maskControl,.maskAlternate,.maskShift,.maskSecondaryFn]).isEmpty,
              !CGEventSource.buttonState(.hidSystemState,button:.left),
              !CGEventSource.buttonState(.hidSystemState,button:.right),
              events.allSatisfy({ CGEventSource.secondsSinceLastEventType(.hidSystemState,eventType:$0) > 1 })
        else { throw ProbeStop.user_active }
        return ui
    }

    let selection = kAXSelectedTextRangeAttribute as CFString
    let ui = try verify(request,location:length,count:0)
    if checkOnly {
        guard ui == initial && ui.sendEnabled else { throw Failure.target_changed }
        return
    }
    if ui.sendEnabled { return }
    var writable = DarwinBoolean(false)
#if SPACE_PROBE
    let key = CGKeyCode(kVK_Space)
    var character = UniChar(32)
    let text = kAXSelectedTextAttribute as CFString
    guard AXUIElementIsAttributeSettable(field,text,&writable) == .success, writable.boolValue
    else { throw ProbeStop.unsupported_edit }
#else
    let key = CGKeyCode(kVK_ANSI_Period)
    var character = UniChar(46)
#endif
    guard ui == initial, request.hasSuffix("."), pid > 0,
          AXUIElementIsAttributeSettable(field,selection,&writable) == .success, writable.boolValue,
          let source = CGEventSource(stateID:.privateState),
          let down = CGEvent(keyboardEventSource:source,virtualKey:key,keyDown:true),
          let up = CGEvent(keyboardEventSource:source,virtualKey:key,keyDown:false)
    else { throw ProbeStop.unsupported_edit }
    for event in [down,up] {
        event.flags = []
        event.keyboardSetUnicodeString(stringLength:1,unicodeString:&character)
    }
#if SPACE_PROBE
    guard try verify(request,location:length,count:0) == ui else { throw Failure.target_changed }
#else
    var last = CFRange(location:length-1,length:1)
    guard let range = AXValueCreate(.cfRange,&last),
          AXUIElementSetAttributeValue(field,selection,range) == .success else { throw ProbeStop.selection_changed }
    guard try verify(request,location:length-1,count:1) == ui else { throw Failure.target_changed }
#endif
    // A single editing character to the verified PID. No global event or submission key.
    down.postToPid(pid)
    up.postToPid(pid)
    mac.settle()
#if SPACE_PROBE
    let padded = request + " "
    let after = try verify(padded,location:length+1,count:0)
    var last = CFRange(location:length,length:1)
    guard let range = AXValueCreate(.cfRange,&last),
          AXUIElementSetAttributeValue(field,selection,range) == .success,
          try verify(padded,location:length,count:1) == after else { throw ProbeStop.selection_changed }
    guard AXUIElementSetAttributeValue(field,text,"" as CFString) == .success else { throw ProbeStop.edit_unconfirmed }
#endif
    _ = try verify(request,location:length,count:0)
}
#endif
