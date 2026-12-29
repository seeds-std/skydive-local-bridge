import ApplicationServices
import Foundation

enum Failure: String, Error {
    case usage, invalid_input, no_accessibility, not_running, multiple_instances
    case unverified_app, not_frontmost, wrong_target, not_writable, unreadable
    case not_empty, target_changed, busy, write_uncertain, reply_unsupported
    case store_unavailable, unsupported_schema, store_changed, ambiguous, unsupported_record
    case ticket_error, duplicate_id, unknown_id, other_request, invalid_reply, send_unavailable, release_refused
    case launcher_windows, launcher_role, launcher_title, launcher_hierarchy, launcher_group
    case launcher_scroll, launcher_editor, editor_window, editor_description, editor_placeholder, editor_disabled
    case launcher_unknown, launcher_layout, launcher_progress, launcher_unreadable, launcher_other_input
    case keyboard_focus, input_method, user_active, caret_not_at_end, competing_window, process_changed
    case session_unavailable, activation_failed, handoff_required, handoff_invalid
    case other_dialog, modal_window, unknown_window, other_controls
    case empty_system_panel, system_panel_with_controls, system_panel_unknown
    case panel_changed, action_changed, route_changed, scrollbar_changed, layout_unstable

    var exitCode: Int32 {
        switch self {
        case .usage, .invalid_input: 2
        case .no_accessibility: 3
        case .not_running, .multiple_instances, .unverified_app: 4
        case .write_uncertain: 6
        case .reply_unsupported: 7
        case .store_unavailable, .unsupported_schema, .store_changed, .ambiguous, .unsupported_record,
             .ticket_error, .duplicate_id, .unknown_id, .other_request, .invalid_reply, .release_refused,
             .handoff_required, .handoff_invalid: 8
        default: 5
        }
    }
}

// No AX objects, free-form labels, field values or per-element identifiers.
struct LayoutInfo: Encodable {
    enum Cause: String, Encodable {
        case target, panel, button, route, scrollbar, references, readiness, content, focus, database
        case enabled, enabledUnknown, focusUnknown, focusable, editable, linkedControl
        case action, childrenOrUnreadable, readFailure, structure
    }
    var before: [String:Int]?
    var after: [String:Int] = [:]
    var partial = true
    var role: String?
    var causes: [Cause] = []
}

struct Report: Encodable {
    let ok: Bool
    let code: String
    let retry = false
    var accessibility: Bool?
    var bytes: Int?
    var text: String?
    var id: String?
    var sendAttempted: Bool?
    var accepted: Bool?
    var completed: Bool?
    var source: String?
    var pendingID: String?
    var blockers: [String]?
    var layout: LayoutInfo?

    static func error(_ reason: Failure) -> Report {
        Report(ok: false, code: reason.rawValue)
    }
}

// One UTF-8 line. Remove only a single terminating LF or CRLF.
func message(_ data: Data) throws -> String {
    var bytes = data
    if bytes.last == 10 {
        bytes.removeLast()
        if bytes.last == 13 { bytes.removeLast() }
    }
    guard bytes.count <= 1024, let s = String(data: bytes, encoding: .utf8),
          !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
          s.unicodeScalars.allSatisfy({
              !CharacterSet.controlCharacters.contains($0) && !CharacterSet.newlines.contains($0)
          }) else { throw Failure.invalid_input }
    return s
}

protocol Desktop {
    associatedtype Item: Equatable
    var trusted: Bool { get }
    func signedPID() throws -> pid_t
    func frontmost(_ pid: pid_t) -> Bool
    func application(_ pid: pid_t) -> Item
    func owns(_ pid: pid_t, _ item: Item) -> Bool
    func element(_ item: Item, _ name: String) -> Item?
    func text(_ item: Item, _ name: String) -> String?
    func flag(_ item: Item, _ name: String) -> Bool?
    func writable(_ item: Item) -> Bool
    func characterCount(_ item: Item) -> Int?
    func setValue(_ item: Item, _ value: String) -> Bool
}

struct Target<Item: Equatable>: Equatable {
    let pid: pid_t
    let window: Item
    let field: Item
}

