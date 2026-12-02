import AppKit
import Foundation
import UniformTypeIdentifiers

protocol PasteboardItemDataSource {
    var typeIdentifiers: [String] { get }
    func data(forTypeIdentifier typeIdentifier: String) -> Data?
}

struct NSPasteboardItemDataSource: PasteboardItemDataSource {
    let item: NSPasteboardItem

    var typeIdentifiers: [String] {
        item.types.map(\.rawValue)
    }

    func data(forTypeIdentifier typeIdentifier: String) -> Data? {
        item.data(forType: NSPasteboard.PasteboardType(typeIdentifier))
    }
}

enum CaptureOutcome: Equatable {
    case captured(PasteboardSnapshot)
    case skipped(CaptureSkipReason)
    case rejectedOversize(UInt64)
    case empty

    var snapshot: PasteboardSnapshot? {
        if case let .captured(snapshot) = self {
            return snapshot
        }
        return nil
    }
}

protocol PasteboardCapturing: AnyObject {
    func capture(_ pasteboard: NSPasteboard) throws -> CaptureOutcome
    func discardFileSnapshots(for snapshotID: UUID)
}

final class PasteboardCapturer: PasteboardCapturing {
    private let blobStore: BlobStore
    private let fileStore: FileSnapshotStore
    private let policy: PasteboardCapturePolicy
    private let limitLock = NSLock()
    private var maximumSingleSnapshotBytes: UInt64

    init(
        blobStore: BlobStore,
        fileStore: FileSnapshotStore,
        policy: PasteboardCapturePolicy,
        maximumSingleSnapshotBytes: UInt64
    ) {
        self.blobStore = blobStore
        self.fileStore = fileStore
        self.policy = policy
        self.maximumSingleSnapshotBytes = maximumSingleSnapshotBytes
    }

    func updateMaximumSingleSnapshotBytes(_ value: UInt64) {
        limitLock.lock()
        maximumSingleSnapshotBytes = value
        limitLock.unlock()
    }

