import CoreGraphics

/// The same placement drives the Metal viewport and pointer mapping.
public struct DesktopGeometry: Sendable {
    /// How the remote screen sits in the view.
    public enum Zoom: Equatable, Sendable {
        /// Scaled to fit the view, keeping its shape.
        case toFit
        /// One remote pixel per point. A screen larger than the view shows the part `pan` points from its top left.
        case actualSize(pan: CGPoint)
    }

    public let remoteSize: CGSize
    /// The drawn remote screen in view points. At Actual Size it can extend past the view.
    public let contentRect: CGRect
    /// `contentRect` in device pixels. Its origin is on a whole pixel.
    public let pixelRect: CGRect

    public init(remoteSize: CGSize, viewSize: CGSize, backingScale: CGFloat = 1, zoom: Zoom = .toFit) {
        self.remoteSize = remoteSize
        let scale = backingScale > 0 ? backingScale : 1
        guard remoteSize.width > 0, remoteSize.height > 0, viewSize.width > 0, viewSize.height > 0 else {
            contentRect = .zero
            pixelRect = .zero
            return
        }
        let view = CGSize(width: viewSize.width * scale, height: viewSize.height * scale)
        let size: CGSize
        let pan: CGPoint
        switch zoom {
        case .toFit:
            let fit = min(view.width / remoteSize.width, view.height / remoteSize.height)
            size = CGSize(width: remoteSize.width * fit, height: remoteSize.height * fit)
            pan = .zero
        case .actualSize(let offset):
            size = CGSize(width: remoteSize.width * scale, height: remoteSize.height * scale)
            pan = CGPoint(x: offset.x * scale, y: offset.y * scale)
        }
        pixelRect = CGRect(
            x: Self.origin(view: view.width, content: size.width, pan: pan.x),
            y: Self.origin(view: view.height, content: size.height, pan: pan.y),
            width: size.width, height: size.height)
        contentRect = CGRect(
            x: pixelRect.minX / scale, y: pixelRect.minY / scale,
            width: pixelRect.width / scale, height: pixelRect.height / scale)
    }

    /// Centers content that fits. Content larger than the view starts `pan` before the view, at most its overflow.
    private static func origin(view: CGFloat, content: CGFloat, pan: CGFloat) -> CGFloat {
        content <= view ? ((view - content) / 2).rounded(.down) : -min(max(pan, 0), content - view).rounded(.down)
    }

    /// How far the view has panned into a remote screen larger than it, in points.
    public var pan: CGPoint { CGPoint(x: max(0, -contentRect.minX), y: max(0, -contentRect.minY)) }

    /// Each remote pixel covers a whole number of device pixels on the pixel grid, so nearest sampling keeps it sharp.
    public var isPixelAligned: Bool {
        guard remoteSize.width > 0 else { return false }
        let scale = pixelRect.width / remoteSize.width
        return scale >= 1 && scale.rounded() == scale && pixelRect.height == remoteSize.height * scale
            && pixelRect.minX.rounded() == pixelRect.minX && pixelRect.minY.rounded() == pixelRect.minY
    }

    public func remotePoint(for point: CGPoint) -> CGPoint? {
        guard contentRect.width > 0, contentRect.height > 0,
            point.x >= contentRect.minX, point.x < contentRect.maxX,
            point.y >= contentRect.minY, point.y < contentRect.maxY
        else { return nil }
        return CGPoint(
            x: (point.x - contentRect.minX) * remoteSize.width / contentRect.width,
            y: (point.y - contentRect.minY) * remoteSize.height / contentRect.height
        )
    }
}
