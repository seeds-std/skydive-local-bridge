import ApplicationServices
import Foundation
import Security

// No live app or AX calls. IDs: app 1, window 2, group 3, scroll area 4, editor 5.
final class Fake: Controls {
    var trusted = true
    var processFailure: Failure?
    var reportedPID: pid_t = 42
    var active = true
    var front = true
    var foreign: Int?
    var settable = true
    var characters: Int? = 0
    var writeOK = true
    var readback: String?
    var links = [1: [kAXFocusedWindowAttribute: 2, kAXFocusedUIElementAttribute: 5],
                 3: [kAXParentAttribute: 2], 4: [kAXParentAttribute: 3],
                 5: [kAXParentAttribute: 4, kAXWindowAttribute: 2]]
    var labels = [2: [kAXRoleAttribute: kAXWindowRole, kAXSubroleAttribute: kAXSystemDialogSubrole,
                      kAXTitleAttribute: "Skydive Launcher"],
                  3: [kAXRoleAttribute: kAXGroupRole], 4: [kAXRoleAttribute: kAXScrollAreaRole],
                  5: [kAXRoleAttribute: kAXTextAreaRole, kAXDescriptionAttribute: "Instructions",
                      kAXPlaceholderValueAttribute: "Control computer", kAXValueAttribute: ""]]
    var flags = [1: [kAXFrontmostAttribute: true], 5: [kAXEnabledAttribute: true, kAXFocusedAttribute: true]]
    var inspections = 0, reads = 0, writes = 0, locks = 0, waits = 0
    var beforeInspection: ((Fake) -> Void)?
    var afterWrite: ((Fake) -> Void)?
    var send: ((String) -> Void)?
    var presses = 0
    var pressOK = true
    var returnChecks = 0, returns = 0
    var returnGuard: ((Int) throws -> Void)?
    var keyboard: Int? = 5
    var inputFailures: [Failure] = []
    var onInputCheck: ((Fake) -> Void)?
    func inputBlockers() -> [Failure] { onInputCheck?(self); return inputFailures }
    var failedButtonAttribute: String?
    var actionMap: [Int:[String]] = [:]
    var facts: [Int:[String:AXFact]] = [:]
    var setters: [Int:[String:AXFact]] = [:]
    var focusReads = 0
    var focusSequence: [FocusRead<Int>] = []
    var activations = 0, focusRequests = 0, sessionChecks = 0
    var sessionError: Failure?
    var onActivation: ((Fake) throws -> Void)?
    var onSystemAppCheck: ((Fake) -> Void)?
    var systemAppOK = true
    func checkActivationSession(since: Double) throws {
        sessionChecks += 1
        if let sessionError { throw sessionError }
    }
    func requestActivation(_ process: ProcessStamp, since: Double) throws {
        precondition(activations == 0 && focusReads == 0 && writes == 0 && focusRequests == 0)
        precondition(process.pid == 42 && process.launched == launched && sessionChecks >= 2)
        activations += 1
        front = true
        try onActivation?(self)
    }
    func systemAppMatches(_ pid: pid_t) -> Bool {
        onSystemAppCheck?(self)
        return pid == 42 && systemAppOK
    }
    func readFocus() -> FocusRead<Int> {
        focusReads += 1
        if !focusSequence.isEmpty { return focusSequence.removeFirst() }
        return keyboard.map(FocusRead.focused) ?? .unavailable
    }
    func actions(_ item: Int) -> [String]? {
        if let a = actionMap[item] { return a }
        if labels[item]?[kAXRoleAttribute] == kAXGroupRole && links[item]?[kAXWindowAttribute] == nil { return [] }
        if decorative && labels[item]?[kAXRoleAttribute] == kAXUnknownRole { return [] }
        return nil
    }
    func fact(_ item: Int, _ name: String) -> AXFact { facts[item]?[name] ?? .unsupported }
    func settableFact(_ item: Int, _ name: String) -> AXFact { setters[item]?[name] ?? .unsupported }
    func installPanel(window: Int = 90, group: Int = 91) {
        tree[1] = [window,2]
        tree[window] = [group]
        tree[group] = []
        labels[window] = [kAXRoleAttribute:kAXWindowRole, kAXSubroleAttribute:kAXSystemDialogSubrole]
        labels[group] = [kAXRoleAttribute:kAXGroupRole]
        links[window] = [kAXParentAttribute:1]
        links[group] = [kAXParentAttribute:window,kAXWindowAttribute:window]
        actionMap[window] = [kAXRaiseAction]
        actionMap[group] = []
        facts[window] = [kAXModalAttribute:.flag(false),kAXMainAttribute:.flag(false),
                         kAXFocusedAttribute:.flag(false),kAXDefaultButtonAttribute:.noValue]
        facts[group] = [kAXFocusedAttribute:.flag(false)]
        setters[window] = [kAXFocusedAttribute:.flag(false)]
        setters[group] = [kAXFocusedAttribute:.flag(false),kAXValueAttribute:.flag(false)]
    }
    var launched = Date(timeIntervalSince1970: 1_800_000_000.125)
    func processStamp(_ pid: pid_t) throws -> ProcessStamp {
        ProcessStamp(pid: pid, launched: launched)
    }
    func prepareReturn(_ ui: Launcher<Int>, request: String, process: ProcessStamp) throws -> () -> Void {
        guard try processStamp(ui.target.pid) == process else { throw Failure.process_changed }
        returnChecks += 1
        try returnGuard?(returnChecks)
        if activations > 0 && systemFocus() != ui.target.field { throw Failure.keyboard_focus }
        return {
            precondition(ui.target.pid == 42 && ui.target.field == 5 && self.returns == 0)
            self.returns += 1
            self.send?(request)
        }
    }
    var tree = [1:[2], 2:[3], 3:[4,7,8], 4:[5]]
    init() {
        links[7] = [kAXWindowAttribute: 2,kAXParentAttribute: 3]
        links[8] = links[7]
        labels[7] = [kAXRoleAttribute:kAXButtonRole,kAXDescriptionAttribute:"Speak to Skydive"]
        labels[8] = [kAXRoleAttribute:kAXButtonRole,kAXDescriptionAttribute:"Stop Skydive"]
        flags[7] = [kAXEnabledAttribute:true]
    }
    func children(_ item: Int, _ name: String) -> [Int]? { tree[item] }
    func visible(_ pid: pid_t) -> Bool { active }
    var decorative = false
    func leaf(_ item: Int) -> Bool { tree[item]?.isEmpty ?? true }
    func confirmedEmpty(_ item: Int) -> Bool { tree[item] == [] }
    func buttonText(_ item: Int, _ name: String) throws -> String? {
        if failedButtonAttribute == name { throw Failure.send_unavailable }
        return text(item,name)
    }
    func editorEnabled(_ item: Int) -> Bool { flag(item,kAXEnabledAttribute) == true }
    var observations = 0
    func settle() { observations += 1; afterWrite?(self) }
    func focus(_ field: Int) -> Bool { focusRequests += 1; return field == 5 }
    func insert(_ field: Int, _ value: String) -> Bool { setValue(field,value) }
    func press(_ button: Int) -> Bool {
        precondition(button == 7 && presses == 0)
        presses += 1
        send?(labels[5]![kAXValueAttribute]!)
        return pressOK
    }
    func signedPID() throws -> pid_t {
        inspections += 1
        beforeInspection?(self)
        if let failure = processFailure { throw failure }
        return reportedPID
    }
    func frontmost(_ pid: pid_t) -> Bool { active && front }
    func application(_ pid: pid_t) -> Int { 1 }
    func owns(_ pid: pid_t, _ item: Int) -> Bool { pid == 42 && foreign != item }
    func element(_ item: Int, _ name: String) -> Int? { links[item]?[name] }
    func text(_ item: Int, _ name: String) -> String? {
        if name == kAXValueAttribute { reads += 1 }
        return labels[item]?[name]
    }
    func flag(_ item: Int, _ name: String) -> Bool? { flags[item]?[name] }
    func writable(_ item: Int) -> Bool { settable }
    func characterCount(_ item: Int) -> Int? { characters }
    func setValue(_ item: Int, _ value: String) -> Bool {
        precondition(item == 5 && labels[item]?[kAXValueAttribute] == "")
        writes += 1
        labels[item]?[kAXValueAttribute] = readback ?? value
        labels[7]?[kAXDescriptionAttribute] = "Send"
        characters = value.utf16.count
        return writeOK
    }
}

