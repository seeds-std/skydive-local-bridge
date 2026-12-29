import CryptoKit
import Foundation

func digest(_ s: String) -> Data { Data(SHA256.hash(data: Data(s.utf8))) }

struct ProcessStamp: Codable, Equatable {
    let pid: pid_t
    let launched: Date
}

struct Ticket: Codable {
    enum Stage: String, Codable { case armed, attempted, withheld }
    enum Transport: String, Codable { case button, returnKey }
    let id: String
    let base: Baseline
    // Missing on old tickets. Never reconstruct identity from the journal's file dates.
    var process: ProcessStamp?
    var transport: Transport?
    var released: Bool?
    var start = "B" + UUID().uuidString.prefix(8) + ":"
    var end = ":" + UUID().uuidString.prefix(8)
    var hash = Data()
    var stage = Stage.armed
    var task: Int64?
    var submission: UUID?
    // Last confirmed terminal state. Optional for receipts from earlier builds.
    var finished: Bool?

    static func tag(_ id: String) -> String { "[Bridge \(id)] " }
    var tag: String { Self.tag(id) }

    // Comparison only. The consumer derives the identity independently from the signed app.
    func handoff(_ stamp: ProcessStamp) -> Data {
        let bits = stamp.launched.timeIntervalSinceReferenceDate.bitPattern
        return digest("v1|\(id)|\(base.file)|\(base.high)|\(hash.base64EncodedString())|\(stamp.pid)|\(bits)")
    }

    // A separate inherited anonymous pipe. Require exactly one frame and EOF
    // within one monotonic deadline, including when the writer stalls mid-frame.
    func verifyHandoff(_ fd: Int32, process: ProcessStamp) throws {
        var st = stat()
        let flags = fcntl(fd,F_GETFL)
        guard fd >= 3, fstat(fd,&st) == 0, st.st_mode & S_IFMT == S_IFIFO, st.st_nlink == 0,
              flags >= 0, flags & O_ACCMODE == O_RDONLY,
              fcntl(fd,F_SETFL,flags | O_NONBLOCK) == 0 else { throw Failure.handoff_invalid }
        defer { _ = fcntl(fd,F_SETFL,flags) }
        let end = ProcessInfo.processInfo.systemUptime + 0.5
        var p = pollfd(fd:fd,events:Int16(POLLIN),revents:0)
        var data = Data()
        var buffer = [UInt8](repeating:0,count:33)
        while true {
            let remaining = end - ProcessInfo.processInfo.systemUptime
            guard remaining > 0, poll(&p,1,Int32(ceil(remaining * 1000))) == 1,
                  p.revents & Int16(POLLERR | POLLNVAL) == 0 else { throw Failure.handoff_invalid }
            let n = Darwin.read(fd,&buffer,33 - data.count)
            guard n >= 0, data.count + n <= 32, ProcessInfo.processInfo.systemUptime <= end
            else { throw Failure.handoff_invalid }
            if n == 0 { break }
            data.append(contentsOf:buffer.prefix(n))
        }
        guard data.count == 32 else { throw Failure.handoff_invalid }
        guard data == handoff(process) else { throw Failure.process_changed }
    }

    private var instruction: String {
        " After success, set the final task title to the short answer only, prefixed with \(start) and suffixed with \(end) (omit spaces around the answer). Do not repeat the task."
    }

    mutating func wrap(_ input: String) throws -> String {
        let request = tag + "Task: " + input + instruction
        guard request.utf16.count <= 800, input == input.trimmingCharacters(in: .whitespaces)
        else { throw Failure.invalid_input }
        hash = digest(request)
        return request
    }

