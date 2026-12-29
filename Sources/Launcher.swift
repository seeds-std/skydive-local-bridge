import AppKit
import ApplicationServices

// Absence of an optional AX relation is different from a failed read.
enum AXFact: Equatable {
    case flag(Bool), unsupported, noValue, present, otherTitle, hostingView, failed

    static func subrole(_ value: CFTypeRef) -> AXFact {
        guard CFGetTypeID(value) == CFStringGetTypeID(), let text = value as? String,
              text.utf8.elementsEqual("AXHostingView".utf8) else { return .present }
        return .hostingView
    }
}

enum FocusRead<Item> {
    case focused(Item), cannotComplete, unavailable
}

protocol Controls: Desktop {
    func children(_ item: Item, _ name: String) -> [Item]?
    func editorEnabled(_ item: Item) -> Bool
    func inert(_ item: Item) -> Bool
    func focus(_ field: Item) -> Bool
    func insert(_ field: Item, _ value: String) -> Bool
    func visible(_ pid: pid_t) -> Bool
    func press(_ button: Item) -> Bool
    func processStamp(_ pid: pid_t) throws -> ProcessStamp
    func readFocus() -> FocusRead<Item>
    func inputBlockers() -> [Failure]
    func actions(_ item: Item) -> [String]?
    func fact(_ item: Item, _ name: String) -> AXFact
    func settableFact(_ item: Item, _ name: String) -> AXFact
    func prepareReturn(_ ui: Launcher<Item>, request: String, process: ProcessStamp) throws -> () -> Void
    func settle()
}

extension Controls {
    func systemFocus() -> Item? {
        guard case let .focused(item) = readFocus() else { return nil }
        return item
    }
}

extension Mac: Controls {
    func readFocus() -> FocusRead<Item> {
        var value: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(AXUIElementCreateSystemWide(),
                                                  kAXFocusedUIElementAttribute as CFString,&value)
        if status == .cannotComplete { return .cannotComplete }
        guard status == .success, let value, CFGetTypeID(value) == AXUIElementGetTypeID()
        else { return .unavailable }
        return .focused(value as! AXUIElement)
    }

    func actions(_ item: Item) -> [String]? {
        var list: CFArray?
        guard AXUIElementCopyActionNames(item,&list) == .success else { return nil }
        return list as? [String]
    }

    func fact(_ item: Item, _ name: String) -> AXFact {
        var value: CFTypeRef?
        switch AXUIElementCopyAttributeValue(item,name as CFString,&value) {
        case .attributeUnsupported: return .unsupported
        case .noValue: return .noValue
        case .success:
            guard let value else { return .failed }
            if name == kAXSubroleAttribute { return .subrole(value) }
            if CFGetTypeID(value) == CFBooleanGetTypeID(), let flag = value as? Bool { return .flag(flag) }
            if name == kAXTitleAttribute, let title = value as? String, title != "Skydive Launcher" {
                return .otherTitle
            }
            return .present
        default: return .failed
        }
    }

    func settableFact(_ item: Item, _ name: String) -> AXFact {
        var result = DarwinBoolean(false)
        switch AXUIElementIsAttributeSettable(item,name as CFString,&result) {
        case .attributeUnsupported: return .unsupported
        case .success: return .flag(result.boolValue)
        default: return .failed
        }
    }

    func focus(_ field: Item) -> Bool {
        if flag(field,kAXFocusedAttribute) == true { return true }
        guard AXUIElementSetAttributeValue(field,kAXFocusedAttribute as CFString,kCFBooleanTrue) == .success
        else { return false }
        Thread.sleep(forTimeInterval: 0.15)
        return flag(field,kAXFocusedAttribute) == true
    }

    func insert(_ field: Item, _ value: String) -> Bool {
        var settable = DarwinBoolean(false)
        let key = kAXSelectedTextAttribute as CFString
        let status = AXUIElementIsAttributeSettable(field,key,&settable)
        if status == .success && settable.boolValue {
            return AXUIElementSetAttributeValue(field,key,value as CFString) == .success
        }
        guard status == .success || status == .attributeUnsupported else { return false }
        return setValue(field,value)
    }

