import SwiftUI

extension StructuredText {
  struct BlockContent<Content: AttributedStringProtocol>: View {
    private let parent: PresentationIntent.IntentType?
    private let content: Content

    init(parent: PresentationIntent.IntentType? = nil, content: Content) {
      self.parent = parent
      self.content = content
    }

    var body: some View {
      let runs = content.blockRuns(parent: parent)

      BlockVStack {
        ForEach(runs.indices, id: \.self) { index in
          let run = runs[index]
          Block(intent: run.intent, content: content[run.range])
        }
      }
    }
  }
}

extension StructuredText {
  struct Block: View {
    private let intent: PresentationIntent.IntentType?
    private let content: AttributedSubstring

    init(intent: PresentationIntent.IntentType?, content: AttributedSubstring) {
      self.intent = intent
      self.content = content
    }

    /// TaoS: every quote or list inside another nests the views once more, so a message of a few
    /// hundred `>` overflowed the main-thread stack. What lies deeper is drawn as plain paragraphs.
    /// A list level counts twice, as the list and its item.
    private static let maximumDepth = 24

    private var isTooDeep: Bool {
      guard let intent, let components = content.runs.first?.presentationIntent?.components,
        let index = components.firstIndex(of: intent)
      else { return false }
      // Components run from the innermost block to the outermost one.
      return components.count - index > Self.maximumDepth
    }

    var body: some View {
      switch intent?.kind {
      case .orderedList where isTooDeep, .unorderedList where isTooDeep, .blockQuote where isTooDeep:
        Paragraph(content)
      case .paragraph where content.isMathBlock:
        MathBlock(content)
      case .paragraph:
        Paragraph(content)
      case .header(let level):
        Heading(content, level: level)
      case .orderedList:
        OrderedList(intent: intent, content: content)
      case .unorderedList:
        UnorderedList(intent: intent, content: content)
      case .codeBlock(let languageHint) where languageHint?.lowercased() == "math":
        MathCodeBlock(content)
      case .codeBlock(let languageHint):
        CodeBlock(content, languageHint: languageHint)
      case .blockQuote:
        BlockQuote(intent: intent, content: content)
      case .thematicBreak:
        ThematicBreak(content)
      case .table(let columns):
        Table(intent: intent, content: content, columns: columns)
      default:
        Paragraph(content)
      }
    }
  }
}
