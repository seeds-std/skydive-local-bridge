import ApplicationServices
import Foundation
import SQLite3

private final class Fixture {
    let root = URL(fileURLWithPath: ".build").appendingPathComponent(UUID().uuidString)
    let ui = Fake()
    let id = UUID().uuidString
    let submission = UUID().uuidString
    var db: OpaquePointer?
    var time = 0.0
    var url: URL { root.appendingPathComponent("primary.sqlite3") }
    var journal: URL { root.appendingPathComponent("receipts") }
    var original = ""
    var onWait: (() -> Void)?
    var input = "Add 246 and 137. Return the answer prefixed by PICO-"
    var expectedAnswer = "PICO-383"
    var frame: Data?

    @discardableResult
    func stageLegacy() throws -> String {
        var old = Ticket(id:id,base:try Store(url).baseline(),stage:.withheld)
        let request = try old.wrap(input)
        try Journal(directory:journal).save(old,reserve:false)
        frame = old.handoff(try ui.processStamp(42))
        return request
    }

    init() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        precondition(sqlite3_open(url.path,&db) == SQLITE_OK)
        sql("""
            PRAGMA user_version=4;
            CREATE TABLE tasks (id INTEGER PRIMARY KEY, record BLOB NOT NULL);
            CREATE TABLE pending (id TEXT);
            """)
        ui.send = { [unowned self] request in
            original = request
            put(request)
        }
    }
    deinit {
        sqlite3_close(db)
        try? FileManager.default.removeItem(at: root)
    }
    func sql(_ sql: String) {
        precondition(sqlite3_exec(db, sql,nil,nil,nil) == SQLITE_OK)
    }
    func put(_ request: String, key: Int = 1, body: String = "PICO-383", tag: Bool = true,
             edit: (inout [String:Any]) -> Void = { _ in }) {
        let start = request.components(separatedBy: "prefixed with ").last!.split(separator:" ").first!
        let end = request.components(separatedBy: "suffixed with ").last!.split(separator:" ").first!
        var row: [String:Any] = [
            "id":key, "request":request, "state":"done", "source":"typed", "submission_id":submission,
            "title":tag ? "\(start)\(body)\(end)" : body, "reason":"success", "deactivated":42.0, "hidden":false
        ]
        edit(&row)
        let hex = try! JSONSerialization.data(withJSONObject: row).map { String(format:"%02x",$0) }.joined()
        sql("INSERT OR REPLACE INTO tasks VALUES(\(key),X'\(hex)')")
    }

    @discardableResult
    func expect(_ command: String, _ code: String, _ presses: Int, key: String? = nil, option: String? = nil,
                activate: Bool = false,
                line: UInt = #line) -> Report {
        var a = Automation(desktop: ui, store: { try Store(self.url) },
                           openJournal: { try Journal(directory: self.journal) })
        a.now = { self.time }
        a.pause = { self.time += 5; self.onWait?() }
        var flags = (activate ? ["--activate"] : []) + (option.map { [$0] } ?? [])
        var channel: Pipe?
        if let frame, command == "run", option != "--return-existing" {
            let pipe = Pipe()
            channel = pipe
            pipe.fileHandleForWriting.write(frame)
            pipe.fileHandleForWriting.closeFile()
            flags += ["--handoff-fd",String(pipe.fileHandleForReading.fileDescriptor)]
        }
        defer { withExtendedLifetime(channel) {} }
        let (report,rc) = a.handle([command] + flags + [key ?? id],read: {
            precondition(["run","send","return-check"].contains(command))
            return Data(self.input.utf8)
        }, lock: { precondition(["run","send","return-check","release"].contains(command)) })
        precondition(report.code == code && report.id == (code == "usage" ? nil : (key ?? id)) && ui.presses == presses,
                     "line \(line) expected \(code), got \(report.code), presses \(ui.presses)")
        precondition(!report.retry && report.ok == (rc == 0))
        if code == "result" {
            precondition(report.text == expectedAnswer && report.completed == true && report.accepted == true
                         && report.sendAttempted == (presses + ui.returns == 1) && report.source == "skydive_task_title")
        } else {
            precondition(report.text == nil)
        }
        return report
    }
}

