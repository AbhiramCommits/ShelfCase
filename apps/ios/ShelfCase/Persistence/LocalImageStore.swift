import Foundation
import ImageIO
import SwiftUI

#if canImport(UIKit)
import UIKit
typealias PlatformImage = UIImage
#elseif canImport(AppKit)
import AppKit
typealias PlatformImage = NSImage
#endif

/// Writes item photos into the app container and hands back a *relative* path.
///
/// Relative paths matter: the container's absolute path changes between installs,
/// and an absolute path persisted in SwiftData would silently point at nothing
/// after an app update. Everything the UI does goes through `thumbnail`, so the
/// absolute prefix is re-resolved on every read.
enum LocalImageStore {
    static let directoryName = "ItemImages"
    /// An iPhone takes 12 megapixel photos. A card is easy to read at this size, for about a third of the space.
    static let maxPixels: CGFloat = 2048
    private static let thumbnails = NSCache<NSString, PlatformImage>()

    enum StoreError: LocalizedError {
        case encodingFailed
        case insufficientSpace(requiredBytes: Int, availableBytes: Int)

        var errorDescription: String? {
            switch self {
            case .encodingFailed:
                return "The photo could not be encoded."
            case .insufficientSpace(let required, let available):
                return "Not enough free space: need \(required) bytes, \(available) available."
            }
        }
    }

    /// Container-relative directory, created on demand.
    static func directoryURL() throws -> URL {
        let base = try FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        let directory = base.appendingPathComponent(directoryName, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    /// Persist a photo and return the relative path to store on the item.
    ///
    /// Refuses to write when free space is below a safety margin, so a full disk
    /// degrades into a clear error instead of a truncated JPEG.
    @discardableResult
    static func save(image: PlatformImage, quality: CGFloat = 0.82) throws -> String {
        guard let data = encode(image, quality: quality) else {
            throw StoreError.encodingFailed
        }
        let required = data.count + 8 * 1_024 * 1_024  // data + headroom
        let available = availableCapacityBytes()
        if available > 0, available < required {
            throw StoreError.insufficientSpace(requiredBytes: required, availableBytes: available)
        }

        let fileName = "\(UUID().uuidString.lowercased()).jpg"
        let url = try directoryURL().appendingPathComponent(fileName)
        try data.write(to: url, options: .atomic)
        return "\(directoryName)/\(fileName)"
    }

    /// A small copy for lists. Reads only as much of the file as it needs, so call it off the main thread.
    static func thumbnail(relativePath: String, maxPixels: Int = 700) -> PlatformImage? {
        let key = "\(relativePath)@\(maxPixels)" as NSString
        if let cached = thumbnails.object(forKey: key) { return cached }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixels,
        ]
        guard let source = CGImageSourceCreateWithURL(absoluteURL(for: relativePath) as CFURL, nil),
            let small = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        else { return nil }
        #if canImport(UIKit)
        let image = UIImage(cgImage: small)
        #else
        let image = NSImage(cgImage: small, size: .zero)
        #endif
        thumbnails.setObject(image, forKey: key)
        return image
    }

    static func absoluteURL(for relativePath: String) -> URL {
        let base =
            (try? FileManager.default.url(
                for: .applicationSupportDirectory,
                in: .userDomainMask,
                appropriateFor: nil,
                create: true
            )) ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return base.appendingPathComponent(relativePath)
    }

    static func delete(relativePath: String) {
        try? FileManager.default.removeItem(at: absoluteURL(for: relativePath))
    }

    /// Deletes photos that belong to no item: the item was deleted, or the photo was retaken or never saved.
    /// Photos newer than `cutoff` stay, because their item may still be on the capture screen.
    @discardableResult
    static func deleteUnused(keeping used: Set<String>, olderThan cutoff: Date, in folder: URL? = nil) throws -> Int {
        let folder = try folder ?? directoryURL()
        let keep = Set(used.map { ($0 as NSString).lastPathComponent })
        var deleted = 0
        for file in try FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [.contentModificationDateKey])
        where !keep.contains(file.lastPathComponent) {
            let modified = try file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            guard let modified, modified < cutoff else { continue }
            try FileManager.default.removeItem(at: file)
            deleted += 1
        }
        return deleted
    }

    static func availableCapacityBytes() -> Int {
        let url = (try? directoryURL()) ?? URL(fileURLWithPath: NSTemporaryDirectory())
        let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return Int(values?.volumeAvailableCapacityForImportantUsage ?? 0)
    }

    // MARK: Encoding

    #if canImport(UIKit)
    private static func shrunk(_ image: UIImage) -> UIImage {
        let pixels = CGSize(width: image.size.width * image.scale, height: image.size.height * image.scale)
        let factor = maxPixels / max(pixels.width, pixels.height, 1)
        guard factor < 1 else { return image }
        let size = CGSize(width: (pixels.width * factor).rounded(), height: (pixels.height * factor).rounded())
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: size, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: size))
        }
    }
    #endif

    private static func encode(_ image: PlatformImage, quality: CGFloat) -> Data? {
        #if canImport(UIKit)
        return shrunk(image).jpegData(compressionQuality: quality)
        #elseif canImport(AppKit)
        guard let tiff = image.tiffRepresentation,
            let rep = NSBitmapImageRep(data: tiff)
        else { return nil }
        return rep.representation(using: .jpeg, properties: [.compressionFactor: quality])
        #else
        return nil
        #endif
    }
}
