import AppKit
import DewCore

/// Collapsible reasoning/thinking disclosure row in an assistant turn.
@MainActor
final class LocalReasoningRow: NSView {
  private let app: AppState
  private let toggleButton: NSButton
  private let chevronLayer = StillLayer()
  private let titleLabel = Label(labelWithString: "")
  private let bodyText: SelectableText?
  private let well: AgentInsetCardWell?
  private let collapsed: Bool
  private let onToggle: () -> Void

  private static let headerHeight: CGFloat = 28
  private static let bodyInset: CGFloat = 10

  init(app: AppState, text: String, collapsed: Bool, streaming: Bool, onToggle: @escaping () -> Void) {
    self.app = app
    self.collapsed = collapsed
    self.onToggle = onToggle
    self.toggleButton = NSButton(title: "", target: nil, action: nil)
    if !collapsed && !text.isEmpty {
      let style = NSMutableParagraphStyle()
      style.lineSpacing = 2
      let attr = NSAttributedString(string: text, attributes: [
        .font: DewType.font(12.5),
        .foregroundColor: NSColor.secondaryLabelColor,
        .paragraphStyle: style,
      ])
      let st = SelectableText(attr, openLink: { _ in })
      st.scrollsIntoView = false
      self.bodyText = st
      self.well = AgentInsetCardWell(app: app)
    } else {
      self.bodyText = nil
      self.well = nil
    }
    super.init(frame: .zero)
    wantsLayer = true

    if let well { addSubview(well) }

    chevronLayer.contentsGravity = .resizeAspect
    layer?.addSublayer(chevronLayer)

    titleLabel.stringValue = streaming ? "Thinking" : (collapsed ? "Thought process" : "Hide thought process")
    DewType.track(titleLabel, 12, weight: .medium)
    titleLabel.textColor = .secondaryLabelColor
    addSubview(titleLabel)

    toggleButton.isBordered = false
    toggleButton.bezelStyle = .regularSquare
    toggleButton.title = ""
    toggleButton.target = self
    toggleButton.action = #selector(pressed)
    toggleButton.setAccessibilityIdentifier("dewLocalAgent.row.reasoning")
    toggleButton.setAccessibilityLabel(collapsed ? "Show details" : "Hide details")
    addSubview(toggleButton)

    if let bodyText { addSubview(bodyText) }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  // Pointer action: none — a button
  @objc private func pressed() {
    onToggle()
  }

  func height(width: CGFloat) -> CGFloat {
    guard !collapsed, let bodyText else { return Self.headerHeight }
    let textH = bodyText.height(width: max(40, width - 2 * Self.bodyInset))
    return Self.headerHeight + textH + Self.bodyInset
  }

  override func layout() {
    super.layout()
    well?.frame = bounds
    let scale = window?.backingScaleFactor ?? 2
    let symbolName = collapsed ? "chevron.right" : "chevron.down"
    if let sym = SymbolImages.image(symbolName, pointSize: 10, weight: .semibold,
                                    color: .secondaryLabelColor, appearance: effectiveAppearance, scale: scale) {
      sym.apply(to: chevronLayer)
      chevronLayer.frame = CGRect(x: 8, y: (Self.headerHeight - sym.size.height) / 2,
                                  width: sym.size.width, height: sym.size.height)
    }
    titleLabel.sizeToFit()
    titleLabel.frame.origin = NSPoint(x: 24, y: (Self.headerHeight - titleLabel.frame.height) / 2)
    toggleButton.frame = CGRect(x: 0, y: 0, width: bounds.width, height: Self.headerHeight)

    if let bodyText {
      let textW = max(40, bounds.width - 2 * Self.bodyInset)
      let textH = bodyText.height(width: textW)
      bodyText.frame = CGRect(x: Self.bodyInset, y: Self.headerHeight, width: textW, height: textH)
    }
  }
}

/// Structured tool invocation row showing status, title, expandable arguments/output, and optional Open page action.
@MainActor
final class LocalToolStepRow: NSView {
  private let app: AppState
  private let well: AgentInsetCardWell
  private let statusLayer = StillLayer()
  private let titleLabel = Label(labelWithString: "")
  private let nameLabel = Label(labelWithString: "")
  private let expandButton: NSButton
  private var openPageButton: StandardButton?
  private let detailText: SelectableText?
  private let expanded: Bool
  private let onToggle: () -> Void
  private let onOpenURL: ((URL) -> Void)?
  private let openedURL: URL?

