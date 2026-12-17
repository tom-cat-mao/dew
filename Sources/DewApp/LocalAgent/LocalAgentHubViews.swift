import AppKit
import DewCore

/// Public-fork integration point for the Agents hub, sidebar rows, page cards, and Ask Dew right panel.
@MainActor
enum LocalAgentHubIntegration {
  static func hubRow(_ kind: RowContent.Kind, reusing current: NSView?, app: AppState) -> NSView? {
    switch kind {
    case .newChat:
      let row = (current as? LocalHubNewChatRow) ?? LocalHubNewChatRow(app: app)
      row.refresh()
      return row
    case .liveWall:
      let row = (current as? LocalHubLiveWallRow) ?? LocalHubLiveWallRow(app: app)
      row.refresh()
      return row
    case .hubHeader(let section, let count):
      let header = (current as? LocalHubSectionHeader) ?? LocalHubSectionHeader()
      header.show(section: section, count: count)
      return header
    default:
      return nil
    }
  }

  static func isHubRow(_ view: NSView) -> Bool {
    view is LocalHubNewChatRow || view is LocalHubLiveWallRow || view is LocalHubSectionHeader
  }

  static func newHubChat(in app: AppState) {
    if let preferences = app.services.localAgents?.preferences, !preferences.isEnabled { return }
    let store = LocalAgentStore.forApp(app)
    let defaultAgent = app.services.localAgents?.preferences.defaultAgent.uiKind ?? .pi
    store.createNewThread(in: app, surface: .hub, agent: defaultAgent, openInHub: true)
  }

  static func agentPage(app: AppState, tab: BrowserTab?, page: DewPage?, liveChat: UUID?) -> AgentPageMaker? {
    if let liveChat {
      return AgentPageMaker(identity: "local-live-\(liveChat.uuidString)") {
        LocalAgentChatPage(app: app, threadID: liveChat)
      }
    }
    switch page {
    case .agentThread:
      guard let id = DewPage.agentThreadID(tab?.url) else { return nil }
      return AgentPageMaker(identity: "local-thread-\(id.uuidString)") {
        LocalAgentChatPage(app: app, threadID: id)
      }
    case .agents:
      return AgentPageMaker(identity: "local-hub-overview") {
        LocalAgentHubOverviewPage(app: app)
      }
    default:
      return nil
    }
  }

  static func agentPageRoute(app: AppState, tab: BrowserTab) -> String? {
    switch tab.dewPage {
    case .agentThread:
      guard let id = DewPage.agentThreadID(tab.url) else { return nil }
      return "local-thread-\(id.uuidString)"
    case .agents: return tab.url?.absoluteString ?? DewPage.agents.url.absoluteString
    default: return nil
    }
  }

  static func agentChat(containing view: NSView) -> (thread: UUID, live: Bool)? {
    var cursor: NSView? = view
    while let v = cursor {
      if let page = v as? LocalAgentChatPage {
        return (page.threadID, false)
      }
      cursor = v.superview
    }
    return nil
  }

  static func askDewPanel(app: AppState) -> NSView {
    if let preferences = app.services.localAgents?.preferences, !preferences.isEnabled {
      return AskDewPanel(app: app)
    }
    return LocalAgentChatPanel(app: app)
  }

  static func threadMark(app: AppState) -> any ThreadRowMark {
    LocalThreadMark(app: app)
  }
}

/// "New chat" row at the top of the Agents hub sidebar.
@MainActor
final class LocalHubNewChatRow: NSView {
  private unowned let app: AppState
  private let pill = StillLayer()
  private let iconLayer = StillLayer()
  private let titleLabel = Label(labelWithString: "New chat")
  private var hovering = false
  private var pressed = false
  private var tracking: NSTrackingArea?

