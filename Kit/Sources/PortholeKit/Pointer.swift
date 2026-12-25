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

/// Zooms into part of a region, for screens too small to show all of it at a readable size.
public struct Viewport: Sendable, Equatable {
    /// 1 shows the whole region.
    public private(set) var zoom = 1.0
    /// The video pixel in the middle of the view.
    private var center: Point?
    public static let most = 6.0

    public init() {}

    /// The part of `region` to show. It keeps at least `least` of zoom, whatever the person chose.
    public func visible(_ region: Region, viewWidth: Double, viewHeight: Double, least: Double = 1) -> Region {
        let scale = Placement(region: region, viewWidth: viewWidth, viewHeight: viewHeight).scale * max(zoom, least)
        guard scale > 0, !region.isEmpty else { return region }
        let width = min(region.width, viewWidth / scale), height = min(region.height, viewHeight / scale)
        let center = center ?? Point(region.x + region.width / 2, region.y + region.height / 2)
        return Region(x: min(max(center.x - width / 2, region.x), region.x + region.width - width),
                      y: min(max(center.y - height / 2, region.y), region.y + region.height - height), width: width, height: height)
    }

    /// How much zoom makes the region as wide as the view.
    public static func filling(_ region: Region, viewWidth: Double, viewHeight: Double) -> Double {
        let scale = Placement(region: region, viewWidth: viewWidth, viewHeight: viewHeight).scale
        return region.width > 0 && scale > 0 ? max(viewWidth / region.width / scale, 1) : 1
    }

    /// Two fingers spread by `factor` while their midpoint went from one place in the view to another.
    /// What was between the fingers stays between them.
    public mutating func pinch(by factor: Double, from: Point, to: Point, in region: Region, viewWidth: Double, viewHeight: Double, least: Double = 1) {
        let held = Placement(region: visible(region, viewWidth: viewWidth, viewHeight: viewHeight, least: least), viewWidth: viewWidth, viewHeight: viewHeight).video(from)
        zoom = min(max(max(zoom, least) * factor, 1), Self.most)
        let scale = Placement(region: region, viewWidth: viewWidth, viewHeight: viewHeight).scale * max(zoom, least)
        guard scale > 0 else { return }
        center = Point(held.x - (to.x - viewWidth / 2) / scale, held.y - (to.y - viewHeight / 2) / scale)
        // Kept within reach, or dragging past the edge would have to be undone before anything moved again.
        let shown = visible(region, viewWidth: viewWidth, viewHeight: viewHeight, least: least)
        center = Point(shown.x + shown.width / 2, shown.y + shown.height / 2)
    }

    /// Moves only as far as it takes to bring a place into view.
    public mutating func reveal(_ place: Point, in region: Region, viewWidth: Double, viewHeight: Double, least: Double = 1) {
        let shown = visible(region, viewWidth: viewWidth, viewHeight: viewHeight, least: least)
        let margin = Point(shown.width * 0.1, shown.height * 0.1)
        center = Point(min(max(shown.x + shown.width / 2, place.x - shown.width / 2 + margin.x), place.x + shown.width / 2 - margin.x),
                       min(max(shown.y + shown.height / 2, place.y - shown.height / 2 + margin.y), place.y + shown.height / 2 - margin.y))
    }

    public mutating func reset() { self = Viewport() }
}

/// The size of the computer's virtual screen, and how many of its pixels make up one of Hyprland's layout units.
public struct ScreenSize: Codable, Sendable, Equatable {
    public var width, height: Int
    public var scale: Double
    public init(_ width: Int, _ height: Int, _ scale: Double) { (self.width, self.height, self.scale) = (width, height, scale) }

    /// One video pixel for each pixel of a view, given its size in points. Hyprland needs whole layout units at this
    /// scale, and video needs even sizes, so both sides are multiples of four.
    public static func fitting(width: Double, height: Double, pixelsPerPoint: Double) -> ScreenSize {
        // Very thin shapes grow, because the computer turns down anything smaller than 640 by 480.
        let grow = max(1, 640 / max(width * pixelsPerPoint, 1), 480 / max(height * pixelsPerPoint, 1))
        func side(_ points: Double) -> Int { min(Int((points * pixelsPerPoint * grow / 4).rounded(.down)) * 4, 4096) }
        return ScreenSize(max(side(width), 640), max(side(height), 480), 2)
    }

    /// Rows under the desktop for windows on their own, within what the decoder keeps up with.
    public var room: Int { min(height * 2 / 3, 4096 - height) & ~3 }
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
