import XCTest
@testable import DewCore

final class LocalChatTranscriptTests: XCTestCase {
  func testTranscriptAppliesEventsAndRoundTrips() throws {
    var transcript = LocalChatTranscript(meta: .init(agent: .pi, model: "provider/model", cwd: "/tmp"))
    let turnID = UUID()
    transcript.beginTurn(id: turnID, question: .init(text: "Open example.com", page: .init(url: "https://example.com", title: "Example")))
    transcript.apply(.textDelta("Hello "))
    transcript.apply(.textDelta("world"))
    transcript.apply(.reasoningDelta("thinking "))
    transcript.apply(.reasoningDelta("more"))
    let call = LocalToolCall(toolCallID: "call-1", name: "open", input: ["url": "https://example.com"], status: .running)
    transcript.apply(.toolStarted(call))
    transcript.applyApprovalRequest(LocalApprovalRequest(id: "req-1", toolCallID: "call-1", title: "Allow open?", options: []))
    XCTAssertEqual(transcript.turns[0].answer.blocks.compactMap { block -> LocalToolStatus? in
      if case .tool(let tool) = block { return tool.status }
      return nil
    }, [.awaitingApproval])
    transcript.applyApprovalResolution(requestID: "req-1", decision: .allowOnce)
    var finished = call
    finished.status = .completed
    finished.resultPreview = "opened"
    transcript.apply(.toolFinished(finished))
    transcript.apply(.usage(LocalTokenUsage(inputTokens: 10, outputTokens: 20)))
    transcript.apply(.turnFinished(turnID: turnID, stopReason: .completed, error: nil))

    XCTAssertEqual(transcript.turns[0].answer.status, .done)
    XCTAssertEqual(transcript.turns[0].answer.usage?.outputTokens, 20)
    let text = transcript.turns[0].answer.blocks.compactMap { block -> String? in
      if case .text(_, let text) = block { return text }
      return nil
    }.joined()
    XCTAssertEqual(text, "Hello world")
    let tools = transcript.turns[0].answer.blocks.compactMap { block -> LocalChatTranscript.ToolBlock? in
      if case .tool(let tool) = block { return tool }
      return nil
    }
    XCTAssertEqual(tools.count, 1)
    XCTAssertEqual(tools[0].status, .completed)
    XCTAssertEqual(tools[0].resultPreview, "opened")

    let encoded = try transcript.encodedString()
    guard case .decoded(let decoded) = LocalChatTranscript.decodeResult(encoded) else {
      return XCTFail("expected decoded transcript")
    }
    XCTAssertEqual(decoded.meta.agent, .pi)
    XCTAssertEqual(decoded.meta.model, "provider/model")
    XCTAssertEqual(decoded.turns.count, 1)
    XCTAssertEqual(decoded.turns[0].answer.blocks.count, transcript.turns[0].answer.blocks.count)
    XCTAssertEqual(decoded.turns[0].answer.status, .done)
    XCTAssertEqual(decoded.turns[0].answer.usage, transcript.turns[0].answer.usage)
    XCTAssertEqual(decoded.turns[0].answer.blocks[0], transcript.turns[0].answer.blocks[0])
    XCTAssertEqual(decoded.turns[0].answer.blocks[2], transcript.turns[0].answer.blocks[2])
    XCTAssertEqual(decoded.turns[0].answer.blocks[3], transcript.turns[0].answer.blocks[3])
  }

  func testDecodeKeepsCorruptAndNewerRawStrings() throws {
    guard case .empty = LocalChatTranscript.decodeResult(nil) else { return XCTFail("nil is empty") }
    guard case .empty = LocalChatTranscript.decodeResult("  \n") else { return XCTFail("blank is empty") }
    let corruptRaw = #"{"not":"a transcript"}"#
    guard case .corrupt(let corruptRaw2, _) = LocalChatTranscript.decodeResult(corruptRaw) else {
      return XCTFail("expected corrupt")
    }
    XCTAssertEqual(corruptRaw2, corruptRaw)
    guard case .corrupt(let badJSON, _) = LocalChatTranscript.decodeResult("{") else { return XCTFail("invalid JSON") }
    XCTAssertEqual(badJSON, "{")
    let newer = #"{"format":"dew.localChat","version":99,"meta":{"agent":"pi"},"turns":[]}"#
    guard case .unknownVersion(let raw, let version) = LocalChatTranscript.decodeResult(newer) else {
      return XCTFail("expected newer version")
    }
    XCTAssertEqual(raw, newer)
    XCTAssertEqual(version, 99)
  }

