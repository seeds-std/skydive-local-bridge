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
        var attempted: Bool? = false
        var accepted = false
        var completed = false
        var pending: String?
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
            let submit = mode == "run" || mode == "send"
            guard submit || mode == "result" || mode == "wait",
                  args.count == 2 || (submit && args.count == 1),
                  let uuid = args.count == 2 ? UUID(uuidString: args[1]) : UUID()
            else { throw Failure.usage }
            let key = uuid.uuidString
            id = key
            var ticket: Ticket
            let journal: Journal
            if submit {
                let input = try message(read())
                guard desktop.trusted else { throw Failure.no_accessibility }
                let pid = try desktop.signedPID()
                try lock()
                journal = try openJournal()
                pending = journal.pending
                // A stopped draft can only be staged again with the identical input,
                // an empty editor and no matching DB record. Never repeat AXPress.
                let prior = journal.lookup(key)
                if let prior, prior.stage != .withheld || prior.task != nil { throw Failure.duplicate_id }
                guard pending == nil else { throw Failure.other_request }
                let base = try store().baseline(excluding: key)
                ticket = prior ?? Ticket(id: key, base: base)
                let request = try ticket.wrap(input)
                if let prior, prior.base != base || prior.hash != ticket.hash { throw Failure.duplicate_id }
#if EDIT_PROBE
                guard let prior, prior.id == key, prior.stage == .withheld, prior.submission == nil,
                      args == ["run",key], let mac = desktop as? Mac else { throw Failure.unknown_id }
                let empty = try launcher(desktop,pid: pid,filled: true,waiting: true)
                guard let original = empty as? Launcher<Mac.Item> else { throw Failure.wrong_target }
                try verifyAndEdit(mac, original, request, prior)
#else
                let empty = try launcher(desktop,pid: pid,filled: false)
                try validateField(desktop,empty,"")
                guard desktop.focus(empty.target.field) else { throw Failure.editor_disabled }
                guard try store().baseline() == base,
                      try launcher(desktop,pid: pid,filled: false) == empty,
                      desktop.flag(empty.target.field,kAXFocusedAttribute) == true else { throw Failure.target_changed }
                ticket.stage = .withheld
                try journal.save(ticket, reserve: false)
                try validateField(desktop,empty,"")
                guard desktop.insert(empty.target.field, request) else { throw Failure.write_uncertain }
#endif
                let filled = try waitForSend(empty,request: request)
                ticket.stage = .armed
                try journal.save(ticket, reserve: true)
                do {
                    guard try store().baseline() == base,
                          try launcher(desktop,pid: pid,filled: true) == filled,
                          desktop.flag(filled.target.field,kAXFocusedAttribute) == true
                    else { throw Failure.target_changed }
                    try validateField(desktop,filled,request)
#if EDIT_PROBE
                    guard let final = filled as? Launcher<Mac.Item> else { throw Failure.target_changed }
                    try verifyAndEdit(mac,final,request,prior,checkOnly:true)
#endif
                } catch {
                    ticket.stage = .withheld
                    try journal.save(ticket, reserve: false)
                    throw error
                }
                // Exactly one AXPress. Even an AX error can mean the action took effect.
                let acknowledged = desktop.press(filled.button)
                attempted = true
                ticket.stage = .attempted
                try journal.save(ticket, reserve: false)
                if !acknowledged { return report("send_uncertain",6) }
            } else {
                journal = try openJournal()
                guard let saved = journal.lookup(key), saved.id == key else { throw Failure.unknown_id }
                ticket = saved
                attempted = saved.stage == .armed ? nil : saved.stage == .attempted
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
                        guard reason == "success" else { return report("task_failed",9) }
                        return report("result",0,text: try ticket.answer(r))
                    }
                    guard ["pending","active","running","queued","paused","working"].contains(r.state)
                    else { throw Failure.unsupported_record }
                    if mode == "send" { return report("accepted",0) }
                    if mode == "result" { return report("pending",9) }
                } else {
                    if ticket.task != nil { throw Failure.store_changed }
                    if ticket.stage == .withheld { return report("withheld",5) }
                    if mode == "result" { return report("unconfirmed",9) }
                }
                if now() >= deadline { return report("timeout",9) }
                pause()
            }
        } catch {
#if EDIT_PROBE
            if let stop = error as? ProbeStop { return report(stop.rawValue,5) }
#endif
            let failure = error as? Failure ?? .ticket_error
            return report(failure.rawValue,failure.exitCode)
        }
    }
}
