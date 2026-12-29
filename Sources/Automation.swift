import ApplicationServices
import Foundation

struct Automation<D: Controls> {
    let desktop: D
    let store: () throws -> Store
    let openJournal: () throws -> Journal
    var now: () -> Double = { ProcessInfo.processInfo.systemUptime }
    var pause: () -> Void = { Thread.sleep(forTimeInterval: 0.5) }

    private func verify(_ process: ProcessStamp) throws {
        guard try desktop.processStamp(process.pid) == process else { throw Failure.process_changed }
    }

    private func verifyActivation(_ process: ProcessStamp, since: Double, front: Bool) throws {
        guard desktop.trusted else { throw Failure.no_accessibility }
        guard try desktop.signedPID() == process.pid, desktop.visible(process.pid)
        else { throw Failure.process_changed }
        try verify(process)
        try desktop.checkActivationSession(since:since)
        guard !desktop.inputBlockers().contains(.user_active) else { throw Failure.user_active }
        if front && !desktop.frontmost(process.pid) { throw Failure.not_frontmost }
    }

    private func requireActivated(_ process: ProcessStamp, since: Double) throws {
        try verifyActivation(process,since:since,front:true)
        guard desktop.systemAppMatches(process.pid) else { throw Failure.keyboard_focus }
        let blockers = desktop.inputBlockers()
        guard blockers.isEmpty else { throw ReturnBlocked(reasons:blockers) }
    }

    // Activation checks themselves can overlap another submission. Take a fresh
    // DB snapshot afterwards, then verify the live recipient and content again.
    private func activatedBoundary(_ ui: Launcher<D.Item>, _ text: String, process: ProcessStamp,
                                   since: Double, ticket: Ticket, trace: LayoutTrace) throws {
        try requireActivated(process,since:since)
        try checkBaseline(ticket,trace:trace)
        try verify(process)
        try verifyKeyboard(desktop,ui)
        try validateField(desktop,ui,text,trace:trace)
    }

    private func checkBaseline(_ ticket: Ticket, trace: LayoutTrace) throws {
        do {
            guard try store().baseline(excluding:ticket.id) == ticket.base else { throw Failure.target_changed }
        } catch {
            trace.info.causes = [.database]
            throw error
        }
    }

    private func checkedReturn(_ ui: Launcher<D.Item>, request: String,
                               process: ProcessStamp, ticket: Ticket, trace: LayoutTrace) throws -> () -> Void {
        let post = try desktop.prepareReturn(ui,request:request,process:process)
        guard try launcher(desktop,pid:process.pid,filled:false,trace:trace).matches(ui,trace:trace)
        else { throw Failure.target_changed }
        try checkBaseline(ticket,trace:trace)
        try verifyKeyboard(desktop,ui)
        try validateField(desktop,ui,request,trace:trace)
        try verify(process)
        let blockers = desktop.inputBlockers()
        guard blockers.isEmpty else { throw ReturnBlocked(reasons:blockers) }
        return post
    }

    private func validateObservation(_ ui: Launcher<D.Item>, request: String, process: ProcessStamp,
                                     ticket: Ticket, trace: LayoutTrace) throws {
        try verify(process)
        guard desktop.flag(ui.target.field,kAXFocusedAttribute) == true else {
            trace.info.causes = [.focus]
            throw Failure.target_changed
        }
        try verifyKeyboard(desktop,ui)
        try validateField(desktop,ui,request,trace:trace)
        let blockers = desktop.inputBlockers()
        guard blockers.isEmpty else { throw ReturnBlocked(reasons:blockers) }
        try checkBaseline(ticket,trace:trace)
    }

    // Called only after the sole write to a verified empty field. Never wait for
    // an unstable hierarchy to become acceptable: the next sample must match.
    private func afterInsert(_ initial: Launcher<D.Item>, request: String, process: ProcessStamp,
                             ticket: Ticket, useReturn: Bool, trace: LayoutTrace) throws -> Launcher<D.Item> {
        var first: Launcher<D.Item>?
        for _ in 0..<2 {
            desktop.settle()
            let observed = try launcher(desktop,pid:process.pid,filled:!useReturn,waiting:!useReturn,trace:trace)
            if let first {
                let becameReady = !useReturn && !first.sendEnabled && observed.sendEnabled
                guard observed.matches(first,trace:trace,structureOnly:becameReady)
                else { throw Failure.layout_unstable }
            } else {
                try observed.checkWriteBoundary(from:initial)
            }
            try validateObservation(observed,request:request,process:process,ticket:ticket,trace:trace)
            first = observed
        }
        guard let first else { throw Failure.layout_unstable }
        return first
    }

