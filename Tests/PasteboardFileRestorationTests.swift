import AppKit
import XCTest
@testable import VeloopCore

final class PasteboardFileRestorationTests: XCTestCase {
    func testFinderStylePDFCopyOmitsIconAndRestoresWithoutSynthesizingImage() throws {
        let fixture = try makeFixture()
        let pdfURL = fixture.paths.root.appendingPathComponent("report.pdf")
        let pdfPayload = Data("%PDF-1.4\n%test\n".utf8)
        try pdfPayload.write(to: pdfURL)

        let iconData = try makeICNSData()
        let item = NSPasteboardItem()
        XCTAssertTrue(item.setData(Data(pdfURL.absoluteString.utf8), forType: .fileURL))
        XCTAssertTrue(item.setData(Data("report.pdf".utf8), forType: .string))
        XCTAssertTrue(item.setData(iconData, forType: NSPasteboard.PasteboardType("com.apple.icns")))
        fixture.pasteboard.clearContents()
        XCTAssertTrue(fixture.pasteboard.writeObjects([item]))

        let snapshot = try XCTUnwrap(fixture.capturer.capture(fixture.pasteboard).snapshot)
        XCTAssertEqual(snapshot.captureStatus, .complete)
        XCTAssertEqual(snapshot.items.first?.fileSnapshots.first?.status, .copied)
        XCTAssertFalse(
            snapshot.items.flatMap(\.representations).contains { $0.typeIdentifier == "com.apple.icns" }
        )

        try FileManager.default.removeItem(at: pdfURL)
        _ = try fixture.restorer.restore(snapshot, to: fixture.pasteboard)

        XCTAssertFalse(fixture.pasteboard.canReadObject(forClasses: [NSImage.self], options: nil))
        XCTAssertNil(fixture.pasteboard.data(forType: .tiff))
        XCTAssertNil(fixture.pasteboard.data(forType: NSPasteboard.PasteboardType("com.apple.icns")))
        let urls = try XCTUnwrap(
            fixture.pasteboard.readObjects(
                forClasses: [NSURL.self],
                options: [.urlReadingFileURLsOnly: true]
            ) as? [URL]
        )
        XCTAssertEqual(urls.count, 1)
        XCTAssertEqual(urls.first?.lastPathComponent, "report.pdf")
        XCTAssertEqual(try Data(contentsOf: try XCTUnwrap(urls.first)), pdfPayload)
    }

    func testRestoringLegacySnapshotContainingICNSAndTIFFStripsFileIconForPDF() throws {
        let fixture = try makeFixture()
        let pdfURL = fixture.paths.root.appendingPathComponent("paper.pdf")
        let pdfPayload = Data("%PDF-1.7\n%legacy\n".utf8)
        try pdfPayload.write(to: pdfURL)

        let snapshotID = UUID()
        let fileRef = fixture.fileStore.snapshot(
            sourceURL: pdfURL,
            snapshotID: snapshotID,
            itemIndex: 0,
            ordinal: 0,
            typeIdentifier: NSPasteboard.PasteboardType.fileURL.rawValue
        )
        XCTAssertEqual(fileRef.status, .copied)

        let urlBlob = try fixture.blobStore.put(Data(pdfURL.absoluteString.utf8))
        let nameBlob = try fixture.blobStore.put(Data("paper.pdf".utf8))
        let icnsBlob = try fixture.blobStore.put(try makeICNSData())
        let tiffBlob = try fixture.blobStore.put(try makeTIFFData())

        let legacySnapshot = PasteboardSnapshot(
            id: snapshotID,
            createdAt: Date(),
            changeCount: 1,
            items: [
                PasteboardItemSnapshot(
                    index: 0,
                    representations: [
                        PasteboardRepresentation(
                            typeIdentifier: NSPasteboard.PasteboardType.fileURL.rawValue,
                            blobHash: urlBlob.hash,
                            byteCount: urlBlob.byteCount,
                            status: .stored,
                            errorIdentifier: nil
                        ),
                        PasteboardRepresentation(
                            typeIdentifier: NSPasteboard.PasteboardType.string.rawValue,
                            blobHash: nameBlob.hash,
                            byteCount: nameBlob.byteCount,
                            status: .stored,
                            errorIdentifier: nil
                        ),
                        PasteboardRepresentation(
                            typeIdentifier: "com.apple.icns",
                            blobHash: icnsBlob.hash,
                            byteCount: icnsBlob.byteCount,
                            status: .stored,
                            errorIdentifier: nil
                        ),
                        PasteboardRepresentation(
                            typeIdentifier: NSPasteboard.PasteboardType.tiff.rawValue,
                            blobHash: tiffBlob.hash,
                            byteCount: tiffBlob.byteCount,
                            status: .stored,
                            errorIdentifier: nil
                        ),
                    ],
                    fileSnapshots: [fileRef]
                ),
            ],
            captureStatus: .complete
        )

        let receipt = try fixture.restorer.restore(legacySnapshot, to: fixture.pasteboard)
        XCTAssertFalse(fixture.pasteboard.canReadObject(forClasses: [NSImage.self], options: nil))
        XCTAssertNil(fixture.pasteboard.data(forType: .tiff))
        XCTAssertNil(fixture.pasteboard.data(forType: NSPasteboard.PasteboardType("com.apple.icns")))

        let recaptured = try XCTUnwrap(fixture.capturer.capture(fixture.pasteboard).snapshot)
        XCTAssertTrue(
            fixture.transaction.consumeIfMatches(
                changeCount: recaptured.changeCount,
                contentHash: recaptured.contentHash
            )
        )
        XCTAssertEqual(recaptured.changeCount, receipt.changeCount)
    }