    func capture(
        changeCount: Int,
        items: [PasteboardItemDataSource],
        snapshotID: UUID = UUID(),
        createdAt: Date = Date()
    ) throws -> CaptureOutcome {
        guard !items.isEmpty else {
            return .empty
        }
        let allTypes = items.flatMap(\.typeIdentifiers)
        if case let .skip(reason) = policy.decision(for: allTypes) {
            return .skipped(reason)
        }

        limitLock.lock()
        let byteLimit = maximumSingleSnapshotBytes
        limitLock.unlock()
        var retainFileSnapshots = false
        defer {
            if !retainFileSnapshots {
                try? fileStore.removeSnapshot(snapshotID)
            }
        }

        var storedBytes: UInt64 = 0
        var itemSnapshots: [PasteboardItemSnapshot] = []
        var partial = false

        for (itemIndex, item) in items.enumerated() {
            var representations: [PasteboardRepresentation] = []
            var fileSnapshots: [FileSnapshotReference] = []
            var copiedURLs: Set<String> = []
            var prefetchedFileURLData: [String: Data] = [:]
            var resolvedFileURLs: [URL] = []

            for typeIdentifier in item.typeIdentifiers
            where PasteboardFileRepresentationFilter.isFileURLType(typeIdentifier) {
                if let data = item.data(forTypeIdentifier: typeIdentifier) {
                    prefetchedFileURLData[typeIdentifier] = data
                    if let fileURL = PasteboardFileRepresentationFilter.materializedFileURL(from: data) {
                        resolvedFileURLs.append(fileURL)
                    }
                }
            }

            let itemHasFileURL = !resolvedFileURLs.isEmpty
            let allFileURLsAreNonImage = itemHasFileURL && resolvedFileURLs.allSatisfy {
                PasteboardFileRepresentationFilter.isNonImageFile(url: $0)
            }

            for typeIdentifier in item.typeIdentifiers {
                if PasteboardFileRepresentationFilter.shouldOmitRepresentation(
                    typeIdentifier: typeIdentifier,
                    itemHasFileURL: itemHasFileURL,
                    allFileURLsAreNonImage: allFileURLsAreNonImage
                ) {
                    continue
                }
                let data = prefetchedFileURLData[typeIdentifier]
                    ?? item.data(forTypeIdentifier: typeIdentifier)
                guard let data else {
                    representations.append(PasteboardRepresentation(
                        typeIdentifier: typeIdentifier,
                        blobHash: nil,
                        byteCount: 0,
                        status: .readFailed,
                        errorIdentifier: "data-unavailable"
                    ))
                    partial = true
                    continue
                }

                let (updatedStoredBytes, overflow) = storedBytes.addingReportingOverflow(UInt64(data.count))
                guard !overflow, updatedStoredBytes <= byteLimit else {
                    return .rejectedOversize(overflow ? .max : updatedStoredBytes)
                }
                storedBytes = updatedStoredBytes
                let blob = try blobStore.put(data)
                representations.append(PasteboardRepresentation(
                    typeIdentifier: typeIdentifier,
                    blobHash: blob.hash,
                    byteCount: blob.byteCount,
                    status: .stored,
                    errorIdentifier: nil
                ))

                guard PasteboardFileRepresentationFilter.isFileURLType(typeIdentifier),
                      let fileURL = PasteboardFileRepresentationFilter.materializedFileURL(from: data),
                      copiedURLs.insert(fileURL.standardizedFileURL.path).inserted else {
                    continue
                }
                let fileSnapshot = fileStore.snapshot(
                    sourceURL: fileURL,
                    snapshotID: snapshotID,
                    itemIndex: itemIndex,
                    ordinal: fileSnapshots.count,
                    typeIdentifier: typeIdentifier,
                    maximumBytes: byteLimit - storedBytes
                )
                if fileSnapshot.status == .tooLarge {
                    let (rejectedBytes, overflow) = storedBytes.addingReportingOverflow(fileSnapshot.byteCount)
                    return .rejectedOversize(overflow ? .max : rejectedBytes)
                }
                fileSnapshots.append(fileSnapshot)
                let (storedBytesIncludingFile, fileByteCountOverflow) = storedBytes.addingReportingOverflow(fileSnapshot.byteCount)
                guard !fileByteCountOverflow else {
                    return .rejectedOversize(.max)
                }
                storedBytes = storedBytesIncludingFile
                if fileSnapshot.status != .copied {
                    partial = true
                }
            }
            itemSnapshots.append(PasteboardItemSnapshot(
                index: itemIndex,
                representations: representations,
                fileSnapshots: fileSnapshots
            ))
        }

        let snapshot = PasteboardSnapshot(
            id: snapshotID,
            createdAt: createdAt,
            changeCount: changeCount,
            items: itemSnapshots,
            captureStatus: partial ? .partial : .complete
        )
        retainFileSnapshots = true
        return .captured(snapshot)
    }

    func capture(_ pasteboard: NSPasteboard) throws -> CaptureOutcome {
        let items = (pasteboard.pasteboardItems ?? []).map(NSPasteboardItemDataSource.init)
        let hasFileURL = items.contains { item in
            item.typeIdentifiers.contains(where: PasteboardFileRepresentationFilter.isFileURLType)
        }
        let activeScopedURLs: [URL]
        if hasFileURL,
           let urls = pasteboard.readObjects(
               forClasses: [NSURL.self],
               options: [.urlReadingFileURLsOnly: true]
           ) as? [URL] {
            activeScopedURLs = urls.filter { $0.startAccessingSecurityScopedResource() }
        } else {
            activeScopedURLs = []
        }
        defer {
            for url in activeScopedURLs {
                url.stopAccessingSecurityScopedResource()
            }
        }
        return try capture(changeCount: pasteboard.changeCount, items: items)
    }

    func discardFileSnapshots(for snapshotID: UUID) {
        try? fileStore.removeSnapshot(snapshotID)
    }
}
