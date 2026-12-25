import Foundation

public struct Point: Sendable, Equatable {
    public var x, y: Double
    public init(_ x: Double, _ y: Double) { (self.x, self.y) = (x, y) }
    func distance(to other: Point) -> Double { hypot(x - other.x, y - other.y) }
}

/// Fits part of the video into a view, and turns places in the view into places in the video.
public struct Placement: Sendable, Equatable {
    public var region: Region
    public var viewWidth, viewHeight: Double

    public init(region: Region, viewWidth: Double, viewHeight: Double) { (self.region, self.viewWidth, self.viewHeight) = (region, viewWidth, viewHeight) }

    /// View points per video pixel.
    public var scale: Double {
        guard region.width > 0, region.height > 0 else { return 1 }
        return min(viewWidth / region.width, viewHeight / region.height)
    }

    /// Where the picture sits in the view. Any leftover space is split evenly.
    public var picture: Region {
        let width = region.width * scale, height = region.height * scale
        return Region(x: (viewWidth - width) / 2, y: (viewHeight - height) / 2, width: width, height: height)
    }

    /// The video pixel under a point in the view, kept inside the region.
    public func video(_ point: Point) -> Point {
        let picture = picture
        guard scale > 0 else { return Point(region.x, region.y) }
        return Point(
            region.x + min(max((point.x - picture.x) / scale, 0), max(region.width - 1, 0)),
            region.y + min(max((point.y - picture.y) / scale, 0), max(region.height - 1, 0)))
    }
}

public enum PointerAction: Sendable, Equatable {
    case move(Point)
    case button(PointerButton, down: Bool)
    case scroll(dx: Double, dy: Double)
}

/// What a pinch means:
/// a quick pinch clicks, pinching and moving scrolls, holding first and then moving drags,
/// and holding without moving right-clicks.
public struct PinchPointer: Sendable {
    public static let hold = 0.4
    static let slop = 10.0
    static let doubleClickTime = 0.5
    static let doubleClickReach = 28.0

    private enum State { case idle, pressed(Point, Double), scrolling(Point), dragging }
    private var state = State.idle
    private var lastClick: (point: Point, time: Double)?
    /// Makes every movement a drag, for selecting text or moving windows.
    public var alwaysDrags = false

    public init() {}

    public mutating func began(_ point: Point, at time: Double) -> [PointerAction] {
        var place = point
        // Eyes wander a little between two pinches. A double click needs both in one spot.
        if let last = lastClick, time - last.time < Self.doubleClickTime, last.point.distance(to: point) < Self.doubleClickReach { place = last.point }
        state = .pressed(place, time)
        return [.move(place)]
    }

    public mutating func moved(_ point: Point, at time: Double) -> [PointerAction] {
        switch state {
        case .idle: return []
        case .pressed(let start, let since):
            guard start.distance(to: point) > Self.slop else { return [] }
            if alwaysDrags || time - since >= Self.hold {
                state = .dragging
                return [.button(.left, down: true), .move(point)]
            }
            state = .scrolling(point)
            return [.scroll(dx: point.x - start.x, dy: point.y - start.y)]
        case .scrolling(let last):
            state = .scrolling(point)
            return [.scroll(dx: point.x - last.x, dy: point.y - last.y)]
        case .dragging: return [.move(point)]
        }
    }

    public mutating func ended(at time: Double) -> [PointerAction] {
        defer { state = .idle }
        switch state {
        case .idle, .scrolling: return []
        case .pressed(let place, let since):
            let button: PointerButton = time - since >= Self.hold ? .right : .left
            lastClick = button == .left ? (place, time) : nil
            return [.button(button, down: true), .button(button, down: false)]
        case .dragging: return [.button(.left, down: false)]
        }
    }

    /// Lets go of anything held, without clicking.
    public mutating func cancelled() -> [PointerAction] {
        defer { state = .idle }
        if case .dragging = state { return [.button(.left, down: false)] }
        return []
    }

    public var isScrolling: Bool { if case .scrolling = state { true } else { false } }
    /// Pinched but not yet moved, so the view can show when a hold has registered.
    public var isWaiting: Bool { if case .pressed = state { true } else { false } }
}