  private static let headerHeight: CGFloat = 32
  private static let sideInset: CGFloat = 10
  private static let bottomInset: CGFloat = 10

  init(app: AppState, name: String, title: String, argumentsPreview: String?, outputPreview: String?,
       status: LocalAgentToolStatus, expanded: Bool, openedURL: URL?,
       onToggle: @escaping () -> Void, onOpenURL: ((URL) -> Void)?) {
    self.app = app
    self.well = AgentInsetCardWell(app: app)
    self.expanded = expanded
    self.openedURL = openedURL
    self.onToggle = onToggle
    self.onOpenURL = onOpenURL
    self.expandButton = NSButton(title: "", target: nil, action: nil)

    if expanded {
      var parts: [String] = []
      if let argumentsPreview, !argumentsPreview.isEmpty { parts.append("Input:\n\(argumentsPreview)") }
      if let outputPreview, !outputPreview.isEmpty { parts.append("Output:\n\(outputPreview)") }
      let combined = parts.isEmpty ? "No details yet." : parts.joined(separator: "\n\n")
      let style = NSMutableParagraphStyle()
      style.lineSpacing = 2
      let attr = NSAttributedString(string: combined, attributes: [
        .font: DewType.font(11.5, design: .monospaced),
        .foregroundColor: NSColor.secondaryLabelColor,
        .paragraphStyle: style,
      ])
      let st = SelectableText(attr, openLink: { _ in })
      st.scrollsIntoView = false
      self.detailText = st
    } else {
      self.detailText = nil
    }

    super.init(frame: .zero)
    wantsLayer = true
    setAccessibilityElement(true)
    setAccessibilityRole(.group)
    setAccessibilityIdentifier("dewLocalAgent.row.tool")
    setAccessibilityLabel("\(title), \(name), \(status.rawValue)")

    addSubview(well)
    statusLayer.contentsGravity = .resizeAspect
    layer?.addSublayer(statusLayer)

    titleLabel.stringValue = title
    DewType.track(titleLabel, 12.5, weight: .medium)
    titleLabel.textColor = .labelColor
    titleLabel.lineBreakMode = .byTruncatingTail
    addSubview(titleLabel)

    nameLabel.stringValue = name
    DewType.track(nameLabel, 11)
    nameLabel.textColor = .secondaryLabelColor
    nameLabel.lineBreakMode = .byTruncatingTail
    addSubview(nameLabel)

    expandButton.isBordered = false
    expandButton.title = ""
    expandButton.target = self
    expandButton.action = #selector(pressedExpand)
    expandButton.setAccessibilityIdentifier("dewLocalAgent.row.tool.toggle")
    expandButton.setAccessibilityLabel(expanded ? "Hide tool details" : "Show tool details")
    addSubview(expandButton)

    if let openedURL {
      let btn = StandardButton(app: app, title: "Open page", style: .secondary)
      btn.setAccessibilityIdentifier("dewLocalAgent.row.tool.openPage")
      btn.action = { [weak self] in self?.onOpenURL?(openedURL) }
      addSubview(btn)
      self.openPageButton = btn
    }

    if let detailText { addSubview(detailText) }
    updateStatusIcon(status)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  // Pointer action: none — a button
  @objc private func pressedExpand() {
    onToggle()
  }

  private func updateStatusIcon(_ status: LocalAgentToolStatus) {
    let scale = window?.backingScaleFactor ?? 2
    let spec: (String, NSColor)
    switch status {
    case .running: spec = ("circle.dotted", app.palette.accent)
    case .completed: spec = ("checkmark.circle.fill", .systemGreen)
    case .failed: spec = ("xmark.circle.fill", .systemRed)
    }
    if let sym = SymbolImages.image(spec.0, pointSize: 12, weight: .semibold, color: spec.1,
                                    appearance: effectiveAppearance, scale: scale) {
      sym.apply(to: statusLayer)
      statusLayer.bounds.size = sym.size
    }
  }

  func height(width: CGFloat) -> CGFloat {
    guard expanded, let detailText else { return Self.headerHeight }
    let textH = detailText.height(width: max(40, width - 2 * Self.sideInset))
    return Self.headerHeight + textH + Self.bottomInset
  }

  override func layout() {
    super.layout()
    well.frame = bounds
    let iconSize = statusLayer.bounds.size
    statusLayer.frame = CGRect(x: Self.sideInset, y: (Self.headerHeight - iconSize.height) / 2,
                               width: iconSize.width, height: iconSize.height)

    var rightEdge = bounds.width - Self.sideInset
    if let openPageButton {
      let btnSize = openPageButton.fittingSize
      rightEdge -= btnSize.width
      openPageButton.frame = CGRect(x: rightEdge, y: (Self.headerHeight - btnSize.height) / 2,
                                    width: btnSize.width, height: btnSize.height)
      rightEdge -= 8
    }

    nameLabel.sizeToFit()
    let nameW = min(nameLabel.frame.width, 110)
    rightEdge -= nameW
    nameLabel.frame = CGRect(x: rightEdge, y: (Self.headerHeight - nameLabel.frame.height) / 2,
                             width: nameW, height: nameLabel.frame.height)

    let titleX = Self.sideInset + max(16, iconSize.width) + 6
    let titleW = max(20, rightEdge - 8 - titleX)
    titleLabel.sizeToFit()
    titleLabel.frame = CGRect(x: titleX, y: (Self.headerHeight - titleLabel.frame.height) / 2,
                              width: titleW, height: titleLabel.frame.height)
    expandButton.frame = CGRect(x: 0, y: 0, width: rightEdge, height: Self.headerHeight)

    if let detailText {
      let textW = max(40, bounds.width - 2 * Self.sideInset)
      let textH = detailText.height(width: textW)
      detailText.frame = CGRect(x: Self.sideInset, y: Self.headerHeight, width: textW, height: textH)
    }
  }
}

/// Inline approval card reusing Dew's `AgentDialogCard(inline: true)` when pending, or a quiet status row when settled.
@MainActor
final class LocalApprovalRow: NSView {
  private let card: AgentDialogCard?
  private let settledWell: AgentInsetCardWell?
  private let settledLabel: Label?