func testAutomation() throws {
    func unknown(_ report: Report) {
        precondition(report.sendAttempted == nil && report.accepted == nil && report.completed == nil)
    }
    for (question,answer) in [("A/B","A"),("OKとだけ","OK"),("「はい」と答えて","はい"),
                              ("Return 0 or 1","0"),("Blue or green?","green")] {
        let f = try Fixture()
        f.input = question
        f.expectedAnswer = answer
        f.ui.send = { [unowned f] in f.put($0,body:answer) }
        f.expect("run","result",1)
        f.expect("result","result",1)
        let duplicate = f.expect("send","duplicate_id",1)
        precondition(duplicate.sendAttempted == true && duplicate.accepted == true && duplicate.completed == true)
        f.sql("PRAGMA user_version=6")
        let unavailable = f.expect("result","unsupported_schema",1)
        precondition(unavailable.sendAttempted == true && unavailable.accepted == true && unavailable.completed == true)
    }
    for echo in ["A/B","You asked: A/B","[Bridge other] Task: A","B1234ABCD:A:AB123456"] {
        let f = try Fixture()
        f.input = "A/B"
        f.ui.send = { [unowned f] in f.put($0,body:echo) }
        f.expect("run","invalid_reply",1)
    }
    do {
        let f = try Fixture()
        unknown(f.expect("result","unknown_id",0))
        unknown(f.expect("wait","unknown_id",0))
        unknown(f.expect("return-check","unknown_id",0))
        f.expect("run","result",1)
        let known = f.expect("return-check","duplicate_id",1)
        precondition(known.sendAttempted == true && known.accepted == true && known.completed == true)
        let journal = try Journal(directory:f.journal)
        withExtendedLifetime(journal) {
            unknown(f.expect("result","busy",1))
            unknown(f.expect("wait","busy",1))
            unknown(f.expect("send","busy",1))
            unknown(f.expect("return-check","busy",1))
        }
    }
    do {
        let f = try Fixture()
        f.ui.afterWrite = { $0.labels[7]?[kAXDescriptionAttribute] = "Speak to Skydive" }
        f.expect("run","unknown_id",0,option:"--return-existing")
        f.expect("run","send_unavailable",0)
        f.ui.returnGuard = { _ in throw ReturnBlocked(reasons:[.input_method,.keyboard_focus,.empty_system_panel]) }
        let stopped = f.expect("return-check","input_method",0)
        precondition(stopped.blockers == ["input_method","keyboard_focus","empty_system_panel"])
        f.ui.returnGuard = nil
        f.expect("return-check","return_ready",0)
        precondition(f.ui.returns == 0 && f.ui.writes == 1)
        f.expect("run","result",0,option:"--return-existing")
        f.expect("result","result",0)
        f.expect("send","duplicate_id",0,option:"--return")
        precondition(f.ui.returns == 1 && f.ui.writes == 1)
    }
    do {
        let f = try Fixture()
        f.ui.afterWrite = { $0.labels[7]?[kAXDescriptionAttribute] = "Speak to Skydive" }
        f.ui.send = nil
        f.expect("run","timeout",0,option:"--return")
        f.expect("run","duplicate_id",0,option:"--return-existing")
        f.expect("run","duplicate_id",0)
        precondition(f.ui.returns == 1 && f.ui.writes == 1)
    }
    for reason in [Failure.keyboard_focus,.input_method,.user_active,.caret_not_at_end,
                   .competing_window,.process_changed] {
        let f = try Fixture()
        f.ui.afterWrite = { $0.labels[7]?[kAXDescriptionAttribute] = "Speak to Skydive" }
        f.ui.returnGuard = { if $0 == 4 { throw reason } }
        f.expect("run",reason.rawValue,0,option:"--return")
        f.expect("result","withheld",0)
        precondition(f.ui.returns == 0 && f.ui.returnChecks == 4)
    }
    do {
        let f = try Fixture()
        f.expect("run","send_unavailable",0,option:"--return")
        precondition(f.ui.returns == 0)
    }
    do {
        let f = try Fixture()
        f.expect("run","result",1)
        f.expect("result","result",1)
        f.expect("wait","result",1)
        f.expect("send","duplicate_id",1)
        let saved = try String(contentsOf: f.journal.appendingPathComponent("tickets.json"),encoding:.utf8)
        precondition(!saved.contains(f.input) && !saved.contains("PICO-383"))
        f.put(f.original) { $0["submission_id"] = UUID().uuidString }
        f.expect("result","ambiguous",1)
        f.sql("DELETE FROM tasks")
        f.expect("result","store_changed",1)
    }
    do {
        let f = try Fixture()
        f.ui.send = { [unowned f] s in
            f.original = s
            f.put(s) { $0["state"] = "running" }
        }
        let r = f.expect("send","accepted",1)
        precondition(r.sendAttempted == true && r.accepted == true && r.completed == false)
        f.expect("result","pending",1)
        let duplicate = f.expect("run","duplicate_id",1)
        precondition(duplicate.sendAttempted == true && duplicate.accepted == true && duplicate.completed == false)
        f.onWait = { [unowned f] in f.put(f.original) }
        f.expect("wait","result",1)
    }
    do {
        let f = try Fixture()
        f.ui.send = { [unowned f] in f.original = $0 }
        let r = f.expect("run","timeout",1)
        precondition(r.sendAttempted == true && r.accepted == nil && r.completed == nil)
        f.expect("result","unconfirmed",1)
        let duplicate = f.expect("run","duplicate_id",1)
        precondition(duplicate.sendAttempted == true && duplicate.accepted == nil && duplicate.completed == nil)
        f.expect("send","other_request",1,key: UUID().uuidString)
        f.put(f.original)
        f.expect("result","result",1)
    }
    do {
        let f = try Fixture()
        f.ui.pressOK = false
        f.expect("send","send_uncertain",1)
        f.expect("wait","result",1)
    }
    do {
        // Power loss between recording intent and observing AXPress must not enable another click.
        let f = try Fixture()
        var ticket = Ticket(id: f.id, base: try Store(f.url).baseline())
        let request = try ticket.wrap(f.input)
        do {
            let journal = try Journal(directory: f.journal)
            try journal.save(ticket, reserve: true)
            _ = withExtendedLifetime(journal) { f.expect("send","busy",0) }
        }
        let uncertain = f.expect("result","unconfirmed",0)
        precondition(uncertain.sendAttempted == nil)
        unknown(f.expect("send","duplicate_id",0))
        unknown(f.expect("return-check","duplicate_id",0))
        unknown(f.expect("release","release_refused",0,option:"--confirm-not-received"))
        f.expect("run","other_request",0,key:UUID().uuidString)
        f.put(request,body:"You asked: \(f.input)")
        f.expect("result","invalid_reply",0)
    }
    do {
        let f = try Fixture()
        f.expect("result","unknown_id",0)
        f.ui.trusted = false
        f.expect("run","no_accessibility",0)
        f.ui.trusted = true
        f.ui.processFailure = .unverified_app
        f.expect("run","unverified_app",0)
        f.ui.processFailure = nil
        f.ui.flags[5]?[kAXEnabledAttribute] = false
        f.expect("run","editor_disabled",0)
        f.ui.flags[5]?[kAXEnabledAttribute] = true
        f.ui.settable = false
        f.expect("run","not_writable",0)
        f.ui.settable = true
        f.ui.characters = 1
        f.expect("run","not_empty",0)
        f.ui.characters = 0
        f.ui.tree[1] = [2,2]
        f.expect("run","launcher_title",0)
        f.ui.tree[1] = [2,9]
        f.ui.links[1]?[kAXFocusedWindowAttribute] = 9
        f.expect("run","launcher_windows",0)
        f.ui.tree[1] = [2]
        f.sql("INSERT INTO pending VALUES('busy')")
        f.expect("run","busy",0)
        f.sql("DELETE FROM pending; PRAGMA user_version=5")
        f.expect("run","unsupported_schema",0)
        precondition(f.ui.writes == 0)
    }
    do {
        let f = try Fixture()
        f.ui.installPanel()
        f.ui.tree[2] = [10,3]
        f.ui.tree[10] = []
        f.ui.labels[10] = [kAXRoleAttribute:kAXGroupRole]
        f.ui.links[10] = [kAXParentAttribute:2]
        f.ui.tree[3] = [11]
        f.ui.tree[11] = [4,7,8]
        f.ui.labels[11] = [kAXRoleAttribute:kAXGroupRole]
        f.ui.links[11] = [kAXParentAttribute:3]
        for i in [4,7,8] { f.ui.links[i]?[kAXParentAttribute] = 11 }
        f.ui.tree[11]?.append(12)
        f.ui.labels[12] = [kAXRoleAttribute:kAXUnknownRole]
        f.ui.links[12] = [kAXParentAttribute:11]
        f.expect("run","launcher_unknown",0)
        f.ui.decorative = true
        f.expect("run","result",1)
    }
    for parent in [2,4,10] {
        for (role, expected) in [(kAXProgressIndicatorRole,"launcher_progress"),
                                 (kAXBusyIndicatorRole,"launcher_progress"),
                                 (kAXTextFieldRole,"launcher_other_input"),
                                 (kAXButtonRole,"launcher_hierarchy")] {
            let f = try Fixture()
            f.ui.tree[2]?.append(10)
            f.ui.tree[10] = []
            f.ui.labels[10] = [kAXRoleAttribute:kAXGroupRole]
            f.ui.links[10] = [kAXParentAttribute:2]
            f.ui.tree[parent]?.append(11)
            f.ui.labels[11] = [kAXRoleAttribute:role]
            f.ui.links[11] = [kAXParentAttribute:parent]
            f.expect("run",expected,0)
            precondition(f.ui.writes == 0)
        }
    }
    do {
        let f = try Fixture()
        f.ui.beforeInspection = { ui in
            if ui.inspections == 5 {
                ui.tree[2]?.append(10)
                ui.labels[10] = [kAXRoleAttribute:kAXProgressIndicatorRole]
                ui.links[10] = [kAXParentAttribute:2]
            }
        }
        f.expect("run","launcher_progress",0)
        f.expect("result","withheld",0)
    }
    for change in 0...4 {
        let f = try Fixture()
        f.ui.afterWrite = { ui in
            if ui.observations < 5 { ui.labels[7]?[kAXDescriptionAttribute] = "Speak to Skydive" }
            if ui.observations == 3 {
                switch change {
                case 1: ui.labels[5]?[kAXValueAttribute] = "other"
                case 2: ui.labels[5]?[kAXPlaceholderValueAttribute] = "Talk or type"
                case 3: ui.flags[5]?[kAXFocusedAttribute] = false
                default: break
                }
            }
            if change != 4 && ui.observations == 5 { ui.labels[7]?[kAXDescriptionAttribute] = "Send" }
        }
        f.expect("run",["result","target_changed","editor_placeholder","target_changed","send_unavailable"][change],
                 change == 0 ? 1 : 0)
        precondition(f.ui.writes == 1 && f.ui.observations == [5,3,3,3,12][change])
    }
    for change in 0...6 {
        let f = try Fixture()
        f.ui.afterWrite = { ui in
            switch change {
            case 0: ui.labels[7]?[kAXDescriptionAttribute] = "Stop"
            case 1: ui.tree[3]?.append(7)
            case 2: ui.foreign = 7
            case 3: ui.flags[7]?[kAXEnabledAttribute] = false
            case 4: ui.links[7]?[kAXWindowAttribute] = 3
            case 5: ui.labels[5]?[kAXValueAttribute] = "changed"
            default: ui.active = false
            }
        }
        f.expect("run",["send_unavailable","launcher_hierarchy","launcher_hierarchy","send_unavailable",
                        "send_unavailable","target_changed","target_changed"][change],0)
    }
    do {
        let f = try Fixture()
        f.ui.afterWrite = { $0.labels[7]?[kAXDescriptionAttribute] = "Speak to Skydive" }
        f.expect("run","send_unavailable",0)
        f.expect("result","withheld",0)
        f.expect("run","not_empty",0)
        precondition(f.ui.writes == 1)
        // An exact draft submitted manually may produce a result, but never a CLI click.
        f.put(f.ui.labels[5]![kAXValueAttribute]!)
        f.expect("result","result",0)
        let manual = f.expect("run","duplicate_id",0)
        precondition(manual.sendAttempted == false && manual.accepted == true && manual.completed == true)
    }
    do {
        let f = try Fixture()
        f.ui.afterWrite = { $0.labels[7]?[kAXDescriptionAttribute] = "Speak to Skydive" }
        f.expect("run","send_unavailable",0)
        let original = f.ui.labels[5]?[kAXValueAttribute]
        f.ui.characters = 0
        f.ui.labels[5]?[kAXValueAttribute] = ""
        f.ui.afterWrite = nil
        f.expect("run","result",1)
        precondition(original == f.original)
    }
    do {
        let f = try Fixture()
        f.ui.beforeInspection = { ui in
            if ui.inspections == 5 { ui.labels[5]?[kAXValueAttribute] = "changed" }
        }
        f.expect("run","target_changed",0)
        f.expect("result","withheld",0)
    }
    do {
        let f = try Fixture()
        f.ui.afterWrite = { [unowned f] _ in f.put("parallel", key: 8) }
        f.expect("run","target_changed",0)
    }
    do {
        let f = try Fixture()
        f.put("[Bridge \(f.id)] old")
        unknown(f.expect("run","duplicate_id",0))
        f.put("old")
        f.ui.send = { [unowned f] s in f.put("different request",key:2) }
        f.expect("run","timeout",1)
    }
    for i in 0...10 {
        let f = try Fixture()
        f.ui.send = { [unowned f] s in
            switch i {
            case 0: f.put(s,tag:false)
            case 1: f.put(s,body:f.input)
            case 2: f.put(s) { $0["source"] = "voice" }
            case 3: f.put(s) { $0["id"] = 99 }
            case 4: f.put(s) { $0["reason"] = "cancelled" }
            case 5: f.put(s) { $0["request"] = s + "!" }
            case 6: f.put(s); f.put(s,key:2) { $0["submission_id"] = UUID().uuidString }
            case 7: f.put(s); f.put("other",key:2)
            case 8: f.put(s) { $0["submission_id"] = nil }
            case 9: f.put(s) { $0["hidden"] = true }
            default: f.put(s) { $0["state"] = "mystery" }
            }
        }
        f.expect("run",["invalid_reply","invalid_reply","unsupported_record","unsupported_record",
                        "task_failed","unsupported_record","ambiguous","ambiguous",
                        "unsupported_record","unsupported_record","unsupported_record"][i],1)
    }
    try testContinuityAndState()
    try testAuxiliaryPanel()
    try testInitialFocus()
    try testSendTransition()
    try testActivation()
    try testHandoff()
    try testObservedQuartet()
    try testWriteBoundary()
    try testRelease()
    print("PASS: automatic submissions and rechecks with synthetic controls and SQLite")
}

