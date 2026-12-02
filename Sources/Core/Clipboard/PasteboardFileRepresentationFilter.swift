import AppKit
import Foundation
import UniformTypeIdentifiers

enum PasteboardFileRepresentationFilter {
    private static let legacyICNSFlavor = "CorePasteboardFlavorType 0x69636E73"
    private static let legacyTIFFFlavor = "NeXT TIFF v4.0 pasteboard type"
    private static let legacyFilenamesTypes: Set<String> = [
        "NSFilenamesPboardType",
        "dyn.ah62d4rv4gu8y6y4grf0gn5xbrzw1gydcr7u1e3cytf2gn",
    ]
    private static let synthesizedTIFFTypes: Set<String> = [
        NSPasteboard.PasteboardType.tiff.rawValue,
        legacyTIFFFlavor,
    ]
    static let qtURIListType = "com.trolltech.anymime.text--uri-list"

    static func isFileURLType(_ typeIdentifier: String) -> Bool {
        if typeIdentifier == NSPasteboard.PasteboardType.fileURL.rawValue {
            return true
        }
        guard let type = UTType(typeIdentifier) else {
            return false
        }
        return type.conforms(to: .fileURL)
    }

    static func materializedFileURL(from data: Data) -> URL? {
        if let value = String(data: data, encoding: .utf8),
           let url = URL(string: value),
           url.isFileURL {
            return (url as NSURL).filePathURL ?? url
        }
        if let propertyList = try? PropertyListSerialization.propertyList(from: data, format: nil),
           let value = propertyList as? String,
           let url = URL(string: value),
           url.isFileURL {
            return (url as NSURL).filePathURL ?? url
        }
        return nil
    }

    static func shouldOmitRepresentation(
        typeIdentifier: String,
        itemHasFileURL: Bool,
        allFileURLsAreNonImage: Bool
    ) -> Bool {
        guard itemHasFileURL else {
            return false
        }
        if legacyFilenamesTypes.contains(typeIdentifier) {
            return true
        }
        return shouldOmitIconRepresentation(
            typeIdentifier: typeIdentifier,
            itemHasFileURL: itemHasFileURL,
            allFileURLsAreNonImage: allFileURLsAreNonImage
        )
    }

    static func shouldOmitIconRepresentation(
        typeIdentifier: String,
        itemHasFileURL: Bool,
        allFileURLsAreNonImage: Bool
    ) -> Bool {
        guard itemHasFileURL else {
            return false
        }
        if isIconType(typeIdentifier) {
            return true
        }
        if allFileURLsAreNonImage && synthesizedTIFFTypes.contains(typeIdentifier) {
            return true
        }
        return false
    }

    static func isNonImageFile(url: URL, isDirectory: Bool? = nil) -> Bool {
        if isDirectory == true {
            return true
        }
        if isDirectory == nil {
            var directoryFlag: ObjCBool = false
            if FileManager.default.fileExists(atPath: url.path, isDirectory: &directoryFlag),
               directoryFlag.boolValue {
                return true
            }
        }
        if let resourceType = (try? url.resourceValues(forKeys: [.contentTypeKey]))?.contentType {
            return !resourceType.conforms(to: .image)
        }
        let ext = url.pathExtension
        if ext.isEmpty {
            return true
        }
        guard let fileType = UTType(filenameExtension: ext) else {
            return true
        }
        return !fileType.conforms(to: .image)
    }

    private static func isIconType(_ typeIdentifier: String) -> Bool {
        if typeIdentifier == UTType.icns.identifier || typeIdentifier == legacyICNSFlavor {
            return true
        }
        guard let type = UTType(typeIdentifier) else {
            return false
        }
        return type.conforms(to: .icns)
    }
}