  init(app: AppState) {
    self.app = app
    super.init(frame: .zero)
    wantsLayer = true
    pill.cornerRadius = Metrics.tabRowCornerRadius
    pill.cornerCurve = .continuous
    pill.actions = ["bounds": NSNull(), "position": NSNull(), "backgroundColor": NSNull()]
    layer?.addSublayer(pill)

    iconLayer.contentsGravity = .resizeAspect
    layer?.addSublayer(iconLayer)

    DewType.track(titleLabel, 13, weight: .medium)
    titleLabel.textColor = .labelColor
    addSubview(titleLabel)

    setAccessibilityElement(true)
    setAccessibilityRole(.button)
    setAccessibilityLabel("New chat")
    setAccessibilityIdentifier("dewLocalAgent.hub.newChat")
    ViewAnchors.tag(self, "dewLocalAgent.hub.newChat")
    Pointer.button(self) { true }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

  func refresh() {
    needsLayout = true
  }

  override func layout() {
    super.layout()
    let insetRect = bounds.insetBy(dx: 8, dy: 2)
    pill.frame = insetRect
    let dark = ColorMath.isDark(effectiveAppearance)
    let alpha: CGFloat = pressed ? (dark ? 0.14 : 0.10) : hovering ? (dark ? 0.09 : 0.07) : 0
    pill.backgroundColor = NSColor.labelColor.withAlphaComponent(alpha).cgColor

    let scale = window?.backingScaleFactor ?? 2
    if let sym = SymbolImages.image("square.and.pencil", pointSize: 13, weight: .medium,
                                    color: app.palette.accent, appearance: effectiveAppearance, scale: scale) {
      sym.apply(to: iconLayer)
      iconLayer.frame = CGRect(
        x: insetRect.minX + 10,
        y: floor((bounds.height - sym.size.height) / 2),
        width: sym.size.width,
        height: sym.size.height
      )
    }
    titleLabel.sizeToFit()
    titleLabel.frame.origin = NSPoint(
      x: insetRect.minX + 10 + 18 + 6,
      y: floor((bounds.height - titleLabel.frame.height) / 2)
    )
  }

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let tracking { removeTrackingArea(tracking) }
    // Pointer action: none — the hover look
    let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                              owner: self, userInfo: nil)
    addTrackingArea(area)
    tracking = area
  }

  // Pointer action: none — the hover look
  override func mouseEntered(with event: NSEvent) { hovering = true; needsLayout = true }
  // Pointer action: none — the hover look
  override func mouseExited(with event: NSEvent) { hovering = false; needsLayout = true }
  // Pointer action: none — a button
  override func mouseDown(with event: NSEvent) { pressed = true; needsLayout = true }
  // Pointer action: none — a button
  override func mouseUp(with event: NSEvent) {
    pressed = false
    needsLayout = true
    if bounds.contains(convert(event.locationInWindow, from: nil)) {
      LocalAgentHubIntegration.newHubChat(in: app)
    }
  }

  override func accessibilityPerformPress() -> Bool {
    LocalAgentHubIntegration.newHubChat(in: app)
    return true
  }
}

/// "Agents" overview row in the Agents hub sidebar.
@MainActor
final class LocalHubLiveWallRow: NSView {
  private unowned let app: AppState
  private let pill = StillLayer()
  private let iconLayer = StillLayer()
  private let titleLabel = Label(labelWithString: "Local Agents")
  private var hovering = false
  private var pressed = false
  private var tracking: NSTrackingArea?

