import CoreGraphics
import IOSurface
#if DEBUG
import AppKit
#endif

/// A large picture ready to be a layer's contents. Core Animation takes an `IOSurface` as it
/// is; a `CGImage` it first copies (and color-converts) into memory of its own, on the main
/// thread, in the commit that first shows it: 10–20 ms for a picture the size of the window.
struct SurfaceImage: @unchecked Sendable {   // the surface is never written again once made
    let contents: IOSurface
    let width: Int
    let height: Int
    var byteCount: Int { contents.allocationSize }

    /// Copies `image` (any thread). Nil for what an 8-bit RGB surface can't hold (deep color,
    /// another color model) or without memory: show the image itself then.
    nonisolated init?(_ image: CGImage) {
        let width = image.width, height = image.height
        guard width > 0, height > 0, image.bitsPerComponent <= 8,
              let space = image.colorSpace, space.model == .rgb, space.supportsOutput else { return nil }
        let rowBytes = IOSurfaceAlignProperty(kIOSurfaceBytesPerRow, width * 4)
        guard let surface = IOSurface(properties: [
            .width: width, .height: height, .bytesPerElement: 4, .bytesPerRow: rowBytes,
            .pixelFormat: 0x4247_5241 as UInt32,   // 'BGRA'
        ]) else { return nil }
        if let profile = space.copyPropertyList() { IOSurfaceSetValue(surface, kIOSurfaceColorSpace, profile) }
        surface.lock(options: [], seed: nil)
        let context = CGContext(data: surface.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                bytesPerRow: surface.bytesPerRow, space: space,
                                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        // Same size and color space: a plain copy of the pixels.
        context?.setBlendMode(.copy)
        context?.interpolationQuality = .none
        context?.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        surface.unlock(options: [], seed: nil)
        guard context != nil else { return nil }
        contents = surface
        self.width = width
        self.height = height
    }

    #if DEBUG
    /// The pixels as an image again (self-tests).
    var image: NSImage? {
        contents.lock(options: .readOnly, seed: nil)
        defer { contents.unlock(options: .readOnly, seed: nil) }
        let space = IOSurfaceCopyValue(contents, kIOSurfaceColorSpace).flatMap { CGColorSpace(propertyListPlist: $0) }
        let context = CGContext(data: contents.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                bytesPerRow: contents.bytesPerRow, space: space ?? CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        return context?.makeImage().map { NSImage(cgImage: $0, size: NSSize(width: width, height: height)) }
    }
    #endif
}
