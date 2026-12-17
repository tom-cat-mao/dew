import Foundation

/// Settings › Advanced "Memory profile": how much memory the app may use before it frees hidden pages, and how
/// aggressive its idle and startup work is. `automatic` keeps Dew's system-derived policy (the 8 GB low-memory policy,
/// otherwise a third of the Mac's memory and the 12-hour unload wait), so existing installs behave exactly as before.
public enum MemoryProfile: String, Sendable, CaseIterable, Codable {
  case automatic
  case lowMemory = "low-memory"
  case balanced
  case unrestricted

  public var title: String {
    switch self {
    case .automatic: return "Automatic"
    case .lowMemory: return "Low memory"
    case .balanced: return "Balanced"
    case .unrestricted: return "Unrestricted"
    }
  }

  /// Its word for `dew settings` and Dew Agent.
  public var name: String { rawValue }

  public init?(name: String) {
    let value = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    switch value {
    case "automatic", "auto": self = .automatic
    case "low-memory", "low", "lowmemory", "memory-saver", "saver": self = .lowMemory
    case "balanced", "standard": self = .balanced
    case "unrestricted", "off", "large": self = .unrestricted
    default: return nil
    }
  }
}

/// The effective system-derived tier: a Mac with 8 GB or less is `low`, anything larger is `standard` unless the
/// person picked an explicit profile.
public enum MemoryTier: String, Sendable, Equatable, CaseIterable {
  case low
  case standard
  case roomy
}

/// The budget, timing, idling and startup policy derived from a memory profile and the Mac's physical memory. Pure
/// data: the app and `TabRuntime` read it, and tests can derive it for any memory size and clock.
public struct ResourcePolicy: Sendable, Equatable {
  public var profile: MemoryProfile
  public var tier: MemoryTier
  public var physicalMemoryBytes: UInt64
  public var appBudgetBytes: UInt64
  public var firstCheckDelay: TimeInterval
  public var unloadDelay: PageUnloadDelay
  public var keepRecent: Int
  public var pressure: MemoryPressureConfiguration
  /// Gate automatic discards on the app's budget and each window's share of it. Off for `automatic` and
  /// `unrestricted`, where the existing pressure pass alone governs the budget.
  public var perWindowBudgetGating: Bool
  /// Seconds a hidden window's pages may stay loaded once the window is idle and not showing; nil keeps the existing
  /// "Unload after" policy only.
  public var idleWindowSuspensionSeconds: TimeInterval?
  /// Kept for source compatibility with callers that inspect the policy. Always nil: process suspension (SIGSTOP) is
  /// disabled in production until a full allowlist with resume-on-quit and event-triggered resume is wired; no process
  /// is signaled.
  public var idleProcessSuspensionSeconds: TimeInterval?
  /// Extra wait after the first frame before nonessential startup work (history prewarm, flight recorder load) starts.
  public var nonessentialStartupDelay: TimeInterval
  /// How long the chrome may hold the restored tab's first paint (and a cold-launch external link) before showing.
  public var firstPageWaitLimit: TimeInterval
  /// Request Chromium's same-site renderer sharing (`process-per-site`). Off in every profile by default, preserving the
  /// existing process-per-site-instance model. Only the explicit A/B environment opt-in (`DEW_RENDERER_SHARING=1`)
  /// turns it on: the launch-wide switch cannot honor per-page critical/private/agent/audible exclusions.
  public var rendererSharingEnabled: Bool

  public init(profile: MemoryProfile, tier: MemoryTier, physicalMemoryBytes: UInt64, appBudgetBytes: UInt64,
              firstCheckDelay: TimeInterval, unloadDelay: PageUnloadDelay, keepRecent: Int,
              pressure: MemoryPressureConfiguration, perWindowBudgetGating: Bool, idleWindowSuspensionSeconds: TimeInterval?,
              idleProcessSuspensionSeconds: TimeInterval?, nonessentialStartupDelay: TimeInterval,
              firstPageWaitLimit: TimeInterval, rendererSharingEnabled: Bool) {
    self.profile = profile
    self.tier = tier
    self.physicalMemoryBytes = physicalMemoryBytes
    self.appBudgetBytes = appBudgetBytes
    self.firstCheckDelay = firstCheckDelay
    self.unloadDelay = unloadDelay
    self.keepRecent = keepRecent
    self.pressure = pressure
    self.perWindowBudgetGating = perWindowBudgetGating
    self.idleWindowSuspensionSeconds = idleWindowSuspensionSeconds
    self.idleProcessSuspensionSeconds = idleProcessSuspensionSeconds
    self.nonessentialStartupDelay = nonessentialStartupDelay
    self.firstPageWaitLimit = firstPageWaitLimit
    self.rendererSharingEnabled = rendererSharingEnabled
  }
}

