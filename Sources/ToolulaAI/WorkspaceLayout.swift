import SwiftUI

enum WorkspaceLayout {
    static func wideModels(_ width: CGFloat) -> Bool { width >= 1120 }

    static func inspectorItems<Item: Equatable>(_ items: [Item], selected: Item?, capacity: Int) -> [Item] {
        var result = Array(items.prefix(max(1, capacity)))
        if let selected, !result.contains(selected) {
            if !result.isEmpty { result.removeLast() }
            result.append(selected)
        }
        return result
    }
}

extension WorkspaceLayout {
    static func splitPosition(length: CGFloat, ratio: Double, movement: CGFloat, horizontal: Bool) -> CGFloat {
        let minimum = min(length / 2, horizontal ? 360 : 250)
        let initial = min(length - minimum, max(minimum, length * ratio))
        return min(length - minimum, max(minimum, initial + movement))
    }
}

/// Keep drag feedback local. Only the final ratio needs to be persisted.
struct ResizablePanes<First: View, Second: View>: View {
    let horizontal: Bool
    let ratio: Double
    let save: (Double) -> Void
    @ViewBuilder var first: First
    @ViewBuilder var second: Second
    @GestureState private var movement: CGFloat = 0

    var body: some View {
        GeometryReader { proxy in
            let across = horizontal && (proxy.size.width >= 720 || proxy.size.height < 500)
            let length = max(1, (across ? proxy.size.width : proxy.size.height) - 1)
            let position = WorkspaceLayout.splitPosition(length: length, ratio: ratio, movement: movement, horizontal: across)
            let layout = across ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))
            layout {
                first.frame(width: across ? position : nil, height: across ? nil : position).clipped()
                PelorusTheme.border.frame(width: across ? 1 : nil, height: across ? nil : 1)
                second.frame(width: across ? length - position : nil, height: across ? nil : length - position).clipped()
            }
            .overlay(alignment: .topLeading) {
                Color.clear
                    .frame(width: across ? 8 : nil, height: across ? nil : 8)
                    .contentShape(Rectangle())
                    .onHover { inside in
                        if inside { (across ? NSCursor.resizeLeftRight : NSCursor.resizeUpDown).push() }
                        else { NSCursor.pop() }
                    }
                    .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                        .updating($movement) { value, state, _ in
                            state = across ? value.translation.width : value.translation.height
                        }
                        .onEnded { value in
                            let delta = across ? value.translation.width : value.translation.height
                            let result = WorkspaceLayout.splitPosition(length: length, ratio: ratio, movement: delta, horizontal: across)
                            save(result / length)
                        })
                    .offset(x: across ? position - 4 : 0, y: across ? 0 : position - 4)
            }
        }
    }
}

extension WorkspaceLayout {
    static func studio(width: CGFloat, history: Bool, historyWidth: CGFloat, settingsWidth: CGFloat)
        -> (historyDrawer: Bool, settingsDrawer: Bool) {
        let minimum = settingsWidth + 420
        return (history && width < minimum + historyWidth + 2, width < minimum + 1)
    }
}
