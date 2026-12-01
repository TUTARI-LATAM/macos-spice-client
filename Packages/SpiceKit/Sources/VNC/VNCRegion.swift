import Foundation

/// A framebuffer size in device pixels.
public struct VNCSize: Sendable, Equatable, Hashable {
    public let width: Int
    public let height: Int

    public init(width: Int, height: Int) {
        self.width = width
        self.height = height
    }
}

/// A rectangle in framebuffer coordinates (origin top-left, pixels).
public struct VNCRect: Sendable, Equatable, Hashable {
    public let x: Int
    public let y: Int
    public let width: Int
    public let height: Int

    public init(x: Int, y: Int, width: Int, height: Int) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    /// A rectangle covering `size` from the origin.
    public init(size: VNCSize) {
        self.init(x: 0, y: 0, width: size.width, height: size.height)
    }

    public var isEmpty: Bool {
        width <= 0 || height <= 0
    }

    public var maxX: Int { x + width }
    public var maxY: Int { y + height }

    /// Whether this rectangle lies completely inside a `width` × `height` area.
    public func isContained(in size: VNCSize) -> Bool {
        x >= 0 && y >= 0 && width >= 0 && height >= 0
            && maxX <= size.width && maxY <= size.height
    }

    /// The part of this rectangle inside `size` (empty when disjoint).
    public func cropped(to size: VNCSize) -> VNCRect {
        guard !isEmpty, size.width > 0, size.height > 0 else { return .empty }
        let startX = max(0, x)
        let startY = max(0, y)
        let endX = min(maxX, size.width)
        let endY = min(maxY, size.height)
        guard endX > startX, endY > startY else { return .empty }
        return VNCRect(x: startX, y: startY, width: endX - startX, height: endY - startY)
    }

    /// A zero-sized rectangle.
    public static let empty = VNCRect(x: 0, y: 0, width: 0, height: 0)
}