    func testPlainImageCopyWithoutFileURLPreservesImageData() throws {
        let fixture = try makeFixture()
        let tiffData = try makeTIFFData()
        let item = NSPasteboardItem()
        XCTAssertTrue(item.setData(tiffData, forType: .tiff))
        fixture.pasteboard.clearContents()
        XCTAssertTrue(fixture.pasteboard.writeObjects([item]))

        let snapshot = try XCTUnwrap(fixture.capturer.capture(fixture.pasteboard).snapshot)
        _ = try fixture.restorer.restore(snapshot, to: fixture.pasteboard)

        XCTAssertTrue(fixture.pasteboard.canReadObject(forClasses: [NSImage.self], options: nil))
        XCTAssertEqual(fixture.pasteboard.data(forType: .tiff), tiffData)
    }

    func testImageFileWithPNGPayloadPreservesImageWhileStrippingICNS() throws {
        let fixture = try makeFixture()
        let pngURL = fixture.paths.root.appendingPathComponent("diagram.png")
        let pngData = try makePNGData()
        try pngData.write(to: pngURL)

        let item = NSPasteboardItem()
        XCTAssertTrue(item.setData(Data(pngURL.absoluteString.utf8), forType: .fileURL))
        XCTAssertTrue(item.setData(pngData, forType: .png))
        XCTAssertTrue(item.setData(try makeICNSData(), forType: NSPasteboard.PasteboardType("com.apple.icns")))
        fixture.pasteboard.clearContents()
        XCTAssertTrue(fixture.pasteboard.writeObjects([item]))

        let snapshot = try XCTUnwrap(fixture.capturer.capture(fixture.pasteboard).snapshot)
        let types = Set(snapshot.items.flatMap(\.representations).map(\.typeIdentifier))
        XCTAssertTrue(types.contains(NSPasteboard.PasteboardType.fileURL.rawValue))
        XCTAssertTrue(types.contains(NSPasteboard.PasteboardType.png.rawValue))
        XCTAssertFalse(types.contains("com.apple.icns"))
    }

    func testPreviewClassifiesFinderPDFAsFileInsteadOfText() throws {
        let fixture = try makeFixture()
        let pdfURL = fixture.paths.root.appendingPathComponent("spec.pdf")
        try Data("%PDF-1.4\n".utf8).write(to: pdfURL)

        let item = NSPasteboardItem()
        XCTAssertTrue(item.setData(Data(pdfURL.absoluteString.utf8), forType: .fileURL))
        XCTAssertTrue(item.setData(Data("spec.pdf".utf8), forType: .string))
        fixture.pasteboard.clearContents()
        XCTAssertTrue(fixture.pasteboard.writeObjects([item]))

        let snapshot = try XCTUnwrap(fixture.capturer.capture(fixture.pasteboard).snapshot)
        let builder = PastePreviewBuilder(blobReader: fixture.blobStore, language: { .english })
        let preview = try builder.build(snapshot: snapshot, showContent: true)
        let typePreview = builder.buildType(snapshot: snapshot)

        XCTAssertEqual(preview.title, "File")
        XCTAssertEqual(preview.content, .files(names: ["spec.pdf"], remainingCount: 0))
        XCTAssertEqual(typePreview.title, "File")
    }

