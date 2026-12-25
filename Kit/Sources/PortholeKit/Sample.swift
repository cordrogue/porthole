import CoreText
import CoreVideo
import Foundation

extension Frame {
    /// A synthetic workspace rendered through the ordinary video and pop-out path.
    public static func sample(width: Int, height: Int, desktop: Int, popped: Bool, region: Region) -> Frame {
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
        func text(_ value: String, x: Double, y: Double, size: Double, gray: Double = 1) {
            let font = CTFontCreateWithName("Menlo" as CFString, size, nil)
            let label = CFAttributedStringCreate(nil, value as CFString, [
                kCTFontAttributeName: font, kCTForegroundColorAttributeName: CGColor(gray: gray, alpha: 1)
            ] as CFDictionary)!
            draw.textPosition = CGPoint(x: x, y: Double(height) - y)
            CTLineDraw(CTLineCreateWithAttributedString(label), draw)
        }
        let w = Double(width), h = Double(desktop), unit = min(w, h)
        draw.setFillColor(gray: 0.89, alpha: 1)
        draw.fillEllipse(in: CGRect(x: w * 0.64, y: Double(height) - h * 0.55, width: unit * 0.32, height: unit * 0.32))
        for layer in 0..<4 {
            let base = h * (0.53 + Double(layer) * 0.12)
            draw.setFillColor(gray: 0.28 - 0.06 * Double(layer), alpha: 1)
            draw.move(to: .zero)
            for i in 0...128 {
                let t = Double(i) / 128
                let wave = sin(8 * t + Double(layer) * 2) + 0.3 * cos(19 * t)
                draw.addLine(to: CGPoint(x: w * t, y: Double(height) - base + wave * h * 0.08))
            }
            draw.addLine(to: CGPoint(x: w, y: 0))
            draw.fillPath()
        }
        text("01   02   03     /     SAMPLE WORKSPACE", x: unit * 0.04, y: unit * 0.07, size: unit * 0.033)
        text(popped ? "Return the terminal to the desktop" : "Choose Windows, then Pop Out", x: unit * 0.05, y: h - unit * 0.06, size: unit * 0.039)
        let box = CGRect(x: region.x, y: Double(height) - region.y - region.height, width: region.width, height: region.height)
        draw.setFillColor(gray: 0.05, alpha: 1)
        draw.fill(box)
        let em = min(region.width / 26, region.height / 9)
        for (line, value) in ["Terminal   ~", "", "$ hostname", "sample-workspace", "$ echo hello", "hello", "$ _"].enumerated() {
            text(value, x: region.x + em, y: region.y + (1.3 + Double(line) * 1.1) * em, size: em, gray: line == 0 ? 0.7 : 1)
        }
        return Frame(picture: picture, hostTime: 0, receiveTime: 0, decodeTime: 0, readyAt: 0)
    }
}
