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

let (report, status) = run(Array(CommandLine.arguments.dropFirst()), Mac(),
                           read: stdinLine, lock: lockExecutable, delay: { Thread.sleep(forTimeInterval: 5) })
let encoder = JSONEncoder()
encoder.outputFormatting = .sortedKeys
if var json = try? encoder.encode(report) {
    json.append(10)
    do { try FileHandle.standardOutput.write(contentsOf: json) }
    catch { exit(6) }
    exit(status)
}
exit(6)