  init(app: AppState) {
    self.app = app
    super.init(frame: .zero)
    wantsLayer = true
    pill.cornerRadius = Metrics.tabRowCornerRadius
    pill.cornerCurve = .continuous
    pill.actions = ["bounds": NSNull(), "position": NSNull(), "backgroundColor": NSNull()]
    layer?.addSublayer(pill)

    iconLayer.contentsGravity = .resizeAspect
    layer?.addSublayer(iconLayer)

    DewType.track(titleLabel, 13, weight: .medium)
    titleLabel.textColor = .labelColor
    addSubview(titleLabel)

    setAccessibilityElement(true)
    setAccessibilityRole(.button)
    setAccessibilityLabel("Local Agents")
    setAccessibilityIdentifier("dewLocalAgent.hub.liveWall")
    Pointer.button(self) { true }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

  func refresh() {
    let working = LocalAgentStore.forApp(app).recentLocalThreads().filter(\.isWorking).count
    titleLabel.stringValue = working > 0 ? "Local Agents (\(working) working)" : "Local Agents"
    needsLayout = true
  }

  override func layout() {
    super.layout()
    let insetRect = bounds.insetBy(dx: 8, dy: 2)
    pill.frame = insetRect
    let dark = ColorMath.isDark(effectiveAppearance)
    let alpha: CGFloat = pressed ? (dark ? 0.14 : 0.10) : hovering ? (dark ? 0.09 : 0.07) : 0
    pill.backgroundColor = NSColor.labelColor.withAlphaComponent(alpha).cgColor

    let scale = window?.backingScaleFactor ?? 2
    if let sym = SymbolImages.image("sparkles", pointSize: 13, weight: .medium,
                                    color: .secondaryLabelColor, appearance: effectiveAppearance, scale: scale) {
      sym.apply(to: iconLayer)
      iconLayer.frame = CGRect(
        x: insetRect.minX + 10,
        y: floor((bounds.height - sym.size.height) / 2),
        width: sym.size.width,
        height: sym.size.height
      )
    }
    titleLabel.sizeToFit()
    titleLabel.frame.origin = NSPoint(
      x: insetRect.minX + 10 + 18 + 6,
      y: floor((bounds.height - titleLabel.frame.height) / 2)
    )
  }

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let tracking { removeTrackingArea(tracking) }
    // Pointer action: none — the hover look
    let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                              owner: self, userInfo: nil)
    addTrackingArea(area)
    tracking = area
  }

  // Pointer action: none — the hover look
  override func mouseEntered(with event: NSEvent) { hovering = true; needsLayout = true }
  // Pointer action: none — the hover look
  override func mouseExited(with event: NSEvent) { hovering = false; needsLayout = true }
  // Pointer action: none — a button
  override func mouseDown(with event: NSEvent) { pressed = true; needsLayout = true }
  // Pointer action: none — a button
  override func mouseUp(with event: NSEvent) {
    pressed = false
    needsLayout = true
    if bounds.contains(convert(event.locationInWindow, from: nil)) {
      openOverview()
    }
  }

  override func accessibilityPerformPress() -> Bool {
    openOverview()
    return true
  }

  private func openOverview() {
    let hub = app.actions.ensureAgents()
    if let existing = hub.tabs.first(where: { $0.dewPage == .agents }) {
      app.actions.goToTab(existing)
    } else {
      _ = app.actions.createTab(in: hub, url: DewPage.agents.url, placement: .sectionTop, title: "Local Agents")
    }
  }
}

/// Section header row ("Chats", "Working", "Archived") in the Agents hub sidebar.
@MainActor
final class LocalHubSectionHeader: NSView {
  private let label = Label(labelWithString: "")

  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    wantsLayer = true
    DewType.track(label, 11, weight: .semibold)
    label.textColor = .secondaryLabelColor
    addSubview(label)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  func show(section: AgentHubSection, count: Int) {
    label.stringValue = count > 0 ? "\(section.title) · \(count)" : section.title
    setAccessibilityIdentifier("dewLocalAgent.hub.section.\(section.rawValue)")
    needsLayout = true
  }

  override func layout() {
    super.layout()
    label.sizeToFit()
    label.frame.origin = NSPoint(x: 18, y: floor((bounds.height - label.frame.height) / 2))
  }
}

/// Thread row mark (hand icon when `needsYou`, unread dot when `isUnread`).
@MainActor
final class LocalThreadMark: NSView, ThreadRowMark {
  private unowned let app: AppState
  private let iconLayer = StillLayer()
  private var currentWidth: CGFloat = 0

  var sharedRoom: CGFloat = 0
  var markWidth: CGFloat { currentWidth }

  init(app: AppState) {
    self.app = app
    super.init(frame: .zero)
    wantsLayer = true
    iconLayer.contentsGravity = .resizeAspect
    layer?.addSublayer(iconLayer)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  func show(tabID: UUID?, folderID: UUID?) {
    guard let tabID, let thread = app.library.agentThread(tab: tabID) else {
      currentWidth = 0
      isHidden = true
      return
    }
    let scale = window?.backingScaleFactor ?? 2
    if thread.needsYou {
      currentWidth = 16
      isHidden = false
      if let sym = SymbolImages.image("hand.raised.fill", pointSize: 12, weight: .semibold,
                                      color: app.palette.accent, appearance: effectiveAppearance, scale: scale) {
        sym.apply(to: iconLayer)
        iconLayer.frame = CGRect(x: 0, y: floor((bounds.height - sym.size.height) / 2),
                                 width: sym.size.width, height: sym.size.height)
      }
    } else if thread.isUnread {
      currentWidth = 10
      isHidden = false
      iconLayer.contents = nil
      iconLayer.backgroundColor = app.palette.accent.cgColor
      iconLayer.cornerRadius = 3.5
      iconLayer.frame = CGRect(x: 2, y: floor((bounds.height - 7) / 2), width: 7, height: 7)
    } else {
      currentWidth = 0
      isHidden = true
    }
  }
}

/// Overview page for `dew://agents` showing New chat button and recent local threads.
@MainActor
final class LocalAgentHubOverviewPage: NSView, DewPageView {
  private unowned let app: AppState
  private let store: LocalAgentStore
  private let titleLabel = Label(labelWithString: "Local Agents")
  private let subtitleLabel = WrapLabel(wrappingLabelWithString: "Start a local pi or dsh chat, or resume a recent thread.")
  private let newChatButton: StandardButton
  private let listScroll = NSScrollView()
  private let listDoc = FlippedOverviewDoc()
  private var threadButtons: [StandardButton] = []
  private var topInset: CGFloat = 0
  private var peekInset: CGFloat = 0
  private var observerToken: UUID?