    func answer(_ record: TaskRecord) throws -> String {
        let prefix = tag + "Task: "
        guard record.request.hasPrefix(prefix), record.request.hasSuffix(instruction),
              let title = record.title, title.hasPrefix(start), title.hasSuffix(end),
              title.count > start.count + end.count else { throw Failure.invalid_reply }
        let body = String(title.dropFirst(start.count).dropLast(end.count))
        let input = String(record.request.dropFirst(prefix.count).dropLast(instruction.count))
        // An answer may be a choice or a literal quoted in the task. Reject the
        // entire echoed task (including whitespace changes) and nested envelopes.
        func normalized(_ value: String) -> String {
            value.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ").lowercased()
        }
        guard body == body.trimmingCharacters(in: .whitespacesAndNewlines),
              (try? message(Data(body.utf8))) == body,
              !body.contains(start), !body.contains(end), !body.localizedCaseInsensitiveContains(id),
              !body.localizedCaseInsensitiveContains("[Bridge "),
              body.range(of: "B[0-9A-F]{8}:.*:[0-9A-F]{8}",options:[.regularExpression,.caseInsensitive]) == nil,
              !input.isEmpty, !normalized(body).contains(normalized(input)),
              !body.localizedCaseInsensitiveContains("set the final task title")
        else { throw Failure.invalid_reply }
        return body
    }
}

// Keep only matching metadata. Atomic replacement under a process-wide exclusive lock.
// Armed is durable before AXPress: after a crash it is unsafe to assume the click failed.
final class Journal {
    struct Entries: Codable {
        var pending: String?
        var tickets: [String: Ticket] = [:]
    }
    private var entries = Entries()
    private let url: URL
    private let fd: Int32
    var pending: String? { entries.pending }

    init(directory: URL) throws {
        let path = directory.path
        var st = stat()
        guard mkdir(path, 0o700) == 0 || errno == EEXIST,
              lstat(path, &st) == 0, st.st_mode & S_IFMT == S_IFDIR,
              st.st_uid == getuid(), st.st_mode & 0o077 == 0 else { throw Failure.ticket_error }
        fd = open(path + "/lock", O_CREAT | O_RDWR | O_NOFOLLOW | O_EXLOCK | O_NONBLOCK | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Failure.busy }
        url = directory.appendingPathComponent("tickets.json")
        if lstat(url.path, &st) == 0 {
            guard st.st_mode & S_IFMT == S_IFREG, st.st_uid == getuid(), st.st_nlink == 1,
                  let data = try? Data(contentsOf: url),
                  let saved = try? JSONDecoder().decode(Entries.self, from: data)
            else { throw Failure.ticket_error }
            entries = saved
        } else if errno != ENOENT { throw Failure.ticket_error }
    }

    deinit { close(fd) }
    func lookup(_ id: String) -> Ticket? { entries.tickets[id] }

    func save(_ ticket: Ticket, reserve: Bool) throws {
        var next = entries
        if reserve {
            guard next.pending == nil else { throw Failure.other_request }
            if let previous = next.tickets[ticket.id] {
                guard previous.stage == .withheld, previous.task == nil,
                      previous.hash == ticket.hash, previous.base == ticket.base,
                      previous.process != nil, previous.process == ticket.process
                else { throw Failure.duplicate_id }
            }
            next.pending = ticket.id
        } else if next.pending == ticket.id && (ticket.task != nil || ticket.stage == .withheld) {
            next.pending = nil
        }
        next.tickets[ticket.id] = ticket
        try persist(next)
    }

    // The caller holds both locks. Preserve the attempted ID even if a task appears later.
    func releaseReturn(_ id: String, store: () throws -> Store) throws {
        guard entries.pending == id, var ticket = entries.tickets[id], ticket.id == id,
              ticket.stage == .attempted, ticket.transport == .returnKey, ticket.released != true,
              ticket.task == nil, ticket.submission == nil, ticket.finished == nil,
              let process = ticket.process, process.pid > 0, process.launched.timeIntervalSince1970.isFinite,
              ticket.hash.count == 32, ticket.base.high >= 0,
              !entries.tickets.contains(where: { key, other in
                  key != other.id || (key != id && other.stage != .withheld &&
                      other.task == nil && other.released != true)
              }) else { throw Failure.release_refused }
        try store().verifyUnreceived(ticket)
        var next = entries
        ticket.released = true
        next.tickets[id] = ticket
        next.pending = nil
        try store().verifyUnreceived(ticket)
        try persist(next)
    }

    private func persist(_ next: Entries) throws {
        do { try JSONEncoder().encode(next).write(to: url, options: .atomic) }
        catch { throw Failure.ticket_error }
        entries = next
    }
}