  init(app: AppState, agent: LocalAgentKind, request: LocalAgentApprovalRequest,
       decision: LocalAgentApprovalDecision?, expired: Bool,
       onDecision: @escaping (LocalAgentApprovalDecision) -> Void) {
    if decision == nil && !expired {
      let dialog = AgentDialogCard(app: app, identifier: "dewLocalAgent.row.approval", inline: true)
      self.card = dialog
      self.settledWell = nil
      self.settledLabel = nil
      super.init(frame: .zero)
      wantsLayer = true
      addSubview(dialog)

      var more: [PromptCard.Button.More] = [
        .item(title: "Allow once", chosen: true, action: { onDecision(.allowOnce) }),
      ]
      if request.allowsChatScope {
        more.append(.item(title: "Allow for this chat", chosen: false, action: { onDecision(.allowForChat) }))
      }
      if request.allowsAlwaysScope {
        more.append(.divider)
        more.append(.item(title: "Always allow \(request.toolName)", chosen: false, action: { onDecision(.allowAlways) }))
      }

      let mainButton = PromptCard.Button(
        role: .mainAction,
        title: "Allow once",
        shortcutEnabled: false,
        more: more.count > 1 ? more : nil,
        action: { onDecision(.allowOnce) }
      )
      let cancelButton = PromptCard.Button(
        role: .cancelAction,
        title: "Don't allow",
        shortcutEnabled: false,
        action: { onDecision(.deny) }
      )
      let list: AgentDialogList? = request.lines.isEmpty ? nil : AgentDialogList(heading: nil, items: request.lines, more: nil)
      dialog.show(
        icon: .symbol(agent.iconSymbol),
        iconColor: app.palette.accent,
        title: request.title,
        notice: nil,
        text: request.detail,
        list: list,
        buttons: [mainButton, cancelButton],
        footnote: "Only you can allow this.",
        extra: nil
      )
    } else {
      self.card = nil
      let well = AgentInsetCardWell(app: app)
      self.settledWell = well
      let label = Label(labelWithString: "")
      let statusWord = expired ? "Expired when Dew closed" : (decision?.summaryText ?? "Resolved")
      label.stringValue = "\(request.title) — \(statusWord)"
      DewType.track(label, 12)
      label.textColor = .secondaryLabelColor
      label.lineBreakMode = .byTruncatingTail
      self.settledLabel = label
      super.init(frame: .zero)
      wantsLayer = true
      setAccessibilityIdentifier("dewLocalAgent.row.approval.settled")
      addSubview(well)
      addSubview(label)
    }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  func height(width: CGFloat) -> CGFloat {
    if let card { return card.height(width: width) }
    return 32
  }

  override func layout() {
    super.layout()
    if let card {
      card.frame = bounds
    }
    if let settledWell, let settledLabel {
      settledWell.frame = bounds
      settledLabel.sizeToFit()
      settledLabel.frame = CGRect(
        x: 10,
        y: (bounds.height - settledLabel.frame.height) / 2,
        width: max(20, bounds.width - 20),
        height: settledLabel.frame.height
      )
    }
  }
}

/// Inline recoverable error card with next-step guidance and Retry button.
@MainActor
final class LocalErrorRow: NSView {
  private let well: AgentInsetCardWell
  private let iconLayer = StillLayer()
  private let messageLabel = WrapLabel(wrappingLabelWithString: "")
  private let nextStepLabel: WrapLabel?
  private let retryButton: StandardButton?
  private let onRetry: (() -> Void)?

