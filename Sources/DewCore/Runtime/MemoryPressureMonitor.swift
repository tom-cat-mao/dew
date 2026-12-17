import Foundation

/// The hysteresis and deadband of the app-budget pressure sampler. `legacy` is the behavior before tuning: one sample
/// over the budget frees pages down to 85 % of it, and the next sample starts another pass if it is still over.
public struct MemoryPressureConfiguration: Sendable, Equatable {
  /// Fraction of the budget at which a pass starts (1.0: over the budget itself).
  public var enterFraction: Double
  /// Fraction of the budget below which the pressure state clears.
  public var exitFraction: Double
  /// Extra distance above the enter threshold the footprint must climb before another pass while pressure continues.
  public var deadbandBytes: UInt64
  /// Consecutive samples over the enter threshold before a pass starts.
  public var minimumSamples: Int
  /// Consecutive samples below the exit threshold before the pressure state clears.
  public var exitSamples: Int
  /// Minimum time between two budget passes.
  public var cooldown: TimeInterval
  /// Nominal interval between samples; the app's timer and tests use it.
  public var sampleInterval: TimeInterval

  public init(enterFraction: Double = 1, exitFraction: Double = 0.85, deadbandBytes: UInt64 = 0, minimumSamples: Int = 1,
              exitSamples: Int = 1, cooldown: TimeInterval = 0, sampleInterval: TimeInterval = 30) {
    self.enterFraction = max(0.05, enterFraction)
    self.exitFraction = min(max(0.05, exitFraction), self.enterFraction)
    self.deadbandBytes = deadbandBytes
    self.minimumSamples = max(1, minimumSamples)
    self.exitSamples = max(1, exitSamples)
    self.cooldown = max(0, cooldown)
    self.sampleInterval = max(1, sampleInterval)
  }

  /// The existing behavior: one sample, no extra deadband or cooldown.
  public static let legacy = MemoryPressureConfiguration()
}

/// Samples the app's footprint against its budget with configurable hysteresis and a deadband. macOS's own memory
/// warnings still pass straight through (`systemLevel`); the hysteresis only governs the periodic app-budget pass.
public struct MemoryPressureMonitor: Sendable, Equatable {
  public private(set) var configuration: MemoryPressureConfiguration
  public private(set) var budgetBytes: UInt64
  public private(set) var isInPressure = false
  public private(set) var lastReliefAt: Date?
  public private(set) var lastFootprintBytes: UInt64 = 0
  public private(set) var lastActionFootprintBytes: UInt64 = 0

  private var highSamples = 0
  private var lowSamples = 0

  public init(budgetBytes: UInt64, configuration: MemoryPressureConfiguration = .legacy) {
    self.budgetBytes = budgetBytes
    self.configuration = configuration
  }

  public mutating func update(budgetBytes: UInt64, configuration: MemoryPressureConfiguration) {
    self.budgetBytes = budgetBytes
    self.configuration = configuration
    highSamples = 0
    lowSamples = 0
    // A changed budget can't keep comparing against the old profile's high-water mark.
    if !isInPressure { lastActionFootprintBytes = 0 }
  }

  /// The footprint at which a pass starts, and the lower bound below which the pressure state clears. The exit bound is
  /// never above the enter bound; the deadband raises the enter bound above the exit bound.
  public func thresholds() -> (enter: UInt64, exit: UInt64) {
    let base = Double(budgetBytes) * configuration.enterFraction
    let exit = min(base, Double(budgetBytes) * configuration.exitFraction)
    let withDeadband = exit + Double(configuration.deadbandBytes)
    let enter = max(base, withDeadband)
    let clamped = { (value: Double) -> UInt64 in value >= Double(UInt64.max) ? UInt64.max : UInt64(max(0, value)) }
    return (clamped(enter), clamped(exit))
  }

