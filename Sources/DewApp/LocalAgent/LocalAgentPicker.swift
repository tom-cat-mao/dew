import AppKit
import DewCore

/// Compact composer chip that opens a `DewMenuList` popover for selecting agent, model, thinking, working folder, and file access.
@MainActor
final class LocalAgentPicker: NSView {
  private unowned let app: AppState
  private let store: LocalAgentStore
  private let threadID: UUID

  private let pill = StillLayer()
  private let iconLayer = StillLayer()
  private let titleLabel = Label(labelWithString: "")
  private let chevronLayer = StillLayer()
  private var tip: ToolTip?
  private weak var openList: DewMenuList?
  private var closedAt: Date?
  private var hovering = false
  private var pressed = false
  private var tracking: NSTrackingArea?

  init(app: AppState, store: LocalAgentStore, threadID: UUID) {
    self.app = app
    self.store = store
    self.threadID = threadID
    super.init(frame: .zero)
    wantsLayer = true

    pill.cornerRadius = 8
    pill.cornerCurve = .continuous
    pill.actions = ["bounds": NSNull(), "position": NSNull(), "backgroundColor": NSNull()]
    layer?.addSublayer(pill)

    iconLayer.contentsGravity = .resizeAspect
    iconLayer.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull()]
    layer?.addSublayer(iconLayer)

    DewType.track(titleLabel, 12, weight: .medium)
    titleLabel.textColor = .labelColor
    addSubview(titleLabel)