/// The one place that derives a `ResourcePolicy` from the Mac, the stored profile and A/B environment hooks. Existing
/// `PressureRelief` and `PageUnloadDelay` formulas stay the source for `automatic`, so nothing changes for a person who
/// never picks a profile.
public enum ResourceProfileCenter {
  /// The environment's own profile override (`DEW_MEMORY_PROFILE` or `DEW_RESOURCE_PROFILE`), for A/B runs.
  public static func effectiveProfile(stored: MemoryProfile,
                                      environment: [String: String] = ProcessInfo.processInfo.environment) -> MemoryProfile {
    let raw = environment["DEW_MEMORY_PROFILE"] ?? environment["DEW_RESOURCE_PROFILE"]
    if let raw, let profile = MemoryProfile(name: raw) { return profile }
    return stored
  }

  public static func automaticTier(forMemory bytes: UInt64) -> MemoryTier {
    bytes <= PressureRelief.lowMemoryMacBytes ? .low : .standard
  }

  /// The app budget for `profile`: `automatic` is `PressureRelief.budget(forMemory:overrideMiB:)`; explicit profiles cap
  /// a large Mac's third at 4 GB (low memory) or 8 GB (balanced). `overrideMiB` wins in every profile when valid.
  public static func budget(forMemory bytes: UInt64, profile: MemoryProfile, overrideMiB: String? = nil) -> UInt64 {
    if let mib = overrideMiB.flatMap({ UInt64($0.trimmingCharacters(in: .whitespaces)) }),
       PressureRelief.budgetOverrideRangeMiB.contains(mib) {
      return mib << 20
    }
    let base = PressureRelief.budget(forMemory: bytes, overrideMiB: nil)
    switch profile {
    case .automatic, .unrestricted:
      return base
    case .lowMemory:
      return min(base, 4 << 30)
    case .balanced:
      return min(base, 8 << 30)
    }
  }

  public static func firstCheckDelay(forMemory bytes: UInt64, profile: MemoryProfile,
                                     overrideSeconds: String? = nil) -> TimeInterval {
    if let seconds = overrideSeconds.flatMap({ Int($0.trimmingCharacters(in: .whitespaces)) }), (1...3_600).contains(seconds) {
      return TimeInterval(seconds)
    }
    let base = PressureRelief.firstCheckDelay(forMemory: bytes, overrideSeconds: nil)
    switch profile {
    case .automatic, .unrestricted: return base
    case .lowMemory: return min(base, 25)
    case .balanced: return min(base, 45)
    }
  }

  public static func unloadDelay(forMemory bytes: UInt64, profile: MemoryProfile) -> PageUnloadDelay {
    switch profile {
    case .automatic: return PageUnloadDelay.standard(forMemory: bytes)
    case .lowMemory: return .oneHour
    case .balanced: return .twoHours
    case .unrestricted: return .twelveHours
    }
  }

  public static func keepRecent(for profile: MemoryProfile) -> Int {
    switch profile {
    case .automatic, .unrestricted: return SuspensionPolicy.keepRecent
    case .lowMemory: return 6
    case .balanced: return 8
    }
  }

  /// The pressure sampler's hysteresis: `automatic` and `unrestricted` reproduce the existing "over budget -> free to
  /// 85 %" behavior with a single sample and no cooldown; explicit memory-saving profiles add a deadband and cooldown.
  /// A/B hooks: `DEW_MEMORY_HYSTERESIS_MIB` (deadband), `DEW_MEMORY_SAMPLE_SECONDS` (minimum sample interval).
  public static func pressureConfiguration(for profile: MemoryProfile,
                                           environment: [String: String] = ProcessInfo.processInfo.environment)
    -> MemoryPressureConfiguration {
    var config: MemoryPressureConfiguration
    switch profile {
    case .automatic, .unrestricted:
      config = .legacy
    case .lowMemory:
      config = MemoryPressureConfiguration(enterFraction: 1.0, exitFraction: 0.8, deadbandBytes: 64 << 20,
                                           minimumSamples: 2, exitSamples: 1, cooldown: 60, sampleInterval: 15)
    case .balanced:
      config = MemoryPressureConfiguration(enterFraction: 1.0, exitFraction: 0.85, deadbandBytes: 32 << 20,
                                           minimumSamples: 1, exitSamples: 1, cooldown: 30, sampleInterval: 30)
    }
    func positiveInt(_ key: String) -> Int? {
      guard let raw = environment[key], let value = Int(raw.trimmingCharacters(in: .whitespaces)), value >= 0 else { return nil }
      return value
    }
    if let mib = positiveInt("DEW_MEMORY_HYSTERESIS_MIB") { config.deadbandBytes = UInt64(mib) << 20 }
    if let seconds = positiveInt("DEW_MEMORY_SAMPLE_SECONDS"), seconds > 0 { config.sampleInterval = TimeInterval(seconds) }
    return config
  }

