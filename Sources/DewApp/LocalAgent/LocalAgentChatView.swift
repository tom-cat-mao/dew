import AppKit
import DewCore

/// Shared chat surface hosting `LocalChatList` and `LocalAgentComposer` for both hub pages and the right panel.
@MainActor
final class LocalAgentChatView: NSView {
  let app: AppState
  let store: LocalAgentStore
  let threadID: UUID
  let usesReadingColumn: Bool

  let list: LocalChatList
  let composer: LocalAgentComposer
  private var observerToken: UUID?
  private var lastItemCount = 0

  init(app: AppState, threadID: UUID, usesReadingColumn: Bool) {
    self.app = app
    let store = LocalAgentStore.forApp(app)
    self.store = store
    self.threadID = threadID
    self.usesReadingColumn = usesReadingColumn
    self.composer = LocalAgentComposer(app: app, store: store, threadID: threadID)
    self.list = LocalChatList(app: app, store: store, threadID: threadID, usesReadingColumn: usesReadingColumn) { url in
      if app.currentWorkspace?.isAgents == true {
        if app.actions.openInAgentThread(url, thread: threadID) == nil {
          _ = app.actions.createTab(in: app.currentWorkspace, url: url, switchToTab: true)
        }
      } else {
        _ = app.actions.createTab(in: app.currentWorkspace, url: url, switchToTab: true)
      }
    }
    super.init(frame: .zero)
    wantsLayer = true
    setAccessibilityIdentifier("dewLocalAgent.chat")
    addSubview(list)
    addSubview(composer)

    composer.onHeightChange = { [weak self] in self?.needsLayout = true }
    observerToken = store.observe(threadID: threadID) { [weak self] in
      self?.syncFromStore()
    }
    syncFromStore(forcePin: true)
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

  func focusComposer() {
    composer.focusField()
  }

  private func syncFromStore(forcePin: Bool = false) {
    let transcript = store.transcript(for: threadID)
    let newUserMessageAdded = transcript.items.count > lastItemCount && {
      if case .user = transcript.items.last { return true }
      return false
    }()
    lastItemCount = transcript.items.count
    list.reload(transcript: transcript, forcePin: forcePin || newUserMessageAdded)
    composer.updateRunning(store.isRunning(threadID))
  }

  override func layout() {
    super.layout()
    let width = bounds.width
    let height = bounds.height
    let compW: CGFloat
    let compX: CGFloat
    if usesReadingColumn {
      compW = min(DewAgentChatMetrics.readingWidth, max(120, width - 2 * DewAgentChatMetrics.columnMargin))
      compX = floor((width - compW) / 2)
    } else {
      compW = max(120, width - 2 * DewAgentChatMetrics.sideInset)
      compX = DewAgentChatMetrics.sideInset
    }

    let compH = composer.height(width: compW)
    let bottomMargin = DewAgentChatMetrics.sideInset
    let compY = max(0, height - bottomMargin - compH)
    composer.frame = CGRect(x: compX, y: compY, width: compW, height: compH)
    list.frame = CGRect(x: 0, y: 0, width: width, height: max(0, compY - 6))
  }
}