  init(app: AppState) {
    self.app = app
    self.store = LocalAgentStore.forApp(app)
    self.newChatButton = SettingsButton.make(app: app, title: "New chat", prominent: true) { [weak app] in
      guard let app else { return }
      LocalAgentHubIntegration.newHubChat(in: app)
    }
    super.init(frame: .zero)
    wantsLayer = true
    setAccessibilityIdentifier("dewLocalAgent.hub.overview")

    DewType.track(titleLabel, 22, weight: .bold)
    titleLabel.textColor = .labelColor
    addSubview(titleLabel)

    DewType.track(subtitleLabel, 13)
    subtitleLabel.textColor = .secondaryLabelColor
    addSubview(subtitleLabel)

    newChatButton.setAccessibilityIdentifier("dewLocalAgent.hub.overview.newChat")
    addSubview(newChatButton)

    listScroll.drawsBackground = false
    listScroll.hasVerticalScroller = true
    listScroll.autohidesScrollers = true
    listScroll.borderType = .noBorder
    listScroll.documentView = listDoc
    addSubview(listScroll)

    observerToken = store.observe(threadID: nil) { [weak self] in
      self?.reloadThreads()
    }
    reloadThreads()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  deinit {
    let token = observerToken
    let store = self.store
    if let token {
      Task { @MainActor in store.removeObserver(token) }
    }
  }

  override var isFlipped: Bool { true }

  func setTopInset(_ inset: CGFloat, animation: Animation?) {
    topInset = inset
    needsLayout = true
  }

  func cut(inset: CGFloat, radius: CGFloat, animation: Animation?) {
    peekInset = inset
    needsLayout = true
  }

  private func reloadThreads() {
    for btn in threadButtons { btn.removeFromSuperview() }
    threadButtons.removeAll()

    let recents = store.recentLocalThreads()
    for thread in recents {
      let title = thread.title ?? "\(thread.agentName) · New chat"
      let btn = SettingsButton.make(app: app, title: title) { [weak app] in
        app?.actions.openAgentThreadChat(thread.id)
      }
      btn.setAccessibilityIdentifier("dewLocalAgent.hub.overview.thread")
      listDoc.addSubview(btn)
      threadButtons.append(btn)
    }
    needsLayout = true
  }

  override func layout() {
    super.layout()
    let colW = min(DewAgentChatMetrics.readingWidth, max(200, bounds.width - 2 * DewAgentChatMetrics.columnMargin - 2 * peekInset))
    let colX = floor((bounds.width - colW) / 2)
    var y = topInset + 28

    titleLabel.sizeToFit()
    titleLabel.frame.origin = NSPoint(x: colX, y: y)
    y += titleLabel.frame.height + 6

    let subH = subtitleLabel.sizeThatFits(NSSize(width: colW, height: .greatestFiniteMagnitude)).height
    subtitleLabel.frame = CGRect(x: colX, y: y, width: colW, height: subH)
    y += subH + 14

    let newBtnSize = SettingsButton.size(newChatButton)
    newChatButton.frame = CGRect(x: colX, y: y, width: newBtnSize.width, height: newBtnSize.height)
    y += newBtnSize.height + 20

    let listH = max(0, bounds.height - y - 20)
    listScroll.frame = CGRect(x: colX, y: y, width: colW, height: listH)

    var docY: CGFloat = 0
    for btn in threadButtons {
      let s = SettingsButton.size(btn)
      btn.frame = CGRect(x: 0, y: docY, width: min(colW, max(220, s.width)), height: s.height)
      docY += s.height + 8
    }
    listDoc.frame = CGRect(x: 0, y: 0, width: colW, height: max(listH, docY))
  }
}

private final class FlippedOverviewDoc: NSView {
  override var isFlipped: Bool { true }
}