  private static let inset: CGFloat = 12

  init(app: AppState, message: String, nextStep: String?, recoverable: Bool, onRetry: @escaping () -> Void) {
    self.well = AgentInsetCardWell(app: app)
    self.onRetry = recoverable ? onRetry : nil
    self.nextStepLabel = nextStep.map { _ in WrapLabel(wrappingLabelWithString: "") }
    self.retryButton = recoverable ? StandardButton(app: app, title: "Retry", style: .secondary) : nil
    super.init(frame: .zero)
    wantsLayer = true
    setAccessibilityIdentifier("dewLocalAgent.row.error")
    addSubview(well)

    iconLayer.contentsGravity = .resizeAspect
    layer?.addSublayer(iconLayer)

    messageLabel.stringValue = message
    DewType.track(messageLabel, 13, weight: .medium)
    messageLabel.textColor = .labelColor
    addSubview(messageLabel)

    if let nextStep, let nextStepLabel {
      nextStepLabel.stringValue = nextStep
      DewType.track(nextStepLabel, 12)
      nextStepLabel.textColor = .secondaryLabelColor
      addSubview(nextStepLabel)
    }

    if let retryButton {
      retryButton.setAccessibilityIdentifier("dewLocalAgent.row.error.retry")
      retryButton.action = { [weak self] in self?.onRetry?() }
      addSubview(retryButton)
    }

    let scale = window?.backingScaleFactor ?? 2
    if let sym = SymbolImages.image("exclamationmark.triangle.fill", pointSize: 14, weight: .semibold,
                                    color: .systemOrange, appearance: effectiveAppearance, scale: scale) {
      sym.apply(to: iconLayer)
      iconLayer.bounds.size = sym.size
    }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  func height(width: CGFloat) -> CGFloat {
    let textW = max(60, width - Self.inset * 2 - 24)
    let msgH = messageLabel.sizeThatFits(NSSize(width: textW, height: .greatestFiniteMagnitude)).height
    var h = Self.inset + msgH
    if let nextStepLabel {
      let stepH = nextStepLabel.sizeThatFits(NSSize(width: textW, height: .greatestFiniteMagnitude)).height
      h += 4 + stepH
    }
    if let retryButton {
      h += 10 + retryButton.fittingSize.height
    }
    return h + Self.inset
  }

  override func layout() {
    super.layout()
    well.frame = bounds
    let iconSize = iconLayer.bounds.size
    iconLayer.frame = CGRect(x: Self.inset, y: Self.inset + 1, width: iconSize.width, height: iconSize.height)

    let textX = Self.inset + max(18, iconSize.width) + 6
    let textW = max(60, bounds.width - textX - Self.inset)
    let msgH = messageLabel.sizeThatFits(NSSize(width: textW, height: .greatestFiniteMagnitude)).height
    messageLabel.frame = CGRect(x: textX, y: Self.inset, width: textW, height: msgH)
    var y = Self.inset + msgH

    if let nextStepLabel {
      let stepH = nextStepLabel.sizeThatFits(NSSize(width: textW, height: .greatestFiniteMagnitude)).height
      nextStepLabel.frame = CGRect(x: textX, y: y + 4, width: textW, height: stepH)
      y += 4 + stepH
    }

    if let retryButton {
      let size = retryButton.fittingSize
      retryButton.frame = CGRect(x: textX, y: y + 10, width: size.width, height: size.height)
    }
  }
}

/// Renders one complete assistant turn in the reading column (caption + markdown/code/reasoning/tool/approval/error).
@MainActor
final class LocalAssistantBlockView: NSView {
  private let captionLabel = Label(labelWithString: "")
  private var segmentViews: [NSView] = []
  private var streamingLabel: Label?
  private var lastWidth: CGFloat = 0
  private var cachedHeight: CGFloat = 0

