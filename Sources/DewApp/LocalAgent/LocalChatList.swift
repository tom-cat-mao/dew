import AppKit
import DewCore

/// Scrollable chat transcript list with bottom-pinning, floating "Jump to latest" pill, and 720 pt reading column.
@MainActor
final class LocalChatList: NSView {
  private let app: AppState
  private let store: LocalAgentStore
  private let threadID: UUID
  private let usesReadingColumn: Bool
  private let openLink: (URL) -> Void

  private let scroll = NSScrollView()
  private let document = FlippedDocumentView()
  private var rowViews: [NSView] = []
  private var rowTopSpacing: [CGFloat] = []
  private let emptyTitle = Label(labelWithString: "Start a local chat")
  private let emptySubtitle = WrapLabel(wrappingLabelWithString: "Messages stay on this Mac and run with your chosen agent.")

  private let jumpPill: EmbossedCard
  private let jumpLabel = Label(labelWithString: "Jump to latest")
  private let jumpButton = NSButton(title: "", target: nil, action: nil)

  private var pinnedToBottom = true
  private var showJumpPill = false
  private var lastTranscript: LocalAgentTranscript?
  nonisolated(unsafe) private var boundsObserver: NSObjectProtocol?

  init(app: AppState, store: LocalAgentStore, threadID: UUID, usesReadingColumn: Bool, openLink: @escaping (URL) -> Void) {
    self.app = app
    self.store = store
    self.threadID = threadID
    self.usesReadingColumn = usesReadingColumn
    self.openLink = openLink
    self.jumpPill = EmbossedCard(app: app)
    super.init(frame: .zero)
    self.jumpPill.liveGlass = true
    wantsLayer = true
    setAccessibilityIdentifier("dewLocalAgent.chat.list")

    scroll.drawsBackground = false
    scroll.hasVerticalScroller = true
    scroll.autohidesScrollers = true
    scroll.borderType = .noBorder
    scroll.documentView = document
    scroll.contentView.postsBoundsChangedNotifications = true
    addSubview(scroll)

    DewType.track(emptyTitle, 16, weight: .semibold)
    emptyTitle.textColor = .labelColor
    emptyTitle.alignment = .center
    addSubview(emptyTitle)

    DewType.track(emptySubtitle, 13)
    emptySubtitle.textColor = .secondaryLabelColor
    emptySubtitle.alignment = .center
    addSubview(emptySubtitle)

    jumpPill.cornerRadius = 14
    jumpPill.isHidden = true
    addSubview(jumpPill)

    DewType.track(jumpLabel, 12, weight: .medium)
    jumpLabel.textColor = app.palette.accent
    jumpPill.addSubview(jumpLabel)

    jumpButton.isBordered = false
    jumpButton.title = ""
    jumpButton.target = self
    jumpButton.action = #selector(pressedJumpToLatest)
    jumpButton.setAccessibilityIdentifier("dewLocalAgent.chat.jumpToLatest")
    jumpButton.setAccessibilityLabel("Jump to latest")
    jumpPill.addSubview(jumpButton)

    boundsObserver = NotificationCenter.default.addObserver(
      forName: NSView.boundsDidChangeNotification,
      object: scroll.contentView,
      queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated { self?.handleScrollChanged() }
    }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  deinit {
    if let boundsObserver { NotificationCenter.default.removeObserver(boundsObserver) }
  }

  override var isFlipped: Bool { true }

  func reload(transcript: LocalAgentTranscript, forcePin: Bool = false) {
    let itemCountChanged = lastTranscript?.items.count != transcript.items.count
    let hadItems = !(lastTranscript?.items.isEmpty ?? true)
    lastTranscript = transcript

    if forcePin {
      pinnedToBottom = true
      showJumpPill = false
    } else if !pinnedToBottom && hadItems && (itemCountChanged || transcript != lastTranscript) {
      showJumpPill = true
    }

    for v in rowViews { v.removeFromSuperview() }
    rowViews.removeAll()
    rowTopSpacing.removeAll()

    let isEmpty = transcript.items.isEmpty
    emptyTitle.isHidden = !isEmpty
    emptySubtitle.isHidden = !isEmpty

    for (index, item) in transcript.items.enumerated() {
      let gap: CGFloat
      if index == 0 {
        gap = 12
      } else if case .user = item {
        gap = DewAgentChatMetrics.exchangeSpacing
      } else {
        gap = 14
      }
      rowTopSpacing.append(gap)

      switch item {
      case .user(let id, let text, let attachments, _):
        let bubbleAttachments: [PersonBubbleAttachment] = attachments.compactMap { att in
          if att.kind == .file {
            let line = LocalAttachmentBubbleLine(name: att.name, detail: att.detail)
            return .line(line)
          }
          if let path = att.path, let img = NSImage(contentsOfFile: path)?.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            return .picture(img)
          }
          return .line(LocalAttachmentBubbleLine(name: att.name, detail: "Image"))
        }
        let bubble = DewAgentPersonBubble(
          app: app,
          text: text,
          attachments: bubbleAttachments,
          copyID: "dewLocalAgent.user.\(id.uuidString).copy"
        )
        document.addSubview(bubble)
        rowViews.append(bubble)

      case .assistant(_, let agent, let segments, let status, _):
        let view = LocalAssistantBlockView(
          app: app,
          threadID: threadID,
          agent: agent,
          segments: segments,
          status: status,
          store: store,
          openLink: openLink
        )
        document.addSubview(view)
        rowViews.append(view)

      case .notice(_, let text, _):
        let lbl = WrapLabel(wrappingLabelWithString: text)
        DewType.track(lbl, 12)
        lbl.textColor = .secondaryLabelColor
        lbl.alignment = .center
        document.addSubview(lbl)
        rowViews.append(lbl)
      }
    }

    needsLayout = true
    layoutSubtreeIfNeeded()
    if pinnedToBottom {
      scrollToBottom()
    } else if !isEmpty {
      showJumpPill = true
      jumpPill.isHidden = false
    }
  }