// Follow the user's focus only. Never search other windows or read an arbitrary field's value.
func target<D: Desktop>(_ d: D) throws -> Target<D.Item> {
    guard d.trusted else { throw Failure.no_accessibility }
    let pid = try d.signedPID()
    guard d.frontmost(pid) else { throw Failure.not_frontmost }
    let app = d.application(pid)
    guard d.owns(pid, app), d.flag(app, kAXFrontmostAttribute) == true,
          let w = d.element(app, kAXFocusedWindowAttribute), d.owns(pid, w),
          d.text(w, kAXRoleAttribute) == kAXWindowRole,
          d.text(w, kAXSubroleAttribute) == kAXSystemDialogSubrole,
          d.text(w, kAXTitleAttribute) == "Skydive Launcher",
          let f = d.element(app, kAXFocusedUIElementAttribute), d.owns(pid, f),
          d.element(f, kAXWindowAttribute) == w,
          d.text(f, kAXRoleAttribute) == kAXTextAreaRole,
          d.text(f, kAXDescriptionAttribute) == "Instructions",
          d.text(f, kAXPlaceholderValueAttribute) == "Control computer",
          let scroll = d.element(f, kAXParentAttribute), d.owns(pid, scroll),
          d.text(scroll, kAXRoleAttribute) == kAXScrollAreaRole,
          let group = d.element(scroll, kAXParentAttribute), d.owns(pid, group),
          d.text(group, kAXRoleAttribute) == kAXGroupRole,
          d.element(group, kAXParentAttribute) == w,
          d.flag(f, kAXEnabledAttribute) == true,
          d.flag(f, kAXFocusedAttribute) == true else { throw Failure.wrong_target }
    guard d.writable(f) else { throw Failure.not_writable }
    return Target(pid: pid, window: w, field: f)
}

func requireEmpty<D: Desktop>(_ d: D, _ t: Target<D.Item>) throws {
    guard d.frontmost(t.pid), d.flag(t.field, kAXFocusedAttribute) == true
    else { throw Failure.target_changed }
    // Reject known nonempty editors before requesting their contents.
    guard let count = d.characterCount(t.field), count >= 0 else { throw Failure.unreadable }
    guard count == 0 else { throw Failure.not_empty }
    guard let value = d.text(t.field, kAXValueAttribute) else { throw Failure.unreadable }
    guard value.isEmpty else { throw Failure.not_empty }
}

func run<D: Desktop>(_ args: [String], _ d: D, read: () throws -> Data,
                     lock: () throws -> Void, delay: () -> Void) -> (Report, Int32) {
    do {
        switch args {
        case ["status"]:
            let trusted = d.trusted
            do { _ = try d.signedPID() }
            catch let failure as Failure {
                var report = Report.error(failure)
                report.accessibility = trusted
                return (report, failure.exitCode)
            }
            if !trusted { return (Report(ok: false, code: "no_accessibility", accessibility: false), 3) }
            return (Report(ok: true, code: "verified_app", accessibility: true), 0)
        case ["preview"], ["preview", "--show-text"]:
            let s = try message(read())
            return (Report(ok: true, code: "preview", bytes: s.utf8.count,
                           text: args.count == 2 ? s : nil), 0)
        case ["check"], ["check", "--after-5s"], ["draft"], ["draft", "--after-5s"]:
            let s = args.first == "draft" ? try message(read()) : nil
            guard d.trusted else { throw Failure.no_accessibility }
            if s != nil { try lock() }
            if args.count == 2 { delay() }
            let t = try target(d)
            try requireEmpty(d, t)
            guard let s else { return (Report(ok: true, code: "empty_target"), 0) }
            guard try target(d) == t else { throw Failure.target_changed }
            try requireEmpty(d, t)
            // AX has no compare-and-set. From here on, every failure means unknown outcome.
            guard d.setValue(t.field, s),
                  (try? target(d)) == t,
                  let actual = d.text(t.field, kAXValueAttribute),
                  actual.utf8.elementsEqual(s.utf8) else { throw Failure.write_uncertain }
            return (Report(ok: true, code: "draft_verified", bytes: s.utf8.count), 0)
        case ["reply"]: throw Failure.reply_unsupported
        default: throw Failure.usage
        }
    } catch {
        let f = error as? Failure ?? .invalid_input
        return (.error(f), f.exitCode)
    }
}
