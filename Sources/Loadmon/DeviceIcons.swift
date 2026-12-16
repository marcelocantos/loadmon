// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import AppKit
import ImageIO
import LoadmonKit
import UniformTypeIdentifiers

/// Only an owner-selected file enters the store. A device can never supply a path.
struct DeviceIcons {
    let directory: URL
    static let local = DeviceIcons(directory: URL.applicationSupportDirectory.appendingPathComponent("Loadmon"))
    static let maxBytes = 16 * 1024 * 1024
    static let maxSide = 512
    static let previewSide = 128

    func file(_ id: UUID) -> URL {
        directory.appendingPathComponent("network-icon-\(id.uuidString).png")
    }

    // Read a bounded, local raster image, apply orientation and discard metadata.
    private static func thumbnail(_ url: URL, size: Int) throws -> CGImage {
        guard url.isFileURL, (url.host(percentEncoded: false) ?? "").isEmpty,
              try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw CocoaError(.fileReadUnsupportedScheme)
        }
        let input = try FileHandle(forReadingFrom: url)
        defer { try? input.close() }
        guard let bytes = try input.read(upToCount: maxBytes + 1), bytes.count <= maxBytes,
              let source = CGImageSourceCreateWithData(bytes as CFData, nil),
              let type = CGImageSourceGetType(source) as String?,
              [UTType.png, .jpeg, .heic].contains(where: { $0.identifier == type }),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: size
              ] as CFDictionary) else { throw CocoaError(.fileReadCorruptFile) }
        return image
    }

    static func prepare(_ url: URL) throws -> Data {
        let image = try thumbnail(url, size: maxSide)
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)
        else { throw CocoaError(.fileWriteUnknown) }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw CocoaError(.fileWriteUnknown) }
        return data as Data
    }

    func load(_ network: HomeNetwork, reusing current: [UUID: NSImage] = [:]) -> [UUID: NSImage] {
        var result = [UUID: NSImage]()
        for id in Set(network.devices.compactMap({ $0.profile?.owner?.icon })) {
            if let cached = current[id] {
                result[id] = cached
            } else if let image = try? Self.thumbnail(file(id), size: Self.previewSide) {
                result[id] = NSImage(cgImage: image, size: .zero)
            }
        }
        return result
    }

    func save(_ choices: NetworkChoices, replacing previous: NetworkChoices,
              additions: [UUID: Data]) throws {
        let old = Set(previous.metadata?.values.compactMap(\.icon) ?? [])
        let keep = Set(choices.metadata?.values.compactMap(\.icon) ?? [])
        var written = [URL]()
        do {
            for (id, png) in additions where keep.contains(id) && !old.contains(id) {
                try NetworkFile.write(png, to: file(id))
                written.append(file(id))
            }
            try choices.save(in: directory)
        } catch {
            for url in written { try? FileManager.default.removeItem(at: url) }
            throw error
        }
        // Replacing an icon on one device must leave every other reference intact.
        for id in old.subtracting(keep) { try? FileManager.default.removeItem(at: file(id)) }
    }
}