private func testSendTransition() throws {
    func transition(_ ui: Fake) {
        ui.labels[7]?[kAXDescriptionAttribute] = ui.observations == 1 ? "Speak to Skydive" : "Send"
    }
    for disabled in [false,true] {
        let f = try Fixture()
        f.ui.afterWrite = { ui in
            if disabled { ui.flags[7]?[kAXEnabledAttribute] = ui.observations == 2 }
            else { transition(ui) }
        }
        let success = f.expect("run","result",1)
        f.expect("run","duplicate_id",1)
        f.expect("result","result",1)
        precondition(success.layout == nil && f.ui.observations == 2 && f.ui.writes == 1 && f.ui.returns == 0)
    }
    let codes = ["layout_unstable","layout_unstable","layout_unstable","keyboard_focus","target_changed",
                 "input_method","user_active","send_unavailable","send_unavailable","send_unavailable",
                 "target_changed","layout_unstable","target_changed"]
    for (index,code) in codes.enumerated() {
        let f = try Fixture()
        f.ui.afterWrite = { [unowned f] ui in
            if index == 0 {
                ui.flags[7]?[kAXEnabledAttribute] = ui.observations == 1
                return
            }
            if index == 7 { ui.flags[7]?[kAXEnabledAttribute] = nil; return }
            transition(ui)
            guard ui.observations == 2 else { return }
            switch index {
            case 1:
                ui.tree[3] = [4,12,8]; ui.labels[12] = ui.labels[7]
                ui.links[12] = ui.links[7]; ui.flags[12] = ui.flags[7]
            case 2: ui.installPanel()
            case 3: ui.keyboard = 7
            case 4: f.put("parallel",key:7)
            case 5: ui.inputFailures = [.input_method]
            case 6: ui.inputFailures = [.user_active]
            case 9,10:
                let next = ui.inspections + 2 // Final inspection, after the second observation.
                ui.beforeInspection = { current in
                    guard current.inspections == next else { return }
                    if index == 9 { current.flags[7]?[kAXEnabledAttribute] = false }
                    else { current.tree[3] = [7,4,8] }
                }
            case 11: ui.tree[3] = [7,4,8]
            case 12: ui.labels[5]?[kAXValueAttribute] = "changed"
            default: break
            }
        }
        let stopped = f.expect("run",code,0,option:index == 8 ? "--return" : nil)
        let causes: [Int:LayoutInfo.Cause] = [0:.readiness,1:.button,2:.panel,3:.focus,4:.database,
                                             7:.button,8:.button,9:.button,10:.route,11:.route,12:.content]
        if let expected = causes[index] { precondition(stopped.layout?.causes.contains(expected) == true) }
        precondition(f.ui.returns == 0 && f.ui.writes == 1 && stopped.sendAttempted == false)
    }
    print("PASS: second observation Send transition, 2 single dispatches and \(codes.count) denials")
}

private func testActivation() throws {
    let a = "--activate", r = "--return"
    do {
        let f = try Fixture()
        let id = f.id
        let invalid = [["run",a],["run",a,r],["run",a,"bad"],["run",a,a,id],["send",a,r,r,id],
                       ["send",id,a],["result",a,id],["wait",a,id],["return-check",a,id],
                       ["run",a,"--return-existing",id],["release",a,id],["run",a,"--other",id]]
        let automation = Automation(desktop:f.ui,store:{ fatalError() },openJournal:{ fatalError() })
        for args in invalid {
            let (report,exit) = automation.handle(args,read:{ fatalError() },lock:{ fatalError() })
            precondition(exit == 2 && report.code == "usage" && report.id == nil)
        }
        precondition(f.ui.activations == 0 && f.ui.inspections == 0)
    }
    do {
        let f = try Fixture()
        var steps: [String] = []
        let automation = Automation(desktop:f.ui,store:{
            steps.append("baseline")
            return try Store(f.url)
        },openJournal:{
            steps.append("journal")
            return try Journal(directory:f.journal)
        })
        f.ui.front = false
        f.ui.onActivation = { ui in
            precondition(steps == ["lock","journal","baseline","baseline"])
            precondition(ui.reads == 0 && ui.focusReads == 0)
            steps.append("activate")
        }
        f.ui.afterWrite = { $0.labels[7]?[kAXDescriptionAttribute] = "Speak to Skydive" }
        let (report,exit) = automation.handle(["send",r,a,f.id],read:{ Data(f.input.utf8) },
                                              lock:{ steps.append("lock") })
        precondition(report.code == "result" && exit == 0 && f.ui.activations == 1 && f.ui.returns == 1)
        f.expect("result","result",0)
        f.expect("send","duplicate_id",0,activate:true)
        precondition(f.ui.activations == 1 && f.ui.focusRequests == 0)
    }
    var blocked = 0
    func refuse(_ code: String, calls: Int = 0, change: (Fixture) throws -> Void) throws {
        let f = try Fixture()
        f.ui.front = false
        try change(f)
        f.expect("run",code,0,option:r,activate:true)
        precondition(f.ui.activations == calls && f.ui.focusRequests == 0 && f.ui.writes == 0 && f.ui.returns == 0)
        blocked += 1
    }
    try refuse("no_accessibility") { $0.ui.trusted = false }
    try refuse("multiple_instances") { $0.ui.processFailure = .multiple_instances }
    try refuse("unverified_app") { $0.ui.processFailure = .unverified_app }
    try refuse("process_changed") { $0.ui.active = false }
    try refuse("session_unavailable") { $0.ui.sessionError = .session_unavailable }
    try refuse("user_active") { $0.ui.inputFailures = [.user_active] }
    try refuse("not_empty") { $0.ui.characters = 1 }
    try refuse("unreadable") { $0.ui.characters = nil }
    try refuse("keyboard_focus") { $0.ui.links[1]?[kAXFocusedUIElementAttribute] = 7 }
    try refuse("system_panel_unknown") { $0.ui.installPanel(); $0.ui.actionMap[91] = [kAXPressAction] }
    try refuse("busy") { $0.sql("INSERT INTO pending VALUES('test')") }
    try refuse("duplicate_id") { $0.put(Ticket.tag($0.id) + "other") }
    try refuse("duplicate_id") { f in
        var old = Ticket(id:f.id,base:try Store(f.url).baseline(),stage:.withheld)
        _ = try old.wrap("different")
        try Journal(directory:f.journal).save(old,reserve:false)
    }
    try refuse("other_request") { f in
        let pending = Ticket(id:UUID().uuidString,base:try Store(f.url).baseline())
        try Journal(directory:f.journal).save(pending,reserve:true)
    }
    func after(_ code: String, _ change: @escaping (Fake) throws -> Void) throws {
        try refuse(code,calls:1) { $0.ui.onActivation = change }
    }
    try after("activation_failed") { _ in throw Failure.activation_failed }
    try after("not_frontmost") { $0.front = false }
    try after("user_active") { $0.inputFailures = [.user_active] }
    try after("input_method") { $0.inputFailures = [.input_method] }
    try after("session_unavailable") { $0.sessionError = .session_unavailable }
    try after("no_accessibility") { $0.trusted = false }
    try after("process_changed") { $0.reportedPID = 43 }
    try after("process_changed") { $0.launched.addTimeInterval(1) }
    try after("multiple_instances") { $0.processFailure = .multiple_instances }
    try after("target_changed") { $0.tree[3] = [7,4,8] }
    try after("not_empty") { $0.characters = 1 }
    try after("keyboard_focus") { $0.systemAppOK = false }
    try after("keyboard_focus") { $0.keyboard = 7 }
    try after("keyboard_focus") { $0.focusSequence = [.cannotComplete,.cannotComplete,.focused(5)] }
    try after("keyboard_focus") { $0.focusSequence = [.focused(5),.cannotComplete,.focused(5)] }
    try refuse("target_changed",calls:1) { f in
        f.ui.onActivation = { [unowned f] _ in f.put("parallel",key:7) }
    }
    try refuse("user_active",calls:1) { f in
        f.ui.returnGuard = { [unowned f] phase in
            if phase == 2 { f.ui.sessionError = .user_active }
        }
    }
    try refuse("keyboard_focus",calls:1) { f in
        f.ui.returnGuard = { [unowned f] phase in
            if phase == 2 { f.ui.systemAppOK = false }
        }
    }
    try refuse("not_empty",calls:1) { f in
        f.ui.onSystemAppCheck = { ui in
            if ui.returnChecks == 2 { ui.characters = 1 }
        }
    }
    do {
        let f = try Fixture()
        f.ui.afterWrite = { $0.labels[7]?[kAXDescriptionAttribute] = "Speak to Skydive" }
        f.ui.onSystemAppCheck = { ui in
            if ui.returnChecks == 4 { ui.characters = 0 }
        }
        f.expect("run","target_changed",0,option:r,activate:true)
        precondition(f.ui.writes == 1 && f.ui.activations == 1 && f.ui.returns == 0)
        blocked += 1
    }
    for phase in 1...4 {
        let f = try Fixture()
        f.ui.installPanel()
        f.ui.afterWrite = { $0.labels[7]?[kAXDescriptionAttribute] = "Speak to Skydive" }
        f.ui.returnGuard = { [unowned f] n in
            if n == phase { f.ui.focusSequence = [.cannotComplete,.focused(5)] }
        }
        f.expect("run","keyboard_focus",0,option:r,activate:true)
        precondition(f.ui.writes == (phase <= 2 ? 0 : 1) && f.ui.returns == 0 && f.ui.focusSequence.count == 1)
        precondition(f.ui.activations == 1 && f.ui.focusRequests == 0)
        blocked += 1
    }
    print("PASS: explicit activation ordering and ID, 12 malformed invocations, \(blocked) safety stops")
}

