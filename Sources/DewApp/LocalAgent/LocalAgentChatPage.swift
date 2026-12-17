import AppKit
import DewCore

/// Agents hub page (`DewPageView`) hosting `LocalAgentChatView` for `dew://agent-thread/<id>`.
@MainActor
final class LocalAgentChatPage: NSView, DewPageView {
  let threadID: UUID
  private let chatView: LocalAgentChatView
  private var topInset: CGFloat = 0
  private var peekInset: CGFloat = 0
  private var cornerRadius: CGFloat = 0

  init(app: AppState, threadID: UUID) {
    self.threadID = threadID
    self.chatView = LocalAgentChatView(app: app, threadID: threadID, usesReadingColumn: true)
    super.init(frame: .zero)
    wantsLayer = true
    setAccessibilityIdentifier("dewLocalAgent.hub.page")
    addSubview(chatView)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    if window != nil {
      DispatchQueue.main.async { [weak self] in self?.chatView.focusComposer() }
    }
  }

  func setTopInset(_ inset: CGFloat, animation: Animation?) {
    topInset = inset
    needsLayout = true
  }

  func cut(inset: CGFloat, radius: CGFloat, animation: Animation?) {
    peekInset = inset
    cornerRadius = radius
    needsLayout = true
  }

  override func layout() {
    super.layout()
    let rect = bounds.insetBy(dx: peekInset, dy: 0)
    chatView.frame = CGRect(
      x: rect.minX,
      y: topInset,
      width: max(0, rect.width),
      height: max(0, bounds.height - topInset - peekInset)
    )
    if cornerRadius > 0 {
      layer?.masksToBounds = true
      layer?.cornerRadius = cornerRadius
    } else {
      layer?.masksToBounds = false
      layer?.cornerRadius = 0
    }
  }
}
