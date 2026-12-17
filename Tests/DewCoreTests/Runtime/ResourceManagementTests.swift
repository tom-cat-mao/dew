import Darwin
import XCTest
@testable import DewCore

/// Memory pressure sampling with configurable hysteresis/deadband and a fake clock / memory source.
final class MemoryPressureMonitorTests: XCTestCase {
  func testHysteresisDeadbandAndCooldown() {
    var monitor = MemoryPressureMonitor(
      budgetBytes: 1_000,
      configuration: MemoryPressureConfiguration(enterFraction: 1, exitFraction: 0.8, deadbandBytes: 100,
                                                 minimumSamples: 2, exitSamples: 2, cooldown: 60, sampleInterval: 10))
    let t0 = Date(timeIntervalSince1970: 1_000)
    XCTAssertNil(monitor.sample(footprintBytes: 900, at: t0), "under budget")
    XCTAssertNil(monitor.sample(footprintBytes: 1_050, at: t0 + 1), "one high sample waits for two")
    XCTAssertEqual(monitor.sample(footprintBytes: 1_050, at: t0 + 2), .budget, "second high sample enters pressure")
    XCTAssertTrue(monitor.isInPressure)
    XCTAssertNil(monitor.sample(footprintBytes: 1_080, at: t0 + 3), "in cooldown")
    XCTAssertNil(monitor.sample(footprintBytes: 1_080, at: t0 + 10), "cooldown still running")
    XCTAssertNil(monitor.sample(footprintBytes: 1_090, at: t0 + 62), "less than the deadband above the last pass")
    XCTAssertEqual(monitor.sample(footprintBytes: 1_150, at: t0 + 63), .budget, "climbed by the deadband past cooldown")
    XCTAssertEqual(monitor.sample(footprintBytes: 850, at: t0 + 64), nil, "above the exit threshold")
    XCTAssertTrue(monitor.isInPressure)
    XCTAssertNil(monitor.sample(footprintBytes: 790, at: t0 + 65), "one low sample waits for two")
    XCTAssertNil(monitor.sample(footprintBytes: 790, at: t0 + 66))
    XCTAssertFalse(monitor.isInPressure, "two low samples clear pressure")
  }

  func testLegacyConfigurationKeepsExistingBehavior() {
    var monitor = MemoryPressureMonitor(budgetBytes: 1_000, configuration: .legacy)
    let t0 = Date(timeIntervalSince1970: 1_000)
    XCTAssertNil(monitor.sample(footprintBytes: 1_000, at: t0), "exactly the budget isn't over it")
    XCTAssertEqual(monitor.sample(footprintBytes: 1_001, at: t0 + 1), .budget)
    XCTAssertEqual(monitor.sample(footprintBytes: 1_001, at: t0 + 2), .budget, "still over: the next sample retries")
    XCTAssertNil(monitor.sample(footprintBytes: 850, at: t0 + 3), "at 85 % the state clears")
    XCTAssertFalse(monitor.isInPressure)
  }

  func testSystemWarningsBypassHysteresis() {
    var monitor = MemoryPressureMonitor(budgetBytes: 1_000_000, configuration: .legacy)
    let t = Date(timeIntervalSince1970: 1_000)
    XCTAssertEqual(monitor.sample(footprintBytes: 10, at: t, systemLevel: .warning), .warning)
    XCTAssertEqual(monitor.sample(footprintBytes: 10, at: t + 1, systemLevel: .critical), .critical)
    XCTAssertEqual(monitor.sample(footprintBytes: 10, at: t + 2, systemLevel: .budget), nil, "budget level still uses sampling")
  }

  func testSamplerUsesInjectedClockAndMemorySource() {
    final class FakeMemory {
      var now = Date(timeIntervalSince1970: 2_000)
      var footprint: UInt64 = 500
    }
    let fake = FakeMemory()
    let sampler = MemoryPressureSampler(
      budgetBytes: 1_000,
      configuration: MemoryPressureConfiguration(enterFraction: 1, exitFraction: 0.8, deadbandBytes: 0,
                                                 minimumSamples: 1, cooldown: 30, sampleInterval: 10),
      clock: { fake.now }, footprint: { fake.footprint })
    XCTAssertNil(sampler.poll())
    fake.footprint = 1_100
    XCTAssertEqual(sampler.poll(), .budget)
    fake.now = fake.now.addingTimeInterval(10)
    XCTAssertNil(sampler.poll(), "cooldown uses the injected clock")
    fake.now = fake.now.addingTimeInterval(25)
    XCTAssertEqual(sampler.poll(), .budget)
    XCTAssertEqual(sampler.noteSystemPressure(.critical), .critical)
    fake.footprint = 100
    fake.now = fake.now.addingTimeInterval(10)
    XCTAssertNil(sampler.poll(), "drops below the exit threshold")
  }
}