    func inert(_ item: Item) -> Bool {
        var actions: CFArray?
        guard AXUIElementCopyActionNames(item, &actions) == .success,
              let actions, CFArrayGetCount(actions) == 0, !writable(item) else { return false }
        var count = 0
        let status = AXUIElementGetAttributeValueCount(item,kAXChildrenAttribute as CFString,&count)
        return status == .attributeUnsupported || (status == .success && count == 0)
    }

    func editorEnabled(_ item: Item) -> Bool {
        // Some NSTextView editors expose settable AXValue but no AXEnabled.
        // An explicitly disabled editor or an AX transport failure is never acceptable.
        var value: CFTypeRef?
        switch AXUIElementCopyAttributeValue(item, kAXEnabledAttribute as CFString, &value) {
        case .attributeUnsupported: return writable(item)
        case .success:
            guard let value, CFGetTypeID(value) == CFBooleanGetTypeID() else { return false }
            return value as? Bool == true
        default: return false
        }
    }

    func children(_ item: Item, _ name: String) -> [Item]? {
        guard let values = attribute(item, name) as? [CFTypeRef], values.count <= 24,
              values.allSatisfy({ CFGetTypeID($0) == AXUIElementGetTypeID() }) else { return nil }
        return values.map { $0 as! AXUIElement }
    }

    func visible(_ pid: pid_t) -> Bool {
        guard let app = NSRunningApplication(processIdentifier: pid) else { return false }
        return !app.isTerminated && !app.isHidden && app.bundleIdentifier == Self.bundle
    }

    func press(_ button: Item) -> Bool {
        AXUIElementPerformAction(button, kAXPressAction as CFString) == .success
    }

    func settle() { Thread.sleep(forTimeInterval: 0.25) }
}

struct AuxiliaryPanel<Item: Equatable>: Equatable {
    let window, group: Item
    let groupSubrole: AXFact
}

struct Launcher<Item: Equatable>: Equatable {
    let target: Target<Item>
    let group: Item
    let button: Item
    let sendEnabled: Bool
    let panel: AuxiliaryPanel<Item>?
    let hierarchy: [[Item]]
}

// Only the observed non-input wrapper is eligible. Never perform its AXRaise action.
private func auxiliary<D: Controls>(_ d: D, _ app: D.Item, _ pid: pid_t,
                                    _ window: D.Item) throws -> AuxiliaryPanel<D.Item> {
    let absent: [AXFact] = [.unsupported,.noValue]
    let inactive: [AXFact] = [.unsupported,.flag(false)]
    guard d.owns(pid,window), d.element(window,kAXParentAttribute) == app,
          d.text(window,kAXRoleAttribute) == kAXWindowRole,
          d.text(window,kAXSubroleAttribute) == kAXSystemDialogSubrole,
          (absent + [.otherTitle]).contains(d.fact(window,kAXTitleAttribute)),
          d.fact(window,kAXModalAttribute) == .flag(false),
          d.fact(window,kAXMainAttribute) == .flag(false),
          d.actions(window) == [kAXRaiseAction],
          d.settableFact(window,kAXValueAttribute) == .unsupported,
          let children = d.children(window,kAXChildrenAttribute), children.count == 1,
          let group = children.first, group != window, d.owns(pid,group),
          d.element(group,kAXParentAttribute) == window, d.element(group,kAXWindowAttribute) == window,
          d.text(group,kAXRoleAttribute) == kAXGroupRole else { throw Failure.system_panel_unknown }
    let subrole = d.fact(group,kAXSubroleAttribute)
    guard (absent + [.hostingView]).contains(subrole),
          inactive.contains(d.fact(group,kAXModalAttribute)),
          inactive.contains(d.fact(group,kAXMainAttribute)),
          d.children(group,kAXChildrenAttribute) == [], d.actions(group) == [],
          d.settableFact(group,kAXValueAttribute) == .flag(false)
    else { throw Failure.system_panel_unknown }
    // Sheets and any other descendants fail the exact two-node tree above.
    // Reject linked controls too, including ones not in AXChildren.
    for node in [window,group] {
        guard d.fact(node,kAXFocusedAttribute) == .flag(false),
              d.settableFact(node,kAXFocusedAttribute) == .flag(false),
              inactive.contains(d.fact(node,kAXEnabledAttribute)),
              inactive.contains(d.settableFact(node,kAXSelectedTextAttribute)),
              inactive.contains(d.settableFact(node,kAXSelectedTextRangeAttribute))
        else { throw Failure.system_panel_unknown }
        for name in [kAXDefaultButtonAttribute,kAXCancelButtonAttribute,kAXFocusedUIElementAttribute,
                     kAXCloseButtonAttribute,kAXZoomButtonAttribute,kAXMinimizeButtonAttribute,
                     kAXToolbarButtonAttribute,kAXFullScreenButtonAttribute] {
            guard absent.contains(d.fact(node,name)) else { throw Failure.system_panel_with_controls }
        }
    }
    return AuxiliaryPanel(window:window,group:group,groupSubrole:subrole)
}

