import Foundation

/// A bounded, thread-safe queue of runtime events. A slow or stopped consumer never lets memory grow without bound:
/// when full, the oldest event is dropped and counted. Waiters are resumed in FIFO order and exactly once.
public final class LocalAgentEventQueue: @unchecked Sendable {
  public let capacity: Int
  private let lock = NSLock()
  private var buffer: [LocalAgentEvent] = []
  private var waiters: [(id: UInt64, continuation: CheckedContinuation<LocalAgentEvent?, Never>)] = []
  private var nextWaiterID: UInt64 = 0
  private var closed = false
  private var droppedCount = 0

  public init(capacity: Int = 512) {
    self.capacity = max(1, capacity)
  }

  private func locked<T>(_ body: () -> T) -> T {
    lock.lock()
    defer { lock.unlock() }
    return body()
  }

  public var dropped: Int { locked { droppedCount } }

  public var count: Int { locked { buffer.count } }

  public func push(_ event: LocalAgentEvent) {
    enum Action { case none, deliver(CheckedContinuation<LocalAgentEvent?, Never>) }
    let action: Action = locked {
      guard !closed else { return .none }
      if !waiters.isEmpty {
        let waiter = waiters.removeFirst()
        return .deliver(waiter.continuation)
      }
      buffer.append(event)
      if buffer.count > capacity {
        buffer.removeFirst(buffer.count - capacity)
        droppedCount += 1
      }
      return .none
    }
    if case .deliver(let continuation) = action { continuation.resume(returning: event) }
  }

  private func takeImmediate() -> LocalAgentEvent?? {
    // nil: must wait; .some(nil): closed; .some(.some(event)): an event.
    locked {
      if !buffer.isEmpty { return .some(buffer.removeFirst()) }
      if closed { return .some(nil) }
      return nil
    }
  }

  /// The next event, or nil once closed and drained.
  public func next() async -> LocalAgentEvent? {
    if let immediate = takeImmediate() { return immediate }
    let id: UInt64 = locked {
      nextWaiterID &+= 1
      return nextWaiterID
    }
    return await withCheckedContinuation { continuation in
      enum Registration { case immediate(LocalAgentEvent?), wait }
      let registration: Registration = locked {
        if !buffer.isEmpty {
          return .immediate(buffer.removeFirst())
        }
        if closed {
          return .immediate(nil)
        }
        waiters.append((id, continuation))
        return .wait
      }
      if case .immediate(let event) = registration { continuation.resume(returning: event) }
    }
  }

  /// Closes the queue: buffered events remain available to `next()`, then it returns nil. New pushes are ignored.
  public func close() {
    let pending = locked { () -> [CheckedContinuation<LocalAgentEvent?, Never>] in
      guard !closed else { return [] }
      closed = true
      let all = waiters.map(\.continuation)
      waiters.removeAll()
      return all
    }
    for continuation in pending { continuation.resume(returning: nil) }
  }

  /// Removes and returns buffered events (for tests and terminal snapshots).
  public func drain() -> [LocalAgentEvent] {
    locked {
      let events = buffer
      buffer.removeAll()
      return events
    }
  }
}
