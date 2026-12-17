import AppKit
import DewCore

/// IME-safe chat composer with attachment chips, `LocalAgentPicker`, and interruptible Send/Stop.
@MainActor
final class LocalAgentComposer: ChatFieldBox {
  private unowned let app: AppState
  private let store: LocalAgentStore
  private let threadID: UUID

  let picker: LocalAgentPicker
  private let attachButton: TabActionIconButton
  private var attachTip: ToolTip?

  private var attachments: [LocalAgentAttachment] = []
  private var attachmentChips: [DewAgentChip] = []
  private var isRunning = false
  private var accentObservation: StateObservation?

  init(app: AppState, store: LocalAgentStore, threadID: UUID) {
    self.app = app
    self.store = store
    self.threadID = threadID
    self.picker = LocalAgentPicker(app: app, store: store, threadID: threadID)
    self.attachButton = TabActionIconButton(app: app, symbol: "paperclip", label: "Attach files")
    super.init(app: app)

    placeholderWords = "Ask local agent"
    setAccessibilityIdentifier("dewLocalAgent.composer")

    attachButton.setAccessibilityIdentifier("dewLocalAgent.composer.attach")
    attachButton.action = { [weak self] in self?.openAttachmentPanel() }
    attachTip = ToolTip(on: attachButton, app: app, text: { "Attach image or file" }, side: .above)

    addSubview(attachButton)
    addSubview(picker)

    field.onSubmit = { [weak self] in self?.submitOrStop() }
    field.onEdit = { [weak self] _ in
      self?.measure()
      self?.refreshControls()
    }
    field.takesPictures = { true }
    field.onPictures = { [weak self] pasteboard in
      self?.acceptAttachments(from: pasteboard) ?? false
    }
    field.clickRegion = self

    send.action = { [weak self] in self?.submitOrStop() }
    accentObservation = StateObservation(value: { [weak app] in app?.palette.accent }, changed: { [weak self] _ in
      self?.refreshControls()
    })
    refreshControls()
  }

  override var controlsBeforeSend: [NSView] {
    [attachButton, picker]
  }

  override var rowEnds: [NSView] {
    [send, attachButton, picker]
  }

  override var showsFocusRing: Bool {
    window?.firstResponder === field
  }

  override var focusRingColor: NSColor {
    app.palette.accent.withAlphaComponent(0.45)
  }

  override func topRoom(width: CGFloat) -> CGFloat {
    attachmentChips.isEmpty ? 0 : 40 + 8
  }

  override func placeTop(_ frame: CGRect) {
    var x = frame.minX
    for chip in attachmentChips {
      let size = chip.fittingSize
      chip.frame = CGRect(x: x, y: frame.minY, width: min(size.width, frame.maxX - x), height: size.height)
      x += chip.frame.width + 6
    }
  }

  func updateRunning(_ running: Bool) {
    isRunning = running
    picker.refresh()
    refreshControls()
  }

  func refreshControls() {
    placeholder.isHidden = !field.string.isEmpty
    let hasPayload = !trimmed.isEmpty || !attachments.isEmpty
    if isRunning && !hasPayload {
      send.update(stops: true, enabled: true, tip: "Stop")
    } else {
      send.update(stops: false, enabled: hasPayload, tip: isRunning ? "Interrupt and send" : "Send")
    }
    needsLayout = true
  }

  func addAttachment(_ attachment: LocalAgentAttachment) {
    attachments.append(attachment)
    rebuildAttachmentChips()
    refreshControls()
    onHeightChange?()
  }

  private func submitOrStop() {
    let hasPayload = !trimmed.isEmpty || !attachments.isEmpty
    if isRunning && !hasPayload {
      store.stopRun(threadID: threadID)
      return
    }
    guard hasPayload else { return }
    let text = trimmed
    let sentAttachments = attachments
    field.string = ""
    attachments.removeAll()
    rebuildAttachmentChips()
    measure()
    refreshControls()
    onHeightChange?()
    store.send(threadID: threadID, text: text, attachments: sentAttachments)
  }

  private func removeAttachment(id: UUID) {
    attachments.removeAll { $0.id == id }
    rebuildAttachmentChips()
    refreshControls()
    onHeightChange?()
  }

  private func rebuildAttachmentChips() {
    for chip in attachmentChips { chip.removeFromSuperview() }
    attachmentChips.removeAll()

    for attachment in attachments {
      let chip: DewAgentChip
      switch attachment.kind {
      case .picture(_, let thumbnail, let name):
        if let thumbnail {
          chip = DewAgentChip(app: app, picture: thumbnail, name: name) { [weak self] in
            self?.removeAttachment(id: attachment.id)
          }
        } else {
          let tile = DewAgentFileLook.tile(for: URL(fileURLWithPath: "/tmp/\(name)"),
                                           appearance: effectiveAppearance,
                                           scale: window?.backingScaleFactor ?? 2)
          chip = DewAgentChip(app: app, tile: tile, name: name, detail: "Image", spoken: name) { [weak self] in
            self?.removeAttachment(id: attachment.id)
          }
        }
      case .file(let url, let name, let detail):
        let tile = DewAgentFileLook.tile(for: url,
                                         appearance: effectiveAppearance,
                                         scale: window?.backingScaleFactor ?? 2)
        chip = DewAgentChip(app: app, tile: tile, name: name, detail: detail, spoken: name) { [weak self] in
          self?.removeAttachment(id: attachment.id)
        }
      }
      chip.setAccessibilityIdentifier("dewLocalAgent.composer.attachmentChip")
      addSubview(chip)
      attachmentChips.append(chip)
    }
  }

  private func openAttachmentPanel() {
    let panel = NSOpenPanel()
    panel.canChooseFiles = true
    panel.canChooseDirectories = false
    panel.allowsMultipleSelection = true
    if panel.runModal() == .OK {
      for url in panel.urls {
        attachFileURL(url)
      }
    }
  }

  private func acceptAttachments(from pasteboard: NSPasteboard) -> Bool {
    if let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: nil) as? [URL], !urls.isEmpty {
      for url in urls where url.isFileURL {
        attachFileURL(url)
      }
      return true
    }
    if let image = NSImage(pasteboard: pasteboard),
       let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) {
      addAttachment(LocalAgentAttachment(kind: .picture(url: nil, thumbnail: cg, name: "Pasted image")))
      return true
    }
    return false
  }

  private func attachFileURL(_ url: URL) {
    let ext = url.pathExtension.lowercased()
    let imageExts: Set<String> = ["png", "jpg", "jpeg", "webp", "gif", "heic"]
    if imageExts.contains(ext),
       let img = NSImage(contentsOf: url),
       let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil) {
      addAttachment(LocalAgentAttachment(kind: .picture(url: url, thumbnail: cg, name: url.lastPathComponent)))
    } else {
      let sizeBytes = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64) ?? 0
      let detail = ByteCountFormatter.string(fromByteCount: sizeBytes, countStyle: .file)
      addAttachment(LocalAgentAttachment(kind: .file(url: url, name: url.lastPathComponent, detail: detail)))
    }
  }
}