@main enum Tests {
    static func main() throws {
        var count = 0
        func expect(_ code: String, _ status: Int32, args: [String] = ["draft"],
                    input: Data = Data("テスト\n".utf8), writes: Int = 0, reads: Int = 0,
                    busy: Bool = false, change: (Fake) -> Void = { _ in }) {
            let d = Fake()
            change(d)
            let (r, result) = run(args, d, read: { input }, lock: {
                d.locks += 1
                if busy { throw Failure.busy }
            }, delay: { d.waits += 1 })
            precondition(r.code == code && result == status && r.ok == (status == 0) && !r.retry,
                         "Expected \(code), got \(r.code)")
            precondition(d.writes == writes && d.reads == reads, "Unexpected access: \(code)")
            if args.first != "draft" { precondition(d.locks == 0) }
            if args.first == "preview" { precondition(d.inspections == 0) }
            if args.contains("--after-5s") { precondition(d.waits == 1) }
            if args == ["preview", "--show-text"] && status == 0 {
                precondition(r.text == "テスト" && r.bytes == 9)
            } else {
                precondition(r.text == nil)
            }
            if writes == 1 { precondition(d.locks == 1) }
            if code == "draft_verified" { precondition(d.labels[5]?[kAXValueAttribute] == "テスト") }
            count += 1
        }
        expect("preview", 0, args: ["preview"]) { $0.trusted = false }
        expect("preview", 0, args: ["preview", "--show-text"], input: Data("テスト\r\n".utf8))
        expect("preview", 0, args: ["preview"], input: Data(repeating: 65, count: 1024))
        for invalid in ["", " \t", "　", "a\nb", "a\n\n", "x\r", "x\u{0}", "\u{1B}a",
                        "x\u{2028}", "x\u{202E}", String(repeating: "a", count: 1025)] {
            expect("invalid_input", 2, input: Data(invalid.utf8))
        }
        expect("invalid_input", 2, input: Data([0xff]))
        for args in [[], ["send"], ["draft", "--show-text"], ["draft", "text"], ["--force"]] {
            expect("usage", 2, args: args)
        }
        expect("reply_unsupported", 7, args: ["reply"])
        expect("verified_app", 0, args: ["status"])
        expect("no_accessibility", 3, args: ["status"]) { $0.trusted = false }
        expect("no_accessibility", 3) { $0.trusted = false }
        expect("busy", 5, busy: true)
        for reason in [Failure.not_running, .unverified_app, .multiple_instances] {
            expect(reason.rawValue, 4) { $0.processFailure = reason }
        }
        expect("not_frontmost", 5) { $0.active = false }
        for id in 1...5 { expect("wrong_target", 5) { $0.foreign = id } }
        for (id, key) in [(2, kAXTitleAttribute), (2, kAXSubroleAttribute), (2, kAXRoleAttribute),
                          (3, kAXRoleAttribute), (4, kAXRoleAttribute), (5, kAXRoleAttribute),
                          (5, kAXDescriptionAttribute), (5, kAXPlaceholderValueAttribute)] {
            expect("wrong_target", 5) { $0.labels[id]?[key] = "unrelated" }
        }
        expect("wrong_target", 5) { $0.links[5]?[kAXWindowAttribute] = 9 }
        expect("wrong_target", 5) { $0.links[3]?[kAXParentAttribute] = nil }
        expect("wrong_target", 5) { $0.flags[1]?[kAXFrontmostAttribute] = false }
        expect("wrong_target", 5) { $0.flags[5]?[kAXFocusedAttribute] = false }
        expect("wrong_target", 5) { $0.flags[5]?[kAXEnabledAttribute] = nil }
        expect("not_writable", 5) { $0.settable = false }
        expect("unreadable", 5, reads: 1) { $0.labels[5]?[kAXValueAttribute] = nil }
        expect("unreadable", 5) { $0.characters = nil }
        expect("unreadable", 5) { $0.characters = -1 }
        expect("not_empty", 5) { $0.characters = 5 }
        expect("not_empty", 5, reads: 1) { $0.labels[5]?[kAXValueAttribute] = " " }
        expect("not_empty", 5, reads: 1) { $0.labels[5]?[kAXValueAttribute] = "prior" }
        expect("not_empty", 5, reads: 2) { d in
            d.beforeInspection = { if $0.inspections == 2 { $0.labels[5]?[kAXValueAttribute] = "new" } }
        }
        expect("target_changed", 5, reads: 1) { d in
            d.beforeInspection = { f in
                if f.inspections == 2 {
                    f.links[1]?[kAXFocusedUIElementAttribute] = 6
                    f.labels[6] = f.labels[5]
                    f.flags[6] = f.flags[5]
                    f.links[6] = f.links[5]
                }
            }
        }
        expect("empty_target", 0, args: ["check", "--after-5s"], reads: 1)
        expect("draft_verified", 0, args: ["draft", "--after-5s"], writes: 1, reads: 3)
        expect("write_uncertain", 6, writes: 1, reads: 2) { $0.writeOK = false }
        expect("write_uncertain", 6, writes: 1, reads: 3) { $0.readback = "different" }
        expect("write_uncertain", 6, writes: 1, reads: 2) { d in
            d.beforeInspection = { if $0.inspections == 3 { $0.active = false } }
        }
        var requirement: SecRequirement?
        precondition(SecRequirementCreateWithString(Mac.requirement as CFString, [], &requirement) == 0)
        try testAutomation()
        try lockExecutable()
        do { try lockExecutable(); fatalError("Unexpected duplicate lock") } catch Failure.busy {}
        print("PASS: \(count) synthetic cases, signature requirement syntax, exclusive lock")
    }
}