  /// The first-page wait budget, overridable for A/B runs with `DEW_FIRST_PAGE_WAIT_MS` (100...5,000 ms).
  public static func firstPageWaitLimit(environment: [String: String] = ProcessInfo.processInfo.environment) -> TimeInterval {
    guard let raw = environment["DEW_FIRST_PAGE_WAIT_MS"], let ms = Int(raw.trimmingCharacters(in: .whitespaces)),
          (100...5_000).contains(ms) else { return FirstPageWaitBudget.defaultLimit }
    return TimeInterval(ms) / 1_000
  }

  public static func policy(forMemory bytes: UInt64 = ProcessInfo.processInfo.physicalMemory,
                            profile storedProfile: MemoryProfile = .automatic,
                            overrideMiB: String? = nil, overrideFirstCheckSeconds: String? = nil,
                            environment: [String: String] = ProcessInfo.processInfo.environment,
                            now: Date = Date()) -> ResourcePolicy {
    let profile = effectiveProfile(stored: storedProfile, environment: environment)
    let tier: MemoryTier
    switch profile {
    case .automatic: tier = automaticTier(forMemory: bytes)
    case .lowMemory: tier = .low
    case .balanced: tier = .standard
    case .unrestricted: tier = .roomy
    }
    let budget = budget(forMemory: bytes, profile: profile, overrideMiB: overrideMiB ?? environment["DEW_MEMORY_BUDGET_MIB"])
    let firstCheck = firstCheckDelay(forMemory: bytes, profile: profile,
                                     overrideSeconds: overrideFirstCheckSeconds ?? environment["DEW_MEMORY_FIRST_CHECK_S"])
    let pressure = pressureConfiguration(for: profile, environment: environment)
    let idleWindow: TimeInterval?
    switch profile {
    case .automatic, .unrestricted: idleWindow = nil
    case .lowMemory: idleWindow = 300
    case .balanced: idleWindow = 900
    }
    // Process suspension stays disabled for every profile; no production path signals processes.
    let idleProcess: TimeInterval? = nil
    var startupDelay: TimeInterval
    switch profile {
    case .automatic, .unrestricted: startupDelay = 0
    case .lowMemory: startupDelay = 1
    case .balanced: startupDelay = 0.25
    }
    if let raw = environment["DEW_STARTUP_DEFER_MS"], let ms = Int(raw.trimmingCharacters(in: .whitespaces)), (0...30_000).contains(ms) {
      startupDelay = TimeInterval(ms) / 1_000
    }
    let sharingFromEnv: Bool? = environment["DEW_RENDERER_SHARING"].flatMap { raw in
      switch raw.lowercased() {
      case "1", "true", "yes", "on": return true
      case "0", "false", "no", "off": return false
      default: return nil
      }
    }
    // Never derive renderer sharing from a profile: `--process-per-site` is launch-wide and cannot exclude critical
    // pages per page. It is an explicit A/B-only opt-in.
    let sharing = sharingFromEnv ?? false
    let effectiveIdleWindow: TimeInterval?
    if let raw = environment["DEW_IDLE_SUSPENSION_SECONDS"], let seconds = TimeInterval(raw), seconds >= 0 {
      effectiveIdleWindow = seconds == 0 ? nil : seconds
    } else {
      effectiveIdleWindow = idleWindow
    }
    // The process-suspension environment hook is not honored while production signaling is disabled.
    let effectiveIdleProcess = idleProcess
    // `now` is accepted for callers that derive deadlines; no derived field depends on it yet.
    _ = now
    return ResourcePolicy(
      profile: profile, tier: tier, physicalMemoryBytes: bytes, appBudgetBytes: budget, firstCheckDelay: firstCheck,
      unloadDelay: unloadDelay(forMemory: bytes, profile: profile), keepRecent: keepRecent(for: profile),
      pressure: pressure, perWindowBudgetGating: profile == .lowMemory || profile == .balanced,
      idleWindowSuspensionSeconds: effectiveIdleWindow, idleProcessSuspensionSeconds: effectiveIdleProcess,
      nonessentialStartupDelay: startupDelay, firstPageWaitLimit: firstPageWaitLimit(environment: environment),
      rendererSharingEnabled: sharing && environment["DEW_ENGINE_NO_RENDERER_SHARING"] == nil)
  }
}


/// Alias for the resource profile center, named for the low-memory profile work in the fork's plan.
public typealias LowMemoryProfileCenter = ResourceProfileCenter
