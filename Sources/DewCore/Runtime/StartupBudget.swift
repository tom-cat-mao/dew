import Foundation

/// Startup work categories: what the first picture or first key needs, and what can wait past it.
public enum StartupTaskClass: String, Sendable, CaseIterable {
  case essential
  case nonessential
}

/// The startup deferral policy derived from the memory profile and A/B environment hooks
/// (`DEW_STARTUP_DEFER_MS`, `DEW_FIRST_PAGE_WAIT_MS`). `automatic` and `unrestricted` keep zero extra delay and the
/// existing 0.45 s first-page wait.
public struct StartupDeferralPolicy: Sendable, Equatable {
  public var nonessentialDelay: TimeInterval
  public var firstPageWaitLimit: TimeInterval

  public init(nonessentialDelay: TimeInterval = 0, firstPageWaitLimit: TimeInterval = FirstPageWaitBudget.defaultLimit) {
    self.nonessentialDelay = max(0, nonessentialDelay)
    self.firstPageWaitLimit = max(0.1, firstPageWaitLimit)
  }

  public static func policy(for profile: MemoryProfile,
                            environment: [String: String] = ProcessInfo.processInfo.environment) -> StartupDeferralPolicy {
    let derived = ResourceProfileCenter.policy(forMemory: ProcessInfo.processInfo.physicalMemory, profile: profile,
                                               environment: environment)
    return StartupDeferralPolicy(nonessentialDelay: derived.nonessentialStartupDelay,
                                 firstPageWaitLimit: derived.firstPageWaitLimit)
  }

  public func delay(for task: StartupTaskClass) -> TimeInterval {
    task == .essential ? 0 : nonessentialDelay
  }
}

/// A first-page wait cap measured on an injected clock: the restored-tab chrome and cold-launch external-link gates
/// stop waiting when the page is ready, the person types or clicks, or this budget runs out, whichever comes first.
public struct FirstPageWaitBudget: Sendable, Equatable {
  /// The wait before there was a choice (and for `automatic`).
  public static let defaultLimit: TimeInterval = 0.45
  /// The budget this launch uses (`DEW_FIRST_PAGE_WAIT_MS`, else 0.45 s).
  public static var launchLimit: TimeInterval { ResourceProfileCenter.firstPageWaitLimit() }

  /// A gate's own default wait, overridden when `DEW_FIRST_PAGE_WAIT_MS` asks for another budget.
  public static func launchLimited(_ fallback: TimeInterval) -> TimeInterval {
    ProcessInfo.processInfo.environment["DEW_FIRST_PAGE_WAIT_MS"] == nil ? fallback : launchLimit
  }

  public let limit: TimeInterval
  public let startedAt: Date

  public init(limit: TimeInterval = defaultLimit, startedAt: Date = Date()) {
    self.limit = max(0, limit)
    self.startedAt = startedAt
  }

  public var deadline: Date { startedAt.addingTimeInterval(limit) }
  public func remaining(at date: Date) -> TimeInterval { max(0, deadline.timeIntervalSince(date)) }
  public func isExpired(at date: Date) -> Bool { date >= deadline }

  /// Whether a gate should keep holding the shell for the first page at `date`.
  public func shouldWait(firstPageReady: Bool, userInput: Bool, at date: Date) -> Bool {
    guard !firstPageReady, !userInput else { return false }
    return !isExpired(at: date)
  }
}

/// A deterministic queue of named startup tasks with fake-clock tests: essential tasks are due at the first frame,
/// nonessential ones after their policy delay following the first frame (or their own scheduled time if later).
public struct StartupDeferralQueue: Sendable, Equatable {
  public struct Task: Sendable, Equatable {
    public var name: String
    public var kind: StartupTaskClass
    public var scheduledAt: Date
    public var dueAt: Date?
  }

  public private(set) var tasks: [Task] = []
  public private(set) var firstFrameAt: Date?

  public init() {}

  public mutating func add(_ name: String, kind: StartupTaskClass, at date: Date) {
    tasks.append(Task(name: name, kind: kind, scheduledAt: date, dueAt: kind == .essential ? date : nil))
  }

  /// Marks the first frame committed; nonessential tasks now become due after the policy's delay.
  public mutating func firstFrameCommitted(at date: Date, policy: StartupDeferralPolicy) {
    firstFrameAt = date
    for index in tasks.indices where tasks[index].kind == .nonessential && tasks[index].dueAt == nil {
      let delayed = date.addingTimeInterval(policy.nonessentialDelay)
      tasks[index].dueAt = max(delayed, tasks[index].scheduledAt)
    }
  }

  /// Task names due at `date`, in insertion order, marking them done.
  public mutating func takeDue(at date: Date) -> [String] {
    var out: [String] = []
    for index in tasks.indices {
      guard let due = tasks[index].dueAt, due <= date, !tasks[index].name.isEmpty else { continue }
      out.append(tasks[index].name)
      tasks[index].dueAt = nil
      tasks[index].name = ""
    }
    return out
  }
}
