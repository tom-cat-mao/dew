import XCTest
@testable import DewCore

final class JSONLineProcessTests: XCTestCase {
  func testProcessFramesLinesStripsCarriageReturnAndExitsOnStdinClose() async throws {
    let lines = AsyncInbox<Data>()
    let exits = AsyncInbox<(Int32?, Int32?)>()
    let configuration = LocalAgentTransportConfiguration(executable: URL(fileURLWithPath: "/bin/cat"), arguments: [],
                                                         environment: ["PATH": "/usr/bin:/bin"], label: "cat")
    let process = JSONLineProcess(configuration: configuration)
    try process.start(onLine: { lines.push($0) }, onStderr: { _ in }, onExit: { code, signal in exits.push((code, signal)) })
    XCTAssertGreaterThan(process.processID, 0)
    XCTAssertNotNil(process.session)
    try process.writeLine(Data("{\"a\":1}".utf8))
    let first = await lines.next()
    XCTAssertEqual(first.map { String(decoding: $0, as: UTF8.self) }, "{\"a\":1}")
    try process.writeLine(Data("line\r".utf8))
    let second = await lines.next()
    XCTAssertEqual(second.map { String(decoding: $0, as: UTF8.self) }, "line")
    process.closeStdin()
    let exit = await exits.next()
    XCTAssertEqual(exit?.0, 0)
    XCTAssertNil(exit?.1)
  }

  func testProcessTerminateStopsProcessGroup() async throws {
    let exits = AsyncInbox<(Int32?, Int32?)>()
    let configuration = LocalAgentTransportConfiguration(executable: URL(fileURLWithPath: "/bin/sh"),
                                                         arguments: ["-c", "sleep 30"],
                                                         environment: ["PATH": "/usr/bin:/bin"], label: "sleep")
    let process = JSONLineProcess(configuration: configuration)
    try process.start(onLine: { _ in }, onStderr: { _ in }, onExit: { code, signal in exits.push((code, signal)) })
    let child = process.processID
    await process.terminate(grace: 0.2)
    let exit = await exits.next(timeout: 2)
    XCTAssertNotNil(exit)
    // The child is gone or a killed zombie reaped by the process source.
    var status: Int32 = 0
    let waited = waitpid(child, &status, WNOHANG)
    XCTAssertTrue(waited == child || waited == -1 || ProcessTree.startTime(child) == nil)
  }
}