private func testHandoff() throws {
    let opt = "--handoff-fd"
    let codes = ["handoff_required","handoff_invalid","handoff_invalid","handoff_invalid",
                 "process_changed","process_changed","process_changed","process_changed","handoff_invalid"]
    for (i,code) in codes.enumerated() {
        let f = try Fixture()
        if i != 8 { try f.stageLegacy() }
        switch i {
        case 0: f.frame = nil
        case 1: f.frame = Data()
        case 2: f.frame?.removeLast()
        case 3: f.frame?.append(0)
        case 4: f.frame?[0] ^= 1
        case 5:
            var other = Ticket(id:UUID().uuidString,base:try Store(f.url).baseline())
            other.hash = try Journal(directory:f.journal).lookup(f.id)!.hash
            f.frame = other.handoff(try f.ui.processStamp(42))
        case 6: f.ui.reportedPID = 43
        case 7: f.ui.launched.addTimeInterval(1)
        default: f.frame = Data(repeating:0,count:32)
        }
        let report = f.expect("run",code,0,option:"--return",activate:true)
        let saved = try Journal(directory:f.journal).lookup(f.id)
        precondition(saved?.process == nil && f.ui.activations == 0 && f.ui.writes == 0 && f.ui.returns == 0)
        precondition(report.text == nil && f.ui.focusReads == 0)
        f.expect("run",code,0)
    }
    do {
        let f = try Fixture()
        try f.stageLegacy()
        let a = Automation(desktop:f.ui,store:{try Store(f.url)},openJournal:{try Journal(directory:f.journal)})
        for flags in [[opt],[opt,"0"],[opt,"2"],[opt,"-1"],[opt,"+5"],[opt,"3",opt,"4"],
                      [opt,"3","--return"],["--return-existing",opt,"3"]] {
            let (_,rc) = a.handle(["run"] + flags + [f.id],read:{ fatalError() },lock:{ fatalError() })
            precondition(rc == 2)
        }
        let pipe = Pipe()
        defer { pipe.fileHandleForWriting.closeFile() }
        // A complete frame without EOF must not authorize a write.
        pipe.fileHandleForWriting.write(f.frame!)
        let fd = String(pipe.fileHandleForReading.fileDescriptor)
        let (r,rc) = a.handle(["run","--activate","--return",opt,fd,f.id],
                              read:{ Data(f.input.utf8) },lock:{})
        precondition(rc == 8 && r.code == "handoff_invalid" && f.ui.activations == 0 && f.ui.writes == 0)
    }
    for option in [nil,"--return"] {
        for phase in [2,3] {
            let f = try Fixture()
            try f.stageLegacy()
            if option != nil { f.ui.afterWrite = { $0.labels[7]?[kAXDescriptionAttribute] = "Speak to Skydive" } }
            var checks = 0
            f.ui.onSystemAppCheck = { [unowned f] _ in
                checks += 1
                if checks == phase { f.sql("INSERT INTO pending VALUES('other')") }
            }
            let r = f.expect("run","busy",0,option:option,activate:true)
            precondition(r.layout?.causes == [.database] && r.sendAttempted == false && checks == phase)
            precondition(f.ui.returns == 0 && f.ui.writes == phase - 2)
        }
    }
    print("PASS: legacy process handoff, framing, stalled EOF and 4 late DB conflicts")
}

private func scrollbar(_ ui: Fake, _ key: Int = 20) {
    ui.tree[4] = [5,key]
    ui.tree[key] = [key+1,key+2]
    ui.labels[key] = [kAXRoleAttribute:kAXScrollBarRole,kAXOrientationAttribute:kAXVerticalOrientationValue]
    ui.labels[key+1] = [kAXRoleAttribute:kAXValueIndicatorRole]
    ui.labels[key+2] = [kAXRoleAttribute:kAXButtonRole,kAXSubroleAttribute:kAXIncrementArrowSubrole]
    for i in key...key+2 { ui.links[i] = [kAXParentAttribute:i == key ? 4 : key,kAXWindowAttribute:2] }
    ui.actionMap[key] = [kAXIncrementAction,kAXDecrementAction]
    ui.actionMap[key+1] = []
    ui.actionMap[key+2] = [kAXPressAction]
}

