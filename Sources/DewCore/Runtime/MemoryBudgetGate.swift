import Foundation

/// What an automatic discard is for. Existing paths ask the gate before freeing a page; the gate decides whether the
/// app or the page's window is actually over its budget (when per-window gating is on) and always lets macOS critical
/// pressure through.
public struct MemoryBudgetGate: Sendable, Equatable {
  public enum DiscardReason: String, Sendable, CaseIterable {
    case suspension
    case pressureBudget = "pressure-budget"
    case pressureWarning = "pressure-warning"
    case pressureCritical = "pressure-critical"
    case closedWindow = "closed-window"
    case idleWindow = "idle-window"
  }

  public var appBudgetBytes: UInt64
  /// When false the gate allows every non-critical discard, preserving the existing automatic suspension, closed-window
  /// and pressure behavior (`automatic` and `unrestricted` profiles).
  public var perWindowGatingEnabled: Bool
  /// A window's share of the app budget when it has no explicit override. Nil: `appBudget / windowCount`.
  public var windowBudgetBytes: UInt64?
  public var windowBudgetOverrides: [UUID: UInt64]

  public init(appBudgetBytes: UInt64, perWindowGatingEnabled: Bool = false, windowBudgetBytes: UInt64? = nil,
              windowBudgetOverrides: [UUID: UInt64] = [:]) {
    self.appBudgetBytes = appBudgetBytes
    self.perWindowGatingEnabled = perWindowGatingEnabled
    self.windowBudgetBytes = windowBudgetBytes
    self.windowBudgetOverrides = windowBudgetOverrides
  }

  /// A window's share of the app budget: its override, the configured share, or an even split among open windows. At
  /// least one window is assumed, and a share is never zero (a single window gets the whole app budget).
  public func budget(forWindow id: UUID, windowCount: Int) -> UInt64 {
    if let override = windowBudgetOverrides[id] { return override }
    if let windowBudgetBytes { return windowBudgetBytes }
    let count = UInt64(max(1, windowCount))
    return max(1, appBudgetBytes / count)
  }

  public func appOverBudget(_ footprintBytes: UInt64, level: PressureRelief.Level = .budget) -> Bool {
    switch level {
    case .budget: return footprintBytes > appBudgetBytes
    case .warning, .critical: return true
    }
  }

  public func windowOverBudget(_ footprintBytes: UInt64, windowID: UUID?, windowCount: Int) -> Bool {
    guard let windowID else { return false }
    return footprintBytes > budget(forWindow: windowID, windowCount: windowCount)
  }

  /// Whether a discard with `reason` may proceed. `automatic` (gate off) allows all; macOS memory warnings and
  /// critical pressure always allow and bypass explicit app budgets. With gating on, the app or the page's window must
  /// be over budget for the app-budget and automatic discard paths. Protection checks (visible, playing, audible,
  /// recording, agent-active, edits, downloads…) stay with `SuspensionPolicy` and are re-checked by the runtime before
  /// freeing the page.
  public func allows(_ reason: DiscardReason, appFootprintBytes: UInt64, windowID: UUID? = nil,
                     windowFootprintBytes: UInt64? = nil, windowCount: Int = 1) -> Bool {
    if reason == .pressureWarning || reason == .pressureCritical { return true }
    guard perWindowGatingEnabled else { return true }
    if appFootprintBytes > appBudgetBytes { return true }
    if let windowID, let windowFootprintBytes, windowFootprintBytes > budget(forWindow: windowID, windowCount: windowCount) {
      return true
    }
    return false
  }
}
