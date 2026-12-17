import AppKit
import DewCore

/// Right-panel local agent chat host (Ask Dew slot) with close, New chat, recent thread switcher, and `LocalAgentChatView`.
@MainActor
final class LocalAgentChatPanel: NSView {
  private unowned let app: AppState
  private let store: LocalAgentStore

  private let close = DewCloseButton(identifier: "dewAgent.chat.close")
  private let titleLabel = Label(labelWithString: "Local Agent")
  private let newChatButton: TabActionIconButton
  private let recentButton: TabActionIconButton
  private var newChatTip: ToolTip?
  private var recentTip: ToolTip?
  private weak var recentMenu: DewMenuList?

  private var activeThreadID: UUID
  private var chatView: LocalAgentChatView
  private var observerToken: UUID?
  private var shownObservation: StateObservation?

  init(app: AppState) {
    self.app = app
    let store = LocalAgentStore.forApp(app)
    self.store = store
    let initialID = store.ensurePanelThread(in: app)
    self.activeThreadID = initialID
    self.chatView = LocalAgentChatView(app: app, threadID: initialID, usesReadingColumn: false)
    self.newChatButton = TabActionIconButton(symbol: "square.and.pencil")
    self.recentButton = TabActionIconButton(symbol: "clock.arrow.circlepath")
    super.init(frame: .zero)
    wantsLayer = true
    setAccessibilityIdentifier("dewLocalAgent.panel")

    close.action = { [weak app] in app?.closeSideViewToHome() }
    SidePanelHeader.trackTitle(titleLabel)
    titleLabel.textColor = .labelColor
    titleLabel.lineBreakMode = .byTruncatingTail

    newChatButton.setAccessibilityLabel("New chat")
    newChatButton.setAccessibilityIdentifier("dewLocalAgent.panel.newChat")
    newChatButton.action = { [weak self] in self?.startNewChat() }
    newChatTip = ToolTip(on: newChatButton, app: app, text: { "New chat" }, side: .below)

    recentButton.setAccessibilityLabel("Recent chats")

    recentButton.setAccessibilityIdentifier("dewLocalAgent.panel.recent")
    recentButton.action = { [weak self] in self?.openRecentMenu() }
    recentTip = ToolTip(on: recentButton, app: app, text: { "Recent chats" }, side: .below)

    addSubview(chatView)
    addSubview(close)
    addSubview(titleLabel)
    addSubview(newChatButton)
    addSubview(recentButton)

    observerToken = store.observe(threadID: nil) { [weak self] in
      self?.syncActiveThread()
    }
    shownObservation = StateObservation(value: { [weak app] in
      app.map { $0.rightPanel.showing && $0.rightPanel.sideViewType == .assistant } ?? false
    }, changed: { [weak self] _ in
      guard let self, self.app.rightPanel.showing, self.app.rightPanel.sideViewType == .assistant else { return }
      DispatchQueue.main.async { [weak self] in self?.chatView.focusComposer() }
    })
    updateTitle()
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

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    if window != nil {
      DispatchQueue.main.async { [weak self] in self?.chatView.focusComposer() }
    }
  }

  private func startNewChat() {
    if let preferences = app.services.localAgents?.preferences, !preferences.isEnabled { return }
    let created = store.createNewThread(in: app, surface: .panel, openInHub: false)
    switchToThread(created.id)
  }

  private func switchToThread(_ threadID: UUID) {
    guard threadID != activeThreadID else { return }
    activeThreadID = threadID
    store.activePanelThreadID = threadID
    chatView.removeFromSuperview()
    chatView = LocalAgentChatView(app: app, threadID: threadID, usesReadingColumn: false)
    addSubview(chatView, positioned: .below, relativeTo: close)
    needsLayout = true
    updateTitle()
    DispatchQueue.main.async { [weak self] in self?.chatView.focusComposer() }
  }

  private func syncActiveThread() {
    if let storeThread = store.activePanelThreadID, storeThread != activeThreadID {
      switchToThread(storeThread)
    } else {
      updateTitle()
    }
  }

  private func updateTitle() {
    if let thread = app.library.agentThread(activeThreadID) {
      titleLabel.stringValue = thread.title ?? thread.agentName
    } else {
      titleLabel.stringValue = "Local Agent"
    }
  }

  private func openRecentMenu() {
    if recentMenu != nil { return }
    let recents = store.recentLocalThreads()
    var items: [DewMenuItem] = recents.prefix(12).map { thread in
      let label = thread.title ?? "\(thread.agentName) · New chat"
      return .button(label, checked: thread.id == activeThreadID, enabled: true) { [weak self] in
        self?.switchToThread(thread.id)
      }
    }
    if items.isEmpty {
      items = [.button("No recent chats", checked: false, enabled: false) {}]
    }
    let menu = DewMenuList(app: app, items: items, id: "dewLocalAgent.panel.recentMenu", label: "Recent chats", hiddenFromAgents: true)
    recentMenu = menu
    _ = menu.present(from: recentButton) { [weak self] in
      self?.recentMenu = nil
    }
  }

  override func layout() {
    super.layout()
    let headerH: CGFloat = 44
    let closeSize = NSSize(width: DewCloseButton.side, height: DewCloseButton.side)
    close.frame = CGRect(x: 12, y: floor((headerH - closeSize.height) / 2), width: closeSize.width, height: closeSize.height)

    let btnSize = NSSize(width: 24, height: 24)
    newChatButton.frame = CGRect(
      x: bounds.width - 12 - btnSize.width,
      y: floor((headerH - btnSize.height) / 2),
      width: btnSize.width,
      height: btnSize.height
    )
    recentButton.frame = CGRect(
      x: newChatButton.frame.minX - 4 - btnSize.width,
      y: floor((headerH - btnSize.height) / 2),
      width: btnSize.width,
      height: btnSize.height
    )

    titleLabel.sizeToFit()
    let titleX = close.frame.maxX + 8
    let titleMaxW = max(20, recentButton.frame.minX - 8 - titleX)
    titleLabel.frame = CGRect(
      x: titleX,
      y: floor((headerH - titleLabel.frame.height) / 2),
      width: min(titleLabel.frame.width, titleMaxW),
      height: titleLabel.frame.height
    )

    chatView.frame = CGRect(x: 0, y: headerH, width: bounds.width, height: max(0, bounds.height - headerH))
  }
}