  /// Takes one sample at `date`. Returns the pressure pass to run now, or nil when no pass is due. `systemLevel` is a
  /// macOS memory-pressure event (warning or critical): it runs at once regardless of the deadband and cooldown.
  @discardableResult
  public mutating func sample(footprintBytes: UInt64, at date: Date,
                              systemLevel: PressureRelief.Level? = nil) -> PressureRelief.Level? {
    lastFootprintBytes = footprintBytes
    if let systemLevel, systemLevel != .budget {
      isInPressure = true
      highSamples = 0
      lowSamples = 0
      lastReliefAt = date
      lastActionFootprintBytes = footprintBytes
      return systemLevel
    }
    let (enter, exit) = thresholds()
    if !isInPressure {
      if footprintBytes > enter {
        highSamples += 1
        guard highSamples >= configuration.minimumSamples else { return nil }
        if let last = lastReliefAt, configuration.cooldown > 0, date.timeIntervalSince(last) < configuration.cooldown { return nil }
        isInPressure = true
        highSamples = 0
        lowSamples = 0
        lastReliefAt = date
        lastActionFootprintBytes = footprintBytes
        return .budget
      }
      highSamples = 0
      return nil
    }
    if footprintBytes <= exit {
      lowSamples += 1
      if lowSamples >= configuration.exitSamples {
        isInPressure = false
        lowSamples = 0
        highSamples = 0
        lastActionFootprintBytes = 0
      }
      return nil
    }
    lowSamples = 0
    // Already in pressure: wait for the footprint to climb by the deadband above the last pass's level, and respect the
    // cooldown, before starting another pass. With the legacy configuration (no deadband or cooldown) this retries on
    // the next sample, as before.
    let retrigger = max(enter, lastActionFootprintBytes + configuration.deadbandBytes)
    let climbed = configuration.deadbandBytes == 0 ? footprintBytes > enter : footprintBytes >= retrigger
    guard climbed, footprintBytes > exit else { return nil }
    if let last = lastReliefAt, configuration.cooldown > 0, date.timeIntervalSince(last) < configuration.cooldown { return nil }
    lastReliefAt = date
    lastActionFootprintBytes = footprintBytes
    return .budget
  }

  /// A pass ended without freeing anything: keep the hysteresis state but don't treat the same footprint as a fresh
  /// climb until the next sample does.
  public mutating func notePassFinished(footprintBytes: UInt64) {
    lastFootprintBytes = footprintBytes
  }
}

/// A small poller over injected clock and footprint sources, used by the app's budget timer and by fake-clock tests.
/// On macOS the app also feeds `noteSystemPressure` from `DispatchSourceMemoryPressure`.
public final class MemoryPressureSampler {
  public var budgetBytes: UInt64
  public var configuration: MemoryPressureConfiguration
  public let clock: () -> Date
  public let footprint: () -> UInt64
  private var monitor: MemoryPressureMonitor

  public init(budgetBytes: UInt64, configuration: MemoryPressureConfiguration, clock: @escaping () -> Date,
              footprint: @escaping () -> UInt64) {
    self.budgetBytes = budgetBytes
    self.configuration = configuration
    self.clock = clock
    self.footprint = footprint
    monitor = MemoryPressureMonitor(budgetBytes: budgetBytes, configuration: configuration)
  }

  public var monitorState: MemoryPressureMonitor { monitor }

  public func update(budgetBytes: UInt64, configuration: MemoryPressureConfiguration) {
    self.budgetBytes = budgetBytes
    self.configuration = configuration
    monitor.update(budgetBytes: budgetBytes, configuration: configuration)
  }

  /// Polls the source once. Returns the pass due now, if any.
  @discardableResult
  public func poll() -> PressureRelief.Level? {
    monitor.sample(footprintBytes: footprint(), at: clock())
  }

  /// A macOS memory-pressure event: warning or critical passes straight through.
  @discardableResult
  public func noteSystemPressure(_ level: PressureRelief.Level) -> PressureRelief.Level {
    monitor.sample(footprintBytes: footprint(), at: clock(), systemLevel: level) ?? level
  }

  public func notePassFinished() {
    monitor.notePassFinished(footprintBytes: footprint())
  }
}
