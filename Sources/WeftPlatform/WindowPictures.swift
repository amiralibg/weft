import CoreGraphics
import Foundation
import SkyLightShim
import WeftCore

/// Small pictures of windows, for the switcher.
///
/// The WindowServer keeps every window's pixels, on hidden desktops too, so a
/// picture is there without showing anything (S15: about 11 ms each at full
/// size). Without Screen Recording there are none, and the caller draws the
/// app's icon.
public enum WindowPictures {
    /// `wid` at no more than `maxPixels` on its longer side. Any thread but
    /// the main one.
    public static func picture(of wid: WindowID, maxPixels: Int) -> CGImage? {
        guard CGPreflightScreenCaptureAccess(),
              let full = weft_window_capture(
                  .null, .optionIncludingWindow, wid, [.boundsIgnoreFraming, .nominalResolution]
              )?.takeRetainedValue(),
              full.width > 1, full.height > 1
        else { return nil }
        let scale = min(1, Double(maxPixels) / Double(max(full.width, full.height)))
        guard scale < 1 else { return full }
        // Scaled down now, once: a grid of full-size windows is hundreds of
        // megabytes, and drawing them scaled is work for every frame.
        let (w, h) = (max(1, Int(Double(full.width) * scale)), max(1, Int(Double(full.height) * scale)))
        guard let context = CGContext(
            data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
            space: full.colorSpace.flatMap { $0.model == .rgb ? $0 : nil } ?? CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else { return full }
        context.interpolationQuality = .high
        context.draw(full, in: CGRect(x: 0, y: 0, width: w, height: h))
        return context.makeImage()
    }
}