  func scrollToBottom() {
    pinnedToBottom = true
    showJumpPill = false
    jumpPill.isHidden = true
    let maxY = max(0, document.frame.height - scroll.contentView.bounds.height)
    scroll.contentView.scroll(to: NSPoint(x: 0, y: maxY))
    scroll.reflectScrolledClipView(scroll.contentView)
  }

  // Pointer action: none — a button
  @objc private func pressedJumpToLatest() {
    scrollToBottom()
  }

  private func handleScrollChanged() {
    let visible = scroll.contentView.bounds
    let distanceFromBottom = document.frame.height - visible.maxY
    let nowPinned = distanceFromBottom <= 24
    pinnedToBottom = nowPinned
    if nowPinned && showJumpPill {
      showJumpPill = false
      jumpPill.isHidden = true
    } else if !nowPinned && !rowViews.isEmpty {
      jumpPill.isHidden = !showJumpPill
    }
  }

  override func layout() {
    super.layout()
    scroll.frame = bounds

    let availW = max(120, scroll.contentView.bounds.width)
    let colW: CGFloat
    let colX: CGFloat
    if usesReadingColumn {
      colW = min(DewAgentChatMetrics.readingWidth, max(120, availW - 2 * DewAgentChatMetrics.columnMargin))
      colX = floor((availW - colW) / 2)
    } else {
      colW = max(120, availW - 2 * DewAgentChatMetrics.sideInset)
      colX = DewAgentChatMetrics.sideInset
    }

    var y: CGFloat = 0
    for (idx, view) in rowViews.enumerated() {
      y += rowTopSpacing[idx]
      let h = rowHeight(view, width: colW)
      view.frame = CGRect(x: colX, y: y, width: colW, height: h)
      y += h
    }
    let bottomPad: CGFloat = rowViews.isEmpty ? 0 : 18
    let docHeight = max(scroll.contentView.bounds.height, y + bottomPad)
    document.frame = CGRect(x: 0, y: 0, width: availW, height: docHeight)

    if !emptyTitle.isHidden {
      emptyTitle.sizeToFit()
      let subW = min(320, max(160, bounds.width - 40))
      let subH = emptySubtitle.sizeThatFits(NSSize(width: subW, height: .greatestFiniteMagnitude)).height
      let totalH = emptyTitle.frame.height + 6 + subH
      let startY = floor((bounds.height - totalH) / 2)
      emptyTitle.frame = CGRect(x: floor((bounds.width - emptyTitle.frame.width) / 2), y: startY,
                                width: emptyTitle.frame.width, height: emptyTitle.frame.height)
      emptySubtitle.frame = CGRect(x: floor((bounds.width - subW) / 2), y: startY + emptyTitle.frame.height + 6,
                                   width: subW, height: subH)
    }

    jumpLabel.sizeToFit()
    let pillW = jumpLabel.frame.width + 24
    let pillH: CGFloat = 28
    jumpPill.frame = CGRect(
      x: floor((bounds.width - pillW) / 2),
      y: max(8, bounds.height - pillH - 10),
      width: pillW,
      height: pillH
    )
    jumpLabel.frame.origin = NSPoint(x: 12, y: floor((pillH - jumpLabel.frame.height) / 2))
    jumpButton.frame = jumpPill.bounds
    jumpPill.isHidden = !showJumpPill || pinnedToBottom || rowViews.isEmpty
  }

