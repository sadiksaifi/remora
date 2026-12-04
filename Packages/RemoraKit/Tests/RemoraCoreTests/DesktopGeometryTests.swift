import CoreGraphics
import Testing

@testable import RemoraCore

@Test func zoomToFitScalesASmallScreenUpAndCentersIt() {
    // A 1024 by 600 screen in a 2000 by 1000 point view on a Retina display.
    let geometry = DesktopGeometry(remoteSize: CGSize(width: 1024, height: 600), viewSize: CGSize(width: 2000, height: 1000), backingScale: 2)
    #expect(geometry.pixelRect.height == 2000)
    #expect(geometry.contentRect.height == 1000)
    #expect(abs(geometry.contentRect.midX - 1000) <= 0.5)
    #expect(!geometry.isPixelAligned)
}

@Test func zoomToFitKeepsAWindowSizedScreenPixelExact() {
    let geometry = DesktopGeometry(remoteSize: CGSize(width: 2000, height: 1200), viewSize: CGSize(width: 1000, height: 600), backingScale: 2)
    #expect(geometry.pixelRect == CGRect(x: 0, y: 0, width: 2000, height: 1200))
    #expect(geometry.isPixelAligned)
}

@Test func actualSizeDrawsOneRemotePixelPerPointCenteredOnWholePixels() {
    let geometry = DesktopGeometry(
        remoteSize: CGSize(width: 1024, height: 600), viewSize: CGSize(width: 1281, height: 801), backingScale: 2, zoom: .actualSize(pan: .zero))
    #expect(geometry.contentRect.size == CGSize(width: 1024, height: 600))
    #expect(geometry.pixelRect == CGRect(x: 257, y: 201, width: 2048, height: 1200))
    #expect(geometry.isPixelAligned)
    #expect(geometry.pan == .zero)
    #expect(geometry.remotePoint(for: CGPoint(x: 128.5, y: 100.5)) == CGPoint(x: 0, y: 0))
}

@Test func actualSizePansALargerScreenWithinItsOverflow() {
    let remote = CGSize(width: 5120, height: 2880)
    let view = CGSize(width: 1500, height: 900)
    let panned = DesktopGeometry(remoteSize: remote, viewSize: view, backingScale: 2, zoom: .actualSize(pan: CGPoint(x: 100, y: 50)))
    #expect(panned.contentRect.origin == CGPoint(x: -100, y: -50))
    #expect(panned.pan == CGPoint(x: 100, y: 50))
    #expect(panned.remotePoint(for: CGPoint(x: 0, y: 0)) == CGPoint(x: 100, y: 50))

    let past = DesktopGeometry(remoteSize: remote, viewSize: view, backingScale: 2, zoom: .actualSize(pan: CGPoint(x: 99_999, y: -10)))
    #expect(past.pan == CGPoint(x: 5120 - 1500, y: 0))
    #expect(past.contentRect.maxX == view.width)
}

@Test func actualSizePansOnlyTheAxisThatOverflows() {
    let geometry = DesktopGeometry(
        remoteSize: CGSize(width: 3000, height: 400), viewSize: CGSize(width: 1000, height: 800), zoom: .actualSize(pan: CGPoint(x: 500, y: 500)))
    #expect(geometry.contentRect == CGRect(x: -500, y: 200, width: 3000, height: 400))
    #expect(geometry.pan == CGPoint(x: 500, y: 0))
}

@Test func emptySizesDrawNothing() {
    #expect(DesktopGeometry(remoteSize: .zero, viewSize: CGSize(width: 10, height: 10)).contentRect == .zero)
    #expect(DesktopGeometry(remoteSize: CGSize(width: 10, height: 10), viewSize: .zero, zoom: .actualSize(pan: .zero)).contentRect == .zero)
}