/// Resource profile center: automatic keeps the existing system-derived behavior; explicit profiles and A/B hooks alter
/// budget, pressure, idling, startup and renderer sharing.
final class ResourceProfileCenterTests: XCTestCase {
  func testAutomaticPreservesExistingPolicyForEveryMac() {
    let gb: UInt64 = 1 << 30
    for memory in [UInt64(4) * gb, 8 * gb, 16 * gb, 24 * gb, 64 * gb] {
      let policy = ResourceProfileCenter.policy(forMemory: memory, profile: .automatic, environment: [:])
      XCTAssertEqual(policy.profile, .automatic)
      XCTAssertEqual(policy.appBudgetBytes, PressureRelief.budget(forMemory: memory, overrideMiB: nil))
      XCTAssertEqual(policy.firstCheckDelay, PressureRelief.firstCheckDelay(forMemory: memory, overrideSeconds: nil))
      XCTAssertEqual(policy.unloadDelay, PageUnloadDelay.standard(forMemory: memory))
      XCTAssertEqual(policy.keepRecent, SuspensionPolicy.keepRecent)
      XCTAssertEqual(policy.pressure, .legacy)
      XCTAssertFalse(policy.perWindowBudgetGating, "automatic leaves existing discard paths alone")
      XCTAssertNil(policy.idleWindowSuspensionSeconds)
      XCTAssertNil(policy.idleProcessSuspensionSeconds)
      XCTAssertEqual(policy.nonessentialStartupDelay, 0)
      XCTAssertFalse(policy.rendererSharingEnabled)
      XCTAssertEqual(policy.firstPageWaitLimit, FirstPageWaitBudget.defaultLimit)
    }
  }

  func testExplicitProfilesDeriveSystemBasedLimitsAndTiers() {
    let gb: UInt64 = 1 << 30
    let low = ResourceProfileCenter.policy(forMemory: 64 * gb, profile: .lowMemory, environment: [:])
    XCTAssertEqual(low.tier, .low)
    XCTAssertEqual(low.appBudgetBytes, 4 * gb)
    XCTAssertEqual(low.unloadDelay, .oneHour)
    XCTAssertEqual(low.keepRecent, 6)
    XCTAssertEqual(low.firstCheckDelay, 25)
    XCTAssertTrue(low.perWindowBudgetGating)
    XCTAssertEqual(low.idleWindowSuspensionSeconds, 300)
    XCTAssertNil(low.idleProcessSuspensionSeconds, "process suspension stays disabled in production")
    XCTAssertEqual(low.nonessentialStartupDelay, 1)
    XCTAssertFalse(low.rendererSharingEnabled, "profiles never enable launch-wide renderer sharing")
    XCTAssertGreaterThan(low.pressure.deadbandBytes, 0)

    let balanced = ResourceProfileCenter.policy(forMemory: 64 * gb, profile: .balanced, environment: [:])
    XCTAssertEqual(balanced.tier, .standard)
    XCTAssertEqual(balanced.appBudgetBytes, 8 * gb)
    XCTAssertEqual(balanced.unloadDelay, .twoHours)
    XCTAssertEqual(balanced.keepRecent, 8)
    XCTAssertEqual(balanced.idleWindowSuspensionSeconds, 900)
    XCTAssertEqual(balanced.nonessentialStartupDelay, 0.25)
    XCTAssertFalse(balanced.rendererSharingEnabled)
    XCTAssertNil(balanced.idleProcessSuspensionSeconds)

    let unrestricted = ResourceProfileCenter.policy(forMemory: 64 * gb, profile: .unrestricted, environment: [:])
    XCTAssertEqual(unrestricted.tier, .roomy)
    XCTAssertEqual(unrestricted.appBudgetBytes, 64 * gb / 3)
    XCTAssertEqual(unrestricted.unloadDelay, .twelveHours)
    XCTAssertFalse(unrestricted.perWindowBudgetGating)
    XCTAssertNil(unrestricted.idleWindowSuspensionSeconds)
    XCTAssertNil(unrestricted.idleProcessSuspensionSeconds)
    XCTAssertFalse(unrestricted.rendererSharingEnabled)

    // A small Mac is already low-memory in automatic; explicit profiles never raise its budget above its third.
    let small = ResourceProfileCenter.policy(forMemory: 4 * gb, profile: .lowMemory, environment: [:])
    XCTAssertEqual(small.appBudgetBytes, PressureRelief.lowMemoryBudgetBytes)
  }

  func testEnvironmentAOverrides() {
    let gb: UInt64 = 1 << 30
    let env = ["DEW_MEMORY_PROFILE": "low-memory", "DEW_MEMORY_HYSTERESIS_MIB": "256",
               "DEW_MEMORY_SAMPLE_SECONDS": "12", "DEW_STARTUP_DEFER_MS": "750",
               "DEW_FIRST_PAGE_WAIT_MS": "800", "DEW_IDLE_SUSPENSION_SECONDS": "42",
               "DEW_IDLE_PROCESS_SUSPENSION_SECONDS": "30", "DEW_RENDERER_SHARING": "false"]
    let policy = ResourceProfileCenter.policy(forMemory: 32 * gb, profile: .automatic, environment: env)
    XCTAssertEqual(policy.profile, .lowMemory)
    XCTAssertEqual(policy.pressure.deadbandBytes, 256 << 20)
    XCTAssertEqual(policy.pressure.sampleInterval, 12)
    XCTAssertEqual(policy.nonessentialStartupDelay, 0.75)
    XCTAssertEqual(policy.firstPageWaitLimit, 0.8)
    XCTAssertEqual(policy.idleWindowSuspensionSeconds, 42)
    XCTAssertNil(policy.idleProcessSuspensionSeconds, "the process-suspension hook is ignored while signaling is disabled")
    XCTAssertFalse(policy.rendererSharingEnabled, "explicit false wins over the profile")
    let off = ResourceProfileCenter.policy(forMemory: 32 * gb, profile: .lowMemory,
                                           environment: ["DEW_IDLE_SUSPENSION_SECONDS": "0", "DEW_ENGINE_NO_RENDERER_SHARING": "1"])
    XCTAssertNil(off.idleWindowSuspensionSeconds)
    XCTAssertFalse(off.rendererSharingEnabled)
  }