private func testObservedQuartet() throws {
    func installLeaves(_ d: Fake, start: Int) {
        d.tree[10] = Array(start...start+3) + [15,3]
        for i in start...start+3 {
            d.tree[i] = []
            d.labels[i] = [kAXRoleAttribute:kAXUnknownRole]
            d.links[i] = [kAXParentAttribute:10,kAXWindowAttribute:2]
            d.actionMap[i] = []
            d.facts[i] = [kAXEnabledAttribute:.flag(true),kAXFocusedAttribute:.noValue,
                          kAXDefaultButtonAttribute:.noValue,kAXCancelButtonAttribute:.noValue,
                          kAXFocusedUIElementAttribute:.noValue,kAXLinkedUIElementsAttribute:.noValue]
            d.setters[i] = [kAXValueAttribute:.flag(false),kAXFocusedAttribute:.flag(false),
                            kAXSelectedTextAttribute:.flag(false),kAXSelectedTextRangeAttribute:.flag(false),
                            kAXSelectedTextRangesAttribute:.flag(false)]
        }
    }
    func fixture() throws -> Fixture {
        let f = try Fixture()
        try f.stageLegacy()
        let d = f.ui
        d.installPanel()
        d.facts[91]?[kAXSubroleAttribute] = .hostingView
        d.tree[2] = [9,10]
        d.tree[9] = []; d.tree[15] = []
        d.links[3]?[kAXParentAttribute] = 10
        d.actionMap[3] = []
        for i in [9,10,15] {
            d.labels[i] = [kAXRoleAttribute:kAXGroupRole]
            d.links[i] = [kAXParentAttribute:i == 15 ? 10 : 2,kAXWindowAttribute:2]
            d.actionMap[i] = []
        }
        installLeaves(d,start:11)
        return f
    }
    func emptyFixture() throws -> Fixture {
        let f = try fixture()
        let d = f.ui
        d.tree[10] = [15,3,11,12,13,14]
        d.tree[3] = [16,4,7,8]
        d.tree[16] = []
        d.labels[16] = [kAXRoleAttribute:kAXStaticTextRole]
        d.links[16] = [kAXParentAttribute:3,kAXWindowAttribute:2]
        d.facts[16] = d.facts[11]
        d.setters[16] = d.setters[11]
        d.actionMap[16] = []
        d.links[4]?[kAXWindowAttribute] = 2
        for key in [9,10,15,3] {
            d.links[key]?[kAXWindowAttribute] = 2
            d.facts[key] = [kAXFocusedAttribute:.flag(false)]
            d.setters[key] = d.setters[11]
        }
        for key in [7,8] { d.actionMap[key] = [kAXPressAction] }
        return f
    }
    func filled(_ d: Fake) {
        installLeaves(d,start:21)
        d.tree[10] = [15,3,21,22,23,24]
        d.tree[3] = [4,7,8]
        d.labels[7]?[kAXDescriptionAttribute] = "Speak to Skydive"
    }
    for useReturn in [true,false] {
        let f = try emptyFixture()
        let d = f.ui
        let before = try initialLauncher(d,process:d.processStamp(42),requireKeyboard:true)
        precondition(d.characterCount(before.target.field) == 0 && before.panel != nil)
        let next = try launcher(d,pid:42,filled:false)
        precondition(before == next && d.characterCount(next.target.field) == 0 && d.reads == 0 && d.writes == 0)
        d.afterWrite = { ui in
            filled(ui)
            if !useReturn && ui.observations == 2 { ui.labels[7]?[kAXDescriptionAttribute] = "Send" }
        }
        // Start the CLI's own focus checks independently of the empty observations.
        d.focusReads = 0
        let opt = useReturn ? "--return" : nil
        let presses = useReturn ? 0 : 1
        let first = f.expect("run","result",presses,option:opt,activate:true)
        let second = f.expect("result","result",presses)
        f.expect("run","duplicate_id",presses,option:opt,activate:true)
        precondition(first.text == second.text && d.writes == 1 && d.activations == 1 &&
                     d.returns + d.presses == 1 && d.observations == 2)
    }
    var refusals = 0
    func rejectEmpty(_ code: String = "launcher_unknown", _ change: (Fake) -> Void) throws {
        let f = try emptyFixture()
        change(f.ui)
        f.expect("run",code,0,option:"--return",activate:true)
        let old = try Journal(directory:f.journal).lookup(f.id)
        precondition(old?.process == nil && f.ui.writes == 0 && f.ui.returns == 0 && f.ui.activations == 0)
        refusals += 1
    }
    for key in [kAXFocusedAttribute,kAXValueAttribute,kAXSelectedTextAttribute,
                kAXSelectedTextRangeAttribute,kAXSelectedTextRangesAttribute] {
        for bad in [AXFact.unsupported,.failed,.flag(true)] { try rejectEmpty { $0.setters[16]?[key] = bad } }
    }
    for key in [kAXDefaultButtonAttribute,kAXCancelButtonAttribute,kAXFocusedUIElementAttribute,kAXLinkedUIElementsAttribute] {
        for bad in [AXFact.unsupported,.failed,.present] { try rejectEmpty { $0.facts[16]?[key] = bad } }
    }
    for bad in [AXFact.failed,.unsupported,.present,.flag(true),.flag(false)] {
        try rejectEmpty { $0.facts[16]?[kAXFocusedAttribute] = bad }
    }
    for bad in [AXFact.failed,.unsupported,.present,.noValue,.flag(false)] {
        try rejectEmpty { $0.facts[16]?[kAXEnabledAttribute] = bad }
    }
    try rejectEmpty { $0.tree[16] = [17] }
    try rejectEmpty { $0.tree[16] = nil }
    try rejectEmpty { $0.actionMap[16] = nil }
    try rejectEmpty { $0.actionMap[16] = [kAXPressAction] }
    try rejectEmpty { $0.actionMap[7] = nil }
    try rejectEmpty { $0.actionMap[3] = [kAXPressAction] }
    try rejectEmpty { $0.links[16]?[kAXWindowAttribute] = 90 }
    try rejectEmpty { $0.tree[3]?.swapAt(0,1) }
    try rejectEmpty { $0.tree[10]?.swapAt(0,1) }
    try rejectEmpty { $0.tree[2]?.swapAt(0,1) }
    try rejectEmpty { $0.labels[16]?[kAXRoleAttribute] = kAXUnknownRole }
    try rejectEmpty { $0.tree[1] = [2] }
    try rejectEmpty { $0.characters = 1 }
    try rejectEmpty { $0.characters = nil }
    try rejectEmpty("launcher_hierarchy") { $0.links[16]?[kAXParentAttribute] = 10 }
    try rejectEmpty("launcher_hierarchy") { $0.foreign = 16 }
    try rejectEmpty("launcher_other_input") { $0.labels[16]?[kAXRoleAttribute] = kAXTextFieldRole }
    try rejectEmpty("keyboard_focus") { $0.links[1]?[kAXFocusedUIElementAttribute] = 7 }
    for (i,code) in ["launcher_unknown","route_changed","layout_unstable","target_changed",
                     "keyboard_focus","target_changed","route_changed","panel_changed",
                     "route_changed","layout_unstable","route_changed"].enumerated() {
        let f = try emptyFixture()
        f.ui.afterWrite = { [unowned f] ui in
            filled(ui)
            switch i {
            case 0: ui.tree[3]?.insert(16,at:0)
            case 1: ui.tree[3]?.swapAt(1,2)
            case 2: if ui.observations == 2 { ui.tree[10]?.swapAt(2,3) }
            case 3: ui.labels[5]?[kAXValueAttribute] = "changed"
            case 4: ui.keyboard = 7
            case 5: f.put("other")
            case 6:
                ui.tree[10]?[2] = 16
                ui.links[16]?[kAXParentAttribute] = 10
                ui.labels[16]?[kAXRoleAttribute] = kAXUnknownRole
            case 7: ui.tree[1] = [2]
            case 8: ui.setters[3]?[kAXValueAttribute] = .flag(true)
            case 9: if ui.observations == 2 { ui.facts[10]?[kAXLinkedUIElementsAttribute] = .failed }
            default: ui.actionMap[8] = []
            }
        }
        f.expect("run",code,0,option:"--return",activate:true)
        let old = try Journal(directory:f.journal).lookup(f.id)
        precondition(old?.process == nil && f.ui.writes == 1 && f.ui.returns == 0)
        refusals += 1
    }
    do {
        let f = try emptyFixture()
        f.ui.afterWrite = filled
        f.ui.returnGuard = { [unowned f] phase in
            if phase == 4 { f.ui.tree[3]?.insert(16,at:0) }
        }
        f.expect("run","launcher_unknown",0,option:"--return",activate:true)
        f.expect("result","withheld",0)
        let old = try Journal(directory:f.journal).lookup(f.id)
        precondition(old?.process != nil && f.ui.writes == 1 && f.ui.returns == 0)
        refusals += 1
    }
    try rejectEmpty { scrollbar($0,40) }
    for option in [nil,"--return"] {
        let f = try emptyFixture()
        f.ui.afterWrite = { ui in
            ui.tree[3] = [4,7,8]
            scrollbar(ui,40)
            if option != nil { ui.labels[7]?[kAXDescriptionAttribute] = "Speak to Skydive" }
        }
        let presses = option == nil ? 1 : 0
        let first = f.expect("run","result",presses,option:option,activate:true)
        let second = f.expect("result","result",presses)
        f.expect("run","duplicate_id",presses,option:option,activate:true)
        precondition(first.text == second.text && f.ui.writes == 1 && f.ui.returns + f.ui.presses == 1)
        for (i,code) in ["layout_unstable","launcher_hierarchy","launcher_hierarchy","launcher_hierarchy",
                         "launcher_hierarchy","route_changed","route_changed","layout_unstable"].enumerated() {
            let bad = try emptyFixture()
            bad.ui.afterWrite = { ui in
                ui.tree[3] = [4,7,8]
                if option != nil { ui.labels[7]?[kAXDescriptionAttribute] = "Speak to Skydive" }
                if i == 0 && ui.observations == 1 { return }
                scrollbar(ui,40)
                switch i {
                case 1: ui.actionMap[40] = [kAXPressAction]
                case 2: ui.links[40]?[kAXParentAttribute] = 3
                case 3: ui.labels[41]?[kAXRoleAttribute] = kAXTextAreaRole
                case 4: ui.actionMap[42] = nil
                case 5:
                    scrollbar(ui,16) // Reuse of the missing static text.
                    ui.facts[16] = nil
                case 6:
                    // A regenerated empty group cannot migrate into a scrollbar.
                    ui.tree[2] = [39,10]
                    ui.tree[39] = []; ui.actionMap[39] = []
                    ui.labels[39] = ui.labels[9]; ui.links[39] = ui.links[9]
                    ui.facts[39] = ui.facts[9]; ui.setters[39] = ui.setters[9]
                    ui.tree[40] = [9,42]; ui.labels[9] = ui.labels[41]
                    ui.links[9] = ui.links[41]; ui.actionMap[9] = []
                case 7: if ui.observations == 2 { scrollbar(ui,50) }
                default: break
                }
            }
            bad.expect("run",code,0,option:option,activate:true)
            let old = try Journal(directory:bad.journal).lookup(bad.id)
            precondition(old?.process == nil && bad.ui.writes == 1 && bad.ui.returns == 0)
            refusals += 1
        }
    }
    print("PASS: measured empty layout and legacy handoff, 4 single dispatches and \(refusals) denials")
    for scenario in 0..<6 {
        let useReturn = scenario % 2 == 1
        let activate = scenario >= 2
        let f = try fixture()
        f.ui.front = scenario < 2 || scenario >= 4
        if activate { f.ui.focusSequence = [.cannotComplete,.focused(5),.focused(5)] }
        f.ui.afterWrite = { d in
            installLeaves(d,start:21)
            if useReturn || d.observations == 1 { d.labels[7]?[kAXDescriptionAttribute] = "Speak to Skydive" }
            else { d.labels[7]?[kAXDescriptionAttribute] = "Send" }
        }
        let option = useReturn ? "--return" : nil
        let presses = useReturn ? 0 : 1
        f.expect("run","result",presses,option:option,activate:activate)
        f.expect("result","result",presses)
        f.expect("run","duplicate_id",presses,option:option,activate:activate)
        f.expect("send","duplicate_id",presses,option:useReturn ? nil : "--return")
        let saved = try Journal(directory:f.journal).lookup(f.id)
        precondition(f.ui.writes == 1 && f.ui.returns + f.ui.presses == 1 && saved?.stage == .attempted)
        precondition(f.ui.activations == (activate ? 1 : 0) && f.ui.focusRequests == (activate || useReturn ? 0 : 1))
        if activate && useReturn { precondition(f.ui.focusReads == 24) }
    }
    var denied = 0
    func stop(_ code: String = "launcher_unknown", _ change: (Fake) -> Void) throws {
        let f = try fixture()
        change(f.ui)
        f.expect("run",code,0,option:"--return")
        precondition(f.ui.writes == 0 && f.ui.returns == 0)
        denied += 1
    }
    for fact in [AXFact.flag(false),.unsupported,.noValue,.present,.failed] {
        try stop { $0.facts[14]?[kAXEnabledAttribute] = fact }
    }
    for fact in [AXFact.flag(false),.flag(true),.unsupported,.present,.failed] {
        try stop { $0.facts[14]?[kAXFocusedAttribute] = fact }
    }
    for key in [kAXValueAttribute,kAXFocusedAttribute,kAXSelectedTextAttribute,
                kAXSelectedTextRangeAttribute,kAXSelectedTextRangesAttribute] {
        for fact in [AXFact.flag(true),.unsupported,.noValue,.failed,.present] {
            try stop { $0.setters[13]?[key] = fact }
        }
    }
    for key in [kAXDefaultButtonAttribute,kAXCancelButtonAttribute,kAXFocusedUIElementAttribute,kAXLinkedUIElementsAttribute] {
        for fact in [AXFact.present,.unsupported,.failed,.flag(false)] {
            try stop { $0.facts[12]?[key] = fact }
        }
    }
    try stop { $0.tree[11] = nil }
    try stop { $0.tree[11] = [16] }
    try stop { $0.actionMap[11] = nil }
    try stop { $0.actionMap[11] = [kAXPressAction] }
    try stop { $0.actionMap[3] = [kAXPressAction] }
    try stop { $0.actionMap[10] = nil }
    try stop { $0.labels[11]?[kAXRoleAttribute] = kAXStaticTextRole }
    try stop { $0.links[11]?[kAXWindowAttribute] = 90 }
    try stop { $0.tree[10]?.removeFirst() }
    try stop { $0.tree[2] = [10] }
    try stop { $0.tree[10]?.removeFirst(); $0.tree[3]?.append(11); $0.links[11]?[kAXParentAttribute] = 3 }
    try stop("launcher_hierarchy") { $0.foreign = 11 }
    try stop("launcher_hierarchy") { $0.links[11]?[kAXParentAttribute] = 3 }
    for option in [nil,"--return"] {
        let f = try fixture()
        f.ui.focusSequence = [.cannotComplete,.cannotComplete,.focused(5)]
        let r = f.expect("run","keyboard_focus",0,option:option)
        precondition(f.ui.focusReads == 2 && f.ui.writes == 0 && f.ui.returns == 0)
        precondition(r.layout?.causes == [.focus,.readFailure])
        denied += 1
    }
    try stop("keyboard_focus") { $0.keyboard = 7 }
    try stop("system_panel_with_controls") { $0.facts[91]?[kAXDefaultButtonAttribute] = .present }
    for i in 0...4 {
        let f = try fixture()
        f.ui.afterWrite = { d in
            switch i {
            case 0: d.tree[10]?.swapAt(0,1)
            case 1: d.tree[10]?.swapAt(1,4)
            case 2: for item in 11...14 { d.facts[item] = [:] }
            case 3: if d.observations == 2 { installLeaves(d,start:21) }
            default: if d.observations == 2 { d.facts[12]?[kAXFocusedAttribute] = .failed }
            }
        }
        f.expect("run",["route_changed","route_changed","route_changed","layout_unstable","launcher_unknown"][i],0)
        f.expect("result","withheld",0)
        let old = try Journal(directory:f.journal).lookup(f.id)
        precondition(old?.process == nil && f.ui.returns == 0 && f.ui.writes == 1)
        denied += 1
    }
    for i in 0...7 {
        let f = try fixture()
        var checks = 0
        f.ui.onInputCheck = { d in
            guard d.observations == 2 else { return }
            checks += 1
            guard checks == 2 else { return } // Last validation before the DB read.
            switch i {
            case 0: d.labels[7]?[kAXDescriptionAttribute] = "Speak to Skydive"
            case 1: d.flags[7]?[kAXEnabledAttribute] = false
            case 2: d.flags[7]?[kAXEnabledAttribute] = nil
            case 3: d.labels[7]?[kAXTitleAttribute] = "Stop Skydive"
            case 4: d.failedButtonAttribute = kAXTitleAttribute
            case 5: d.tree[3] = [4,16,8]
            case 6: d.links[7]?[kAXWindowAttribute] = 90
            default: d.labels[7]?[kAXRoleAttribute] = kAXUnknownRole
            }
        }
        let r = f.expect("run","send_unavailable",0)
        f.expect("result","withheld",0)
        precondition(checks == 2 && r.sendAttempted == false && f.ui.returns == 0 && f.ui.writes == 1)
        denied += 1
    }
    print("PASS: four observed leaves, panel and legacy ID, 6 single dispatches, \(denied) denials including 8 late button changes")
}