    func testMultiFileMixedTypesWithIconsRestoreAllFilesWithoutImageSynthesis() throws {
        let fixture = try makeFixture()
        let sources: [(name: String, content: Data?)] = [
            ("report.pdf", Data("%PDF-1.4\n".utf8)),
            ("notes.docx", Data("PK\u{03}\u{04}docx".utf8)),
            ("bundle.zip", Data([0x50, 0x4b, 0x03, 0x04])),
            ("photo.png", try makePNGData()),
            ("Makefile", Data("all:\n\t@echo ok\n".utf8)),
            ("project_dir", nil),
        ]

        let iconData = try makeICNSData()
        var urls: [URL] = []
        var items: [NSPasteboardItem] = []
        for entry in sources {
            let url = fixture.paths.root.appendingPathComponent(
                entry.name,
                isDirectory: entry.content == nil
            )
            if let content = entry.content {
                try content.write(to: url)
            } else {
                try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
                try Data("nested".utf8).write(to: url.appendingPathComponent("inner.txt"))
            }
            urls.append(url)
            let item = NSPasteboardItem()
            XCTAssertTrue(item.setData(Data(url.absoluteString.utf8), forType: .fileURL))
            XCTAssertTrue(item.setData(Data(entry.name.utf8), forType: .string))
            XCTAssertTrue(item.setData(iconData, forType: NSPasteboard.PasteboardType("com.apple.icns")))
            items.append(item)
        }

        fixture.pasteboard.clearContents()
        XCTAssertTrue(fixture.pasteboard.writeObjects(items))

        let snapshot = try XCTUnwrap(fixture.capturer.capture(fixture.pasteboard).snapshot)
        XCTAssertEqual(snapshot.captureStatus, .complete)
        XCTAssertEqual(snapshot.items.count, sources.count)

        let builder = PastePreviewBuilder(blobReader: fixture.blobStore, language: { .english })
        let preview = try builder.build(snapshot: snapshot, showContent: true)
        XCTAssertEqual(preview.title, "Files")
        XCTAssertEqual(
            preview.content,
            .files(names: ["report.pdf", "notes.docx", "bundle.zip"], remainingCount: 3)
        )

        for url in urls {
            try FileManager.default.removeItem(at: url)
        }

        _ = try fixture.restorer.restore(snapshot, to: fixture.pasteboard)
        XCTAssertFalse(fixture.pasteboard.canReadObject(forClasses: [NSImage.self], options: nil))
        XCTAssertNil(fixture.pasteboard.data(forType: .tiff))

        let restoredURLs = try XCTUnwrap(
            fixture.pasteboard.readObjects(
                forClasses: [NSURL.self],
                options: [.urlReadingFileURLsOnly: true]
            ) as? [URL]
        )
        XCTAssertEqual(restoredURLs.map(\.lastPathComponent), sources.map(\.name))
        let filenames = try XCTUnwrap(
            fixture.pasteboard.propertyList(
                forType: NSPasteboard.PasteboardType("NSFilenamesPboardType")
            ) as? [String]
        )
        XCTAssertEqual(filenames.count, sources.count)
        for path in filenames {
            XCTAssertTrue(FileManager.default.fileExists(atPath: path), "missing restored path: \(path)")
        }
        let restoredFolder = try XCTUnwrap(restoredURLs.last)
        XCTAssertEqual(
            try Data(contentsOf: restoredFolder.appendingPathComponent("inner.txt")),
            Data("nested".utf8)
        )
    }

