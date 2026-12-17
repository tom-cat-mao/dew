import Darwin
import Foundation

/// A window as the idle-suspension policy sees it. Hidden, idle, nonessential windows are suspended after the policy's
/// threshold; anything the person sees or hears, is recording, or an agent is using is always protected.
public struct IdleWindowSnapshot: Sendable, Equatable {
  public var id: UUID
  public var lastActivity: Date
  public var isVisible: Bool
  public var isKey: Bool
  public var isMinimized: Bool
  public var isOccluded: Bool
  public var isAudible: Bool
  public var isPlayingVideo: Bool
  public var isRecording: Bool
  public var hasActiveAgent: Bool
  public var isEssential: Bool

  public init(id: UUID, lastActivity: Date, isVisible: Bool = false, isKey: Bool = false, isMinimized: Bool = false,
              isOccluded: Bool = false, isAudible: Bool = false, isPlayingVideo: Bool = false, isRecording: Bool = false,
              hasActiveAgent: Bool = false, isEssential: Bool = false) {
    self.id = id; self.lastActivity = lastActivity; self.isVisible = isVisible; self.isKey = isKey
    self.isMinimized = isMinimized; self.isOccluded = isOccluded; self.isAudible = isAudible
    self.isPlayingVideo = isPlayingVideo; self.isRecording = isRecording; self.hasActiveAgent = hasActiveAgent
    self.isEssential = isEssential
  }

  /// Whether it must stay running: shown, focused, audible, playing video, recording, or used by an agent.
  public var isProtected: Bool {
    isEssential || isVisible || isKey || isAudible || isPlayingVideo || isRecording || hasActiveAgent
  }
}

/// The roles of processes the idle policy may see. Chromium's essential helpers are kept by default; only explicitly
/// registered nonessential processes (for example an idle sidecar) can be suspended.
public enum IdleProcessRole: String, Sendable, CaseIterable {
  case browser
  case gpu
  case network
  case audio
  case extensionProcess = "extension"
  case renderer
  case agent
  case utility
  case helper
  case other
}

public struct IdleProcessSnapshot: Sendable, Equatable {
  public var pid: Int32
  public var role: IdleProcessRole
  public var startTime: UInt64
  public var lastActivity: Date?
  public var isIdle: Bool
  public var isEssential: Bool

  public init(pid: Int32, role: IdleProcessRole, startTime: UInt64 = 0, lastActivity: Date? = nil, isIdle: Bool = false,
              isEssential: Bool = false) {
    self.pid = pid; self.role = role; self.startTime = startTime; self.lastActivity = lastActivity; self.isIdle = isIdle
    self.isEssential = isEssential
  }
}

public struct IdleSuspensionConfiguration: Sendable, Equatable {
  public var windowIdleThreshold: TimeInterval
  public var processIdleThreshold: TimeInterval
  public var allowlistRoles: Set<IdleProcessRole>
  public var allowlistPIDs: Set<Int32>

  public init(windowIdleThreshold: TimeInterval = 300, processIdleThreshold: TimeInterval = 300,
              allowlistRoles: Set<IdleProcessRole> = IdleSuspensionConfiguration.defaultEssentialRoles,
              allowlistPIDs: Set<Int32> = []) {
    self.windowIdleThreshold = max(0, windowIdleThreshold)
    self.processIdleThreshold = max(0, processIdleThreshold)
    self.allowlistRoles = allowlistRoles
    self.allowlistPIDs = allowlistPIDs
  }

  /// Roles that are never suspended: the browser process, GPU, network and audio services, extensions and agents.
  public static let defaultEssentialRoles: Set<IdleProcessRole> = [
    .browser, .gpu, .network, .audio, .extensionProcess, .agent,
  ]
}

/// A plan produced by an evaluation or an event: windows/processes to suspend or resume, only transitions.
public struct IdleSuspensionPlan: Sendable, Equatable {
  public var windowsToSuspend: Set<UUID> = []
  public var windowsToResume: Set<UUID> = []
  public var processesToSuspend: [Int32] = []
  public var processesToResume: [Int32] = []

  public init() {}
  public var isEmpty: Bool {
    windowsToSuspend.isEmpty && windowsToResume.isEmpty && processesToSuspend.isEmpty && processesToResume.isEmpty
  }
}

public enum IdleSuspensionEvent: Sendable, Equatable {
  case activity(windowID: UUID?)
  case windowShown(UUID)
  case audioStarted(UUID)
  case videoStarted(UUID)
  case recordingStarted(UUID)
  case agentStarted(UUID)
  case appActivated
  case processActivity(Int32)
}

/// Pure idle window/process suspension state machine: evaluates snapshots on a clock and handles event-triggered
/// resume. The app uses the window half to free idle windows' hidden pages through the existing suspension path; the
/// process half is a conservative allowlisted policy (actual signaling only happens through `IdleProcessSignaling`, and
/// Chromium's helpers are never registered for suspension).
public struct IdleSuspensionController: Sendable, Equatable {
  public private(set) var configuration: IdleSuspensionConfiguration
  public private(set) var suspendedWindows: Set<UUID> = []
  public private(set) var suspendedProcesses: [Int32: UInt64] = [:]
  /// When an evaluated snapshot was last active, and event-triggered activity seen since: a stale snapshot passed again
  /// after an event still waits a full threshold after the event rather than suspending immediately.
  private var lastWindowActivity: [UUID: Date] = [:]
  private var lastProcessActivity: [Int32: Date] = [:]

  public init(configuration: IdleSuspensionConfiguration = IdleSuspensionConfiguration()) {
    self.configuration = configuration
  }