  func testTranscriptTrimsToolBodiesThenOldTurnsUnderBudget() throws {
    var transcript = LocalChatTranscript(meta: .init(agent: .dsh, cwd: "/tmp"))
    for index in 0..<8 {
      let id = UUID()
      transcript.beginTurn(id: id, question: .init(text: "Question \(index) " + String(repeating: "q", count: 500)))
      transcript.apply(.textDelta("Answer \(index) " + String(repeating: "a", count: 500)))
      transcript.apply(.toolStarted(LocalToolCall(toolCallID: "call-\(index)", name: "read", status: .running)))
      var call = LocalToolCall(toolCallID: "call-\(index)", name: "read", status: .completed)
      call.resultPreview = String(repeating: "r", count: 12_000)
      call.images = [LocalAgentImage(mimeType: "image/png", dataBase64: String(repeating: "A", count: 50_000))]
      transcript.apply(.toolFinished(call))
      transcript.apply(.turnFinished(turnID: id, stopReason: .completed, error: nil))
    }
    let before = transcript.encodedSize()
    XCTAssertGreaterThan(before, 500_000)
    transcript.enforceLimits(maxBytes: 32_000)
    XCTAssertLessThanOrEqual(transcript.encodedSize(), 32_000)
    XCTAssertGreaterThan(transcript.trimmed.toolResults, 0)
    let encoded = try transcript.encodedString()
    XCTAssertFalse(encoded.contains(String(repeating: "A", count: 1000)), "base64 images are not persisted")
    // The most recent text stays readable.
    let decoded: LocalChatTranscript
    guard case .decoded(let value) = LocalChatTranscript.decodeResult(encoded) else { return XCTFail("expected decoded") }
    decoded = value
    let lastText = decoded.turns.last?.answer.blocks.compactMap { block -> String? in
      if case .text(_, let text) = block { return text }
      return nil
    }.joined() ?? ""
    XCTAssertTrue(lastText.hasPrefix("Answer 7"), lastText)
  }

  func testEventQueueIsBoundedAndClosesCleanly() async {
    let queue = LocalAgentEventQueue(capacity: 3)
    for index in 0..<5 { queue.push(.textDelta("\(index)")) }
    XCTAssertEqual(queue.count, 3)
    XCTAssertEqual(queue.dropped, 2)
    XCTAssertEqual(queue.drain(), [.textDelta("2"), .textDelta("3"), .textDelta("4")])
    let waiter = Task { await queue.next() }
    try? await Task.sleep(for: .milliseconds(20))
    queue.push(.notice("late"))
    let got = await waiter.value
    XCTAssertEqual(got, .notice("late"))
    queue.close()
    queue.push(.notice("ignored"))
    let ended = await queue.next()
    XCTAssertNil(ended)
  }

  func testMarkInterruptedSettlesStreamingTurnAndPendingApproval() {
    var transcript = LocalChatTranscript(meta: .init(agent: .pi))
    transcript.beginTurn(question: .init(text: "Open it"))
    transcript.apply(.textDelta("partial"))
    transcript.applyApprovalRequest(.init(id: "req-1", toolCallID: "call-1", title: "Allow open?",
                                          options: [.init(id: "allow", title: "Allow once", kind: .allowOnce)]))
    XCTAssertTrue(transcript.markInterrupted())
    XCTAssertEqual(transcript.turns[0].answer.status, .interrupted)
    guard case .approval(let approval) = transcript.turns[0].answer.blocks.last else {
      return XCTFail("expected approval block")
    }
    XCTAssertEqual(approval.decision, .cancel)
    XCTAssertEqual(approval.answeredByPerson, false)
    XCTAssertFalse(transcript.markInterrupted())
  }
}