  func testRendererSharingIsExplicitAOverridableOnly() {
    let gb: UInt64 = 1 << 30
    for profile in MemoryProfile.allCases {
      let policy = ResourceProfileCenter.policy(forMemory: 64 * gb, profile: profile, environment: [:])
      XCTAssertFalse(policy.rendererSharingEnabled, "off by default for \(profile.rawValue)")
    }
    let on = ResourceProfileCenter.policy(forMemory: 64 * gb, profile: .lowMemory,
                                          environment: ["DEW_RENDERER_SHARING": "1"])
    XCTAssertTrue(on.rendererSharingEnabled, "explicit A/B opt-in enables the experimental arm")
    let blocked = ResourceProfileCenter.policy(forMemory: 64 * gb, profile: .lowMemory,
                                               environment: ["DEW_RENDERER_SHARING": "1", "DEW_ENGINE_NO_RENDERER_SHARING": "1"])
    XCTAssertFalse(blocked.rendererSharingEnabled, "the kill switch wins")
    let off = ResourceProfileCenter.policy(forMemory: 64 * gb, profile: .lowMemory,
                                           environment: ["DEW_RENDERER_SHARING": "0"])
    XCTAssertFalse(off.rendererSharingEnabled)
  }

  @MainActor
  func testPreferencesDefaultAutomaticAndNotifyExistingWindows() {
    let suite = "resource-profile-\(UUID())"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let prefs = Preferences(defaults: defaults)
    XCTAssertEqual(prefs.memoryProfile, .automatic)
    XCTAssertNil(defaults.object(forKey: Preferences.Keys.memoryProfile), "nothing written for the default")
    var changes = 0
    prefs.onMemoryProfileChange = { changes += 1 }
    prefs.memoryProfile = .lowMemory
    XCTAssertEqual(prefs.memoryProfile, .lowMemory)
    XCTAssertEqual(changes, 1, "existing windows are told of the change")
    XCTAssertEqual(Preferences(defaults: defaults).memoryProfile, .lowMemory)
    prefs.memoryProfile = .lowMemory
    XCTAssertEqual(changes, 1, "same profile: no redundant update")
  }
}

/// Budget gate and discard protections.
final class MemoryBudgetGateTests: XCTestCase {
  func testGateOffPreservesExistingAutomaticBehavior() {
    let gate = MemoryBudgetGate(appBudgetBytes: 1_000, perWindowGatingEnabled: false)
    for reason in MemoryBudgetGate.DiscardReason.allCases {
      XCTAssertTrue(gate.allows(reason, appFootprintBytes: 0))
    }
  }

  func testWindowAndAppBudgetsGateDiscards() {
    let windowA = UUID(), windowB = UUID()
    let gate = MemoryBudgetGate(appBudgetBytes: 1_000, perWindowGatingEnabled: true,
                               windowBudgetOverrides: [windowA: 600])
    XCTAssertEqual(gate.budget(forWindow: windowA, windowCount: 2), 600)
    XCTAssertEqual(gate.budget(forWindow: windowB, windowCount: 2), 500, "even split by default")
    XCTAssertFalse(gate.allows(.pressureBudget, appFootprintBytes: 900, windowID: windowA, windowFootprintBytes: 500, windowCount: 2))
    XCTAssertTrue(gate.allows(.pressureBudget, appFootprintBytes: 1_001, windowID: windowA, windowFootprintBytes: 500, windowCount: 2))
    XCTAssertTrue(gate.allows(.pressureBudget, appFootprintBytes: 900, windowID: windowA, windowFootprintBytes: 601, windowCount: 2))
    XCTAssertFalse(gate.allows(.closedWindow, appFootprintBytes: 900, windowID: windowB, windowFootprintBytes: 500, windowCount: 2))
    XCTAssertTrue(gate.allows(.pressureCritical, appFootprintBytes: 1, windowID: windowB, windowFootprintBytes: 1, windowCount: 2))
  }

  func testSystemWarningAndCriticalBypassExplicitBudgets() {
    let window = UUID()
    let gate = MemoryBudgetGate(appBudgetBytes: 1 << 30, perWindowGatingEnabled: true, windowBudgetBytes: 1 << 30)
    // Far under both budgets: macOS warning and critical still pass through.
    XCTAssertTrue(gate.allows(.pressureWarning, appFootprintBytes: 1_000, windowID: window,
                              windowFootprintBytes: 1_000, windowCount: 2))
    XCTAssertTrue(gate.allows(.pressureCritical, appFootprintBytes: 1_000, windowID: window,
                              windowFootprintBytes: 1_000, windowCount: 2))
    XCTAssertFalse(gate.allows(.pressureBudget, appFootprintBytes: 1_000, windowID: window,
                               windowFootprintBytes: 1_000, windowCount: 2))
  }