  public mutating func update(configuration: IdleSuspensionConfiguration) {
    self.configuration = configuration
  }

  public func isEssential(_ process: IdleProcessSnapshot) -> Bool {
    process.isEssential || configuration.allowlistRoles.contains(process.role) || configuration.allowlistPIDs.contains(process.pid)
  }

  /// Evaluates the current windows and processes at `now`, returning transitions to apply.
  public mutating func evaluate(windows: [IdleWindowSnapshot], processes: [IdleProcessSnapshot] = [],
                                at now: Date) -> IdleSuspensionPlan {
    var plan = IdleSuspensionPlan()
    let windowIDs = Set(windows.map(\.id))
    for suspended in suspendedWindows where !windowIDs.contains(suspended) {
      suspendedWindows.remove(suspended)
      plan.windowsToResume.insert(suspended)
    }
    for window in windows {
      let last = max(window.lastActivity, lastWindowActivity[window.id] ?? .distantPast)
      lastWindowActivity[window.id] = last
      if window.isProtected {
        if suspendedWindows.remove(window.id) != nil { plan.windowsToResume.insert(window.id) }
      } else if !suspendedWindows.contains(window.id),
                now.timeIntervalSince(last) >= configuration.windowIdleThreshold {
        suspendedWindows.insert(window.id)
        plan.windowsToSuspend.insert(window.id)
      }
    }
    let livePIDs = Set(processes.map(\.pid))
    for pid in suspendedProcesses.keys where !livePIDs.contains(pid) {
      suspendedProcesses[pid] = nil
      plan.processesToResume.append(pid)
    }
    for process in processes {
      if isEssential(process) {
        if suspendedProcesses.removeValue(forKey: process.pid) != nil { plan.processesToResume.append(process.pid) }
        continue
      }
      if let activity = process.lastActivity {
        lastProcessActivity[process.pid] = max(activity, lastProcessActivity[process.pid] ?? .distantPast)
      }
      let last = max(process.lastActivity ?? .distantPast, lastProcessActivity[process.pid] ?? .distantPast)
      let idle: Bool
      if process.isIdle {
        idle = true
      } else if process.lastActivity != nil {
        idle = now.timeIntervalSince(last) >= configuration.processIdleThreshold
      } else {
        idle = false
      }
      if idle {
        if suspendedProcesses[process.pid] == nil {
          suspendedProcesses[process.pid] = process.startTime
          plan.processesToSuspend.append(process.pid)
        }
      } else if suspendedProcesses.removeValue(forKey: process.pid) != nil {
        plan.processesToResume.append(process.pid)
      }
    }
    return plan
  }

  /// Event-triggered resume: input, showing a window, media/recording/agent activity, app activation or a process's
  /// work resumes the matching suspended windows/processes immediately, before the next evaluation.
  public mutating func note(_ event: IdleSuspensionEvent, at now: Date = Date()) -> IdleSuspensionPlan {
    var plan = IdleSuspensionPlan()
    func resumeWindow(_ id: UUID) {
      lastWindowActivity[id] = now
      if suspendedWindows.remove(id) != nil { plan.windowsToResume.insert(id) }
    }
    switch event {
    case .activity(let windowID):
      if let windowID { resumeWindow(windowID) } else { for id in suspendedWindows { resumeWindow(id) } }
    case .windowShown(let id), .audioStarted(let id), .videoStarted(let id), .recordingStarted(let id), .agentStarted(let id):
      resumeWindow(id)
    case .appActivated:
      for id in suspendedWindows { plan.windowsToResume.insert(id) }
      for id in Set(suspendedWindows).union(lastWindowActivity.keys) { lastWindowActivity[id] = now }
      suspendedWindows.removeAll()
      plan.processesToResume = Array(suspendedProcesses.keys).sorted()
      for pid in Set(suspendedProcesses.keys).union(lastProcessActivity.keys) { lastProcessActivity[pid] = now }
      suspendedProcesses.removeAll()
    case .processActivity(let pid):
      lastProcessActivity[pid] = now
      if suspendedProcesses.removeValue(forKey: pid) != nil { plan.processesToResume.append(pid) }
    }
    return plan
  }

}

/// The signaling boundary for process suspension: production sends SIGSTOP/SIGCONT to an explicitly registered,
/// nonessential process; tests inject a fake and never signal a real process.
public protocol IdleProcessSignaling: AnyObject {
  @discardableResult func suspend(pid: Int32, startTime: UInt64) -> Bool
  @discardableResult func resume(pid: Int32, startTime: UInt64) -> Bool
}

/// Sends SIGSTOP/SIGCONT to a process, guarding against signaling PID 1, the current process or a process whose start
/// time no longer matches (a reused pid). Only call with pids the controller allowlist approved.
public final class SystemProcessSuspender: IdleProcessSignaling {
  public init() {}

  @discardableResult
  public func suspend(pid: Int32, startTime: UInt64) -> Bool {
    guard safe(pid: pid, startTime: startTime) else { return false }
    return kill(pid, SIGSTOP) == 0
  }

  @discardableResult
  public func resume(pid: Int32, startTime: UInt64) -> Bool {
    guard safe(pid: pid, startTime: startTime) else { return false }
    return kill(pid, SIGCONT) == 0
  }

  private func safe(pid: Int32, startTime: UInt64) -> Bool {
    guard pid > 1, pid != getpid() else { return false }
    guard startTime != 0 else { return false }
    var info = rusage_info_v4()
    let rc = withUnsafeMutablePointer(to: &info) { ptr in
      ptr.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
    }
    guard rc == 0 else { return false }
    return info.ri_proc_start_abstime == startTime
  }
}