    private func waitForSend(_ initial: Launcher<D.Item>, request: String, process: ProcessStamp,
                             ticket: Ticket, deadline: Double, samples: Int, trace: LayoutTrace) throws -> Launcher<D.Item> {
        if initial.sendEnabled && now() <= deadline { return initial }
        for _ in 0..<samples {
            desktop.settle()
            let ui = try launcher(desktop, pid: initial.target.pid, filled: true, waiting: true,trace:trace)
            guard ui.matches(initial,trace:trace,structureOnly:true) else { throw Failure.layout_unstable }
            try validateObservation(ui,request:request,process:process,ticket:ticket,trace:trace)
            guard now() <= deadline else { break }
            if ui.sendEnabled { return ui }
        }
        throw Failure.send_unavailable
    }

    func handle(_ arguments: [String], read: () throws -> Data, lock: () throws -> Void) -> (Report, Int32) {
        let trace = LayoutTrace()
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
            var args = arguments
            var handoff: Int32?
            if let i = args.firstIndex(of:"--handoff-fd") {
                guard i > 0, i == args.count - 3, args.first == "run" || args.first == "send",
                      !args.contains("--return-existing"), let fd = Int32(args[i+1]),
                      fd >= 3, String(fd) == args[i+1] else { throw Failure.usage }
                handoff = fd
                args.removeSubrange(i...i+1)
            }
            let activate = args.contains("--activate")
            if activate {
#if EDIT_PROBE
                throw Failure.usage
#else
                let flags = Array(args.dropFirst().dropLast())
                guard args.first == "run" || args.first == "send",
                      flags == ["--activate"] || flags == ["--activate","--return"] || flags == ["--return","--activate"],
                      let last = args.last, UUID(uuidString:last) != nil else { throw Failure.usage }
                args.removeAll { $0 == "--activate" }
#endif
            }
            if args == ["id"] { return (Report(ok: true, code: "id", id: UUID().uuidString),0) }
            if args == ["store-check"] {
                _ = try store().baseline()
                return (Report(ok: true, code: "store_idle"),0)
            }
            guard let mode = args.first else { throw Failure.usage }
            if mode == "release" {
                guard args.count == 3, args[1] == "--confirm-not-received",
                      let uuid = UUID(uuidString: args[2]) else { throw Failure.usage }
                let key = uuid.uuidString
                id = key
                try lock()
                let journal = try openJournal()
                pending = journal.pending
                guard let saved = journal.lookup(key) else { throw Failure.unknown_id }
                try restore(saved)
                try journal.releaseReturn(key, store: store)
                pending = nil
                return report("released",0)
            }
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
                if let prior, prior.stage != .withheld || prior.task != nil || prior.released == true {
                    throw Failure.duplicate_id
                }
                if existing && prior == nil { throw Failure.unknown_id }
                if existing && prior?.process == nil { throw Failure.process_changed }
                guard desktop.trusted else { throw Failure.no_accessibility }
                let pid = try desktop.signedPID()
                let process = try desktop.processStamp(pid)
                if let original = prior?.process, original != process { throw Failure.process_changed }
                guard pending == nil else { throw Failure.other_request }
                let base = try store().baseline(excluding: key)
                attempted = false
                ticket = prior ?? Ticket(id: key, base: base, process: process)
                let request = try ticket.wrap(input)
                if let prior, prior.base != base || prior.hash != ticket.hash { throw Failure.duplicate_id }
                if let prior, prior.process == nil {
                    guard let handoff else { throw Failure.handoff_required }
                    guard prior.transport == nil, prior.released == nil else { throw Failure.duplicate_id }
                    try prior.verifyHandoff(handoff,process:process)
                    try store().verifyUnreceived(prior)
                } else if handoff != nil {
                    // A missing or replaced legacy receipt must not start a fresh request.
                    throw Failure.handoff_invalid
                }
                let activationStart = activate ? now() : nil
                let initial: Launcher<D.Item>
                let reference: Launcher<D.Item>
                let sendDeadline: Double
                let remaining: Int
#if EDIT_PROBE
                guard let probeTicket = prior, probeTicket.id == key, probeTicket.stage == .withheld, probeTicket.submission == nil,
                      args == ["run",key], let mac = desktop as? Mac else { throw Failure.unknown_id }
                initial = try initialLauncher(desktop,process:process,requireKeyboard:true,filled:true,waiting:true,trace:trace)
                guard let original = initial as? Launcher<Mac.Item> else { throw Failure.wrong_target }
                try verifyAndEdit(mac, original, request, probeTicket)
                reference = initial
                sendDeadline = now() + 3
                remaining = 12
#else
                var candidate: Launcher<D.Item>?
                if let since = activationStart {
                    try verifyActivation(process,since:since,front:false)
                    candidate = try activationCandidate(desktop,process:process,trace:trace)
                    try checkBaseline(ticket,trace:trace)
                    try verifyActivation(process,since:since,front:false)
                    try desktop.requestActivation(process,since:since)
                    try verifyActivation(process,since:since,front:true)
                }
                initial = try initialLauncher(desktop,process:process,requireKeyboard:useReturn || activate,trace:trace)
                if let since = activationStart {
                    guard let candidate, initial.matches(candidate,trace:trace) else { throw Failure.target_changed }
                    try requireActivated(process,since:since)
                }
                if existing {
                    guard let prior, prior.id == key, prior.submission == nil else { throw Failure.unknown_id }
                    try validateField(desktop,initial,request,trace:trace)
                    reference = initial
                    sendDeadline = now() + 3
                    remaining = 12
                } else {
                    try validateField(desktop,initial,"",trace:trace)
                    try verify(process)
                    if useReturn {
                        _ = try checkedReturn(initial,request:"",process:process,ticket:ticket,trace:trace)
                    } else if !activate && !desktop.focus(initial.target.field) { throw Failure.editor_disabled }
                    try checkBaseline(ticket,trace:trace)
                    guard try launcher(desktop,pid:pid,filled:false,trace:trace).matches(initial,trace:trace),
                          desktop.flag(initial.target.field,kAXFocusedAttribute) == true else { throw Failure.target_changed }
                    ticket.stage = .withheld
                    if prior == nil { try journal.save(ticket, reserve: false) }
                    try validateField(desktop,initial,"",trace:trace)
                    try verify(process)
                    if useReturn {
                        _ = try checkedReturn(initial,request:"",process:process,ticket:ticket,trace:trace)
                    } else {
                        try validateObservation(initial,request:"",process:process,ticket:ticket,trace:trace)
                    }
                    if let since = activationStart {
                        try activatedBoundary(initial,"",process:process,since:since,ticket:ticket,trace:trace)
                    }
                    guard desktop.insert(initial.target.field, request) else { throw Failure.write_uncertain }
                    sendDeadline = now() + 3
                    remaining = 10
                    reference = try afterInsert(initial,request:request,process:process,ticket:ticket,useReturn:useReturn,trace:trace)
                    if ticket.process == nil {
                        // Never attribute an existing legacy draft to the current process.
                        ticket.process = process
                        try journal.save(ticket,reserve:false)
                    }
                }
#endif
                let filled: Launcher<D.Item>
                if useReturn {
                    filled = try launcher(desktop,pid:pid,filled:false,trace:trace)
                    guard filled.matches(reference,trace:trace) else { throw Failure.target_changed }
                    try validateField(desktop,filled,request,trace:trace)
                    _ = try checkedReturn(filled,request:request,process:process,ticket:ticket,trace:trace)
                    if preflight { return report("return_ready",0) }
                } else {
                    filled = try waitForSend(reference,request:request,process:process,ticket:ticket,
                                             deadline:sendDeadline,samples:remaining,trace:trace)
                }
                let action: () -> Bool
                ticket.stage = .armed
                ticket.transport = useReturn ? .returnKey : .button
                try journal.save(ticket, reserve: true)
                do {
                    try checkBaseline(ticket,trace:trace)
                    guard try launcher(desktop,pid:pid,filled:!useReturn,trace:trace).matches(filled,trace:trace),
                          desktop.flag(filled.target.field,kAXFocusedAttribute) == true
                    else { throw Failure.target_changed }
                    try checkBaseline(ticket,trace:trace)
                    try validateField(desktop,filled,request,trace:trace)
#if EDIT_PROBE
                    guard let final = filled as? Launcher<Mac.Item> else { throw Failure.target_changed }
                    try verifyAndEdit(mac,final,request,probeTicket,checkOnly:true)
#endif
                    if useReturn {
                        let post = try checkedReturn(filled,request:request,process:process,ticket:ticket,trace:trace)
                        action = { post(); return true }
                    } else {
                        try validateObservation(filled,request:request,process:process,ticket:ticket,trace:trace)
                        action = { desktop.press(filled.button) }
                    }
                    try verify(process)
                    if let since = activationStart {
                        try activatedBoundary(filled,request,process:process,since:since,ticket:ticket,trace:trace)
                    }
                    if !useReturn { try verifySend(desktop,filled) }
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
                    // Absence in one snapshot cannot rule out manual submission or DB lag.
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
            var stopped = report(failure.rawValue,failure.exitCode)
            stopped.0.layout = trace.diagnostic(failure)
            return stopped
        }
    }
}