private func testWriteBoundary() throws {
    func fixture(legacy: Bool = false) throws -> Fixture {
        let f = try Fixture()
        if legacy { try f.stageLegacy() }
        return f
    }
    func decoration(_ ui: Fake, _ key: Int, _ role: String = kAXUnknownRole) {
        ui.tree[3] = [4,7,8,key]
        ui.tree[key] = []
        ui.labels[key] = [kAXRoleAttribute:role]
        ui.links[key] = [kAXParentAttribute:3]
        ui.actionMap[key] = []
    }
    func speak(_ ui: Fake) { ui.labels[7]?[kAXDescriptionAttribute] = "Speak to Skydive" }
    var allowed = 0, denied = 0
    do {
        let f = try fixture(legacy:true)
        f.ui.installPanel()
        f.ui.facts[91]?[kAXSubroleAttribute] = .hostingView
        decoration(f.ui,10)
        f.ui.afterWrite = { ui in speak(ui); decoration(ui,11) }
        f.expect("run","result",0,option:"--return")
        f.expect("run","duplicate_id",0,option:"--return")
        f.expect("result","result",0)
        let saved = try Journal(directory:f.journal).lookup(f.id)
        precondition(f.ui.writes == 1 && f.ui.returns == 1 && saved?.process != nil)
        allowed += 1
    }
    let cases: [(String,[LayoutInfo.Cause])] = [
        ("launcher_unknown",[.enabled,.focusUnknown]), ("launcher_unknown",[.enabled]),
        ("launcher_unknown",[.readFailure]), ("launcher_unknown",[.enabledUnknown]),
        ("launcher_unknown",[.focusUnknown]), ("launcher_unknown",[.editable]),
        ("launcher_unknown",[.childrenOrUnreadable]), ("launcher_unknown",[.linkedControl]),
        ("route_changed",[.route]), ("wrong_target",[.structure]), ("launcher_unknown",[.action])
    ]
    for (index,expected) in cases.enumerated() {
        let f = try fixture()
        f.input = "DO-NOT-PRINT-input"
        decoration(f.ui,790001)
        f.ui.afterWrite = { ui in
            let key = 790002
            decoration(ui,key)
            ui.labels[key]?[kAXDescriptionAttribute] = "DO-NOT-PRINT-label"
            switch index {
            case 0: ui.facts[key] = [kAXEnabledAttribute:.flag(true),kAXFocusedAttribute:.noValue]
            case 1: ui.facts[key] = [kAXEnabledAttribute:.flag(true)]
            case 2: ui.facts[key] = [kAXEnabledAttribute:.failed]
            case 3: ui.facts[key] = [kAXEnabledAttribute:.present]
            case 4: ui.facts[key] = [kAXFocusedAttribute:.noValue]
            case 5: ui.setters[key] = [kAXValueAttribute:.flag(true)]
            case 6: ui.tree[key] = [790003]
            case 7: ui.facts[key] = [kAXDefaultButtonAttribute:.present]
            case 8: ui.tree[3]?.append(790001)
            case 9: ui.labels[key]?[kAXRoleAttribute] = "DO-NOT-PRINT-role"
            default: ui.actionMap[key] = ["DO-NOT-PRINT-action"]
            }
        }
        let report = f.expect("run",expected.0,0)
        let layout = report.layout!
        precondition(!layout.partial && layout.causes == expected.1 && layout.before?["unknown"] == 1)
        if index == 9 { precondition(layout.after["other"] == 1) }
        else if index == 8 { precondition(layout.after["unknown"] == 2) }
        else { precondition(layout.role == "unknown" && layout.after["unknown"] == 1) }
        let json = String(decoding:try JSONEncoder().encode(report),as:UTF8.self)
        let anonymous = String(decoding:try JSONEncoder().encode(layout),as:UTF8.self)
        precondition(!json.contains("DO-NOT-PRINT") && !json.contains("[Bridge") && !anonymous.contains(f.id))
        precondition(!anonymous.contains("79000") && !anonymous.contains("Send") && !anonymous.contains("Instructions"))
        precondition(f.ui.returns == 0 && f.ui.writes == 1)
        denied += 1
    }
    for legacy in [false,true] {
        for useReturn in [false,true] {
            for i in 0...4 {
                let f = try fixture(legacy:legacy)
                let roles = [kAXUnknownRole,kAXStaticTextRole,kAXGroupRole]
                if i < 3 { decoration(f.ui,10,roles[i]) }
                if i == 4 { scrollbar(f.ui) }
                f.ui.afterWrite = { ui in
                    if useReturn { speak(ui) }
                    if i < 3 { decoration(ui,11,roles[i]) }
                    if i == 3 { scrollbar(ui) }
                    if i == 4 { ui.tree[4] = [5] }
                }
                let option = useReturn ? "--return" : nil
                let presses = useReturn ? 0 : 1
                f.expect("run","result",presses,option:option)
                f.expect("run","duplicate_id",presses,option:option)
                f.expect("result","result",presses)
                let saved = try Journal(directory:f.journal).lookup(f.id)
                precondition(saved?.process != nil && f.ui.writes == 1 && f.ui.presses + f.ui.returns == 1)
                allowed += 1
            }
        }
    }
    let errors = ["layout_unstable","launcher_unknown","launcher_hierarchy","launcher_unknown",
                  "launcher_unknown","launcher_hierarchy","launcher_hierarchy","launcher_hierarchy",
                  "route_changed","route_changed","action_changed","panel_changed",
                  "target_changed","duplicate_id","keyboard_focus","keyboard_focus",
                  "keyboard_focus","user_active","input_method","process_changed","launcher_progress",
                  "launcher_other_input","launcher_unknown","route_changed","scrollbar_changed",
                  "target_changed","target_changed","route_changed","launcher_hierarchy",
                  "launcher_hierarchy","launcher_hierarchy","launcher_unknown"]
    for (i,code) in errors.enumerated() {
        let f = try fixture(legacy:true)
        decoration(f.ui,10)
        if i == 24 || i == 27 { scrollbar(f.ui) }
        f.ui.afterWrite = { [unowned f] ui in
            speak(ui)
            decoration(ui,11)
            switch i {
            case 0: decoration(ui,11 + ui.observations)
            case 1: ui.actionMap[11] = [kAXPressAction]
            case 2: decoration(ui,11,kAXGroupRole); ui.actionMap[11] = [kAXPressAction]
            case 3: ui.setters[11] = [kAXValueAttribute:.failed]
            case 4: ui.setters[11] = [kAXFocusedAttribute:.flag(true)]
            case 5: scrollbar(ui); ui.labels[21]?[kAXRoleAttribute] = kAXTextAreaRole
            case 6: scrollbar(ui); ui.actionMap[20] = [kAXPressAction]
            case 7: scrollbar(ui); ui.tree[22] = [11]
            case 8:
                ui.tree[3] = [30,7,8,11]; ui.tree[30] = [4]
                ui.labels[30] = [kAXRoleAttribute:kAXGroupRole]
                ui.links[30] = [kAXParentAttribute:3]; ui.links[4]?[kAXParentAttribute] = 30
            case 9: decoration(ui,11,kAXStaticTextRole)
            case 10:
                ui.tree[3] = [4,12,8,11]; ui.labels[12] = ui.labels[7]; ui.links[12] = ui.links[7]
            case 11: ui.installPanel()
            case 12: ui.labels[5]?[kAXValueAttribute] = "changed"
            case 13: f.put(Ticket.tag(f.id) + "manual")
            case 14: ui.keyboard = 11
            case 15: ui.links[1]?[kAXFocusedUIElementAttribute] = 11
            case 16: ui.front = false
            case 17: ui.inputFailures = [.user_active]
            case 18: ui.inputFailures = [.input_method]
            case 19: ui.launched.addTimeInterval(1)
            case 20: decoration(ui,11,kAXProgressIndicatorRole)
            case 21: decoration(ui,11,kAXTextFieldRole)
            case 22: ui.actionMap[11] = nil
            case 23: ui.tree[3] = [7,4,8,11]
            case 24: scrollbar(ui,30)
            case 25:
                ui.tree[4] = [12]; ui.labels[12] = ui.labels[5]; ui.links[12] = ui.links[5]
                ui.flags[12] = ui.flags[5]
            case 26: f.put("parallel",key:7)
            case 27: ui.tree[4] = [20,5]
            case 28: scrollbar(ui); ui.labels[20]?[kAXOrientationAttribute] = nil
            case 29: decoration(ui,11,kAXGroupRole); ui.facts[11] = [kAXDefaultButtonAttribute:.present]
            case 30: scrollbar(ui); ui.setters[21] = [kAXSelectedTextAttribute:.flag(true)]
            default: ui.facts[11] = [kAXFocusedUIElementAttribute:.failed]
            }
        }
        let report = f.expect("run",code,0,option:"--return")
        if i == 0 { precondition(report.layout?.causes == [.references]) }
        if i == 2 { precondition(report.layout?.partial == true && report.layout?.causes == [.action]) }
        let saved = try Journal(directory:f.journal).lookup(f.id)
        precondition(f.ui.returns == 0 && f.ui.writes == 1 && saved?.process == nil && saved?.stage == .withheld)
        denied += 1
    }
    for phase in [3,4] {
        let f = try fixture()
        decoration(f.ui,10)
        f.ui.afterWrite = { ui in speak(ui); decoration(ui,11) }
        f.ui.returnGuard = { [unowned f] check in if check == phase { decoration(f.ui,12) } }
        f.expect("run","target_changed",0,option:"--return")
        f.expect("result","withheld",0)
        precondition(f.ui.writes == 1 && f.ui.returns == 0)
        denied += 1
    }
    do {
        let f = try fixture()
        decoration(f.ui,10)
        f.ui.afterWrite = { ui in speak(ui); decoration(ui,11) }
        f.expect("run","send_unavailable",0)
        f.ui.returnGuard = { [unowned f] _ in decoration(f.ui,12) }
        f.expect("run","target_changed",0,option:"--return-existing")
        precondition(f.ui.writes == 1 && f.ui.returns == 0)
        denied += 1
    }
    print("PASS: write boundary \(allowed) single dispatches, \(denied) denials")
}