  func testProtectedPagesStayUnderEveryDiscardPath() {
    let now = Date(timeIntervalSince1970: 10_000)
    let old = now.addingTimeInterval(-20 * 3_600)
    let mutations: [(inout SuspensionPolicy.Candidate) -> Void] = [
      { $0.isPlayingVideo = true },
      { $0.isRecording = true },
      { $0.isAgentActive = true },
    ]
    for mutate in mutations {
      var candidate = SuspensionPolicy.Candidate(id: UUID(), lastAccessed: old, isVisible: false)
      mutate(&candidate)
      XCTAssertNotNil(SuspensionPolicy.stayReason(candidate, now: now), "automatic suspension keeps it")
      XCTAssertTrue(SuspensionPolicy.tabsToSuspend([candidate], now: now).isEmpty)
      XCTAssertNotNil(SuspensionPolicy.closedWindowKeepReason(candidate), "closed-window pass keeps it")
      XCTAssertNotNil(SuspensionPolicy.pressureKeepReason(candidate, level: .warning), "warning keeps it")
      XCTAssertNotNil(SuspensionPolicy.pressureKeepReason(candidate, level: .critical), "even critical keeps it")
    }
  }

  func testKeepRecentIsConfigurable() {
    let now = Date(timeIntervalSince1970: 1_000)
    let candidates = (0..<10).map { index in
      SuspensionPolicy.Candidate(id: UUID(), lastAccessed: now.addingTimeInterval(-Double(index) * 60), isVisible: false)
    }
    let recentTen = Set(SuspensionPolicy.tabsToSuspend(candidates, now: now + 3_600, maxIdle: 7_200, keepRecent: 10))
      .intersection(candidates.map(\.id))
    XCTAssertTrue(recentTen.isEmpty, "ages under maxIdle and all among the 10 most recent")
    let recentSix = Set(SuspensionPolicy.tabsToSuspend(candidates, now: now + 3_600, maxIdle: 7_200, keepRecent: 6))
    XCTAssertEqual(recentSix, Set(candidates.dropFirst(6).map(\.id)), "the four beyond the six most recent go")
  }
}

/// Idle window/process suspension with event-triggered resume and an essential-process allowlist.
final class IdleSuspensionTests: XCTestCase {
  func testIdleWindowsSuspendAndProtectedWindowsStay() {
    var controller = IdleSuspensionController(configuration: IdleSuspensionConfiguration(windowIdleThreshold: 300))
    let t0 = Date(timeIntervalSince1970: 1_000)
    let idleID = UUID(), visibleNonKeyID = UUID(), audibleID = UUID(), videoID = UUID(), recordingID = UUID(), agentID = UUID(), essentialID = UUID()
    let windows = [
      IdleWindowSnapshot(id: idleID, lastActivity: t0),
      IdleWindowSnapshot(id: visibleNonKeyID, lastActivity: t0, isVisible: true, isKey: false),
      IdleWindowSnapshot(id: audibleID, lastActivity: t0, isAudible: true),
      IdleWindowSnapshot(id: videoID, lastActivity: t0, isPlayingVideo: true),
      IdleWindowSnapshot(id: recordingID, lastActivity: t0, isRecording: true),
      IdleWindowSnapshot(id: agentID, lastActivity: t0, hasActiveAgent: true),
      IdleWindowSnapshot(id: essentialID, lastActivity: t0, isEssential: true),
    ]
    XCTAssertTrue(controller.evaluate(windows: windows, at: t0 + 299).isEmpty)
    let plan = controller.evaluate(windows: windows, at: t0 + 300)
    XCTAssertEqual(plan.windowsToSuspend, [idleID], "only the truly idle window suspends; visible non-key stays")
    XCTAssertTrue(plan.windowsToResume.isEmpty)
    XCTAssertTrue(IdleWindowSnapshot(id: UUID(), lastActivity: t0, isVisible: true, isKey: false).isProtected)
    // Activity resumes immediately, and the next evaluation suspends it again only after another threshold.
    let resumed = controller.note(.activity(windowID: idleID), at: t0 + 301)
    XCTAssertEqual(resumed.windowsToResume, [idleID])
    XCTAssertTrue(controller.suspendedWindows.isEmpty)
    XCTAssertTrue(controller.evaluate(windows: windows, at: t0 + 302).isEmpty)
  }

  func testEventTriggeredResumeForWindowAndProcess() {
    var controller = IdleSuspensionController(configuration: IdleSuspensionConfiguration(windowIdleThreshold: 60, processIdleThreshold: 60))
    let t0 = Date(timeIntervalSince1970: 2_000)
    let windowID = UUID()
    let windows = [IdleWindowSnapshot(id: windowID, lastActivity: t0)]
    let processes = [
      IdleProcessSnapshot(pid: 100, role: .browser, startTime: 1, lastActivity: t0, isIdle: true),
      IdleProcessSnapshot(pid: 101, role: .gpu, startTime: 2, lastActivity: t0, isIdle: true),
      IdleProcessSnapshot(pid: 102, role: .renderer, startTime: 3, lastActivity: t0, isIdle: true),
      IdleProcessSnapshot(pid: 103, role: .helper, startTime: 4, lastActivity: t0, isIdle: false),
    ]
    let plan = controller.evaluate(windows: windows, processes: processes, at: t0 + 61)
    XCTAssertEqual(plan.windowsToSuspend, [windowID])
    XCTAssertEqual(plan.processesToSuspend, [102, 103], "essential browser/GPU roles stay, nonessential idle processes suspend")
    XCTAssertEqual(plan.processesToResume, [])
    let shown = controller.note(.windowShown(windowID), at: t0 + 62)
    XCTAssertEqual(shown.windowsToResume, [windowID])
    let process = controller.note(.processActivity(102), at: t0 + 62)
    XCTAssertEqual(process.processesToResume, [102])
    let activated = controller.note(.appActivated, at: t0 + 63)
    XCTAssertTrue(activated.processesToResume.contains(103))
    XCTAssertTrue(controller.suspendedProcesses.isEmpty)
  }

