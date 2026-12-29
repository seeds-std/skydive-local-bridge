import ApplicationServices
import Foundation

struct Automation<D: Controls> {
    let desktop: D
    let store: () throws -> Store
    let openJournal: () throws -> Journal
    var now: () -> Double = { ProcessInfo.processInfo.systemUptime }
    var pause: () -> Void = { Thread.sleep(forTimeInterval: 0.5) }

    private func waitForSend(_ initial: Launcher<D.Item>, request: String) throws -> Launcher<D.Item> {
        let deadline = now() + 3
        for _ in 0..<12 {
            desktop.settle()
            let ui = try launcher(desktop, pid: initial.target.pid, filled: true, waiting: true)
            guard ui.target == initial.target, ui.group == initial.group,
                  desktop.flag(ui.target.field,kAXFocusedAttribute) == true else { throw Failure.target_changed }
            try validateField(desktop,ui,request)
            guard now() <= deadline else { break }
            if ui.sendEnabled { return ui }
        }
        throw Failure.send_unavailable
    }

    func handle(_ args: [String], read: () throws -> Data, lock: () throws -> Void) -> (Report, Int32) {
        var id: String?
        // An inaccessible receipt is not evidence that an ID was never sent.
        var attempted: Bool?
        var accepted: Bool?
        var completed: Bool?
        var pending: String?
        func restore(_ saved: Ticket) throws {
            guard saved.id == id, (saved.task == nil) == (saved.submission == nil),
                  saved.finished == nil || saved.task != nil else { throw Failure.ticket_error }
            attempted = saved.stage == .armed ? nil : saved.stage == .attempted
            accepted = saved.task == nil ? nil : true
            completed = saved.finished
        }
        func report(_ code: String, _ exit: Int32, text: String? = nil) -> (Report,Int32) {
            (Report(ok: exit == 0, code: code, text: text, id: id, sendAttempted: attempted,
                    accepted: accepted, completed: completed, source: text == nil ? nil : "skydive_task_title",
                    pendingID: pending),exit)
        }

        do {
            if args == ["id"] { return (Report(ok: true, code: "id", id: UUID().uuidString),0) }
            if args == ["store-check"] {
                _ = try store().baseline()
                return (Report(ok: true, code: "store_idle"),0)
            }
            guard let mode = args.first else { throw Failure.usage }
            let preflight = mode == "return-check" && args.count == 2
            let submit = mode == "run" || mode == "send" || preflight
            let existing = preflight || (args.count == 3 && args[1] == "--return-existing")
            let useReturn = preflight || (submit && args.count == 3 && (existing || args[1] == "--return"))
            guard submit || mode == "result" || mode == "wait",
                  args.count == 2 || (submit && args.count == 1) || useReturn,
                  let uuid = args.count > 1 ? UUID(uuidString: args[args.count - 1]) : UUID()
            else { throw Failure.usage }
            let key = uuid.uuidString
            id = key
            var ticket: Ticket
            let journal: Journal
            if submit {
                let input = try message(read())
                try lock()
                journal = try openJournal()
                pending = journal.pending
                // A stopped draft can only be staged again with the identical input,
                // an empty editor and no matching DB record. Never repeat AXPress.
                let prior = journal.lookup(key)
                if let prior { try restore(prior) }
                if let prior, prior.stage != .withheld || prior.task != nil { throw Failure.duplicate_id }
                guard desktop.trusted else { throw Failure.no_accessibility }
                let pid = try desktop.signedPID()
                guard pending == nil else { throw Failure.other_request }
                let base = try store().baseline(excluding: key)
                if existing && prior == nil { throw Failure.unknown_id }
                attempted = false
                accepted = false
                completed = false
                ticket = prior ?? Ticket(id: key, base: base)
                let request = try ticket.wrap(input)
                if let prior, prior.base != base || prior.hash != ticket.hash { throw Failure.duplicate_id }
                let initial: Launcher<D.Item>
#if EDIT_PROBE
                guard let probeTicket = prior, probeTicket.id == key, probeTicket.stage == .withheld, probeTicket.submission == nil,
                      args == ["run",key], let mac = desktop as? Mac else { throw Failure.unknown_id }
                initial = try launcher(desktop,pid: pid,filled: true,waiting: true)
                guard let original = initial as? Launcher<Mac.Item> else { throw Failure.wrong_target }
                try verifyAndEdit(mac, original, request, probeTicket)
#else
                if existing {
                    guard let prior, prior.id == key, prior.submission == nil else { throw Failure.unknown_id }
                    initial = try launcher(desktop,pid: pid,filled: false)
                    try validateField(desktop,initial,request)
                } else {
                    initial = try launcher(desktop,pid: pid,filled: false)
                    try validateField(desktop,initial,"")
                    if useReturn {
                        _ = try desktop.prepareReturn(initial,request:"",before:Date())
                    } else if !desktop.focus(initial.target.field) { throw Failure.editor_disabled }
                    guard try store().baseline() == base,
                          try launcher(desktop,pid: pid,filled: false) == initial,
                          desktop.flag(initial.target.field,kAXFocusedAttribute) == true else { throw Failure.target_changed }
                    ticket.stage = .withheld
                    try journal.save(ticket, reserve: false)
                    try validateField(desktop,initial,"")
                    guard desktop.insert(initial.target.field, request) else { throw Failure.write_uncertain }
                    if useReturn { desktop.settle() }
                }
#endif
                let filled: Launcher<D.Item>
                let receipt = try journal.receiptDate()
                if useReturn {
                    filled = try launcher(desktop,pid:pid,filled:false)
                    guard filled == initial else { throw Failure.target_changed }
                    try validateField(desktop,filled,request)
                    _ = try desktop.prepareReturn(filled, request:request, before:receipt)
                    if preflight { return report("return_ready",0) }
                } else {
                    filled = try waitForSend(initial,request: request)
                }
                let action: () -> Bool
                ticket.stage = .armed
                try journal.save(ticket, reserve: true)
                do {
                    guard try store().baseline(excluding:key) == base,
                          try launcher(desktop,pid: pid,filled: !useReturn) == filled,
                          desktop.flag(filled.target.field,kAXFocusedAttribute) == true
                    else { throw Failure.target_changed }
                    try validateField(desktop,filled,request)
#if EDIT_PROBE
                    guard let final = filled as? Launcher<Mac.Item> else { throw Failure.target_changed }
                    try verifyAndEdit(mac,final,request,probeTicket,checkOnly:true)
#endif
                    if useReturn {
                        let post = try desktop.prepareReturn(filled,request:request,before:receipt)
                        action = { post(); return true }
                    } else {
                        action = { desktop.press(filled.button) }
                    }
                } catch {
                    ticket.stage = .withheld
                    try journal.save(ticket, reserve: false)
                    throw error
                }
                // Exactly one selected dispatch. Never fall back after attempting it.
                let acknowledged = action()
                attempted = true
                accepted = nil
                completed = nil
                ticket.stage = .attempted
                try journal.save(ticket, reserve: false)
                if !acknowledged { return report("send_uncertain",6) }
            } else {
                journal = try openJournal()
                guard let saved = journal.lookup(key), saved.id == key else { throw Failure.unknown_id }
                ticket = saved
                try restore(saved)
            }

            let deadline = now() + (mode == "send" ? 5 : 90)
            while true {
                if let r = try store().match(ticket) {
                    accepted = true
                    if ticket.task == nil {
                        ticket.task = r.id
                        ticket.submission = r.submission_id
                        try journal.save(ticket, reserve: false)
                    }
                    if r.state == "done" {
                        guard let ended = r.deactivated, ended.isFinite, ended > 0, !r.hidden,
                              let reason = r.reason else { throw Failure.unsupported_record }
                        completed = true
                        if ticket.finished != true {
                            ticket.finished = true
                            try journal.save(ticket, reserve: false)
                        }
                        guard reason == "success" else { return report("task_failed",9) }
                        return report("result",0,text: try ticket.answer(r))
                    }
                    guard ["pending","active","running","queued","paused","working"].contains(r.state)
                    else { throw Failure.unsupported_record }
                    guard ticket.finished != true else { throw Failure.store_changed }
                    completed = false
                    if ticket.finished == nil {
                        ticket.finished = false
                        try journal.save(ticket, reserve: false)
                    }
                    if mode == "send" { return report("accepted",0) }
                    if mode == "result" { return report("pending",9) }
                } else {
                    if ticket.task != nil { throw Failure.store_changed }
                    accepted = false
                    completed = false
                    if ticket.stage == .withheld { return report("withheld",5) }
                    if mode == "result" { return report("unconfirmed",9) }
                }
                if now() >= deadline { return report("timeout",9) }
                pause()
            }
        } catch {
            if let block = error as? ReturnBlocked, let first = block.reasons.first {
                var stopped = report(first.rawValue,first.exitCode)
                stopped.0.blockers = block.reasons.map { $0.rawValue }
                return stopped
            }
#if EDIT_PROBE
            if let stop = error as? ProbeStop { return report(stop.rawValue,5) }
#endif
            let failure = error as? Failure ?? .ticket_error
            return report(failure.rawValue,failure.exitCode)
        }
    }
}
