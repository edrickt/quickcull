import CoreGraphics
import Foundation
import ImageIO

/// Decodes common image formats (JPEG, PNG, HEIC/HEIF) via ImageIO at full
/// resolution. EXIF orientation is baked into the pixels, so the cache's
/// JPEGs and the scrub view both show upright images (LibRaw output is
/// already rotated the same way).
public final class ImageIODecoder: RawDecoding {

    public init() {}

    public func decodeRaw(at url: URL, options: DecodeOptions) throws -> RawBitmap {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            throw DecodeError.cannotOpen("cannot open image source")
        }
        guard let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = props[kCGImagePropertyPixelWidth] as? Int,
              let height = props[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0 else {
            // `CGImageSourceCreateWithURL` succeeds for any existing file (it
            // parses lazily), so a truncated or zero-byte image reaches here.
            // That is unreadable input, not a decoder returning something
            // unusable: the banner should not blame the decoder for a file that
            // was cut short during a copy off the card.
            throw DecodeError.cannotOpen("unreadable image")
        }

        // Full-resolution decode; the thumbnail API with transform bakes the
        // EXIF orientation into the pixels (mirrors ImageWindow.loadJPEG).
        let maxPixel = max(width, height)
        let thumbOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
            kCGImageSourceCreateThumbnailWithTransform: true,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions as CFDictionary) else {
            throw DecodeError.cannotProcess("image decode failed")
        }

        return RawBitmap(image: image,
                         width: image.width,
                         height: image.height,
                         flip: 0)   // orientation baked in
    }
}

/// Routes files to the right decoder pipeline by extension.
public struct RoutingDecoder: RawDecoding {
    private let librawDecoder: RawDecoding
    private let imageIODecoder: RawDecoding

    public init(librawDecoder: RawDecoding, imageIODecoder: RawDecoding) {
        self.librawDecoder = librawDecoder
        self.imageIODecoder = imageIODecoder
    }

    public func decodeRaw(at url: URL, options: DecodeOptions) throws -> RawBitmap {
        switch RawFileIdentity.decoderKind(for: url) {
        case .libraw: return try librawDecoder.decodeRaw(at: url, options: options)
        case .imageIO: return try imageIODecoder.decodeRaw(at: url, options: options)
        case nil: throw DecodeError.cannotOpen(ImportFailureSummary.unsupportedMessage)
        }
    }
}