  func testIncompleteWindowSuspensionRetriesOnNextEvaluation() {
    var controller = IdleSuspensionController(configuration: IdleSuspensionConfiguration(windowIdleThreshold: 300))
    let t0 = Date(timeIntervalSince1970: 1_500)
    let id = UUID()
    let windows = [IdleWindowSnapshot(id: id, lastActivity: t0)]
    let first = controller.evaluate(windows: windows, at: t0 + 300)
    XCTAssertEqual(first.windowsToSuspend, [id])
    XCTAssertTrue(controller.suspendedWindows.contains(id))
    controller.noteSuspensionIncomplete(windowID: id)
    XCTAssertFalse(controller.suspendedWindows.contains(id), "skipped work is not marked settled")
    let retry = controller.evaluate(windows: windows, at: t0 + 330)
    XCTAssertEqual(retry.windowsToSuspend, [id], "next evaluation retries when conditions change")
  }

  func testAllowlistPIDsAndRolesAreNeverSuspended() {
    var controller = IdleSuspensionController(configuration: IdleSuspensionConfiguration(
      windowIdleThreshold: 60, processIdleThreshold: 60, allowlistRoles: [.renderer], allowlistPIDs: [205]))
    let t0 = Date(timeIntervalSince1970: 3_000)
    let processes = [
      IdleProcessSnapshot(pid: 201, role: .renderer, startTime: 1, lastActivity: t0, isIdle: true),
      IdleProcessSnapshot(pid: 202, role: .helper, startTime: 2, lastActivity: t0, isIdle: true),
      IdleProcessSnapshot(pid: 205, role: .helper, startTime: 3, lastActivity: t0, isIdle: true),
    ]
    let plan = controller.evaluate(windows: [], processes: processes, at: t0 + 61)
    XCTAssertEqual(plan.processesToSuspend, [202])
    XCTAssertTrue(controller.suspendedProcesses.keys.contains(202))
    XCTAssertFalse(controller.suspendedProcesses.keys.contains(201))
    XCTAssertFalse(controller.suspendedProcesses.keys.contains(205))
  }
}

/// Nonessential startup deferral and first-page wait budget on a fake clock.
final class StartupBudgetTests: XCTestCase {
  func testFirstPageWaitBudgetWithFakeClock() {
    let t0 = Date(timeIntervalSince1970: 100)
    let budget = FirstPageWaitBudget(limit: 0.45, startedAt: t0)
    XCTAssertTrue(budget.shouldWait(firstPageReady: false, userInput: false, at: t0))
    XCTAssertFalse(budget.shouldWait(firstPageReady: true, userInput: false, at: t0), "page ready ends the wait")
    XCTAssertFalse(budget.shouldWait(firstPageReady: false, userInput: true, at: t0), "input ends the wait")
    XCTAssertTrue(budget.shouldWait(firstPageReady: false, userInput: false, at: t0.addingTimeInterval(0.44)))
    XCTAssertFalse(budget.shouldWait(firstPageReady: false, userInput: false, at: t0.addingTimeInterval(0.45)))
    XCTAssertEqual(budget.remaining(at: t0.addingTimeInterval(0.2)), 0.25, accuracy: 0.0001)
    XCTAssertTrue(budget.isExpired(at: t0.addingTimeInterval(1)))
  }

  func testStartupDeferralQueueUsesPolicyAndFakeClock() {
    let t0 = Date(timeIntervalSince1970: 500)
    let policy = StartupDeferralPolicy(nonessentialDelay: 1, firstPageWaitLimit: 0.5)
    var queue = StartupDeferralQueue()
    queue.add("essential", kind: .essential, at: t0)
    queue.add("history", kind: .nonessential, at: t0)
    queue.add("flight", kind: .nonessential, at: t0)
    XCTAssertEqual(queue.takeDue(at: t0), ["essential"], "nonessential work waits for the first frame")
    queue.firstFrameCommitted(at: t0.addingTimeInterval(0.1), policy: policy)
    XCTAssertTrue(queue.takeDue(at: t0.addingTimeInterval(0.5)).isEmpty, "still in the deferral delay")
    XCTAssertEqual(queue.takeDue(at: t0.addingTimeInterval(1.1)), ["history", "flight"])
    XCTAssertTrue(queue.takeDue(at: t0.addingTimeInterval(2)).isEmpty)
  }

  func testAutomaticStartupPolicyHasNoExtraDelay() {
    let policy = StartupDeferralPolicy.policy(for: .automatic, environment: [:])
    XCTAssertEqual(policy.nonessentialDelay, 0)
    XCTAssertEqual(policy.firstPageWaitLimit, FirstPageWaitBudget.defaultLimit)
    let low = StartupDeferralPolicy.policy(for: .lowMemory, environment: [:])
    XCTAssertGreaterThan(low.nonessentialDelay, 0)
  }
}