private func testInitialFocus() throws {
    let hosting = AXFact.subrole("AXHostingView" as CFString)
    precondition(hosting == .hostingView)
    func observed() -> Fake {
        let d = Fake()
        d.installPanel()
        d.facts[91]?[kAXSubroleAttribute] = hosting
        return d
    }
    func check(_ d: Fake, _ reads: Int, _ error: Failure? = nil,
               change: (Fake,inout Double) -> Void = { _,_ in }) throws {
        var clock = 0.0
        do {
            let ui = try initialLauncher(d,process:d.processStamp(42),requireKeyboard:true,now:{ clock },
                                         pause:{ clock += 0.05; change(d,&clock) })
            precondition(error == nil && ui.panel?.groupSubrole == hosting)
        } catch let actual as Failure { precondition(actual == error) }
        precondition(d.focusReads == reads && d.writes == 0 && d.returns == 0 && d.presses == 0)
    }
    try check(observed(),2)
    for invalid in [AXFact.subrole("AXHostingView2" as CFString),.subrole(" AXHostingView" as CFString),
                    .subrole("axhostingview" as CFString),.subrole("AXUnknown" as CFString),
                    .subrole(NSNumber(value:1)),.failed] {
        let d = observed()
        d.facts[91]?[kAXSubroleAttribute] = invalid
        try check(d,0,.system_panel_unknown)
    }
    for change in 0...2 {
        let d = observed()
        if change == 0 { d.tree[91] = [92] }
        if change == 1 { d.setters[91]?[kAXValueAttribute] = .flag(true) }
        if change == 2 { d.actionMap[91] = [kAXPressAction] }
        try check(d,0,.system_panel_unknown)
    }
    let ok = FocusRead<Int>.focused(5)
    for sequence in [[FocusRead<Int>.focused(91)],[.unavailable],[ok,.cannotComplete],
                     [.cannotComplete,.cannotComplete],[.cannotComplete,.unavailable],
                     [.cannotComplete,.focused(91)],[.cannotComplete,ok,.cannotComplete],
                     [.cannotComplete,ok,.focused(91)]] {
        let d = observed()
        d.focusSequence = sequence
        try check(d,sequence.count,.keyboard_focus)
    }
    try check(observed(),1,.user_active) { d,_ in d.inputFailures = [.user_active] }
    try check(observed(),1,.target_changed) { _,clock in clock = 0.76 }
    try check(observed(),1,.process_changed) { d,_ in d.launched.addTimeInterval(1) }
    try check(observed(),1,.target_changed) { d,_ in d.facts[91]?[kAXSubroleAttribute] = .unsupported }
    try check(observed(),1,.keyboard_focus) { d,_ in d.links[1]?[kAXFocusedUIElementAttribute] = 91 }
    for phase in [0,2,4] {
        let f = try Fixture()
        f.ui.installPanel()
        f.ui.facts[91]?[kAXSubroleAttribute] = hosting
        f.ui.focusSequence = [.cannotComplete,ok,ok]
        f.ui.afterWrite = { $0.labels[7]?[kAXDescriptionAttribute] = "Speak to Skydive" }
        f.ui.returnGuard = { [unowned f] i in
            if i == phase { f.ui.focusSequence = [.cannotComplete,ok,ok] }
        }
        f.expect("run",phase == 0 ? "result" : "keyboard_focus",0,option:"--return")
        precondition(f.ui.returns == (phase == 0 ? 1 : 0) && f.ui.writes == (phase == 2 ? 0 : 1))
        if phase != 0 { precondition(f.ui.focusSequence.count == 2) }
    }
    print("PASS: AXHostingView and first-read-only focus stabilization")
}

private func testAuxiliaryPanel() throws {
    func fixture() throws -> Fixture {
        let f = try Fixture()
        f.ui.installPanel()
        f.ui.afterWrite = { $0.labels[7]?[kAXDescriptionAttribute] = "Speak to Skydive" }
        return f
    }
    do {
        let f = try fixture()
        f.expect("run","result",0,option:"--return")
        precondition(f.ui.returns == 1 && f.ui.writes == 1)
    }
    var denials = 0
    func reject(_ code: String = "system_panel_unknown", _ change: (Fake) -> Void) throws {
        let f = try fixture()
        change(f.ui)
        f.expect("run",code,0,option:"--return")
        precondition(f.ui.writes == 0 && f.ui.returns == 0)
        denials += 1
    }
    for name in [kAXModalAttribute,kAXMainAttribute,kAXFocusedAttribute] {
        for value in [AXFact.unsupported,.noValue,.failed,.present,.flag(true)] {
            try reject { $0.facts[90]?[name] = value }
        }
    }
    for node in [90,91] {
        try reject { $0.actionMap[node] = nil }
        try reject { $0.actionMap[node]?.append(kAXPressAction) }
        try reject { $0.tree[node] = nil }
        try reject { $0.links[node]?[kAXParentAttribute] = 2 }
        try reject { $0.facts[node]?[kAXEnabledAttribute] = .failed }
        try reject { $0.facts[node]?[kAXFocusedAttribute] = .flag(true) }
        for name in [kAXFocusedAttribute,kAXValueAttribute,kAXSelectedTextAttribute,kAXSelectedTextRangeAttribute] {
            try reject { $0.setters[node]?[name] = .flag(true) }
            try reject { $0.setters[node]?[name] = .failed }
        }
        for name in [kAXDefaultButtonAttribute,kAXCancelButtonAttribute,kAXFocusedUIElementAttribute] {
            try reject("system_panel_with_controls") { $0.facts[node]?[name] = .present }
            try reject("system_panel_with_controls") { $0.facts[node]?[name] = .failed }
        }
    }
    for role in [kAXButtonRole,kAXTextFieldRole,kAXTextAreaRole,kAXProgressIndicatorRole,
                 kAXBusyIndicatorRole,kAXSheetRole,kAXUnknownRole,kAXGroupRole] {
        try reject { ui in
            ui.tree[91] = [92]
            ui.labels[92] = [kAXRoleAttribute:role]
            ui.links[92] = [kAXParentAttribute:91]
        }
    }
    try reject { $0.labels[90]?[kAXSubroleAttribute] = kAXStandardWindowSubrole }
    try reject { $0.facts[90]?[kAXTitleAttribute] = .failed }
    try reject { $0.actionMap[90] = [] }
    try reject { $0.tree[90] = [] }
    try reject { $0.tree[90] = [91,91] }
    try reject { $0.foreign = 91 }
    try reject { $0.links[91]?[kAXWindowAttribute] = 2 }
    try reject { $0.setters[91]?[kAXValueAttribute] = .unsupported }
    try reject { $0.setters[90]?[kAXFocusedAttribute] = .unsupported }
    try reject("launcher_windows") { $0.foreign = 90 }
    try reject("competing_window") { $0.tree[1]?.append(90) }
    try reject("keyboard_focus") { $0.keyboard = nil }
    try reject("keyboard_focus") { $0.keyboard = 91 }
    try reject("keyboard_focus") { $0.links[1]?[kAXFocusedUIElementAttribute] = 90 }
    try reject("keyboard_focus") { $0.flags[5]?[kAXFocusedAttribute] = false }
    try reject("input_method") { $0.returnGuard = { _ in throw Failure.input_method } }
    for phase in [2,4] {
        for code in [Failure.input_method,.user_active,.keyboard_focus,.system_panel_unknown,.duplicate_id] {
            let f = try fixture()
            f.ui.returnGuard = { [unowned f] check in
                guard check == phase else { return }
                switch code {
                case .input_method,.user_active: f.ui.inputFailures = [code]
                case .keyboard_focus: f.ui.keyboard = nil
                case .system_panel_unknown: f.ui.actionMap[91] = [kAXPressAction]
                default: f.put(Ticket.tag(f.id) + "manual")
                }
            }
            f.expect("run",code.rawValue,0,option:"--return")
            precondition(f.ui.returns == 0 && f.ui.writes == (phase == 2 ? 0 : 1))
            denials += 1
        }
    }
    // Change the panel, launcher hierarchy or focus after one successful check.
    for (i,code) in ["target_changed","target_changed","target_changed","target_changed",
                     "keyboard_focus","system_panel_unknown","target_changed"].enumerated() {
        let f = try fixture()
        f.ui.returnGuard = { [unowned f] check in
            guard check == (i == 0 ? 1 : 4) else { return }
            switch i {
            case 0,1: f.ui.installPanel(window:93,group:94)
            case 2: f.ui.installPanel(group:94)
            case 3: f.ui.tree[1] = [2]
            case 4: f.ui.keyboard = 91
            case 5: f.ui.facts[90]?[kAXMainAttribute] = .failed
            default:
                f.ui.tree[3] = [93,7,8]
                f.ui.tree[93] = [4]
                f.ui.labels[93] = [kAXRoleAttribute:kAXGroupRole]
                f.ui.links[93] = [kAXParentAttribute:3]
                f.ui.links[4]?[kAXParentAttribute] = 93
            }
        }
        f.expect("run",code,0,option:"--return")
        precondition(f.ui.returns == 0 && f.ui.writes == (i == 0 ? 0 : 1))
        if i > 0 { f.expect("result","withheld",0) }
        denials += 1
    }
    print("PASS: exact AXRaise panel and \(denials) rejection cases")
}

