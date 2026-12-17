import AppKit
import DewCore

/// Parsed block in an assistant markdown segment.
enum LocalMarkdownBlock: Equatable, Sendable {
  case heading(level: Int, text: String)
  case paragraph(String)
  case list(items: [String], ordered: Bool)
  case blockquote(String)
  case code(language: String?, code: String)
  case rule
}

/// Line-oriented markdown block parser + `NSAttributedString` renderer using `DewType`.
@MainActor
enum LocalMarkdownParser {
  static func parseBlocks(_ source: String) -> [LocalMarkdownBlock] {
    let lines = source.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    var blocks: [LocalMarkdownBlock] = []
    var index = 0
    var paragraphLines: [String] = []

    func flushParagraph() {
      let joined = paragraphLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
      if !joined.isEmpty { blocks.append(.paragraph(joined)) }
      paragraphLines.removeAll(keepingCapacity: true)
    }

    while index < lines.count {
      let line = lines[index]
      let trimmed = line.trimmingCharacters(in: .whitespaces)

      // Fenced code block
      if trimmed.hasPrefix("```") {
        flushParagraph()
        let lang = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
        var codeLines: [String] = []
        index += 1
        while index < lines.count {
          if lines[index].trimmingCharacters(in: .whitespaces).hasPrefix("```") {
            index += 1
            break
          }
          codeLines.append(lines[index])
          index += 1
        }
        blocks.append(.code(language: lang.isEmpty ? nil : lang, code: codeLines.joined(separator: "\n")))
        continue
      }

      // Blank line
      if trimmed.isEmpty {
        flushParagraph()
        index += 1
        continue
      }

      // Horizontal rule
      if trimmed == "---" || trimmed == "***" || trimmed == "___" {
        flushParagraph()
        blocks.append(.rule)
        index += 1
        continue
      }

      // ATX heading
      if let (level, title) = parseHeading(trimmed) {
        flushParagraph()
        blocks.append(.heading(level: level, text: title))
        index += 1
        continue
      }

      // Blockquote
      if trimmed.hasPrefix(">") {
        flushParagraph()
        var quoteLines: [String] = []
        while index < lines.count {
          let q = lines[index].trimmingCharacters(in: .whitespaces)
          guard q.hasPrefix(">") else { break }
          let content = String(q.dropFirst()).trimmingCharacters(in: .whitespaces)
          quoteLines.append(content)
          index += 1
        }
        blocks.append(.blockquote(quoteLines.joined(separator: "\n")))
        continue
      }

      // Unordered list
      if isBulletLine(trimmed) {
        flushParagraph()
        var items: [String] = []
        while index < lines.count {
          let cur = lines[index].trimmingCharacters(in: .whitespaces)
          guard isBulletLine(cur) else { break }
          items.append(String(cur.dropFirst(2)).trimmingCharacters(in: .whitespaces))
          index += 1
        }
        blocks.append(.list(items: items, ordered: false))
        continue
      }

      // Ordered list
      if let firstItem = orderedListItem(trimmed) {
        flushParagraph()
        var items: [String] = [firstItem]
        index += 1
        while index < lines.count {
          let cur = lines[index].trimmingCharacters(in: .whitespaces)
          guard let nextItem = orderedListItem(cur) else { break }
          items.append(nextItem)
          index += 1
        }
        blocks.append(.list(items: items, ordered: true))
        continue
      }

      paragraphLines.append(line)
      index += 1
    }

    flushParagraph()
    return blocks
  }