private func verifyAppFocus<D: Controls>(_ d: D, _ ui: Launcher<D.Item>) throws {
    let target = ui.target
    let app = d.application(target.pid)
    guard d.frontmost(target.pid), d.element(app,kAXFocusedWindowAttribute) == target.window,
          d.element(app,kAXFocusedUIElementAttribute) == target.field,
          d.flag(target.field,kAXFocusedAttribute) == true
    else { throw Failure.keyboard_focus }
}

func verifyKeyboard<D: Controls>(_ d: D, _ ui: Launcher<D.Item>) throws {
    try verifyAppFocus(d,ui)
    guard d.systemFocus() == ui.target.field else { throw Failure.keyboard_focus }
}

// Called once before any mutation. Only the first system-wide read can be
// inconclusive due to AX messaging. Every later observation must be an exact hit.
func initialLauncher<D: Controls>(_ d: D, process: ProcessStamp, requireKeyboard: Bool,
                                  filled: Bool = false, waiting: Bool = false,
                                  now: () -> Double = { ProcessInfo.processInfo.systemUptime },
                                  pause: () -> Void = { Thread.sleep(forTimeInterval:0.05) }) throws -> Launcher<D.Item> {
    let ui = try inspectLauncher(d,pid:process.pid,filled:filled,waiting:waiting)
    guard requireKeyboard || ui.panel != nil else { return ui }
    let deadline = now() + 0.75
    var hits = 0
    for index in 0..<3 {
        if index > 0 {
            pause()
            guard now() <= deadline,
                  try inspectLauncher(d,pid:process.pid,filled:filled,waiting:waiting) == ui
            else { throw Failure.target_changed }
        }
        guard try d.processStamp(process.pid) == process else { throw Failure.process_changed }
        try verifyAppFocus(d,ui)
        guard !d.inputBlockers().contains(.user_active) else { throw Failure.user_active }
        switch d.readFocus() {
        case .focused(let item) where item == ui.target.field: hits += 1
        case .cannotComplete where index == 0: break
        default: throw Failure.keyboard_focus
        }
        guard now() <= deadline else { throw Failure.keyboard_focus }
        if hits == 2 {
            try verifyAppFocus(d,ui)
            guard !d.inputBlockers().contains(.user_active) else { throw Failure.user_active }
            guard try d.processStamp(process.pid) == process, now() <= deadline else { throw Failure.target_changed }
            return ui
        }
    }
    throw Failure.keyboard_focus
}

// All checks after the initial observation are single-shot, even for -25204.
func launcher<D: Controls>(_ d: D, pid: pid_t, filled: Bool, waiting: Bool = false) throws -> Launcher<D.Item> {
    let ui = try inspectLauncher(d,pid:pid,filled:filled,waiting:waiting)
    if ui.panel != nil { try verifyKeyboard(d,ui) }
    return ui
}