private func testContinuityAndState() throws {
    do {
        let f = try Fixture()
        let request = try f.stageLegacy()
        f.ui.labels[5]?[kAXValueAttribute] = request
        f.ui.characters = request.utf16.count
        f.expect("return-check","process_changed",0)
        f.expect("run","process_changed",0,option:"--return-existing")
        f.expect("run","not_empty",0)
        precondition(f.ui.writes == 0 && f.ui.returns == 0)
        f.put(request)
        f.expect("result","result",0)
        f.expect("wait","result",0)
    }
    for useReturn in [false,true] {
        let f = try Fixture()
        let request = try f.stageLegacy()
        if useReturn { f.ui.afterWrite = { $0.labels[7]?[kAXDescriptionAttribute] = "Speak to Skydive" } }
        f.expect("run","result",useReturn ? 0 : 1,option:useReturn ? "--return" : nil)
        f.expect("result","result",useReturn ? 0 : 1)
        precondition(f.ui.writes == 1 && f.original == request && f.ui.returns == (useReturn ? 1 : 0))
        let saved = try Journal(directory:f.journal).lookup(f.id)
        precondition(saved?.process == ProcessStamp(pid:42,launched:f.ui.launched))
    }
    for (i,code) in ["duplicate_id","duplicate_id","duplicate_id","write_uncertain",
                     "target_changed","process_changed","busy"].enumerated() {
        let f = try Fixture()
        let request = try f.stageLegacy()
        switch i {
        case 0: f.input += " changed"
        case 1: f.put("other")
        case 2: f.put(request)
        case 3: f.ui.writeOK = false
        case 4: f.ui.readback = "changed"
        case 5: f.ui.beforeInspection = { if $0.inspections == 4 { $0.launched.addTimeInterval(1) } }
        default: f.sql("INSERT INTO pending VALUES('other')")
        }
        f.expect("run",code,0)
        let saved = try Journal(directory:f.journal).lookup(f.id)
        precondition(saved?.process == nil && saved?.stage == .withheld && saved?.hash == digest(request))
        precondition(f.ui.writes == ((3...5).contains(i) ? 1 : 0))
    }
    do {
        let f = try Fixture()
        f.ui.afterWrite = { $0.labels[7]?[kAXDescriptionAttribute] = "Speak to Skydive" }
        f.expect("run","send_unavailable",0)
        f.ui.launched.addTimeInterval(1)
        // Another ticket rewrites the shared file after a restart with the same PID.
        let other = Ticket(id:UUID().uuidString,base:try Store(f.url).baseline(),stage:.withheld)
        try Journal(directory:f.journal).save(other,reserve:false)
        f.expect("return-check","process_changed",0)
        f.expect("run","process_changed",0,option:"--return-existing")
        precondition(f.ui.writes == 1 && f.ui.returns == 0)
    }
    for index in [2,3,4,5] {
        let f = try Fixture()
        f.ui.beforeInspection = { if $0.inspections == index { $0.launched.addTimeInterval(1) } }
        f.expect("run","process_changed",0)
        precondition(f.ui.writes == (index <= 3 ? 0 : 1))
    }
    do {
        let f = try Fixture()
        var previous = Ticket(id:f.id,base:try Store(f.url).baseline(),
                              process:try f.ui.processStamp(41),stage:.withheld)
        _ = try previous.wrap(f.input)
        try Journal(directory:f.journal).save(previous,reserve:false)
        f.expect("run","process_changed",0)
        precondition(f.ui.writes == 0)
    }
    do {
        let f = try Fixture()
        f.ui.afterWrite = { $0.labels[7]?[kAXDescriptionAttribute] = "Speak to Skydive" }
        f.ui.returnGuard = { [unowned f] in if $0 == 4 { f.ui.launched.addTimeInterval(1) } }
        f.expect("run","process_changed",0,option:"--return")
        precondition(f.ui.returns == 0)
    }
    do {
        let f = try Fixture()
        f.ui.afterWrite = { [unowned f] ui in
            f.put(ui.labels[5]![kAXValueAttribute]!)
            ui.labels[5]?[kAXValueAttribute] = ""
        }
        let stopped = f.expect("run","target_changed",0)
        precondition(stopped.sendAttempted == false && stopped.accepted == nil && stopped.completed == nil)
        f.expect("result","result",0)
        let duplicate = f.expect("return-check","duplicate_id",0)
        precondition(duplicate.sendAttempted == false && duplicate.accepted == true && duplicate.completed == true)
    }
    do {
        let f = try Fixture()
        f.ui.send = nil
        f.onWait = { [unowned f] in f.sql("PRAGMA user_version=5") }
        let failure = f.expect("run","unsupported_schema",1)
        precondition(failure.sendAttempted == true && failure.accepted == nil && failure.completed == nil)
        let check = f.expect("return-check","duplicate_id",1)
        precondition(check.sendAttempted == true && check.accepted == nil && check.completed == nil)
    }
    for duringInspection in [false,true] {
        let f = try Fixture()
        // AX may still show the original request and enabled button even after manual submission.
        if duringInspection {
            f.ui.beforeInspection = { [unowned f] ui in
                if ui.inspections == 5 { f.put(ui.labels[5]![kAXValueAttribute]!) }
            }
        } else {
            f.ui.afterWrite = { [unowned f] ui in f.put(ui.labels[5]![kAXValueAttribute]!) }
        }
        let stopped = f.expect("run","duplicate_id",0)
        precondition(stopped.sendAttempted == false && stopped.accepted == nil && stopped.completed == nil)
        f.expect("result","result",0)
        let duplicate = f.expect("return-check","duplicate_id",0)
        precondition(duplicate.sendAttempted == false && duplicate.accepted == true && duplicate.completed == true)
    }
}

private func testRelease() throws {
    let confirm = "--confirm-not-received"
    func timedOut() throws -> Fixture {
        let f = try Fixture()
        f.ui.afterWrite = { $0.labels[7]?[kAXDescriptionAttribute] = "Speak to Skydive" }
        f.ui.send = { [unowned f] in f.original = $0 }
        f.expect("send","timeout",0,option:"--return")
        return f
    }
    do {
        let f = try timedOut()
        f.expect("release","usage",0)
        f.expect("release","usage",0,option:"--return")
        f.expect("release","unknown_id",0,key:UUID().uuidString,option:confirm)
        do {
            let journal = try Journal(directory:f.journal)
            precondition(journal.pending == f.id)
            _ = withExtendedLifetime(journal) { f.expect("release","busy",0,option:confirm) }
        }
        f.expect("run","other_request",0,key:UUID().uuidString)
        let released = f.expect("release","released",0,option:confirm)
        precondition(released.sendAttempted == true && released.accepted == nil &&
                     released.completed == nil && released.pendingID == nil)
        f.expect("release","release_refused",0,option:confirm)
        f.expect("result","unconfirmed",0)
        f.expect("run","duplicate_id",0)
        f.expect("return-check","duplicate_id",0)
        let next = UUID().uuidString
        var other = Ticket(id:next,base:try Store(f.url).baseline())
        _ = try other.wrap("Another request")
        try Journal(directory:f.journal).save(other,reserve:true)
        f.put(f.original)
        f.expect("result","result",0)
        let journal = try Journal(directory:f.journal)
        precondition(journal.pending == next && journal.lookup(f.id)?.released == true)
        precondition(f.ui.returns == 1 && f.ui.writes == 1)
    }
    do {
        let f = try Fixture()
        f.ui.send = nil
        f.expect("run","timeout",1)
        f.expect("release","release_refused",1,option:confirm)
        f.expect("send","other_request",1,key:UUID().uuidString)
    }
    do {
        let f = try timedOut()
        let journal = try Journal(directory:f.journal)
        var observations = 0
        do {
            try journal.releaseReturn(f.id) {
                observations += 1
                if observations == 2 { f.put(f.original) }
                return try Store(f.url)
            }
            preconditionFailure("Late receipt must block release")
        } catch Failure.release_refused {
            precondition(observations == 2 && journal.pending == f.id)
        }
    }
    do {
        let f = try timedOut()
        // A relocated tag even at or below the original high watermark is contradictory.
        f.put("reformatted " + f.original,key:0)
        f.expect("release","release_refused",0,option:confirm)
        f.expect("send","other_request",0,key:UUID().uuidString)
    }
    for (i,code) in ["busy","unsupported_schema","release_refused","store_changed",
                     "unsupported_record","store_changed","store_unavailable"].enumerated() {
        let f = try timedOut()
        switch i {
        case 0: f.sql("INSERT INTO pending VALUES('other')")
        case 1: f.sql("PRAGMA user_version=9")
        case 2: f.put(f.original)
        case 3: f.put("another task")
        case 4: f.put(f.original + "!")
        case 5:
            let old = f.root.appendingPathComponent("original.sqlite3")
            try FileManager.default.moveItem(at:f.url,to:old)
            try FileManager.default.copyItem(at:old,to:f.url)
        default: f.sql("INSERT INTO tasks VALUES(1,X'01')")
        }
        let refused = f.expect("release",code,0,option:confirm)
        precondition(refused.pendingID == f.id && refused.sendAttempted == true && f.ui.returns == 1)
        let journal = try Journal(directory:f.journal)
        precondition(journal.pending == f.id && journal.lookup(f.id)?.released == nil)
    }
}
