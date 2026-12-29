import AppKit
import ApplicationServices

protocol Controls: Desktop {
    func children(_ item: Item, _ name: String) -> [Item]?
    func visible(_ pid: pid_t) -> Bool
    func press(_ button: Item) -> Bool
    func settle()
}

extension Mac: Controls {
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

struct Launcher<Item: Equatable>: Equatable {
    let target: Target<Item>
    let group: Item
    let button: Item
}

// AXValue and AXPress address these objects directly, independent of keyboard focus.
// Accept only the single known launcher hierarchy. No global search, activation or keystrokes.
func launcher<D: Controls>(_ d: D, pid: pid_t, filled: Bool) throws -> Launcher<D.Item> {
    guard d.trusted else { throw Failure.no_accessibility }
    guard try d.signedPID() == pid, d.visible(pid) else { throw Failure.target_changed }
    let app = d.application(pid)
    guard d.owns(pid, app), let windows = d.children(app, kAXWindowsAttribute),
          windows.count == 1, let w = windows.first, d.owns(pid,w),
          d.text(w,kAXRoleAttribute) == kAXWindowRole,
          d.text(w,kAXSubroleAttribute) == kAXSystemDialogSubrole,
          d.text(w,kAXTitleAttribute) == "Skydive Launcher",
          d.flag(w,kAXMinimizedAttribute) != true else { throw Failure.wrong_target }

    func nodes(_ parent: D.Item) throws -> [D.Item] {
        guard let nodes = d.children(parent,kAXChildrenAttribute), nodes.count <= 16,
              nodes.allSatisfy({ d.owns(pid,$0) && d.element($0,kAXParentAttribute) == parent })
        else { throw Failure.wrong_target }
        return nodes
    }
    func one(_ list: [D.Item], _ role: String) throws -> D.Item {
        let hits = list.filter { d.text($0,kAXRoleAttribute) == role }
        guard hits.count == 1, let hit = hits.first else { throw Failure.wrong_target }
        return hit
    }
    let group = try one(nodes(w), kAXGroupRole)
    let contents = try nodes(group)
    let scroll = try one(contents,kAXScrollAreaRole)
    let field = try one(nodes(scroll),kAXTextAreaRole)
    guard d.element(field,kAXWindowAttribute) == w,
          d.text(field,kAXDescriptionAttribute) == "Instructions",
          d.text(field,kAXPlaceholderValueAttribute) == "Control computer",
          d.flag(field,kAXEnabledAttribute) == true, d.writable(field)
    else { throw Failure.wrong_target }

    var action: D.Item?
    for item in contents {
        switch d.text(item,kAXRoleAttribute) {
        case kAXScrollAreaRole, kAXStaticTextRole: continue
        case kAXButtonRole:
            let labels = [kAXTitleAttribute,kAXDescriptionAttribute].compactMap { d.text(item,$0) }
                .filter { !$0.isEmpty }
            guard let label = labels.first, labels.allSatisfy({ $0 == label }),
                  d.element(item,kAXWindowAttribute) == w else { throw Failure.send_unavailable }
            if label == "Stop Skydive" { continue } // Launcher close control, never pressed.
            guard label == (filled ? "Send" : "Speak to Skydive"), action == nil,
                  !filled || d.flag(item,kAXEnabledAttribute) == true
            else { throw Failure.send_unavailable }
            action = item
        default: throw Failure.wrong_target
        }
    }
    guard let button = action else { throw Failure.send_unavailable }
    return Launcher(target: Target(pid: pid,window: w,field: field), group: group, button: button)
}

func validateField<D: Controls>(_ d: D, _ ui: Launcher<D.Item>, _ expected: String) throws {
    let field = ui.target.field
    guard let count = d.characterCount(field) else { throw Failure.unreadable }
    if expected.isEmpty && count != 0 { throw Failure.not_empty }
    guard count == expected.utf16.count, let value = d.text(field,kAXValueAttribute),
          value.utf8.elementsEqual(expected.utf8) else { throw Failure.target_changed }
}
