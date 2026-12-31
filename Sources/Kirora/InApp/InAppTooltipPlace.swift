import CoreGraphics

/// A side of a tooltip's element.
enum TooltipSide {
    case top, bottom, left, right
}

/// Where a tooltip goes on screen, worked out from sizes alone. The distances are the web's,
/// so the platforms pick the same side.
enum TooltipPlace {
    /// From the edges of the screen's safe area.
    static let margin: CGFloat = 12
    /// From its element, past the arrow's point.
    static let gap: CGFloat = 14

    /// How wide it is, in the safe area `screen`.
    static func width(in screen: CGRect) -> CGFloat {
        min(280, screen.width - 2 * margin)
    }

    /// Its side and frame beside `element`, `size` as it would like to be: kept inside the
    /// margins of `screen`.
    static func beside(_ element: CGRect, preferred: String, rightToLeft: Bool, size: CGSize, screen: CGRect) -> (side: TooltipSide, frame: CGRect) {
        let safe = screen.insetBy(dx: margin, dy: margin)
        let size = CGSize(width: size.width, height: min(size.height, max(screen.height - 2 * margin, 0)))
        let side = self.side(preferred, rightToLeft: rightToLeft, element: element, size: size, screen: screen)
        var origin: CGPoint
        switch side {
        case .top: origin = CGPoint(x: element.midX - size.width / 2, y: element.minY - gap - size.height)
        case .bottom: origin = CGPoint(x: element.midX - size.width / 2, y: element.maxY + gap)
        case .left: origin = CGPoint(x: element.minX - gap - size.width, y: element.midY - size.height / 2)
        case .right: origin = CGPoint(x: element.maxX + gap, y: element.midY - size.height / 2)
        }
        origin.x = min(max(origin.x, safe.minX), safe.maxX - size.width)
        origin.y = min(max(origin.y, safe.minY), safe.maxY - size.height)
        return (side, CGRect(origin: origin, size: size))
    }

    /// Which side of its element it goes on (format 5.5, correction 19): the side it names
    /// when it fits there, otherwise, as for `auto`, the side with the most room, so it
    /// never covers its element. Room is measured from the edge of `screen`; to fit, a side
    /// needs the tooltip, the gap to its element and the margin from that edge, as on the web.
    static func side(_ preferred: String, rightToLeft: Bool, element: CGRect, size: CGSize, screen: CGRect) -> TooltipSide {
        // The first with the most room wins, top first.
        let room: [(side: TooltipSide, free: CGFloat)] = [
            (.top, element.minY - screen.minY), (.bottom, screen.maxY - element.maxY),
            (.left, element.minX - screen.minX), (.right, screen.maxX - element.maxX),
        ]
        let named: TooltipSide?
        switch preferred {
        case "top": named = .top
        case "bottom": named = .bottom
        case "left": named = .left
        case "right": named = .right
        case "start": named = rightToLeft ? .right : .left
        case "end": named = rightToLeft ? .left : .right
        default: named = nil
        }
        if let wanted = room.first(where: { $0.side == named }) {
            let needed = (wanted.side == .top || wanted.side == .bottom ? size.height : size.width) + gap + margin
            if wanted.free >= needed { return wanted.side }
        }
        return room.reduce(room[0]) { $1.free > $0.free ? $1 : $0 }.side
    }
}
