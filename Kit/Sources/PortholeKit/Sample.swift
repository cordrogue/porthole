import CoreText
import CoreVideo
import Foundation

extension Frame {
    /// A drawn picture for testing screens without a computer: numbered squares 200 pixels wide, a bright edge
    /// around the desktop, and a lighter area below it where separate windows would be.
    public static func sample(width: Int, height: Int, desktop: Int) -> Frame {
        var made: CVPixelBuffer?
        let options = [kCVPixelBufferMetalCompatibilityKey: true, kCVPixelBufferIOSurfacePropertiesKey: [:]] as [CFString: Any]
        CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, options as CFDictionary, &made)
        let picture = made!
        CVPixelBufferLockBaseAddress(picture, [])
        defer { CVPixelBufferUnlockBaseAddress(picture, []) }
        // Gray is 128 in both color channels. A little blue makes it clear that color works.
        let color = CVPixelBufferGetBaseAddressOfPlane(picture, 1)!.assumingMemoryBound(to: UInt8.self)
        for i in 0..<CVPixelBufferGetBytesPerRowOfPlane(picture, 1) * CVPixelBufferGetHeightOfPlane(picture, 1) { color[i] = i % 2 == 0 ? 150 : 118 }

        let draw = CGContext(data: CVPixelBufferGetBaseAddressOfPlane(picture, 0), width: width, height: height, bitsPerComponent: 8,
                             bytesPerRow: CVPixelBufferGetBytesPerRowOfPlane(picture, 0), space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)!
        draw.setFillColor(gray: 0.35, alpha: 1)
        draw.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let font = CTFontCreateWithName("Menlo" as CFString, 26, nil) // 13 units at scale 2, a usual terminal size.
        for y in stride(from: 0, to: height, by: 200) {
            for x in stride(from: 0, to: width, by: 200) {
                let dark = (x + y) / 200 % 2 == 0
                draw.setFillColor(gray: (dark ? 0.12 : 0.2) + (y >= desktop ? 0.25 : 0), alpha: 1)
                draw.fill(CGRect(x: x, y: height - y - 200, width: 200, height: 200))
                let text = CFAttributedStringCreate(nil, "\(x),\(y)" as CFString, [kCTFontAttributeName: font, kCTForegroundColorAttributeName: CGColor(gray: 0.9, alpha: 1)] as CFDictionary)!
                draw.textPosition = CGPoint(x: x + 12, y: height - y - 40)
                CTLineDraw(CTLineCreateWithAttributedString(text), draw)
            }
        }
        draw.setStrokeColor(gray: 1, alpha: 1)
        draw.setLineWidth(8)
        draw.stroke(CGRect(x: 4, y: height - desktop + 4, width: width - 8, height: desktop - 8))
        return Frame(picture: picture, hostTime: 0, receiveTime: 0, decodeTime: 0, readyAt: 0)
    }
}
