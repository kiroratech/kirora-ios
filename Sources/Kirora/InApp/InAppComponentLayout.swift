import Foundation

/// What the message's frame takes from its root: its border, its fill and its last buttons.
extension Component {
    /// A container's box: a row's, a column's or a stack's; nil for the rest.
    private var box: Box? {
        get {
            switch kind {
            case .row(let container), .column(let container): return container.box
            case .stack(let stack): return stack.box
            default: return nil
            }
        }
        set {
            guard let newValue else { return }
            switch kind {
            case .row(var container):
                container.box = newValue
                kind = .row(container)
            case .column(var container):
                container.box = newValue
                kind = .column(container)
            case .stack(var stack):
                stack.box = newValue
                kind = .stack(stack)
            default: break
            }
        }
    }

    /// A root's own border (its borderColor, borderWidth and borderStyle together), which
    /// the message's frame draws in place of its own; nil when it sets none.
    var rootBorder: Box? {
        guard let box, box.borderColor != nil || box.effects.borderWidth != nil || box.effects.dashed else { return nil }
        return Box(borderColor: box.borderColor, effects: Effects(borderWidth: box.effects.borderWidth, dashed: box.effects.dashed))
    }

    /// A root column split in two for a box over the app: its last buttons (buttons, or
    /// rows of only buttons, at its end), to stay in view below the rest as it scrolls,
    /// and the rest. Nil when it ends in no buttons, has nothing else, or can't be split
    /// cleanly (a gradient, rounded fill or tap of its own).
    var lastButtons: (rest: Component, buttons: Component)? {
        guard case .column(let root) = kind, root.box.gradient == nil, root.actions == nil,
              root.box.backgroundColor == nil || root.box.borderRadius == 0 else { return nil }
        func isButtons(_ child: Component) -> Bool {
            switch child.kind {
            case .button: return true
            case .row(let row): return !row.children.isEmpty && row.children.allSatisfy(isButtons)
            default: return false
            }
        }
        var cut = root.children.count
        while cut > 0, isButtons(root.children[cut - 1]) { cut -= 1 }
        guard cut > 0, cut < root.children.count else { return nil }
        var rest = root, buttons = root
        rest.children = Array(root.children[..<cut])
        rest.box.padding.bottom = 0
        buttons.children = Array(root.children[cut...])
        // The root's gap above them, its padding around them.
        buttons.box.padding.top = root.gap
        return (Component(id: id, kind: .column(rest)), Component(id: nil, kind: .column(buttons)))
    }

    /// A root's own fill, which the close button stands out against.
    var fill: ColorValue? { box?.backgroundColor }

    /// This component without its border, which the frame draws instead.
    var withoutBorder: Component {
        var copy = self
        copy.box?.borderColor = nil
        copy.box?.effects.borderWidth = nil
        copy.box?.effects.dashed = false
        return copy
    }
}

/// The height of a custom HTML document's view, which follows the document's. A document can
/// follow the view's in turn (`100vh`), so a change that only answers the view's is told
/// apart, by the rule the web SDK has.
struct HTMLDocumentHeight {
    /// The height it was given last, and by how much more than before.
    private var shown = 0.0
    private var grew = 0.0
    /// How many times running it grew by the same amount because the view had.
    private var echoes = 0

    /// The document is `height` tall now; `viewResized`: only the view's height had just
    /// changed. Answers the view's new height, or nil to leave it.
    mutating func reported(_ height: Double, viewResized: Bool) -> Double? {
        let growth = height - shown
        // As tall as the view (`100vh`) and a little more, it would grow for ever. One that
        // does still does when the view's width changes.
        echoes = (viewResized || echoes > 2) && growth > 0 && growth == grew ? echoes + 1 : 0
        // Shorter only because the view is (`90vh`), it would shrink for ever.
        let shrinks = viewResized && growth < 0
        guard height > 0, echoes < 3, !shrinks else { return nil }
        shown = height
        grew = growth
        return min(height, 2000)
    }
}