/// Same-origin idle renderer sharing, critical exclusions and A/B launch switches.
final class RendererSharingPolicyTests: XCTestCase {
  func testPlanSeparatesIdleSameOriginPagesFromCriticalOnes() {
    let idle1 = UUID(), idle2 = UUID(), visible = UUID(), audible = UUID(), video = UUID(), recording = UUID(), agent = UUID(), privatePage = UUID()
    let criticalOrigin = "https://bank.example"
    let pages: [RendererSharingPolicy.Page] = [
      .init(id: idle1, origin: "https://Example.com/a"),
      .init(id: idle2, origin: "https://example.com/b"),
      .init(id: visible, origin: "https://example.com/c", isVisible: true),
      .init(id: audible, origin: "https://example.com/d", isAudible: true),
      .init(id: video, origin: "https://example.com/e", isPlayingVideo: true),
      .init(id: recording, origin: "https://example.com/f", isRecording: true),
      .init(id: agent, origin: "https://example.com/g", hasActiveAgent: true),
      .init(id: privatePage, origin: "https://example.com/h", isPrivate: true),
      .init(id: UUID(), origin: criticalOrigin),
    ]
    let processes = [
      RendererSharingPolicy.Process(pid: 10, origin: "https://example.com", role: .renderer),
      RendererSharingPolicy.Process(pid: 11, origin: nil, role: .browser),
      RendererSharingPolicy.Process(pid: 12, origin: nil, role: .renderer, isExtension: true),
    ]
    let decision = RendererSharingPolicy.plan(pages: pages, processes: processes, criticalOrigins: [criticalOrigin])
    let example = decision.groups.first { $0.origin == "https://example.com" }
    XCTAssertEqual(example?.shareablePageIDs, [idle1, idle2].sorted { $0.uuidString < $1.uuidString })
    XCTAssertEqual(Set(example?.criticalPageIDs ?? []).count, 6)
    XCTAssertEqual(decision.excluded[visible], "visible")
    XCTAssertEqual(decision.excluded[audible], "audible")
    XCTAssertEqual(decision.excluded[video], "playing-video")
    XCTAssertEqual(decision.excluded[recording], "recording")
    XCTAssertEqual(decision.excluded[agent], "agent-active")
    XCTAssertEqual(decision.excluded[privatePage], "private")
    XCTAssertEqual(decision.criticalPIDs, [11, 12])
    let bank = decision.groups.first { $0.origin == criticalOrigin }
    XCTAssertEqual(bank?.shareablePageIDs, [])
    XCTAssertEqual(bank?.criticalPageIDs.count, 1)
  }

  func testEngineSwitchesHonorAOverridesAndCriticalOrigins() {
    XCTAssertTrue(RendererSharingPolicy.engineSwitches(requested: false, environment: [:]).isEmpty)
    let on = RendererSharingPolicy.engineSwitches(requested: true, criticalOrigins: ["https://Bank.example/"], environment: [:])
    XCTAssertNotNil(on["process-per-site"])
    XCTAssertEqual(on["isolate-origins"], "https://bank.example")
    XCTAssertTrue(RendererSharingPolicy.engineSwitches(requested: true, environment: ["DEW_ENGINE_NO_RENDERER_SHARING": "1"]).isEmpty)
    let configured = RendererSharingPolicy.engineSwitches(requested: true,
                                                          environment: ["DEW_RENDERER_CRITICAL_ORIGINS": "https://Bank.example, https://mail.example/"])
    XCTAssertEqual(configured["isolate-origins"], "https://bank.example,https://mail.example")
  }
}

/// Runtime integration: budget gating of existing pressure/suspension paths, protection checks, and explicit profile
/// changing existing windows' effective policy.
@MainActor
final class ResourceDiscardIntegrationTests: XCTestCase {
  private var engine: MockBrowserEngine!
  private var library: BrowserLibrary!
  private var ws: Workspace!
  private var actions: BrowserActions!
  private var runtime: TabRuntime!
  private var effects: RecordingEffects!
  private var db: AppDatabase!

  override func setUp() async throws {
    engine = MockBrowserEngine(loadDuration: .zero)
    library = BrowserLibrary()
    ws = Workspace(title: "W")
    library.addToWorkspaces(ws)
    library.currentWorkspace = ws
    effects = RecordingEffects()
    actions = BrowserActions(library: library, preferences: Preferences(defaults: UserDefaults(suiteName: "resource-\(UUID())")!), effects: effects)
    db = try AppDatabase.inMemory()
    runtime = TabRuntime(engine: engine, library: library, actions: actions, preferences: actions.preferences, history: HistoryStore(database: db))
    runtime.pressureMinimumHidden = 0
    runtime.closedWindowReleaseSpacing = .zero
    runtime.loadsPageAfterClosing = false
  }

  private func openTabs(_ urls: [String]) -> [BrowserTab] {
    let tabs = urls.map { actions.createTab(in: ws, url: URL(string: $0)!, switchToTab: false)! }
    for tab in tabs { runtime.ensureBrowser(for: tab) }
    return tabs
  }

  private func census(_ renderers: [Int32], mainMB: UInt64 = 1) -> ProcessCensus {
    ProcessCensus(processes: [.init(pid: 99_999, type: "", footprintBytes: mainMB << 20)]
                  + renderers.map { .init(pid: $0, type: "renderer", footprintBytes: 100 << 20) })
  }