  static func attributedText(for block: LocalMarkdownBlock, accent: NSColor) -> NSAttributedString {
    let baseSize = SelectableText.chatFontSize
    let paragraphStyle = NSMutableParagraphStyle()
    paragraphStyle.lineSpacing = 2
    paragraphStyle.lineBreakMode = .byWordWrapping

    switch block {
    case .heading(let level, let text):
      let size: CGFloat
      switch level {
      case 1: size = baseSize + 5
      case 2: size = baseSize + 3
      case 3: size = baseSize + 1.5
      default: size = baseSize
      }
      let font = DewType.font(size, weight: .semibold)
      return inlineAttributed(text, baseFont: font, color: .labelColor, accent: accent, style: paragraphStyle)

    case .paragraph(let text):
      let font = DewType.font(baseSize)
      return inlineAttributed(text, baseFont: font, color: .labelColor, accent: accent, style: paragraphStyle)

    case .blockquote(let text):
      let quoteStyle = NSMutableParagraphStyle()
      quoteStyle.lineSpacing = 2
      quoteStyle.firstLineHeadIndent = 10
      quoteStyle.headIndent = 10
      let font = DewType.font(baseSize)
      return inlineAttributed(text, baseFont: font, color: .secondaryLabelColor, accent: accent, style: quoteStyle)

    case .list(let items, let ordered):
      let out = NSMutableAttributedString()
      let font = DewType.font(baseSize)
      for (idx, item) in items.enumerated() {
        let prefix = ordered ? "\(idx + 1). " : "• "
        let itemStyle = NSMutableParagraphStyle()
        itemStyle.lineSpacing = 2
        itemStyle.headIndent = 16
        itemStyle.paragraphSpacing = idx + 1 < items.count ? 3 : 0
        out.append(NSAttributedString(string: prefix, attributes: [
          .font: font, .foregroundColor: NSColor.secondaryLabelColor, .paragraphStyle: itemStyle
        ]))
        out.append(inlineAttributed(item, baseFont: font, color: .labelColor, accent: accent, style: itemStyle))
        if idx + 1 < items.count { out.append(NSAttributedString(string: "\n")) }
      }
      return out

    case .code, .rule:
      return NSAttributedString()
    }
  }

  private static func inlineAttributed(_ text: String, baseFont: NSFont, color: NSColor,
                                       accent: NSColor, style: NSParagraphStyle) -> NSAttributedString {
    if let parsed = try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)) {
      let result = NSMutableAttributedString(attributedString: NSAttributedString(parsed))
      let full = NSRange(location: 0, length: result.length)
      result.enumerateAttributes(in: full) { attrs, range, _ in
        var updated = attrs
        updated[.paragraphStyle] = style
        if let intent = attrs[NSAttributedString.Key("NSInlinePresentationIntent")] as? UInt {
          if (intent & 4) != 0 {
            updated[.font] = DewType.font(12.5, design: .monospaced)
            updated[.foregroundColor] = NSColor.labelColor
            updated[.backgroundColor] = NSColor.labelColor.withAlphaComponent(0.07)
          } else {
            let bold = (intent & 2) != 0
            updated[.font] = DewType.font(baseFont.pointSize, weight: bold ? .semibold : .regular)
            updated[.foregroundColor] = color
          }
        } else {
          let existingFont = attrs[.font] as? NSFont
          let traits = existingFont?.fontDescriptor.symbolicTraits ?? []
          if traits.contains(.monoSpace) {
            updated[.font] = DewType.font(12.5, design: .monospaced)
            updated[.foregroundColor] = NSColor.labelColor
            updated[.backgroundColor] = NSColor.labelColor.withAlphaComponent(0.07)
          } else {
            let weight: NSFont.Weight = traits.contains(.bold) ? .semibold : .regular
            updated[.font] = DewType.font(baseFont.pointSize, weight: weight)
            updated[.foregroundColor] = color
          }
        }
        if attrs[.link] != nil {
          updated[.foregroundColor] = accent
          updated[.underlineStyle] = NSUnderlineStyle.single.rawValue
        }
        result.setAttributes(updated, range: range)
      }
      return result
    }
    return NSAttributedString(string: text, attributes: [
      .font: baseFont, .foregroundColor: color, .paragraphStyle: style
    ])
  }

  private static func parseHeading(_ line: String) -> (Int, String)? {
    var count = 0
    for ch in line {
      if ch == "#" { count += 1 } else { break }
    }
    guard count >= 1, count <= 4, line.count > count else { return nil }
    let after = line.dropFirst(count)
    guard after.first == " " else { return nil }
    let title = String(after.dropFirst()).trimmingCharacters(in: .whitespaces)
    return title.isEmpty ? nil : (count, title)
  }

  private static func isBulletLine(_ line: String) -> Bool {
    line.hasPrefix("- ") || line.hasPrefix("* ")
  }

  private static func orderedListItem(_ line: String) -> String? {
    guard let dotIndex = line.firstIndex(of: "."), dotIndex > line.startIndex else { return nil }
    let digits = line[..<dotIndex]
    guard digits.allSatisfy(\.isNumber) else { return nil }
    let rest = line[line.index(after: dotIndex)...]
    guard rest.first == " " else { return nil }
    return String(rest.dropFirst()).trimmingCharacters(in: .whitespaces)
  }
}