    chevronLayer.contentsGravity = .resizeAspect
    chevronLayer.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull()]
    layer?.addSublayer(chevronLayer)

    setAccessibilityElement(true)
    setAccessibilityRole(.popUpButton)
    setAccessibilityIdentifier("dewLocalAgent.picker")
    ViewAnchors.tag(self, "dewLocalAgent.picker")
    Pointer.button(self) { true }
    tip = ToolTip(on: self, app: app, text: { [weak self] in self?.tooltipText ?? "" }, side: .above)
    refresh()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

  private var tooltipText: String {
    let meta = store.transcript(for: threadID).meta
    let model = meta.modelID ?? "Agent's default"
    return "\(meta.agent.displayName) · \(model) · \(meta.thinking.displayName)"
  }

  func refresh() {
    let meta = store.transcript(for: threadID).meta
    titleLabel.stringValue = meta.agent.displayName
    titleLabel.sizeToFit()
    setAccessibilityLabel("Agent: \(meta.agent.displayName)")
    setAccessibilityValue("\(meta.agent.displayName), \(meta.modelID ?? "Agent's default"), \(meta.thinking.displayName)")
    needsLayout = true
  }

  override var fittingSize: NSSize {
    titleLabel.sizeToFit()
    return NSSize(width: 8 + 16 + 5 + titleLabel.frame.width + 5 + 10 + 8, height: 28)
  }

  override func layout() {
    super.layout()
    let appearance = effectiveAppearance
    let dark = ColorMath.isDark(appearance)
    pill.frame = bounds
    let alpha: CGFloat = pressed ? (dark ? 0.16 : 0.12) : (hovering || openList != nil) ? (dark ? 0.11 : 0.08) : (dark ? 0.07 : 0.05)
    pill.backgroundColor = NSColor.labelColor.withAlphaComponent(alpha).cgColor

    let meta = store.transcript(for: threadID).meta
    let scale = window?.backingScaleFactor ?? 2
    if let sym = SymbolImages.image(meta.agent.iconSymbol, pointSize: 13, weight: .medium,
                                    color: .labelColor, appearance: appearance, scale: scale) {
      sym.apply(to: iconLayer)
      iconLayer.frame = CGRect(x: 8, y: floor((bounds.height - sym.size.height) / 2),
                               width: sym.size.width, height: sym.size.height)
    }

    titleLabel.sizeToFit()
    titleLabel.frame.origin = NSPoint(x: 8 + 16 + 5, y: floor((bounds.height - titleLabel.frame.height) / 2))

    if let chev = SymbolImages.image("chevron.down", pointSize: 9, weight: .semibold,
                                     color: .secondaryLabelColor, appearance: appearance, scale: scale) {
      chev.apply(to: chevronLayer)
      chevronLayer.frame = CGRect(
        x: bounds.width - 8 - chev.size.width,
        y: floor((bounds.height - chev.size.height) / 2),
        width: chev.size.width,
        height: chev.size.height
      )
    }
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
    if bounds.contains(convert(event.locationInWindow, from: nil)) { openMenu() }
  }

  override func accessibilityPerformPress() -> Bool {
    openMenu()
    return true
  }

  func openMenu() {
    if openList != nil { return }
    if let closedAt, Date().timeIntervalSince(closedAt) < 0.3 { return }
    DewToolTipCenter.shared.dismissAll()

    let items = buildMenuItems()
    let list = DewMenuList(app: app, items: items, id: "dewLocalAgent.picker.menu", label: "Local agent", hiddenFromAgents: true)
    openList = list
    needsLayout = true
    _ = list.present(from: self) { [weak self, weak list] in
      guard let self, self.openList === list else { return }
      self.closedAt = NSApp.currentEvent?.type == .leftMouseDown ? Date() : nil
      self.openList = nil
      self.needsLayout = true
    }
  }

  private func buildMenuItems() -> [DewMenuItem] {
    let transcript = store.transcript(for: threadID)
    let meta = transcript.meta
    let isDraft = !transcript.hasUserTurns
    let isRunning = store.isRunning(threadID)

    var sections: [DewMenuItem] = []

    if isDraft {
      let agentChoices = LocalAgentKind.allCases.map { kind in
        DewMenuItem.button(kind.displayName, checked: meta.agent == kind, enabled: !isRunning) { [weak self] in
          guard let self else { return }
          self.store.updateDraftAgent(kind, for: self.threadID)
        }
      }
      sections.append(.section("Agent", agentChoices))
    }

    let models = store.runtime.availableModels(for: meta.agent)
    var modelItems: [DewMenuItem] = [
      .button("Agent's default", checked: meta.modelID == nil, enabled: !isRunning) { [weak self] in
        guard let self else { return }
        self.store.updateModel(nil, for: self.threadID)
      },
    ]
    modelItems.append(contentsOf: models.map { model in
      DewMenuItem.button(model.title, checked: meta.modelID == model.id, enabled: !isRunning) { [weak self] in
        guard let self else { return }
        self.store.updateModel(model.id, for: self.threadID)
      }
    })
    sections.append(.section("Model", modelItems))

    let thinkingItems = LocalAgentThinkingLevel.allCases.map { level in
      DewMenuItem.button(level.displayName, checked: meta.thinking == level, enabled: !isRunning) { [weak self] in
        guard let self else { return }
        self.store.updateThinking(level, for: self.threadID)
      }
    }
    sections.append(.section("Thinking", thinkingItems))

    let folderTitle = URL(fileURLWithPath: meta.workingFolderPath).lastPathComponent
    let folderItems: [DewMenuItem] = [
      .button("Folder: \(folderTitle)", checked: false, enabled: false) {},
      .button("Choose Working Folder", checked: false, enabled: isDraft && !isRunning) { [weak self] in
        self?.chooseWorkingFolder()
      },
      .button("Use Home Folder", checked: meta.workingFolderPath == NSHomeDirectory(), enabled: isDraft && !isRunning) { [weak self] in
        guard let self else { return }
        self.store.updateWorkingFolder(URL(fileURLWithPath: NSHomeDirectory()), for: self.threadID)
      },
    ]
    sections.append(.section("Working folder", folderItems))

    let accessItems = LocalAgentFileAccess.allCases.map { access in
      DewMenuItem.button(access.displayName, checked: meta.fileAccess == access, enabled: isDraft && !isRunning) { [weak self] in
        guard let self else { return }
        self.store.updateFileAccess(access, for: self.threadID)
      }
    }
    sections.append(.section("File access", accessItems))

    return sections
  }

  private func chooseWorkingFolder() {
    let panel = NSOpenPanel()
    panel.canChooseDirectories = true
    panel.canChooseFiles = false
    panel.allowsMultipleSelection = false
    panel.directoryURL = URL(fileURLWithPath: store.transcript(for: threadID).meta.workingFolderPath)
    if panel.runModal() == .OK, let url = panel.url {
      store.updateWorkingFolder(url, for: threadID)
    }
  }
}
