import GWMCore
import GWMDesign
import SwiftUI

/// The card lists only controls that are currently on or need attention. When every
/// control rests it renders nothing at all, including its glass backing. Pending
/// actions stay on their buttons.
struct VehicleStatusCard: View {
    let active: [VehicleActiveControl]

    var body: some View {
        if !active.isEmpty {
            ActiveChipFlow(spacing: 6) {
                ForEach(active.indices, id: \.self) { index in
                    VehicleStateChip(VehicleFlagStyle.active(active[index]))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 10).padding(.vertical, 9)
            .gwmGlass(radius: 16)
        }
    }
}

/// Left-to-right wrapping row. Dynamic chips vary in width, so the row takes each
/// chip's ideal size and moves to the next line only when the current one is full.
struct ActiveChipFlow: Layout {
    var spacing: CGFloat = 6

    private struct Line {
        var indices: [Int] = []
        var width: CGFloat = 0
        var height: CGFloat = 0
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let limit = proposal.width ?? .infinity
        let lines = wrap(maxWidth: limit, subviews: subviews)
        let contentHeight = lines.reduce(0) { $0 + $1.height }
            + spacing * CGFloat(max(0, lines.count - 1))
        let contentWidth = lines.map(\.width).max() ?? 0
        return CGSize(width: proposal.width ?? contentWidth, height: contentHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for line in wrap(maxWidth: bounds.width, subviews: subviews) {
            var x = bounds.minX
            for index in line.indices {
                let size = subviews[index].sizeThatFits(.unspecified)
                subviews[index].place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
                x += size.width + spacing
            }
            y += line.height + spacing
        }
    }

    private func wrap(maxWidth: CGFloat, subviews: Subviews) -> [Line] {
        var lines: [Line] = []
        var current = Line()
        for (index, subview) in subviews.enumerated() {
            let size = subview.sizeThatFits(.unspecified)
            let width = current.indices.isEmpty ? size.width : current.width + spacing + size.width
            if !current.indices.isEmpty, width > maxWidth {
                lines.append(current)
                current = Line(indices: [index], width: size.width, height: size.height)
            } else {
                current.indices.append(index)
                current.width = width
                current.height = max(current.height, size.height)
            }
        }
        if !current.indices.isEmpty { lines.append(current) }
        return lines
    }
}