  init(app: AppState,
       threadID: UUID,
       agent: LocalAgentKind,
       segments: [LocalAssistantSegment],
       status: LocalAnswerStatus,
       store: LocalAgentStore,
       openLink: @escaping (URL) -> Void) {
    super.init(frame: .zero)
    wantsLayer = true
    setAccessibilityElement(true)
    setAccessibilityRole(.group)
    setAccessibilityIdentifier("dewLocalAgent.row.assistant")
    setAccessibilityLabel("\(agent.displayName) response")

    captionLabel.stringValue = agent.displayName
    DewType.track(captionLabel, 11.5, weight: .semibold)
    captionLabel.textColor = .secondaryLabelColor
    addSubview(captionLabel)

    let accent = app.palette.accent
    for segment in segments {
      switch segment {
      case .reasoning(let segID, let text, let collapsed):
        let row = LocalReasoningRow(app: app, text: text, collapsed: collapsed, streaming: status == .streaming) {
          store.toggleReasoningCollapsed(threadID: threadID, segmentID: segID)
        }
        addSubview(row)
        segmentViews.append(row)

      case .markdown(_, let text):
        let blocks = LocalMarkdownParser.parseBlocks(text)
        for block in blocks {
          switch block {
          case .code(let lang, let code):
            let codeView = LocalCodeBlockView(app: app, language: lang, code: code, openLink: openLink)
            addSubview(codeView)
            segmentViews.append(codeView)
          case .rule:
            let rule = NSView()
            rule.wantsLayer = true
            rule.layer?.backgroundColor = NSColor.separatorColor.cgColor
            addSubview(rule)
            segmentViews.append(rule)
          default:
            let attr = LocalMarkdownParser.attributedText(for: block, accent: accent)
            let st = SelectableText(attr, openLink: openLink)
            st.scrollsIntoView = false
            st.setAccessibilityIdentifier("dewLocalAgent.row.markdown")
            addSubview(st)
            segmentViews.append(st)
          }
        }

      case .tool(let segID, _, let name, let title, let args, let out, let st, let expanded, let url, _):
        let row = LocalToolStepRow(
          app: app, name: name, title: title, argumentsPreview: args, outputPreview: out,
          status: st, expanded: expanded, openedURL: url,
          onToggle: { store.toggleToolExpanded(threadID: threadID, segmentID: segID) },
          onOpenURL: { target in openLink(target) }
        )
        addSubview(row)
        segmentViews.append(row)

      case .approval(_, let request, let decision, let expired):
        let row = LocalApprovalRow(app: app, agent: agent, request: request, decision: decision, expired: expired) { choice in
          store.resolveApproval(threadID: threadID, requestID: request.id, decision: choice)
        }
        addSubview(row)
        segmentViews.append(row)

      case .error(_, let message, let nextStep, let recoverable):
        let row = LocalErrorRow(app: app, message: message, nextStep: nextStep, recoverable: recoverable) {
          store.retryLastTurn(threadID: threadID)
        }
        addSubview(row)
        segmentViews.append(row)
      }
    }

    if status == .streaming {
      let lbl = Label(labelWithString: segments.isEmpty ? "Thinking" : "Streaming")
      DewType.track(lbl, 11.5)
      lbl.textColor = .secondaryLabelColor
      addSubview(lbl)
      streamingLabel = lbl
    } else if status == .stopped {
      let lbl = Label(labelWithString: "Stopped")
      DewType.track(lbl, 11.5)
      lbl.textColor = .secondaryLabelColor
      addSubview(lbl)
      streamingLabel = lbl
    }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  func height(width: CGFloat) -> CGFloat {
    if abs(lastWidth - width) < 0.5 && cachedHeight > 0 { return cachedHeight }
    lastWidth = width
    captionLabel.sizeToFit()
    var y = captionLabel.frame.height + 4
    for (idx, view) in segmentViews.enumerated() {
      let h = Self.viewHeight(view, width: width)
      y += h + (idx + 1 < segmentViews.count ? 8 : 0)
    }
    if let streamingLabel {
      streamingLabel.sizeToFit()
      y += 6 + streamingLabel.frame.height
    }
    cachedHeight = max(20, y)
    return cachedHeight
  }

  override func layout() {
    super.layout()
    let width = bounds.width
    captionLabel.sizeToFit()
    captionLabel.frame = CGRect(x: 0, y: 0, width: width, height: captionLabel.frame.height)
    var y = captionLabel.frame.height + 4
    for (idx, view) in segmentViews.enumerated() {
      let h = Self.viewHeight(view, width: width)
      view.frame = CGRect(x: 0, y: y, width: width, height: h)
      y += h + (idx + 1 < segmentViews.count ? 8 : 0)
    }
    if let streamingLabel {
      streamingLabel.sizeToFit()
      streamingLabel.frame = CGRect(x: 0, y: y + 6, width: width, height: streamingLabel.frame.height)
    }
  }

  private static func viewHeight(_ view: NSView, width: CGFloat) -> CGFloat {
    if let st = view as? SelectableText { return st.height(width: width) }
    if let code = view as? LocalCodeBlockView { return code.height(width: width) }
    if let reasoning = view as? LocalReasoningRow { return reasoning.height(width: width) }
    if let tool = view as? LocalToolStepRow { return tool.height(width: width) }
    if let approval = view as? LocalApprovalRow { return approval.height(width: width) }
    if let err = view as? LocalErrorRow { return err.height(width: width) }
    return 1
  }
}