    func testLegacyNSFilenamesPboardTypeRedirectsToRestoredCopiesAfterSourceRemoval() throws {
        let fixture = try makeFixture()
        let first = fixture.paths.root.appendingPathComponent("first.pdf")
        let second = fixture.paths.root.appendingPathComponent("second.docx")
        try Data("%PDF-1.4\n1".utf8).write(to: first)
        try Data("docx-2".utf8).write(to: second)

        fixture.pasteboard.clearContents()
        fixture.pasteboard.declareTypes(
            [NSPasteboard.PasteboardType("NSFilenamesPboardType")],
            owner: nil
        )
        XCTAssertTrue(fixture.pasteboard.setPropertyList(
            [first.path, second.path],
            forType: NSPasteboard.PasteboardType("NSFilenamesPboardType")
        ))

        let snapshot = try XCTUnwrap(fixture.capturer.capture(fixture.pasteboard).snapshot)
        XCTAssertEqual(snapshot.captureStatus, .complete)
        try FileManager.default.removeItem(at: first)
        try FileManager.default.removeItem(at: second)

        _ = try fixture.restorer.restore(snapshot, to: fixture.pasteboard)
        let filenames = try XCTUnwrap(
            fixture.pasteboard.propertyList(
                forType: NSPasteboard.PasteboardType("NSFilenamesPboardType")
            ) as? [String]
        )
        XCTAssertEqual(filenames.count, 2)
        XCTAssertNotEqual(filenames[0], first.path)
        XCTAssertNotEqual(filenames[1], second.path)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: filenames[0])), Data("%PDF-1.4\n1".utf8))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: filenames[1])), Data("docx-2".utf8))
    }

    func testQtURIListRedirectsToRestoredFileAfterSourceRemoval() throws {
        let fixture = try makeFixture()
        let doc = fixture.paths.root.appendingPathComponent("说明.docx")
        let payload = Data("wechat-docx".utf8)
        try payload.write(to: doc)

        let item = NSPasteboardItem()
        XCTAssertTrue(item.setData(Data(doc.absoluteString.utf8), forType: .fileURL))
        XCTAssertTrue(item.setData(
            Data((doc.absoluteString + "\r\n").utf8),
            forType: NSPasteboard.PasteboardType(PasteboardFileRepresentationFilter.qtURIListType)
        ))
        fixture.pasteboard.clearContents()
        XCTAssertTrue(fixture.pasteboard.writeObjects([item]))

        let snapshot = try XCTUnwrap(fixture.capturer.capture(fixture.pasteboard).snapshot)
        try FileManager.default.removeItem(at: doc)

        _ = try fixture.restorer.restore(snapshot, to: fixture.pasteboard)
        let restoredURIList = try XCTUnwrap(
            fixture.pasteboard.data(
                forType: NSPasteboard.PasteboardType(PasteboardFileRepresentationFilter.qtURIListType)
            )
        )
        let uriString = try XCTUnwrap(String(data: restoredURIList, encoding: .utf8))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let restoredURL = try XCTUnwrap(URL(string: uriString))
        XCTAssertNotEqual(restoredURL.standardizedFileURL.path, doc.standardizedFileURL.path)
        XCTAssertEqual(try Data(contentsOf: restoredURL), payload)
    }

    func testExtensionlessAndCustomExtensionFilesStripIconAndTIFF() throws {
        let fixture = try makeFixture()
        let iconData = try makeICNSData()
        let tiffData = try makeTIFFData()
        for name in ["Makefile", "top.sv", "chip.gds"] {
            let fileURL = fixture.paths.root.appendingPathComponent(name)
            try Data("content-\(name)".utf8).write(to: fileURL)

            let item = NSPasteboardItem()
            XCTAssertTrue(item.setData(Data(fileURL.absoluteString.utf8), forType: .fileURL))
            XCTAssertTrue(item.setData(iconData, forType: NSPasteboard.PasteboardType("com.apple.icns")))
            XCTAssertTrue(item.setData(tiffData, forType: .tiff))
            fixture.pasteboard.clearContents()
            XCTAssertTrue(fixture.pasteboard.writeObjects([item]))

            let snapshot = try XCTUnwrap(fixture.capturer.capture(fixture.pasteboard).snapshot)
            _ = try fixture.restorer.restore(snapshot, to: fixture.pasteboard)

            XCTAssertFalse(
                fixture.pasteboard.canReadObject(forClasses: [NSImage.self], options: nil),
                name
            )
            XCTAssertNil(fixture.pasteboard.data(forType: .tiff), name)
            let urls = try XCTUnwrap(
                fixture.pasteboard.readObjects(
                    forClasses: [NSURL.self],
                    options: [.urlReadingFileURLsOnly: true]
                ) as? [URL]
            )
            XCTAssertEqual(urls.first?.lastPathComponent, name)
        }
    }

    func testReadOnlyFileAndDirectoryCanBeSnapshottedRestoredAndRemoved() throws {
        let fixture = try makeFixture()
        let readOnlyDir = fixture.paths.root.appendingPathComponent("ro_dir", isDirectory: true)
        try FileManager.default.createDirectory(at: readOnlyDir, withIntermediateDirectories: true)
        let readOnlyFile = readOnlyDir.appendingPathComponent("locked.pdf")
        try Data("%PDF-1.4\nlocked".utf8).write(to: readOnlyFile)
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: readOnlyFile.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: readOnlyDir.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: readOnlyDir.path)
            try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: readOnlyFile.path)
        }

        let item = NSPasteboardItem()
        XCTAssertTrue(item.setData(Data(readOnlyDir.absoluteString.utf8), forType: .fileURL))
        fixture.pasteboard.clearContents()
        XCTAssertTrue(fixture.pasteboard.writeObjects([item]))

        let snapshot = try XCTUnwrap(fixture.capturer.capture(fixture.pasteboard).snapshot)
        XCTAssertEqual(snapshot.captureStatus, .complete)
        XCTAssertEqual(snapshot.items.first?.fileSnapshots.first?.status, .copied)

        _ = try fixture.restorer.restore(snapshot, to: fixture.pasteboard)
        XCTAssertNoThrow(try fixture.fileStore.removeSnapshot(snapshot.id))
        XCTAssertEqual(try fixture.fileStore.storedBytes(), 0)
    }

    func testVectorPDFSelectionWithoutFileURLPreservesPDFAndTIFF() throws {
        let fixture = try makeFixture()
        let pdfData = Data("%PDF-1.4\nvector".utf8)
        let tiffData = try makeTIFFData()
        let item = NSPasteboardItem()
        XCTAssertTrue(item.setData(pdfData, forType: .pdf))
        XCTAssertTrue(item.setData(tiffData, forType: .tiff))
        fixture.pasteboard.clearContents()
        XCTAssertTrue(fixture.pasteboard.writeObjects([item]))

        let snapshot = try XCTUnwrap(fixture.capturer.capture(fixture.pasteboard).snapshot)
        _ = try fixture.restorer.restore(snapshot, to: fixture.pasteboard)

        XCTAssertEqual(fixture.pasteboard.data(forType: .pdf), pdfData)
        XCTAssertEqual(fixture.pasteboard.data(forType: .tiff), tiffData)
    }

    private func makeFixture() throws -> Fixture {
        let paths = StoragePaths(
            root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        )
        try paths.createDirectories()
        let pasteboard = NSPasteboard.withUniqueName()
        addTeardownBlock {
            pasteboard.releaseGlobally()
            try? FileManager.default.removeItem(at: paths.root)
        }
        let blobs = try BlobStore(rootURL: paths.blobs)
        let files = try FileSnapshotStore(rootURL: paths.files)
        let transaction = RestorationTransaction()
        return Fixture(
            paths: paths,
            pasteboard: pasteboard,
            blobStore: blobs,
            fileStore: files,
            transaction: transaction,
            capturer: PasteboardCapturer(
                blobStore: blobs,
                fileStore: files,
                policy: PasteboardCapturePolicy(configuration: .default),
                maximumSingleSnapshotBytes: Configuration.default.effectiveMaximumSnapshotBytes
            ),
            restorer: PasteboardRestorer(
                blobStore: blobs,
                fileStore: files,
                transaction: transaction
            )
        )
    }

    private func makePNGData() throws -> Data {
        let rep = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: 4,
            pixelsHigh: 4,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ))
        return try XCTUnwrap(rep.representation(using: .png, properties: [:]))
    }

    private func makeTIFFData() throws -> Data {
        let rep = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: 4,
            pixelsHigh: 4,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ))
        return try XCTUnwrap(rep.tiffRepresentation)
    }

    private func makeICNSData() throws -> Data {
        let png = try makePNGData()
        var data = Data("icns".utf8)
        var totalLength = UInt32(8 + 8 + png.count).bigEndian
        withUnsafeBytes(of: &totalLength) { data.append(contentsOf: $0) }
        data.append(Data("icp4".utf8))
        var chunkLength = UInt32(8 + png.count).bigEndian
        withUnsafeBytes(of: &chunkLength) { data.append(contentsOf: $0) }
        data.append(png)
        return data
    }

    private struct Fixture {
        let paths: StoragePaths
        let pasteboard: NSPasteboard
        let blobStore: BlobStore
        let fileStore: FileSnapshotStore
        let transaction: RestorationTransaction
        let capturer: PasteboardCapturer
        let restorer: PasteboardRestorer
    }
}
