import CryptoKit
import Foundation

func digest(_ s: String) -> Data { Data(SHA256.hash(data: Data(s.utf8))) }

struct Ticket: Codable {
    enum Stage: String, Codable { case armed, attempted, withheld }
    let id: String
    let base: Baseline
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
    func receiptDate() throws -> Date {
        guard let date = try url.resourceValues(forKeys: [.creationDateKey]).creationDate
        else { throw Failure.ticket_error }
        return date
    }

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
                      previous.hash == ticket.hash, previous.base == ticket.base
                else { throw Failure.duplicate_id }
            }
            next.pending = ticket.id
        } else if next.pending == ticket.id && (ticket.task != nil || ticket.stage == .withheld) {
            next.pending = nil
        }
        next.tickets[ticket.id] = ticket
        do { try JSONEncoder().encode(next).write(to: url, options: .atomic) }
        catch { throw Failure.ticket_error }
        entries = next
    }
}
