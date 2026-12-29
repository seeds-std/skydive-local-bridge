#if EDIT_PROBE
import AppKit
import ApplicationServices

// Separate diagnostic build only. The normal executable has no path to edit a nonempty field.
enum ProbeStop: String, Error {
    case process_continuity, focus_changed, user_active, selection_unavailable, caret_not_at_end
    case unsupported_edit, append_uncertain, selection_changed, removal_uncertain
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
            guard mac.text(field,kAXSelectedTextAttribute) == " " else { throw ProbeStop.selection_changed }
        }
        let events: [CGEventType] = [.keyDown,.keyUp,.leftMouseDown,.rightMouseDown,.otherMouseDown,
                                     .leftMouseDragged,.scrollWheel,.mouseMoved]
        guard events.allSatisfy({ CGEventSource.secondsSinceLastEventType(.combinedSessionState,eventType:$0) > 1 })
        else { throw ProbeStop.user_active }
        return ui
    }

    let text = kAXSelectedTextAttribute as CFString
    let selection = kAXSelectedTextRangeAttribute as CFString
    for key in [text,selection] {
        var writable = DarwinBoolean(false)
        guard AXUIElementIsAttributeSettable(field,key,&writable) == .success, writable.boolValue
        else { throw ProbeStop.unsupported_edit }
    }
    let ui = try verify(request,location:length,count:0)
    if checkOnly {
        guard ui == initial && ui.sendEnabled else { throw Failure.target_changed }
        return
    }
    if ui.sendEnabled { return }
    guard ui == initial else { throw Failure.target_changed }
    guard AXUIElementSetAttributeValue(field,text," " as CFString) == .success else { throw ProbeStop.append_uncertain }
    let padded = request + " "
    _ = try verify(padded,location:length+1,count:0)
    var last = CFRange(location:length,length:1)
    guard let range = AXValueCreate(.cfRange,&last),
          AXUIElementSetAttributeValue(field,selection,range) == .success else { throw ProbeStop.selection_changed }
    _ = try verify(padded,location:length,count:1)
    guard AXUIElementSetAttributeValue(field,text,"" as CFString) == .success else { throw ProbeStop.removal_uncertain }
    _ = try verify(request,location:length,count:0)
}
#endif
