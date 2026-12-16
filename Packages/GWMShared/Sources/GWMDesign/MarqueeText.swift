#if os(iOS)
import SwiftUI
import UIKit

enum MarqueeMetrics {
    static func width(_ text: String, font: UIFont) -> CGFloat {
        ceil((text as NSString).size(withAttributes: [.font: font]).width)
    }
}

/// One line of text shifted horizontally only when it is wider than its container.
/// `progress` runs 0 (start) to 1 (end). The width is measured synchronously, so a static
/// widget snapshot renders the same offset without an extra layout pass.
@MainActor
public struct MarqueeLine: View {
    private let text: String
    private let font: UIFont
    private let progress: Double
    private let height: CGFloat

    public init(_ text: String, font: UIFont, progress: Double, height: CGFloat) {
        self.text = text
        self.font = font
        self.progress = progress
        self.height = height
    }

    public var body: some View {
        GeometryReader { bounds in
            let shift = max(0, MarqueeMetrics.width(text, font: font) - bounds.size.width)
                * CGFloat(min(max(progress, 0), 1))
            Text(text)
                .font(Font(font as CTFont))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .offset(x: -shift)
        }
        .frame(height: height)
        .clipped()
        .accessibilityHidden(true)
    }
}

/// Continuously scrolling label for the app. Text that fits stays still; Reduce Motion
/// keeps the static, tail-truncated line.
@MainActor
public struct MarqueeText: View {
    private let text: String
    private let font: UIFont
    private let height: CGFloat
    private let speed: CGFloat
    private let gap: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var offset: CGFloat = 0

    public init(_ text: String, font: UIFont, height: CGFloat, speed: CGFloat = 28, gap: CGFloat = 24) {
        self.text = text
        self.font = font
        self.height = height
        self.speed = speed
        self.gap = gap
    }

    public var body: some View {
        GeometryReader { bounds in
            let width = MarqueeMetrics.width(text, font: font)
            let scrolling = !reduceMotion && width > bounds.size.width && bounds.size.width > 0
            Group {
                if scrolling {
                    HStack(spacing: gap) { label; label }
                        .fixedSize(horizontal: true, vertical: false)
                        .offset(x: offset)
                        .onAppear { start(distance: width + gap) }
                        .onChange(of: text) { _, _ in start(distance: width + gap) }
                } else {
                    Text(text).font(Font(font as CTFont)).lineLimit(1)
                }
            }
            .frame(width: bounds.size.width, height: bounds.size.height, alignment: .leading)
        }
        .frame(height: height)
        .clipped()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(text)
    }

    private var label: some View {
        Text(text)
            .font(Font(font as CTFont))
            .fixedSize(horizontal: true, vertical: false)
    }

    private func start(distance: CGFloat) {
        guard distance > 0 else { return }
        offset = 0
        withAnimation(.linear(duration: Double(distance / speed)).repeatForever(autoreverses: false)) {
            offset = -distance
        }
    }
}
#endif