  func testSystemWarningAndCriticalBypassExplicitAppBudgets() async {
    let tabs = openTabs(["https://a.test/", "https://b.test/"])
    for (index, tab) in tabs.enumerated() { (runtime.browser(for: tab) as! MockBrowserHandle).simulatedRendererPIDs = [Int32(index + 1)] }
    runtime.setVisibleTabs([])
    let windowID = UUID()
    runtime.windowIDForTab = { _ in windowID }
    runtime.windowCount = { 2 }
    runtime.windowFootprints = { [windowID: 200] }
    runtime.budgetGate = MemoryBudgetGate(appBudgetBytes: 1 << 30, perWindowGatingEnabled: true, windowBudgetBytes: 1 << 30)
    runtime.resourcePolicy = ResourceProfileCenter.policy(forMemory: 16 << 30, profile: .lowMemory, environment: [:])

    // A macOS warning asks for 512 MB even under the explicit app and window budgets: it frees hidden pages anyway.
    let under = ProcessCensus(processes: [.init(pid: 1, type: "", footprintBytes: 500),
                                          .init(pid: 2, type: "renderer", footprintBytes: 100 << 20)])
    let warning = await runtime.relieveMemoryPressure(.warning, census: under, budget: 6_000)
    XCTAssertFalse(warning.freed.isEmpty, "system warnings bypass explicit app budgets")
    XCTAssertNil(runtime.browser(for: tabs[0]))

    // Critical also passes through explicit budgets.
    let criticalTab = openTabs(["https://c.test/"])[0]
    (runtime.browser(for: criticalTab) as! MockBrowserHandle).simulatedRendererPIDs = [3]
    let critical = await runtime.relieveMemoryPressure(.critical, census: census([3]), budget: 6_000)
    XCTAssertEqual(critical.freed, [criticalTab.id])
    XCTAssertNil(runtime.browser(for: criticalTab))
  }

  func testSkippedAutomaticAndIdleSuspensionRetryWhenBudgetChanges() {
    let old = Date().addingTimeInterval(-2 * 3_600)
    let tab = openTabs(["https://old.test/"])[0]
    tab.lastAccessed = old
    runtime.setVisibleTabs([])
    runtime.budgetGate = MemoryBudgetGate(appBudgetBytes: 1 << 30, perWindowGatingEnabled: true, windowBudgetBytes: 1 << 30)
    runtime.resourcePolicy = ResourceProfileCenter.policy(forMemory: 16 << 30, profile: .lowMemory, environment: [:])
    runtime.noteAppFootprint(100, budget: 1 << 30)

    runtime.runSuspensionPass(now: Date().addingTimeInterval(60))
    XCTAssertNotNil(runtime.browser(for: tab), "budget gate skips automatic suspension while under budget")
    XCTAssertFalse(runtime.suspendHiddenPages(in: ws, now: Date().addingTimeInterval(60), maxIdle: 300),
                   "idle-window pass reports the skipped work")

    runtime.noteAppFootprint(2 << 30, budget: 1 << 30)
    runtime.runSuspensionPass(now: Date().addingTimeInterval(60))
    XCTAssertNil(runtime.browser(for: tab), "automatic suspension retries once the app is over budget")
  }

  func testIdleWindowSuspensionRetriesAfterBudgetDenial() {
    let old = Date().addingTimeInterval(-2 * 3_600)
    let tab = openTabs(["https://old.test/"])[0]
    tab.lastAccessed = old
    runtime.setVisibleTabs([])
    runtime.budgetGate = MemoryBudgetGate(appBudgetBytes: 1 << 30, perWindowGatingEnabled: true, windowBudgetBytes: 1 << 30)
    runtime.noteAppFootprint(100, budget: 1 << 30)
    XCTAssertFalse(runtime.suspendHiddenPages(in: ws, now: Date().addingTimeInterval(60), maxIdle: 300))
    XCTAssertNotNil(runtime.browser(for: tab))
    runtime.noteAppFootprint(2 << 30, budget: 1 << 30)
    XCTAssertTrue(runtime.suspendHiddenPages(in: ws, now: Date().addingTimeInterval(60), maxIdle: 300))
    XCTAssertNil(runtime.browser(for: tab))
  }

  func testLiveLocalAgentThreadProtectsPagesBetweenToolCalls() async {
    let thread = AgentThread(kind: .local, agentName: "pi", title: "Local", sourceWorkspaceID: ws.id,
                             sourceProfileID: BrowserProfile.personalID, surface: .hub)
    XCTAssertNotNil(actions.openAgentThread(thread))
    let tab = actions.openInAgentThread(URL(string: "https://local-agent.test/")!, thread: thread.id)!
    runtime.ensureBrowser(for: tab)
    tab.lastAccessed = Date().addingTimeInterval(-13 * 3_600)
    runtime.setVisibleTabs([])
    // AgentPresence marks exist only during a tool call: between calls the hook is false.
    runtime.isAgentActiveOnPage = { _ in false }
    library.agentThreadIsLiveObservers["test-local-agent"] = { $0 == thread.id }

    XCTAssertTrue(runtime.suspensionCandidates.first { $0.id == tab.id }?.isAgentActive == true,
                  "a live local-agent thread owns its page between tool calls")
    runtime.runSuspensionPass(now: Date().addingTimeInterval(20 * 3_600))
    XCTAssertNotNil(runtime.browser(for: tab), "suspension keeps it")
    (runtime.browser(for: tab) as! MockBrowserHandle).simulatedRendererPIDs = [1]
    let pressure = await runtime.relieveMemoryPressure(.critical, census: census([1]))
    XCTAssertFalse(pressure.freed.contains(tab.id), "pressure keeps it")

    library.agentThreadIsLiveObservers["test-local-agent"] = nil
    runtime.runSuspensionPass(now: Date().addingTimeInterval(20 * 3_600))
    XCTAssertNil(runtime.browser(for: tab), "when the local thread goes idle the page may be freed")
  }