// AXValue and AXPress address these objects directly, independent of keyboard focus.
// Accept only the single known launcher hierarchy. No global search, activation or keystrokes.
private func inspectLauncher<D: Controls>(_ d: D, pid: pid_t, filled: Bool, waiting: Bool) throws -> Launcher<D.Item> {
    guard d.trusted else { throw Failure.no_accessibility }
    guard try d.signedPID() == pid, d.visible(pid) else { throw Failure.target_changed }
    let app = d.application(pid)
    guard d.owns(pid, app), let windows = d.children(app, kAXWindowsAttribute),
          !windows.isEmpty, windows.allSatisfy({ d.owns(pid,$0) }) else { throw Failure.launcher_windows }
    let candidates = windows.filter {
        d.text($0,kAXSubroleAttribute) == kAXSystemDialogSubrole &&
        d.text($0,kAXTitleAttribute) == "Skydive Launcher"
    }
    guard candidates.count == 1, let w = candidates.first else { throw Failure.launcher_title }
    if windows.count > 1 {
        guard d.element(app,kAXFocusedWindowAttribute) == w else { throw Failure.launcher_windows }
    }
    guard d.text(w,kAXRoleAttribute) == kAXWindowRole,
          d.text(w,kAXSubroleAttribute) == kAXSystemDialogSubrole else { throw Failure.launcher_role }
    guard d.text(w,kAXTitleAttribute) == "Skydive Launcher",
          d.flag(w,kAXMinimizedAttribute) != true else { throw Failure.launcher_title }

    var hierarchy: [[D.Item]] = []
    func nodes(_ parent: D.Item) throws -> [D.Item] {
        guard let nodes = d.children(parent,kAXChildrenAttribute), nodes.count <= 16,
              nodes.allSatisfy({ d.owns(pid,$0) && d.element($0,kAXParentAttribute) == parent })
        else { throw Failure.launcher_hierarchy }
        hierarchy.append([parent] + nodes)
        return nodes
    }
    func one(_ list: [D.Item], _ role: String, _ failure: Failure) throws -> D.Item {
        let hits = list.filter { d.text($0,kAXRoleAttribute) == role }
        guard hits.count == 1, let hit = hits.first else { throw failure }
        return hit
    }
    // AX exposes nested layout groups that aren't separate visible controls.
    // Follow groups only and reject duplicate editors or action buttons.
    var remaining = 64
    func controls(_ group: D.Item, depth: Int = 0) throws -> [D.Item] {
        guard depth <= 10 else { throw Failure.launcher_hierarchy }
        let children = try nodes(group)
        remaining -= children.count
        guard remaining >= 0 else { throw Failure.launcher_hierarchy }
        var result: [D.Item] = []
        for child in children {
            if d.text(child,kAXRoleAttribute) == kAXGroupRole {
                result += try controls(child, depth: depth + 1)
            } else {
                result.append(child)
            }
        }
        return result
    }
    var composers: [(D.Item,[D.Item])] = []
    var outside: [D.Item] = []
    for item in try nodes(w) {
        guard d.text(item,kAXRoleAttribute) == kAXGroupRole else {
            outside.append(item)
            continue
        }
        let items = try controls(item)
        if items.contains(where: { d.text($0,kAXRoleAttribute) == kAXScrollAreaRole }) {
            composers.append((item,items))
        } else {
            outside += items
        }
    }
    guard composers.count == 1, let (group,contents) = composers.first else { throw Failure.launcher_group }
    let scroll = try one(contents,kAXScrollAreaRole, .launcher_scroll)
    let scrollContents = try controls(scroll)
    let field = try one(scrollContents,kAXTextAreaRole, .launcher_editor)
    for item in scrollContents where item != field {
        if d.text(item,kAXRoleAttribute) == kAXScrollBarRole {
            for part in try nodes(item) {
                let role = d.text(part,kAXRoleAttribute)
                let arrows = [kAXIncrementArrowSubrole,kAXDecrementArrowSubrole,
                              kAXIncrementPageSubrole,kAXDecrementPageSubrole]
                guard role == kAXValueIndicatorRole ||
                      (role == kAXButtonRole && arrows.contains(d.text(part,kAXSubroleAttribute) ?? ""))
                else { throw Failure.launcher_hierarchy }
            }
        } else {
            outside.append(item)
        }
    }
    // A second editor, action, progress indicator or unknown container elsewhere
    // in the same window invalidates even an otherwise exact composer match.
    for item in outside {
        switch d.text(item,kAXRoleAttribute) {
        case kAXStaticTextRole: continue
        case kAXUnknownRole where d.inert(item): continue
        case kAXProgressIndicatorRole, kAXBusyIndicatorRole: throw Failure.launcher_progress
        case kAXTextAreaRole, kAXTextFieldRole: throw Failure.launcher_other_input
        default: throw Failure.launcher_hierarchy
        }
    }
    guard d.element(field,kAXWindowAttribute) == w else { throw Failure.editor_window }
    guard d.text(field,kAXDescriptionAttribute) == "Instructions" else { throw Failure.editor_description }
    guard d.text(field,kAXPlaceholderValueAttribute) == "Control computer" else { throw Failure.editor_placeholder }
    guard d.editorEnabled(field) else { throw Failure.editor_disabled }
    guard d.writable(field) else { throw Failure.not_writable }

    var action: D.Item?
    var sendEnabled = false
    for item in contents {
        switch d.text(item,kAXRoleAttribute) {
        case kAXScrollAreaRole, kAXStaticTextRole: continue
        case kAXUnknownRole:
            guard d.inert(item) else { throw Failure.launcher_unknown }
        case kAXLayoutAreaRole, kAXLayoutItemRole: throw Failure.launcher_layout
        case kAXProgressIndicatorRole, kAXBusyIndicatorRole: throw Failure.launcher_progress
        case kAXTextAreaRole, kAXTextFieldRole: throw Failure.launcher_other_input
        case nil: throw Failure.launcher_unreadable
        case kAXButtonRole:
            let labels = [kAXTitleAttribute,kAXDescriptionAttribute].compactMap { d.text(item,$0) }
                .filter { !$0.isEmpty }
            guard let label = labels.first, labels.allSatisfy({ $0 == label }),
                  d.element(item,kAXWindowAttribute) == w else { throw Failure.send_unavailable }
            if label == "Stop Skydive" { continue } // Launcher close control, never pressed.
            guard action == nil else { throw Failure.send_unavailable }
            if filled && label == "Send" {
                sendEnabled = d.flag(item,kAXEnabledAttribute) == true
                guard sendEnabled || waiting else { throw Failure.send_unavailable }
            } else {
                guard (!filled || waiting) && label == "Speak to Skydive" else { throw Failure.send_unavailable }
            }
            action = item
        default: throw Failure.wrong_target
        }
    }
    guard let button = action else { throw Failure.send_unavailable }
    guard windows.count <= 2 else { throw Failure.competing_window }
    let panel = try windows.first(where: { $0 != w }).map { try auxiliary(d,app,pid,$0) }
    let ui = Launcher(target: Target(pid: pid,window: w,field: field), group: group,
                      button: button, sendEnabled: sendEnabled,panel:panel,hierarchy:hierarchy)
    return ui
}

func validateField<D: Controls>(_ d: D, _ ui: Launcher<D.Item>, _ expected: String) throws {
    let field = ui.target.field
    guard let count = d.characterCount(field) else { throw Failure.unreadable }
    if expected.isEmpty && count != 0 { throw Failure.not_empty }
    guard count == expected.utf16.count, let value = d.text(field,kAXValueAttribute),
          value.utf8.elementsEqual(expected.utf8) else { throw Failure.target_changed }
}
