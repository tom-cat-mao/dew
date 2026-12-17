import Foundation

/// A/B-only renderer-sharing classification and launch switches. Chromium's `--process-per-site` is launch-wide and
/// stock CEF cannot enforce per-page exclusions for visible, audible, private, agent-active or otherwise critical pages;
/// this policy therefore stays off in every production profile and is enabled only by the explicit `DEW_RENDERER_SHARING`
/// A/B opt-in. `plan` classifies pages and processes for diagnostics/future engine work, not as an enforcement guarantee
/// for the launch-wide switch. The default process-per-site-instance model stays untouched in production.
public enum RendererSharingPolicy {
  public struct Page: Sendable, Equatable {
    public var id: UUID
    public var origin: String
    public var windowID: UUID?
    public var isVisible: Bool
    public var isAudible: Bool
    public var isPlayingVideo: Bool
    public var isRecording: Bool
    public var hasActiveAgent: Bool
    public var isPrivate: Bool

    public init(id: UUID = UUID(), origin: String, windowID: UUID? = nil, isVisible: Bool = false, isAudible: Bool = false,
                isPlayingVideo: Bool = false, isRecording: Bool = false, hasActiveAgent: Bool = false, isPrivate: Bool = false) {
      self.id = id; self.origin = origin; self.windowID = windowID; self.isVisible = isVisible; self.isAudible = isAudible
      self.isPlayingVideo = isPlayingVideo; self.isRecording = isRecording; self.hasActiveAgent = hasActiveAgent
      self.isPrivate = isPrivate
    }

    /// A page whose renderer must not be shared with idle siblings: shown, sounding, playing video, recording, driven by
    /// an agent, or private (its process is its own cookie jar).
    public var isCritical: Bool {
      isVisible || isAudible || isPlayingVideo || isRecording || hasActiveAgent || isPrivate
    }

    public var originKey: String { Self.normalizedOrigin(origin) }

    public static func normalizedOrigin(_ raw: String) -> String {
      let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      guard let url = URL(string: trimmed), let scheme = url.scheme, let host = url.host else { return trimmed }
      if let port = url.port { return "\(scheme)://\(host):\(port)" }
      return "\(scheme)://\(host)"
    }
  }

  public struct Process: Sendable, Equatable {
    public var pid: Int32
    public var origin: String?
    public var role: IdleProcessRole
    public var isExtension: Bool
    public var isEssential: Bool

    public init(pid: Int32, origin: String? = nil, role: IdleProcessRole = .renderer, isExtension: Bool = false,
                isEssential: Bool = false) {
      self.pid = pid; self.origin = origin; self.role = role; self.isExtension = isExtension; self.isEssential = isEssential
    }

    public var isCritical: Bool {
      isEssential || isExtension || role != .renderer && role != .helper && role != .other
    }
  }

  public struct Group: Sendable, Equatable {
    public var origin: String
    public var shareablePageIDs: [UUID]
    public var criticalPageIDs: [UUID]
  }

  public struct Decision: Sendable, Equatable {
    public var groups: [Group]
    /// Pages the advisory plan classes as critical, with why. Stock CEF's launch-wide `--process-per-site` switch does
    /// not enforce these per-page exclusions; they are only hints for diagnostics or an engine that supports them.
    public var excluded: [UUID: String]
    /// Process ids that are critical and must not be suspended or merged.
    public var criticalPIDs: [Int32]

    public init(groups: [Group] = [], excluded: [UUID: String] = [:], criticalPIDs: [Int32] = []) {
      self.groups = groups; self.excluded = excluded; self.criticalPIDs = criticalPIDs
    }
  }

  /// Groups same-origin pages into idle-shareable and critical sets, and lists the processes that are off limits.
  public static func plan(pages: [Page], processes: [Process] = [], criticalOrigins: Set<String> = []) -> Decision {
    let critical = Set(criticalOrigins.map(Page.normalizedOrigin))
    var byOrigin: [String: (shareable: [UUID], critical: [UUID])] = [:]
    var excluded: [UUID: String] = [:]
    for page in pages {
      let origin = page.originKey
      if page.isVisible { excluded[page.id] = "visible" }
      else if page.isAudible { excluded[page.id] = "audible" }
      else if page.isPlayingVideo { excluded[page.id] = "playing-video" }
      else if page.isRecording { excluded[page.id] = "recording" }
      else if page.hasActiveAgent { excluded[page.id] = "agent-active" }
      else if page.isPrivate { excluded[page.id] = "private" }
      else if critical.contains(origin) { excluded[page.id] = "critical-origin" }
      let isCritical = excluded[page.id] != nil
      if isCritical {
        byOrigin[origin, default: ([], [])].critical.append(page.id)
      } else {
        byOrigin[origin, default: ([], [])].shareable.append(page.id)
      }
    }
    let groups = byOrigin.keys.sorted().map { origin in
      let entry = byOrigin[origin] ?? ([], [])
      return Group(origin: origin, shareablePageIDs: entry.shareable.sorted { $0.uuidString < $1.uuidString },
                   criticalPageIDs: entry.critical.sorted { $0.uuidString < $1.uuidString })
    }
    let criticalPIDs = processes.filter(\.isCritical).map(\.pid).sorted()
    return Decision(groups: groups, excluded: excluded, criticalPIDs: criticalPIDs)
  }

  /// The Chromium launch switches for the explicit A/B renderer-sharing arm. `requested` comes from
  /// `DEW_RENDERER_SHARING` (never from a memory profile); `DEW_ENGINE_NO_RENDERER_SHARING` always forces it off.
  /// `--isolate-origins` can keep explicitly listed origins in their own processes, but it cannot honor the advisory
  /// plan's per-page critical/private/agent/audible exclusions.
  public static func engineSwitches(requested: Bool, criticalOrigins: [String] = [],
                                    environment: [String: String] = ProcessInfo.processInfo.environment) -> [String: String?] {
    guard requested, environment["DEW_ENGINE_NO_RENDERER_SHARING"] == nil else { return [:] }
    var switches: [String: String?] = ["process-per-site": nil]
    var origins = criticalOrigins
    if let configured = environment["DEW_RENDERER_CRITICAL_ORIGINS"] {
      origins += configured.split(separator: ",").map(String.init)
    }
    let normalized = Array(Set(origins.map(Page.normalizedOrigin).filter { !$0.isEmpty })).sorted()
    if !normalized.isEmpty { switches["isolate-origins"] = normalized.joined(separator: ",") }
    return switches
  }
}
