import Foundation

func stdinLine() throws -> Data {
    guard isatty(STDIN_FILENO) == 0 else { throw Failure.invalid_input }
    let input = FileHandle.standardInput
    var data = Data()
    while let chunk = try input.read(upToCount: 1027 - data.count), !chunk.isEmpty {
        data.append(chunk)
        if data.count > 1026 { throw Failure.invalid_input }
    }
    return data
}

func main(_ args: [String]) -> (Report, Int32) {
    if let command = args.first, ["run","send","wait","result","id","store-check","return-check","release"].contains(command) {
        let automation = Automation(desktop: Mac(), store: Store.current, openJournal: {
            guard let dir = Bundle.main.executableURL?.deletingLastPathComponent() else { throw Failure.ticket_error }
            return try Journal(directory: dir.appendingPathComponent("bridge-receipts"))
        })
        return automation.handle(args, read: stdinLine, lock: lockExecutable)
    }
    return run(args, Mac(), read: stdinLine, lock: lockExecutable, delay: { Thread.sleep(forTimeInterval: 5) })
}

let (report, status) = main(Array(CommandLine.arguments.dropFirst()))
let encoder = JSONEncoder()
encoder.outputFormatting = .sortedKeys
if var json = try? encoder.encode(report) {
    json.append(10)
    do { try FileHandle.standardOutput.write(contentsOf: json) }
    catch { exit(6) }
    exit(status)
}
exit(6)