  func testClosedWindowBudgetDenialDefersWithoutRepeatedWaking() async {
    let closed = Workspace(title: "Closed")
    library.addToWorkspaces(closed)
    let tab = actions.createTab(in: closed, url: URL(string: "https://closed.test/")!, switchToTab: false)!
    runtime.ensureBrowser(for: tab)
    runtime.setVisibleTabs([])
    runtime.closedWindowGracePeriod = .milliseconds(100)
    let time = VirtualTime()
    defer { time.finish() }
    runtime.closedWindowNow = { time.now }
    runtime.closedWindowSleep = { duration in
      await time.sleep(duration)
      if time.isFinished { throw CancellationError() }
    }
    runtime.budgetGate = MemoryBudgetGate(appBudgetBytes: 1_000, perWindowGatingEnabled: true)
    runtime.noteAppFootprint(100, budget: 1_000)

    runtime.releasePagesOfClosedWindow(showing: closed)
    await time.advance(by: .milliseconds(400))
    XCTAssertNotNil(runtime.browser(for: tab), "budget gate keeps the page")
    XCTAssertEqual(runtime.closedWindowFreedCount, 0)
    XCTAssertTrue(runtime.closedWorkspaceIDs.isEmpty, "denied work is not rescheduled every grace period")
    XCTAssertEqual(runtime.budgetDeferredClosedWorkspaceIDs, [closed.id])

    // Conditions change: the app is now over its budget, so the deferred workspace retries.
    runtime.noteAppFootprint(2_000, budget: 1_000)
    await time.advance(by: .milliseconds(1))
    XCTAssertNil(runtime.browser(for: tab))
    XCTAssertTrue(runtime.budgetDeferredClosedWorkspaceIDs.isEmpty)
    XCTAssertTrue(runtime.closedWorkspaceIDs.isEmpty)
  }

  func testPlayingRecordingAndAgentActivePagesSurvivePressureAndSuspension() async {
    let video = openTabs(["https://video.test/"])[0]
    let record = openTabs(["https://record.test/"])[0]
    let agentPage = openTabs(["https://agent.test/"])[0]
    let idle = openTabs(["https://idle.test/"])[0]
    (runtime.browser(for: video) as! MockBrowserHandle).simulatePlayingVideo(true)
    (runtime.browser(for: record) as! MockBrowserHandle).simulateCapture(screen: true)
    runtime.isAgentActiveOnPage = { $0 === agentPage }
    for (index, tab) in [video, record, agentPage, idle].enumerated() {
      (runtime.browser(for: tab) as! MockBrowserHandle).simulatedRendererPIDs = [Int32(index + 1)]
    }
    runtime.setVisibleTabs([])
    runtime.runSuspensionPass(now: Date().addingTimeInterval(20 * 3_600))
    XCTAssertNotNil(runtime.browser(for: video), "playing video stays")
    XCTAssertNotNil(runtime.browser(for: record), "recording stays")
    XCTAssertNotNil(runtime.browser(for: agentPage), "agent-active stays")
    XCTAssertNil(runtime.browser(for: idle), "ordinary hidden page is suspended")

    // Pressure keeps the protected ones and frees the ordinary remaining page.
    let pressure = await runtime.relieveMemoryPressure(.critical, census: census([1, 2, 3, 4]))
    XCTAssertFalse(pressure.freed.contains(video.id))
    XCTAssertFalse(pressure.freed.contains(record.id))
    XCTAssertFalse(pressure.freed.contains(agentPage.id))
  }

  func testExplicitProfileChangesExistingWindowSuspensionWait() {
    let old = Date().addingTimeInterval(-2 * 3_600)
    let tab = openTabs(["https://old.test/"])[0]
    tab.lastAccessed = old
    runtime.setVisibleTabs([])
    runtime.pressureMinimumHidden = 0
    runtime.resourcePolicy = ResourceProfileCenter.policy(forMemory: 16 << 30, profile: .automatic, environment: [:])
    XCTAssertNotNil(runtime.browser(for: tab), "automatic keeps the 12-hour default")
    runtime.runSuspensionPass(now: Date().addingTimeInterval(60))
    XCTAssertNotNil(runtime.browser(for: tab), "two hours is under automatic's 12 hours")
    runtime.resourcePolicy = ResourceProfileCenter.policy(forMemory: 16 << 30, profile: .lowMemory, environment: [:])
    runtime.runSuspensionPass(now: Date().addingTimeInterval(60))
    XCTAssertNil(runtime.browser(for: tab), "existing page follows the low-memory profile's 1-hour cap")
  }
}
