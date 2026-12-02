import AppKit
import SwiftUI

enum NotificationTextPaging {
    static let maximumPageBytes = 32 * 1024

    @concurrent
    static func prepare(_ text: String) async -> [String]? { split(text) }

    static func split(_ text: String) -> [String]? {
        let bytes = Array(text.utf8)
        var pages: [String] = []
        var start = 0
        while start < bytes.count {
            guard !Task.isCancelled else { return nil }
            var end = start + min(maximumPageBytes, bytes.count - start)
            if end < bytes.count {
                // Keep every UTF-8 scalar intact, preferring a nearby line end.
                while bytes[end] & 0xC0 == 0x80 { end -= 1 }
                let searchStart = start + maximumPageBytes / 2
                if let newline = bytes[searchStart..<end].lastIndex(of: 10) {
                    end = newline + 1
                }
            }
            pages.append(String(decoding: bytes[start..<end], as: UTF8.self))
            start = end
        }
        return pages.isEmpty ? [""] : pages
    }
}

/// Keep large messages in TextKit's scrollable document instead of asking
/// SwiftUI to measure one unbounded Text whenever the window changes.
struct NotificationTextView: NSViewRepresentable {
    /// Text up to this height opens whole; taller text opens in a box this tall.
    static let maximumFittedHeight: CGFloat = 320
    /// A resized window can shrink the box to this, or to its text if shorter.
    static let minimumHeight: CGFloat = 96

    let contentID: UUID
    let page: Int
    let text: String

    func makeNSView(context: Context) -> NotificationTextScrollView {
        NotificationTextScrollView()
    }

    func updateNSView(_ view: NotificationTextScrollView, context: Context) {
        view.show(text, id: contentID, page: page)
    }

    /// Ideally the box is as tall as its text, up to the scrolling height.
    /// Otherwise it takes the height it is offered, scrolling when that is less.
    func sizeThatFits(
        _ proposal: ProposedViewSize, nsView: NotificationTextScrollView, context: Context
    ) -> CGSize? {
        guard let width = proposal.width, width.isFinite, width > 0 else { return nil }
        let ideal = nsView.fittingHeight(of: text, width: width)
        guard let height = proposal.height else { return CGSize(width: width, height: ideal) }
        return CGSize(width: width, height: max(height, min(ideal, Self.minimumHeight)))
    }
}

@MainActor
final class NotificationTextScrollView: NSScrollView {
    /// Longer text is never laid out just to learn that it must scroll.
    private static let maximumFittedBytes = 4096

    let textView = NotificationTextScrollView.makeTextView()
    private var contentID: UUID?
    private var page = 0
    /// SwiftUI asks for a size several times per layout and on each resize frame.
    private var fitting: (text: String, width: CGFloat, height: CGFloat)?

    init() {
        super.init(frame: .zero)
        drawsBackground = false
        borderType = .noBorder
        hasVerticalScroller = true
        autohidesScrollers = true
        documentView = textView
    }

    required init?(coder: NSCoder) { nil }

    /// The height `text` needs at `width`, up to the height where it scrolls.
    func fittingHeight(of text: String, width: CGFloat) -> CGFloat {
        if let fitting, fitting.width == width, fitting.text == text { return fitting.height }
        let height = Self.measure(text, width: width)
        fitting = (text, width, height)
        return height
    }

    private static func measure(_ text: String, width: CGFloat) -> CGFloat {
        let maximum = NotificationTextView.maximumFittedHeight
        guard text.utf8.count <= maximumFittedBytes else { return maximum }
        let textView = makeTextView()
        textView.frame.size.width = width
        textView.string = text
        guard let layout = textView.textLayoutManager else { return maximum }
        layout.ensureLayout(for: layout.documentRange)
        let height =
            layout.usageBoundsForTextContainer.height + textView.textContainerInset.height * 2
        return min(height.rounded(.up), maximum)
    }

    /// Both the shown text and its measurement use this configuration.
    private static func makeTextView() -> NSTextView {
        let textView = NSTextView(usingTextLayoutManager: true)
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = false
        textView.drawsBackground = false
        textView.textLayoutManager?.limitsLayoutForSuspiciousContents = true
        textView.font = .preferredFont(forTextStyle: .body)
        textView.textColor = .textColor
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 4
        textView.defaultParagraphStyle = paragraph
        textView.textContainerInset = NSSize(width: 13, height: 18)
        textView.isHorizontallyResizable = false
        textView.isVerticallyResizable = true
        textView.autoresizingMask = [.width]
        textView.maxSize = NSSize(
            width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.textContainer?.containerSize = NSSize(
            width: 0, height: CGFloat.greatestFiniteMagnitude)
        textView.textContainer?.widthTracksTextView = true
        textView.setAccessibilityLabel("Full notification")
        return textView
    }

    func show(_ text: String, id: UUID, page: Int = 0) {
        guard contentID != id || self.page != page else { return }
        contentID = id
        self.page = page
        textView.string = text
        textView.setSelectedRange(NSRange(location: 0, length: 0))
        contentView.scroll(to: .zero)
        reflectScrolledClipView(contentView)
    }
}