  private func rowHeight(_ view: NSView, width: CGFloat) -> CGFloat {
    if let bubble = view as? DewAgentPersonBubble { return bubble.height(width: width) }
    if let assistant = view as? LocalAssistantBlockView { return assistant.height(width: width) }
    if let wrap = view as? WrapLabel {
      return wrap.sizeThatFits(NSSize(width: width, height: .greatestFiniteMagnitude)).height
    }
    return 24
  }
}

/// Minimal `PersonBubbleLine` for file attachments inside `DewAgentPersonBubble`.
@MainActor
private final class LocalAttachmentBubbleLine: NSView, PersonBubbleLine {
  private let iconLayer = StillLayer()
  private let label = Label(labelWithString: "")

  init(name: String, detail: String) {
    super.init(frame: .zero)
    wantsLayer = true
    iconLayer.contentsGravity = .resizeAspect
    layer?.addSublayer(iconLayer)
    label.stringValue = detail.isEmpty ? name : "\(name) · \(detail)"
    DewType.track(label, 12, weight: .medium)
    label.textColor = .labelColor
    label.lineBreakMode = .byTruncatingMiddle
    addSubview(label)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }
  var lineHeight: CGFloat { 20 }

  func width(limit: CGFloat) -> CGFloat {
    label.sizeToFit()
    return min(limit, label.frame.width + 22)
  }

  override func layout() {
    super.layout()
    let scale = window?.backingScaleFactor ?? 2
    if let sym = SymbolImages.image("doc.fill", pointSize: 12, weight: .medium, color: .secondaryLabelColor,
                                    appearance: effectiveAppearance, scale: scale) {
      sym.apply(to: iconLayer)
      iconLayer.frame = CGRect(x: 0, y: floor((bounds.height - sym.size.height) / 2),
                               width: sym.size.width, height: sym.size.height)
    }
    label.sizeToFit()
    label.frame = CGRect(x: 18, y: floor((bounds.height - label.frame.height) / 2),
                         width: max(20, bounds.width - 18), height: label.frame.height)
  }
}

/// Flipped document view for `LocalChatList`'s `NSScrollView`.
private final class FlippedDocumentView: NSView {
  override var isFlipped: Bool { true }
}
