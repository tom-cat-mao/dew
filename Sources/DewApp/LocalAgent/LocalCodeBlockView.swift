import AppKit
import DewCore

/// Fenced code block rendered inside an inset card well with a language header and Copy button.
@MainActor
final class LocalCodeBlockView: NSView {
  private let well: AgentInsetCardWell
  private let headerLabel = Label(labelWithString: "")
  private let copyButton: TabActionIconButton
  private var copyTip: ToolTip?
  private let codeText: SelectableText
  private let codeString: String

  private static let headerHeight: CGFloat = 28
  private static let sideInset: CGFloat = 12
  private static let bottomInset: CGFloat = 10

  init(app: AppState, language: String?, code: String, openLink: @escaping (URL) -> Void) {
    self.codeString = code
    self.well = AgentInsetCardWell(app: app)
    self.copyButton = TabActionIconButton(symbol: "doc.on.doc")
    let style = NSMutableParagraphStyle()
    style.lineSpacing = 2
    let font = DewType.font(12.5, design: .monospaced)
    let attr = NSAttributedString(string: code, attributes: [
      .font: font, .foregroundColor: NSColor.labelColor, .paragraphStyle: style
    ])
    self.codeText = SelectableText(attr, openLink: openLink)
    self.codeText.scrollsIntoView = false
    super.init(frame: .zero)
    copyButton.setAccessibilityLabel("Copy code")
    wantsLayer = true
    addSubview(well)

    headerLabel.stringValue = language ?? "code"
    DewType.track(headerLabel, 11, weight: .medium)
    headerLabel.textColor = .secondaryLabelColor
    addSubview(headerLabel)

    copyButton.setAccessibilityIdentifier("dewLocalAgent.code.copy")
    copyButton.action = { [weak self] in
      guard let self else { return }
      NSPasteboard.general.clearContents()
      NSPasteboard.general.setString(self.codeString, forType: .string)
    }
    copyTip = ToolTip(on: copyButton, app: app, text: { "Copy code" }, side: .above)
    addSubview(copyButton)
    addSubview(codeText)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  func height(width: CGFloat) -> CGFloat {
    let textW = max(40, width - 2 * Self.sideInset)
    let textH = codeText.height(width: textW)
    return Self.headerHeight + textH + Self.bottomInset
  }

  override func layout() {
    super.layout()
    well.frame = bounds
    headerLabel.sizeToFit()
    headerLabel.frame.origin = NSPoint(x: Self.sideInset, y: (Self.headerHeight - headerLabel.frame.height) / 2)
    let btnSize = copyButton.fittingSize
    copyButton.frame = CGRect(
      x: bounds.width - Self.sideInset - btnSize.width,
      y: (Self.headerHeight - btnSize.height) / 2,
      width: btnSize.width,
      height: btnSize.height
    )
    let textW = max(40, bounds.width - 2 * Self.sideInset)
    let textH = codeText.height(width: textW)
    codeText.frame = CGRect(x: Self.sideInset, y: Self.headerHeight, width: textW, height: textH)
  }
}
