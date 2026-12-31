import CoreData
import AppKit
import Foundation
import XCTest
@testable import Qipli

final class HistoryStoreTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: directory)
    }

    @MainActor
    func testStackCollectionKeepsRichTextAndMultipleImagesAsTypedPayloadHandles() async throws {
        let store = try makeStore()
        defer { store.close() }
        let history = HistoryViewModel(service: HistoryService(store: store))
        let controller = StackSessionController()
        XCTAssertTrue(controller.startIfNeeded(captureAfterChangeCount: 10))
        let coordinator = StackCollectionCaptureCoordinator(
            historyViewModel: history,
            stackSessionController: controller
        )
        let context = controller.captureContext
        let thumbnailLoaded = expectation(description: "stack thumbnail loaded")
        let thumbnailObservation = history.$thumbnailUpdateRevisionsByEntryID.sink { revisions in
            if !revisions.isEmpty {
                thumbnailLoaded.fulfill()
            }
        }

        coordinator.enqueueExternalRichText(
            [HistoryRichTextCaptureItem(
                order: 0,
                canonicalText: "rich stack fixture",
                representations: [
                    HistoryRichTextCaptureRepresentation(typeIdentifier: "public.rtf", data: Data("rtf".utf8)),
                    HistoryRichTextCaptureRepresentation(typeIdentifier: "public.html", data: Data("html".utf8))
                ]
            )],
            canonicalText: "rich stack fixture",
            observedChangeCount: 11,
            stackCaptureContext: context
        )
        let imageData = try makeImageData(width: 2, height: 2, format: .png)
        coordinator.enqueueExternalImage(
            [
                ManagedImageCaptureItem(order: 0, representations: [
                    ManagedImageCaptureRepresentation(typeIdentifier: "public.png", data: imageData)
                ]),
                ManagedImageCaptureItem(order: 1, representations: [
                    ManagedImageCaptureRepresentation(typeIdentifier: "public.png", data: imageData)
                ])
            ],
            observedChangeCount: 12,
            stackCaptureContext: context
        )
        await coordinator.drainPendingCaptures()
        await fulfillment(of: [thumbnailLoaded], timeout: 2)
        thumbnailObservation.cancel()

        XCTAssertEqual(controller.occurrences.map(\.payloadHandle.kind), [.richText, .image])
        XCTAssertEqual(controller.occurrences.map(\.payloadHandle.itemCount), [1, 2])
        XCTAssertEqual(controller.occurrences.map(\.text), ["rich stack fixture", ""])
        XCTAssertTrue(controller.occurrences.allSatisfy { $0.payloadHandle.historyEntryID == $0.historyEntryID })
        XCTAssertNotNil(history.thumbnailData(for: controller.occurrences[1].historyEntryID))
    }

    func testActiveStackPayloadLeaseProtectsAnExpiredHistoryEntryUntilReleased() throws {
        let store = try makeStore()
        defer { store.close() }
        let entry = try store.create(text: "lease fixture", activityAt: Date(timeIntervalSinceNow: -10))
        let lease = try XCTUnwrap(store.acquireStackPayloadLease(occurrenceID: entry.id, sessionID: UUID()))

        XCTAssertTrue(store.isStackPayloadLeaseValid(lease))
        _ = try store.fetchCurrent(since: Date())
        XCTAssertNotNil(try store.fetchEntry(id: entry.id))

        store.releaseStackPayloadLease(lease)
        XCTAssertFalse(store.isStackPayloadLeaseValid(lease))
        _ = try store.fetchCurrent(since: Date())
        XCTAssertNil(try store.fetchEntry(id: entry.id))
    }

    func testRetryingStorePreservesLeaseProtectionReleaseAndRevocation() throws {
        let underlying = try makeStore()
        defer { underlying.close() }
        let store = RetryingHistoryStore { underlying }
        let service = HistoryService(store: store)
        let entry = try store.create(text: "retry lease fixture", activityAt: Date(timeIntervalSinceNow: -10))
        let lease = try XCTUnwrap(service.acquireStackPayloadLease(occurrenceID: entry.id, sessionID: UUID()))
        XCTAssertTrue(service.isStackPayloadLeaseValid(lease))
        _ = try store.fetchPage(since: Date(), after: nil, limit: 5)
        XCTAssertNotNil(try service.entry(id: entry.id))
        service.releaseStackPayloadLease(lease)
        XCTAssertFalse(service.isStackPayloadLeaseValid(lease))
        _ = try store.fetchPage(since: Date(), after: nil, limit: 5)
        XCTAssertNil(try service.entry(id: entry.id))

        let second = try store.create(text: "revocation fixture", activityAt: Date())
        let revoked = try XCTUnwrap(service.acquireStackPayloadLease(occurrenceID: second.id, sessionID: UUID()))
        service.revokeStackPayloadLeases(for: second.id)
        XCTAssertFalse(service.isStackPayloadLeaseValid(revoked))
    }

    @MainActor
    func testMemoryPressureReleasesThumbnailCacheAndAllowsItToRefill() async throws {
        let store = try makeStore()
        defer { store.close() }
        let entry = try store.createImage(items: [ManagedImageCaptureItem(order: 0, representations: [
            ManagedImageCaptureRepresentation(typeIdentifier: "public.png", data: try makePNGData())
        ])], activityAt: Date())
        let viewModel = HistoryViewModel(service: HistoryService(store: store))
        await viewModel.reload()
        for _ in 0..<2 {
            let loaded = expectation(description: "thumbnail loaded")
            let observation = viewModel.$thumbnailUpdateRevisionsByEntryID.dropFirst().sink { revisions in
                if revisions[entry.id] != nil { loaded.fulfill() }
            }
            viewModel.requestThumbnail(forEntryID: entry.id)
            await fulfillment(of: [loaded], timeout: 2)
            observation.cancel()
            XCTAssertNotNil(viewModel.thumbnailData(for: entry.id))
            viewModel.releaseThumbnailCache()
            XCTAssertNil(viewModel.thumbnailData(for: entry.id))
        }
    }

    func testAssetByteAccountingReconcilesOnceAndHandlesRepeatedDeletion() throws {
        let assetRoot = directory.appendingPathComponent("images", isDirectory: true)
        let occurrence = assetRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: occurrence, withIntermediateDirectories: true)
        let first = occurrence.appendingPathComponent("first.asset")
        let second = occurrence.appendingPathComponent("second.asset")
        try Data(repeating: 1, count: 7).write(to: first)
        let counter = ManagedAssetByteCounter(rootURL: assetRoot, fileManager: .default)
        XCTAssertEqual(try counter.bytes(), 7)
        try Data(repeating: 2, count: 5).write(to: second)
        counter.didCommit(bytes: 5)
        for _ in 0..<10 { XCTAssertEqual(try counter.bytes(), 12) }
        XCTAssertEqual(counter.reconciliationCount, 1)
        try counter.removeFile(at: first)
        try counter.removeFile(at: first)
        XCTAssertEqual(try counter.bytes(), 5)
        XCTAssertEqual(counter.reconciliationCount, 1)
        counter.invalidate()
        XCTAssertEqual(try counter.bytes(), 5)
        XCTAssertEqual(counter.reconciliationCount, 2)
        let restarted = ManagedAssetByteCounter(rootURL: assetRoot, fileManager: .default)
        XCTAssertEqual(try restarted.bytes(), 5)
    }

    func testRichQuotaAccountingAllowsCapacityAfterDeleteAndRejectsAfterRestart() throws {
        let policy = HistoryRichTextStoragePolicy(maxRepresentationBytes: 8, maxOccurrenceBytes: 8, maxTotalBytes: 8)
        let root = directory.appendingPathComponent("RichText")
        let assets = try HistoryRichTextAssetStore(rootURL: root, policy: policy)
        let items = [HistoryRichTextCaptureItem(order: 0, representations: [
            HistoryRichTextCaptureRepresentation(typeIdentifier: "public.rtf", data: Data(repeating: 1, count: 5))
        ])]
        let first = try assets.commit(occurrenceID: UUID(), items: items, capturedAt: Date())
        XCTAssertThrowsError(try assets.commit(occurrenceID: UUID(), items: items, capturedAt: Date()))
        try assets.remove(manifest: first)
        try assets.remove(manifest: first)
        let second = try assets.commit(occurrenceID: UUID(), items: items, capturedAt: Date())
        let restarted = try HistoryRichTextAssetStore(rootURL: root, policy: policy)
        XCTAssertThrowsError(try restarted.commit(occurrenceID: UUID(), items: items, capturedAt: Date()))
        try restarted.remove(manifest: second)
        XCTAssertNoThrow(try restarted.commit(occurrenceID: UUID(), items: items, capturedAt: Date()))
    }

    func testCreateListAndRestartPreserveExactTextAndDuplicateOccurrences() throws {
        let clock = MutableClock(now: Date(timeIntervalSinceReferenceDate: 8_000_000))
        let store = try makeStore()
        let service = HistoryService(store: store, clock: clock)
        let multiline = ["same", "text"].joined(separator: "\n")
        let first = try XCTUnwrap(service.capture(text: multiline))
        clock.now = clock.now.addingTimeInterval(1)
        let second = try XCTUnwrap(service.capture(text: multiline))

        XCTAssertNotEqual(first.id, second.id)
        XCTAssertEqual(try service.entries().map(\.id), [second.id, first.id])
        XCTAssertEqual(try service.entries().map(\.text), [multiline, multiline])

        let restarted = try CoreDataHistoryStore(storeURL: directory.appendingPathComponent("History.sqlite"))
        XCTAssertEqual(try restarted.fetchCurrent(since: clock.now.addingTimeInterval(-HistoryService.retention)).map(\.id), [second.id, first.id])
        restarted.close()
        store.close()
    }

    func testWhitespaceOnlyTextIsIgnoredAndExistingBlankEntriesStayHidden() throws {
        let clock = MutableClock(now: Date(timeIntervalSinceReferenceDate: 8_250_000))
        let store = try makeStore()
        let service = HistoryService(store: store, clock: clock)

        for blankText in ["", "   ", "\t\r\n"] {
            XCTAssertNil(try service.capture(text: blankText))
        }
        _ = try store.create(text: "\n", activityAt: clock.now)

        let meaningfulText = " \nvisible text\t "
        let meaningfulEntry = try XCTUnwrap(service.capture(text: meaningfulText))

        XCTAssertEqual(meaningfulEntry.text, meaningfulText)
        XCTAssertEqual(try service.entries(), [meaningfulEntry])
        store.close()
    }

    func testManagedImageCaptureSurvivesRestartAndPastesExactRepresentations() throws {
        let clock = MutableClock(now: Date(timeIntervalSinceReferenceDate: 8_300_000))
        let store = try makeStore()
        let service = HistoryService(store: store, clock: clock)
        let imageData = try makePNGData()
        let entry = try XCTUnwrap(try service.capture(imageItems: [
            ManagedImageCaptureItem(order: 0, representations: [
                ManagedImageCaptureRepresentation(typeIdentifier: "public.png", data: imageData)
            ])
        ]))

        XCTAssertTrue(entry.isImageEntry)
        XCTAssertTrue(entry.text.isEmpty)
        XCTAssertEqual(entry.imageMetadata.first?.pixelWidth, 2)
        XCTAssertEqual(try service.entries().map(\.id), [entry.id])
        XCTAssertNotNil(try service.thumbnailData(id: entry.id))

        let restarted = try CoreDataHistoryStore(storeURL: directory.appendingPathComponent("History.sqlite"))
        let restored = try XCTUnwrap(restarted.fetchEntry(id: entry.id))
        XCTAssertEqual(restored.managedImages, entry.managedImages)
        let payload = try XCTUnwrap(restarted.pastePayload(id: entry.id))
        XCTAssertEqual(payload.items.count, 1)
        XCTAssertEqual(payload.items[0].representations.map(\.typeIdentifier), ["public.png"])
        XCTAssertEqual(payload.items[0].representations[0].data, imageData)
        restarted.close()
        store.close()
    }

    func testFormattedTextSurvivesRestartAndRestoresRawRepresentationsWithPlainFallback() throws {
        let clock = MutableClock(now: Date(timeIntervalSinceReferenceDate: 8_310_000))
        let richStore = try HistoryRichTextAssetStore(
            rootURL: directory.appendingPathComponent("RichText"),
            policy: .production
        )
        let store = try CoreDataHistoryStore(
            storeURL: directory.appendingPathComponent("History.sqlite"),
            richTextStore: richStore
        )
        let service = HistoryService(store: store, clock: clock)
        let rtf = Data("{\\rtf1\\b bold fixture}".utf8)
        let html = Data("<p><strong>bold fixture</strong></p>".utf8)
        let result = try XCTUnwrap(try service.capture(
            text: "bold fixture",
            richTextItems: [HistoryRichTextCaptureItem(
                order: 0,
                representations: [
                    HistoryRichTextCaptureRepresentation(typeIdentifier: "public.rtf", data: rtf),
                    HistoryRichTextCaptureRepresentation(typeIdentifier: "public.html", data: html)
                ]
            )]
        ))

        XCTAssertTrue(result.richTextSaved)
        XCTAssertNil(result.notice)
        XCTAssertTrue(result.entry.hasRichText)
        XCTAssertTrue(result.entry.isTextOnly)
        XCTAssertEqual(result.entry.text, "bold fixture")

        store.close()
        let restarted = try CoreDataHistoryStore(
            storeURL: directory.appendingPathComponent("History.sqlite"),
            richTextStore: richStore
        )
        let restored = try XCTUnwrap(restarted.fetchEntry(id: result.entry.id))
        XCTAssertTrue(restored.hasRichText)
        XCTAssertEqual(restored.text, "bold fixture")
        let payload = try XCTUnwrap(restarted.pastePayload(id: result.entry.id))
        XCTAssertEqual(payload.items.count, 1)
        XCTAssertEqual(payload.items[0].representations.map(\.typeIdentifier), [
            "public.utf8-plain-text", "public.rtf", "public.html"
        ])
        XCTAssertEqual(payload.items[0].representations[0].data, Data("bold fixture".utf8))
        XCTAssertEqual(payload.items[0].representations[1].data, rtf)
        XCTAssertEqual(payload.items[0].representations[2].data, html)
        restarted.close()
    }

    func testFormattedTextMultiItemPasteKeepsEachItemPlainFallbackAndOrder() throws {
        let clock = MutableClock(now: Date(timeIntervalSinceReferenceDate: 8_315_000))
        let richStore = try HistoryRichTextAssetStore(rootURL: directory.appendingPathComponent("RichText"))
        let store = try CoreDataHistoryStore(
            storeURL: directory.appendingPathComponent("History.sqlite"),
            richTextStore: richStore
        )
        let service = HistoryService(store: store, clock: clock)
        let result = try XCTUnwrap(try service.capture(
            text: "first item\nsecond item",
            richTextItems: [
                HistoryRichTextCaptureItem(
                    order: 0,
                    canonicalText: "first item",
                    representations: [HistoryRichTextCaptureRepresentation(
                        typeIdentifier: "public.rtf",
                        data: Data("rtf-first".utf8)
                    )]
                ),
                HistoryRichTextCaptureItem(
                    order: 1,
                    canonicalText: "second item",
                    representations: [HistoryRichTextCaptureRepresentation(
                        typeIdentifier: "public.html",
                        data: Data("html-second".utf8)
                    )]
                )
            ]
        ))

        let payload = try XCTUnwrap(service.pastePayload(id: result.entry.id))
        XCTAssertEqual(payload.items.map { $0.representations.map(\.typeIdentifier) }, [
            ["public.utf8-plain-text", "public.rtf"],
            ["public.utf8-plain-text", "public.html"]
        ])
        XCTAssertEqual(payload.items.map { $0.representations[0].data }, [
            Data("first item".utf8), Data("second item".utf8)
        ])
        store.close()
    }

    func testFormattedTextOverflowKeepsOnePlainOccurrenceWithoutManagedRichAsset() throws {
        let clock = MutableClock(now: Date(timeIntervalSinceReferenceDate: 8_320_000))
        let richStore = try HistoryRichTextAssetStore(
            rootURL: directory.appendingPathComponent("RichText"),
            policy: HistoryRichTextStoragePolicy(
                maxRepresentationBytes: 4,
                maxOccurrenceBytes: 6,
                maxTotalBytes: 12
            )
        )
        let store = try CoreDataHistoryStore(
            storeURL: directory.appendingPathComponent("History.sqlite"),
            richTextStore: richStore
        )
        let service = HistoryService(store: store, clock: clock)
        let result = try XCTUnwrap(try service.capture(
            text: "plain survives",
            richTextItems: [HistoryRichTextCaptureItem(
                order: 0,
                representations: [HistoryRichTextCaptureRepresentation(
                    typeIdentifier: "public.html",
                    data: Data("<p>too big</p>".utf8)
                )]
            )]
        ))

        XCTAssertFalse(result.richTextSaved)
        XCTAssertEqual(result.notice, "Formatting was not saved; plain text was kept.")
        XCTAssertFalse(result.entry.hasRichText)
        XCTAssertEqual(try service.entries().map(\.text), ["plain survives"])
        let richRoot = directory.appendingPathComponent("RichText/rich")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: richRoot.path).count, 0)
        store.close()
    }

    func testFormattedTextTotalLimitKeepsExistingRichAssetAndFallsBackWithoutEviction() throws {
        let clock = MutableClock(now: Date(timeIntervalSinceReferenceDate: 8_321_000))
        let richStore = try HistoryRichTextAssetStore(
            rootURL: directory.appendingPathComponent("RichText"),
            policy: HistoryRichTextStoragePolicy(
                maxRepresentationBytes: 5,
                maxOccurrenceBytes: 5,
                maxTotalBytes: 5
            )
        )
        let store = try CoreDataHistoryStore(
            storeURL: directory.appendingPathComponent("History.sqlite"),
            richTextStore: richStore
        )
        let service = HistoryService(store: store, clock: clock)
        let first = try XCTUnwrap(try service.capture(
            text: "first",
            richTextItems: [HistoryRichTextCaptureItem(
                order: 0,
                representations: [HistoryRichTextCaptureRepresentation(
                    typeIdentifier: "public.rtf",
                    data: Data("12345".utf8)
                )]
            )]
        ))
        clock.now = clock.now.addingTimeInterval(1)
        let second = try XCTUnwrap(try service.capture(
            text: "second",
            richTextItems: [HistoryRichTextCaptureItem(
                order: 0,
                representations: [HistoryRichTextCaptureRepresentation(
                    typeIdentifier: "public.html",
                    data: Data("6".utf8)
                )]
            )]
        ))

        XCTAssertTrue(first.richTextSaved)
        XCTAssertFalse(second.richTextSaved)
        XCTAssertFalse(second.entry.hasRichText)
        XCTAssertEqual(try service.entries().map(\.text), ["second", "first"])
        let richRoot = directory.appendingPathComponent("RichText/rich")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: richRoot.path).count, 1)
        let firstPayload = try XCTUnwrap(service.pastePayload(id: first.entry.id))
        XCTAssertEqual(firstPayload.items.first?.representations.map(\.typeIdentifier), [
            "public.utf8-plain-text", "public.rtf"
        ])
        XCTAssertEqual(firstPayload.items.first?.representations.first?.data, Data("first".utf8))
        XCTAssertEqual(second.entry.text, "second")
        store.close()
    }

    func testFormattedTextCorruptionFailsDefaultPayloadButDeleteCleansOwnedAsset() throws {
        let richStore = try HistoryRichTextAssetStore(rootURL: directory.appendingPathComponent("RichText"))
        let store = try CoreDataHistoryStore(
            storeURL: directory.appendingPathComponent("History.sqlite"),
            richTextStore: richStore
        )
        let service = HistoryService(store: store)
        let result = try XCTUnwrap(try service.capture(
            text: "corruptible",
            richTextItems: [HistoryRichTextCaptureItem(
                order: 0,
                representations: [HistoryRichTextCaptureRepresentation(
                    typeIdentifier: "public.rtf",
                    data: Data("{\\rtf1 corruptible}".utf8)
                )]
            )]
        ))
        let manifest = try XCTUnwrap(result.entry.representations.first { $0.typeIdentifier == "public.rtf" })
        XCTAssertEqual(manifest.kind, .text)
        let richDirectory = directory.appendingPathComponent("RichText/rich/\(result.entry.id.uuidString)")
        let assetURL = try XCTUnwrap(
            FileManager.default.contentsOfDirectory(
                at: richDirectory,
                includingPropertiesForKeys: nil,
                options: []
            ).first
        )
        try Data("tampered".utf8).write(to: assetURL)

        XCTAssertThrowsError(try service.pastePayload(id: result.entry.id)) { error in
            XCTAssertEqual(error as? HistoryRichTextStoreError, .corruptAsset)
        }
        try service.delete(id: result.entry.id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: richDirectory.path))
        store.close()
    }

    func testForeignRichManifestCannotPasteOrDeleteAssetsOfAnotherEntry() throws {
        let store = try makeStore()
        func capture(_ text: String) throws -> UUID {
            try store.createRichText(text: text, items: [
                HistoryRichTextCaptureItem(order: 0, representations: [
                    HistoryRichTextCaptureRepresentation(
                        typeIdentifier: "public.rtf", data: Data("{\\rtf1 \(text)}".utf8)
                    )
                ])
            ], activityAt: .now).entry.id
        }
        let owner = try capture("owner")
        let damaged = try capture("damaged")
        let original = try XCTUnwrap(try store.pastePayload(id: owner))
        store.close()

        try sqliteExecute(database: directory.appendingPathComponent("History.sqlite"), sql: """
            UPDATE ZHISTORYENTRY SET ZRICHTEXTMANIFEST =
                (SELECT ZRICHTEXTMANIFEST FROM ZHISTORYENTRY WHERE ZTEXT = 'owner')
            WHERE ZTEXT = 'damaged';
            """)
        let reopened = try makeStore()
        defer { reopened.close() }
        XCTAssertThrowsError(try reopened.pastePayload(id: damaged)) { error in
            XCTAssertEqual(error as? HistoryRichTextStoreError, .corruptAsset)
        }
        try reopened.delete(id: damaged)
        XCTAssertEqual(try reopened.pastePayload(id: owner), original)
    }

    func testMixedImageAndReferenceRemainOneOccurrenceAndOnePasteboardItem() throws {
        let clock = MutableClock(now: Date(timeIntervalSinceReferenceDate: 8_325_000))
        let store = try makeStore()
        let service = HistoryService(store: store, clock: clock)
        let sourceURL = directory.appendingPathComponent("mixed.txt")
        let sourceBytes = Data("mixed source remains outside Qipli".utf8)
        try sourceBytes.write(to: sourceURL)
        defer { try? FileManager.default.removeItem(at: sourceURL) }
        let imageData = try makePNGData()

        let entry = try XCTUnwrap(service.capture(
            imageItems: [ManagedImageCaptureItem(
                order: 0,
                representations: [ManagedImageCaptureRepresentation(typeIdentifier: "public.png", data: imageData)]
            )],
            referenceItems: [makeReferenceItem(url: sourceURL, kind: .fileReference, order: 0)]
        ))

        XCTAssertEqual(try service.entries().map(\.id), [entry.id])
        XCTAssertEqual(entry.representations.map(\.kind), [.inlineImage, .fileReference])
        let payload = try XCTUnwrap(service.pastePayload(id: entry.id))
        XCTAssertEqual(payload.items.count, 1)
        XCTAssertEqual(payload.items[0].representations.map(\.typeIdentifier), ["public.png", "public.file-url"])
        XCTAssertEqual(payload.items[0].representations[0].data, imageData)
        let pastedURL = try XCTUnwrap(URL(string: String(
            data: payload.items[0].representations[1].data,
            encoding: .utf8
        ) ?? ""))
        XCTAssertEqual(pastedURL.lastPathComponent, sourceURL.lastPathComponent)
        XCTAssertEqual(try Data(contentsOf: pastedURL), sourceBytes)
        XCTAssertEqual(try Data(contentsOf: sourceURL), sourceBytes)
        store.close()
    }

    func testManagedImageNameUsesFirstCaptureTimeAndSurvivesReuse() throws {
        let firstCapture = Date(timeIntervalSinceReferenceDate: 8_350_000)
        let clock = MutableClock(now: firstCapture)
        let store = try makeStore()
        let service = HistoryService(store: store, clock: clock)
        let entry = try XCTUnwrap(try service.capture(imageItems: [
            ManagedImageCaptureItem(order: 0, representations: [
                ManagedImageCaptureRepresentation(typeIdentifier: "public.png", data: try makePNGData())
            ])
        ]))
        let expectedName = ManagedImageNaming.name(capturedAt: firstCapture)
        XCTAssertEqual(entry.displayText, expectedName)

        clock.now = firstCapture.addingTimeInterval(120)
        _ = try service.markUsed(id: entry.id)
        XCTAssertEqual(try store.fetchEntry(id: entry.id)?.displayText, expectedName)

        let restarted = try CoreDataHistoryStore(storeURL: directory.appendingPathComponent("History.sqlite"))
        XCTAssertEqual(try restarted.fetchEntry(id: entry.id)?.displayText, expectedName)
        restarted.close()
        store.close()
    }

    func testWebURLStoresExactStringSearchMetadataAndPastePayloadWithoutNetwork() throws {
        let clock = MutableClock(now: Date(timeIntervalSinceReferenceDate: 8_360_000))
        let store = try makeStore()
        let service = HistoryService(store: store, clock: clock)
        let exactURL = "https://example.com/a%2Fb?q=one%20two"
        let entry = try XCTUnwrap(service.capture(referenceItems: [
            makeURLReferenceItem(url: exactURL, domain: "example.com")
        ]))

        XCTAssertEqual(entry.displayText, exactURL)
        XCTAssertEqual(entry.referenceMetadata.first?.domain, "example.com")

        let secondURL = "https://example.com/another-page?item=two"
        let secondEntry = try XCTUnwrap(service.capture(referenceItems: [
            makeURLReferenceItem(url: secondURL, domain: "example.com")
        ]))
        XCTAssertEqual(secondEntry.displayText, secondURL)
        XCTAssertNotEqual(entry.displayText, secondEntry.displayText)

        let page = try store.searchPage(
            query: "a%2Fb",
            since: clock.now.addingTimeInterval(-1),
            after: nil,
            limit: 10
        )
        XCTAssertEqual(page.descriptors.map(\.id), [entry.id])
        let payload = try XCTUnwrap(service.pastePayload(id: entry.id))
        XCTAssertEqual(payload.items.first?.representations.first?.typeIdentifier, "public.url")
        XCTAssertEqual(payload.items.first?.representations.first?.data, Data(exactURL.utf8))
        store.close()
    }

    func testRankedSearchPutsDeepTypedURLBeforeNewerTextMatches() throws {
        let base = Date(timeIntervalSinceReferenceDate: 8_370_000)
        let clock = MutableClock(now: base)
        let store = try makeStore()
        let service = HistoryService(store: store, clock: clock)
        let url = try XCTUnwrap(service.capture(referenceItems: [
            makeURLReferenceItem(url: "http://localhost:8080/older", domain: "localhost")
        ]))

        for index in 0..<501 {
            clock.now = base.addingTimeInterval(TimeInterval(index + 1))
            _ = try service.capture(text: "newer text mentions localhost")
        }

        let page = try store.searchPage(
            query: "localhost",
            since: base.addingTimeInterval(-1),
            after: nil,
            limit: 10
        )

        XCTAssertEqual(page.descriptors.first?.id, url.id)
        XCTAssertEqual(page.descriptors.first?.searchRank, .exactOrPrefixURL)
        XCTAssertTrue(page.descriptors.dropFirst().allSatisfy { $0.searchRank == .otherMatch })
        store.close()
    }

    func testRankedSearchContinuesAcrossGroupsWithoutDuplicateOrGap() throws {
        let base = Date(timeIntervalSinceReferenceDate: 8_380_000)
        let clock = MutableClock(now: base)
        let store = try makeStore()
        let service = HistoryService(store: store, clock: clock)
        let exact = try XCTUnwrap(service.capture(referenceItems: [
            makeURLReferenceItem(url: "http://localhost/exact", domain: "localhost")
        ]))
        clock.now = base.addingTimeInterval(1)
        let substring = try XCTUnwrap(service.capture(referenceItems: [
            makeURLReferenceItem(url: "http://example.com/localhost", domain: "example.com")
        ]))
        clock.now = base.addingTimeInterval(2)
        let text = try XCTUnwrap(service.capture(text: "text localhost match"))

        let first = try store.searchPage(
            query: "localhost",
            since: base.addingTimeInterval(-1),
            after: nil,
            limit: 1
        )
        let second = try store.searchPage(
            query: "localhost",
            since: base.addingTimeInterval(-1),
            after: first.nextCursor,
            limit: 2
        )

        XCTAssertEqual(first.descriptors.map(\.id), [exact.id])
        XCTAssertEqual(first.descriptors.map(\.searchRank), [.exactOrPrefixURL])
        XCTAssertEqual(second.descriptors.map(\.id), [substring.id, text.id])
        XCTAssertEqual(second.descriptors.map(\.searchRank), [.otherTypedURL, .otherMatch])
        XCTAssertEqual(Set(first.descriptors.map(\.id)).intersection(second.descriptors.map(\.id)).count, 0)
        XCTAssertFalse(second.hasMore)
        XCTAssertNil(try store.searchPage(
            query: "localhost",
            since: base.addingTimeInterval(-1),
            after: second.nextCursor,
            limit: 2
        ).nextCursor)
        store.close()
    }

    func testFileAndVideoReferencesKeepOrderAndPasteOnlyFileURLs() throws {
        let store = try makeStore()
        let service = HistoryService(store: store)
        let textURL = directory.appendingPathComponent("notes.txt")
        let videoURL = directory.appendingPathComponent("clip.mov")
        let sourceBytes = Data("source bytes remain owned by the user".utf8)
        try sourceBytes.write(to: textURL)
        try Data(repeating: 4, count: 12).write(to: videoURL)
        let entry = try XCTUnwrap(service.capture(referenceItems: [
            makeReferenceItem(url: videoURL, kind: .videoReference, order: 4),
            makeReferenceItem(url: textURL, kind: .fileReference, order: 2)
        ]))

        XCTAssertEqual(entry.representations.map(\.kind), [.fileReference, .videoReference])
        XCTAssertEqual(entry.referenceMetadata.map(\.displayName), ["notes.txt", "clip.mov"])

        let payload = try XCTUnwrap(service.pastePayload(id: entry.id))
        XCTAssertEqual(payload.items.count, 2)
        XCTAssertEqual(payload.items.map { $0.representations.first?.typeIdentifier }, ["public.file-url", "public.file-url"])
        XCTAssertEqual(
            payload.items.map { URL(string: String(decoding: $0.representations[0].data, as: UTF8.self))?.standardizedFileURL },
            [textURL, videoURL].map(\.standardizedFileURL)
        )
        XCTAssertEqual(try Data(contentsOf: textURL), sourceBytes)
        store.close()
    }

    @MainActor
    func testMovedReferenceRefreshesStaleBookmarkWithoutDuplicateOccurrence() async throws {
        let store = try makeStore()
        let service = HistoryService(store: store)
        let originalURL = directory.appendingPathComponent("original.txt")
        let movedURL = directory.appendingPathComponent("renamed.txt")
        try Data("bookmark source".utf8).write(to: originalURL)
        let entry = try XCTUnwrap(service.capture(referenceItems: [
            makeReferenceItem(url: originalURL, kind: .fileReference, order: 0)
        ]))
        let history = HistoryViewModel(service: service)
        await history.reload()
        try FileManager.default.moveItem(at: originalURL, to: movedURL)

        let payload = try XCTUnwrap(service.pastePayload(id: entry.id))
        XCTAssertEqual(
            URL(string: String(decoding: payload.items[0].representations[0].data, as: UTF8.self))?.standardizedFileURL,
            movedURL.standardizedFileURL
        )
        XCTAssertEqual(try store.fetchCurrent(since: .distantPast).map(\.id), [entry.id])
        XCTAssertEqual(try store.fetchEntry(id: entry.id)?.referenceMetadata.first?.displayName, "renamed.txt")
        await history.markUsedAfterSuccessfulPaste(id: entry.id)
        history.prepareForPresentation()
        XCTAssertEqual(history.visibleDescriptors.first?.referenceMetadata.first?.displayName, "renamed.txt")
        store.close()
    }

    @MainActor
    func testUnavailableReferenceRemainsVisibleAndHistoryDeletionDoesNotDeleteSource() async throws {
        let store = try makeStore()
        let service = HistoryService(store: store)
        let sourceURL = directory.appendingPathComponent("keep.txt")
        let sourceBytes = Data("do not delete this".utf8)
        try sourceBytes.write(to: sourceURL)
        let entry = try XCTUnwrap(service.capture(referenceItems: [
            makeReferenceItem(url: sourceURL, kind: .fileReference, order: 0)
        ]))
        let history = HistoryViewModel(service: service)
        await history.reload()
        try FileManager.default.removeItem(at: sourceURL)

        XCTAssertThrowsError(try service.pastePayload(id: entry.id)) { error in
            XCTAssertEqual(error as? HistoryStoreError, .referenceUnavailable)
        }
        XCTAssertEqual(try store.fetchEntry(id: entry.id)?.referenceMetadata.first?.availability, .unavailable)
        await history.refreshReferenceMetadata(id: entry.id)
        XCTAssertEqual(history.visibleDescriptors.first?.referenceMetadata.first?.availability, .unavailable)
        try service.delete(id: entry.id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: sourceURL.path))

        let protectedURL = directory.appendingPathComponent("protected.txt")
        let protectedBytes = Data("source survives History deletion".utf8)
        try protectedBytes.write(to: protectedURL)
        let protectedEntry = try XCTUnwrap(service.capture(referenceItems: [
            makeReferenceItem(url: protectedURL, kind: .fileReference, order: 0)
        ]))
        try service.delete(id: protectedEntry.id)
        XCTAssertEqual(try Data(contentsOf: protectedURL), protectedBytes)

        let clearURL = directory.appendingPathComponent("clear-keeps-source.txt")
        let clearBytes = Data("clear all must not touch this".utf8)
        try clearBytes.write(to: clearURL)
        _ = try service.capture(referenceItems: [
            makeReferenceItem(url: clearURL, kind: .fileReference, order: 0)
        ])
        try service.clearAll()
        XCTAssertEqual(try Data(contentsOf: clearURL), clearBytes)
        store.close()
    }

    func testManagedImageOccurrencePreservesItemAndRepresentationOrderAcrossRestart() throws {
        let store = try makeStore()
        let service = HistoryService(store: store)
        let firstPNG = try makeImageData(width: 4, height: 2, format: .png)
        let firstTIFF = try makeImageData(width: 4, height: 2, format: .tiff)
        let secondPNG = try makeImageData(width: 2, height: 4, format: .png)
        let entry = try XCTUnwrap(try service.capture(imageItems: [
            ManagedImageCaptureItem(order: 9, representations: [
                ManagedImageCaptureRepresentation(typeIdentifier: "public.png", data: firstPNG),
                ManagedImageCaptureRepresentation(typeIdentifier: "public.tiff", data: firstTIFF)
            ]),
            ManagedImageCaptureItem(order: 3, representations: [
                ManagedImageCaptureRepresentation(typeIdentifier: "public.png", data: secondPNG)
            ])
        ]))

        let restarted = try CoreDataHistoryStore(storeURL: directory.appendingPathComponent("History.sqlite"))
        let payload = try XCTUnwrap(restarted.pastePayload(id: entry.id))
        XCTAssertEqual(payload.items.count, 2)
        XCTAssertEqual(payload.items.map(\.representations.count), [1, 2])
        XCTAssertEqual(payload.items[0].representations[0].data, secondPNG)
        XCTAssertEqual(payload.items[1].representations.map(\.typeIdentifier), ["public.png", "public.tiff"])
        XCTAssertEqual(payload.items[1].representations.map(\.data), [firstPNG, firstTIFF])
        restarted.close()
        store.close()
    }

    func testManagedImageThumbnailRespectsConfiguredLongEdge() throws {
        let policy = HistoryImageStoragePolicy(
            maxImageItemBytes: 2 * 1024 * 1024,
            maxOccurrenceBytes: 2 * 1024 * 1024,
            maxTotalOriginalBytes: 2 * 1024 * 1024,
            thumbnailCacheBytes: 1024,
            thumbnailLongEdge: 32
        )
        let assetStore = try ManagedImageAssetStore(
            rootURL: directory.appendingPathComponent("ManagedImages", isDirectory: true),
            policy: policy
        )
        let source = try makeImageData(width: 128, height: 64, format: .png)
        let manifest = try assetStore.commit(
            occurrenceID: UUID(),
            items: [ManagedImageCaptureItem(order: 0, representations: [
                ManagedImageCaptureRepresentation(typeIdentifier: "public.png", data: source)
            ])]
        )

        let thumbnail = try XCTUnwrap(assetStore.makeThumbnail(for: manifest))
        let dimensions = HistoryImageDimensions.read(from: thumbnail)
        XCTAssertEqual(max(dimensions.width, dimensions.height), 32)
    }

    func testTypedImagePageContainsOnlyDescriptorMetadata() throws {
        let store = try makeStore()
        let service = HistoryService(store: store)
        _ = try service.capture(text: "text row")
        let image = try XCTUnwrap(try service.capture(imageItems: [
            ManagedImageCaptureItem(order: 0, representations: [
                ManagedImageCaptureRepresentation(typeIdentifier: "public.png", data: try makePNGData())
            ])
        ]))

        let page = try store.fetchPage(since: .distantPast, after: nil, limit: 500)
        let descriptor = try XCTUnwrap(page.descriptors.first { $0.id == image.id })
        XCTAssertNil(descriptor.textPreview)
        XCTAssertTrue(descriptor.representations.contains { $0.kind == .inlineImage })
        store.close()
    }

    func testManagedImageDeleteRemovesOwnedAssetAndClearAllRemovesTheRoot() throws {
        let store = try makeStore()
        let service = HistoryService(store: store)
        let entry = try XCTUnwrap(try service.capture(imageItems: [
            ManagedImageCaptureItem(order: 0, representations: [
                ManagedImageCaptureRepresentation(typeIdentifier: "public.png", data: try makePNGData())
            ])
        ]))
        let imagesRoot = directory.appendingPathComponent("ManagedImages/images", isDirectory: true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: imagesRoot.path))

        try service.delete(id: entry.id)
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: imagesRoot.appendingPathComponent(entry.id.uuidString).path
        ))

        _ = try service.capture(imageItems: [
            ManagedImageCaptureItem(order: 0, representations: [
                ManagedImageCaptureRepresentation(typeIdentifier: "public.png", data: try makePNGData())
            ])
        ])
        let unrelatedFile = imagesRoot.appendingPathComponent("do-not-delete.txt")
        try Data("unrelated file".utf8).write(to: unrelatedFile)
        let orphanDirectory = imagesRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: orphanDirectory, withIntermediateDirectories: true)
        try Data("orphan".utf8).write(to: orphanDirectory.appendingPathComponent("orphan.asset"))
        try service.clearAll()
        XCTAssertTrue(try service.entries().isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: imagesRoot.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: unrelatedFile.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphanDirectory.path))
        store.close()
    }

    func testManagedImageCapacityRejectsNewCaptureWithoutRemovingExistingAssets() throws {
        let policy = HistoryImageStoragePolicy(
            maxImageItemBytes: 100,
            maxOccurrenceBytes: 100,
            maxTotalOriginalBytes: 100,
            thumbnailCacheBytes: 100,
            thumbnailLongEdge: 32
        )
        let assetStore = try ManagedImageAssetStore(
            rootURL: directory.appendingPathComponent("ManagedImages", isDirectory: true),
            policy: policy
        )
        let first = try assetStore.commit(
            occurrenceID: UUID(),
            items: [ManagedImageCaptureItem(order: 0, representations: [
                ManagedImageCaptureRepresentation(typeIdentifier: "public.png", data: Data(repeating: 7, count: 60))
            ])]
        )

        XCTAssertThrowsError(try assetStore.commit(
            occurrenceID: UUID(),
            items: [ManagedImageCaptureItem(order: 0, representations: [
                ManagedImageCaptureRepresentation(typeIdentifier: "public.png", data: Data(repeating: 8, count: 60))
            ])]
        )) { error in
            XCTAssertEqual(error as? ManagedImageStoreError, .storageLimitReached)
        }
        XCTAssertEqual(try assetStore.read(first.representations[0]).count, 60)
    }

    func testLowDiskSpaceRejectsBeforeWritingAndPreservesExistingAssets() throws {
        let policy = HistoryImageStoragePolicy(
            maxImageItemBytes: 100,
            maxOccurrenceBytes: 100,
            maxTotalOriginalBytes: 1_000,
            thumbnailCacheBytes: 100,
            thumbnailLongEdge: 32
        )
        var availableCapacity: Int64 = 1_000
        let assetStore = try ManagedImageAssetStore(
            rootURL: directory.appendingPathComponent("ManagedImages", isDirectory: true),
            policy: policy,
            availableCapacityProvider: { _ in availableCapacity }
        )
        let first = try assetStore.commit(
            occurrenceID: UUID(),
            items: [ManagedImageCaptureItem(order: 0, representations: [
                ManagedImageCaptureRepresentation(typeIdentifier: "public.png", data: Data(repeating: 7, count: 60))
            ])]
        )

        availableCapacity = 59
        XCTAssertThrowsError(try assetStore.commit(
            occurrenceID: UUID(),
            items: [ManagedImageCaptureItem(order: 0, representations: [
                ManagedImageCaptureRepresentation(typeIdentifier: "public.png", data: Data(repeating: 8, count: 60))
            ])]
        )) { error in
            XCTAssertEqual(error as? ManagedImageStoreError, .insufficientDiskSpace)
        }
        XCTAssertEqual(try assetStore.read(first.representations[0]).count, 60)
    }

    func testStartupRemovesOwnedOrphansButPreservesUnknownFiles() throws {
        let managedRoot = directory.appendingPathComponent("ManagedImages", isDirectory: true)
        let imagesRoot = managedRoot.appendingPathComponent("images", isDirectory: true)
        try FileManager.default.createDirectory(at: imagesRoot, withIntermediateDirectories: true)

        let orphanDirectory = imagesRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: orphanDirectory, withIntermediateDirectories: true)
        try Data("orphan".utf8).write(to: orphanDirectory.appendingPathComponent("orphan.asset"))

        let unknownFile = imagesRoot.appendingPathComponent("keep-me.txt")
        try Data("unknown".utf8).write(to: unknownFile)

        let temporaryDirectory = managedRoot.appendingPathComponent(".tmp/interrupted", isDirectory: true)
        try FileManager.default.createDirectory(at: temporaryDirectory, withIntermediateDirectories: true)
        try Data("temporary".utf8).write(to: temporaryDirectory.appendingPathComponent("payload"))

        let store = try CoreDataHistoryStore(storeURL: directory.appendingPathComponent("History.sqlite"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphanDirectory.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: temporaryDirectory.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: unknownFile.path))
        store.close()
    }

    func testManagedImageCleanupRejectsSymlinkedImagesRoot() throws {
        let managedRoot = directory.appendingPathComponent("ManagedImages", isDirectory: true)
        let outsideRoot = directory.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: outsideRoot, withIntermediateDirectories: true)
        let protectedFile = outsideRoot.appendingPathComponent("protected.asset")
        try Data("protected".utf8).write(to: protectedFile)

        let assetStore = try ManagedImageAssetStore(rootURL: managedRoot)
        let imagesRoot = managedRoot.appendingPathComponent("images", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: imagesRoot, withDestinationURL: outsideRoot)

        XCTAssertThrowsError(try assetStore.removeAllOwnedAssets()) { error in
            XCTAssertEqual(error as? ManagedImageStoreError, .invalidManagedPath)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: protectedFile.path))
    }

    func testManagedImagePathsAndIntegrityFailClosed() throws {
        let assetStore = try ManagedImageAssetStore(
            rootURL: directory.appendingPathComponent("ManagedImages", isDirectory: true),
            policy: .production
        )
        let manifest = try assetStore.commit(
            occurrenceID: UUID(),
            items: [ManagedImageCaptureItem(order: 0, representations: [
                ManagedImageCaptureRepresentation(typeIdentifier: "public.png", data: Data(repeating: 3, count: 4))
            ])]
        )
        XCTAssertThrowsError(try assetStore.read(HistoryManagedImageRepresentation(
            typeIdentifier: "public.png",
            relativePath: "images/../outside",
            metadata: HistoryImageMetadata(byteCount: 4),
            sha256: manifest.representations[0].sha256
        ))) { error in
            XCTAssertEqual(error as? ManagedImageStoreError, .invalidManagedPath)
        }
        let url = directory.appendingPathComponent("ManagedImages").appendingPathComponent(manifest.representations[0].relativePath)
        try Data(repeating: 9, count: 4).write(to: url)
        XCTAssertThrowsError(try assetStore.read(manifest.representations[0])) { error in
            XCTAssertEqual(error as? ManagedImageStoreError, .corruptAsset)
        }
    }

    func testCorruptImageMetadataStaysVisibleFailsClosedAndCanBeDeleted() throws {
        let storeURL = directory.appendingPathComponent("History.sqlite")
        let store = try CoreDataHistoryStore(storeURL: storeURL)
        let service = HistoryService(store: store)
        let entry = try XCTUnwrap(try service.capture(imageItems: [
            ManagedImageCaptureItem(order: 0, representations: [
                ManagedImageCaptureRepresentation(typeIdentifier: "public.png", data: try makePNGData())
            ])
        ]))
        store.close()

        try sqliteExecute(
            database: storeURL,
            sql: "UPDATE ZHISTORYENTRY SET ZMANAGEDIMAGEMANIFEST = '{corrupt';"
        )

        let reopened = try CoreDataHistoryStore(storeURL: storeURL)
        let reopenedService = HistoryService(store: reopened)
        XCTAssertEqual(try reopenedService.entries().map(\.id), [entry.id])
        XCTAssertThrowsError(try reopenedService.pastePayload(id: entry.id)) { error in
            XCTAssertEqual(error as? ManagedImageStoreError, .corruptAsset)
        }

        try reopenedService.delete(id: entry.id)
        XCTAssertTrue(try reopenedService.entries().isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: directory.appendingPathComponent("ManagedImages/images/\(entry.id.uuidString)").path
        ))
        reopened.close()
    }

    func testExistingCapturedAtSchemaStoreMigratesWithoutDataLossAndCreatesQueryIndexes() throws {
        let storeURL = directory.appendingPathComponent("History.sqlite")
        let id = UUID()
        let activityAt = Date(timeIntervalSinceReferenceDate: 8_500_000)
        try writeLegacyCapturedAtStore(
            at: storeURL,
            id: id,
            text: "legacy occurrence",
            activityAt: activityAt
        )

        let upgradedDomainStore = try CoreDataHistoryStore(storeURL: storeURL)
        let entries = try upgradedDomainStore.fetchCurrent(since: .distantPast)

        XCTAssertEqual(entries, [HistoryEntry(id: id, text: "legacy occurrence", activityAt: activityAt)])
        XCTAssertFalse(entries[0].isFavorite)

        let exactIDPlan = try sqliteOutput(
            database: storeURL,
            sql: "EXPLAIN QUERY PLAN SELECT Z_PK FROM ZHISTORYENTRY WHERE ZID = X'00000000000000000000000000000000';"
        )
        let orderedPlan = try sqliteOutput(
            database: storeURL,
            sql: "EXPLAIN QUERY PLAN SELECT Z_PK FROM ZHISTORYENTRY ORDER BY ZCAPTUREDAT DESC, ZID DESC;"
        )
        XCTAssertTrue(exactIDPlan.contains("USING COVERING INDEX") || exactIDPlan.contains("USING INDEX"), exactIDPlan)
        XCTAssertFalse(exactIDPlan.contains("SCAN ZHISTORYENTRY"), exactIDPlan)
        XCTAssertTrue(orderedPlan.contains("USING COVERING INDEX") || orderedPlan.contains("USING INDEX"), orderedPlan)
        XCTAssertFalse(orderedPlan.contains("USE TEMP B-TREE"), orderedPlan)

        let entry = try XCTUnwrap(upgradedDomainStore.fetchEntry(id: id))
        XCTAssertEqual(entry.id, id)
        XCTAssertEqual(entry.representations.map(\.kind), [.text])
        XCTAssertEqual(entry.text, "legacy occurrence")
        XCTAssertNil(try upgradedDomainStore.pastePayload(id: id), "Plain text is pasted directly from the exact entry")
        upgradedDomainStore.close()
    }

    func testMixedPasteRejectsCorruptReferenceAndExpiryRemovesCorruptImageAssets() throws {
        let database = directory.appendingPathComponent("History.sqlite")
        let store = try makeStore()
        let entry = try store.createImageAndReference(
            imageItems: [ManagedImageCaptureItem(order: 0, representations: [
                ManagedImageCaptureRepresentation(typeIdentifier: "public.png", data: try makePNGData())
            ])],
            referenceItems: [makeURLReferenceItem(url: "https://example.com", domain: "example.com")],
            activityAt: .now
        )
        let asset = directory.appendingPathComponent("ManagedImages/images/\(entry.id.uuidString)")
        XCTAssertTrue(FileManager.default.fileExists(atPath: asset.path))
        XCTAssertEqual(try store.pastePayload(id: entry.id)?.items.first?.representations.count, 2)
        store.close()

        try sqliteExecute(database: database, sql: "UPDATE ZHISTORYENTRY SET ZREFERENCEMANIFEST = '{corrupt';")
        let mixedStore = try makeStore()
        XCTAssertThrowsError(try mixedStore.pastePayload(id: entry.id)) { error in
            XCTAssertEqual(error as? HistoryStoreError, .referenceUnavailable)
        }
        mixedStore.close()

        try sqliteExecute(database: database, sql: "UPDATE ZHISTORYENTRY SET ZMANAGEDIMAGEMANIFEST = '{corrupt';")
        let expiredStore = try makeStore()
        defer { expiredStore.close() }
        XCTAssertTrue(FileManager.default.fileExists(atPath: asset.path))
        XCTAssertTrue(try expiredStore.fetchCurrent(since: .distantFuture).isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: asset.path))
    }

    func testFailedSaveDoesNotLeakInsertionIntoNextCapture() throws {
        let store = try makeStore()
        let rejectedText = UUID().uuidString
        let observer = NotificationCenter.default.addObserver(
            forName: .NSManagedObjectContextWillSave, object: nil, queue: nil
        ) { notification in
            guard let context = notification.object as? NSManagedObjectContext else { return }
            for object in context.insertedObjects where object.entity.name == "HistoryEntry"
                && object.value(forKey: "text") as? String == rejectedText {
                object.setValue(nil, forKey: "capturedAt")
            }
        }
        XCTAssertThrowsError(try store.create(text: rejectedText, activityAt: .now)) { error in
            XCTAssertEqual((error as NSError).code, NSValidationMissingMandatoryPropertyError)
        }
        NotificationCenter.default.removeObserver(observer)
        let accepted = try store.create(text: "accepted fixture", activityAt: .now)
        store.close()

        let reopened = try makeStore()
        defer { reopened.close() }
        XCTAssertEqual(try reopened.fetchCurrent(since: .distantPast), [accepted])
    }

    func testFailedLegacyMigrationPreservesRecoverableStore() throws {
        let storeURL = directory.appendingPathComponent("History.sqlite")
        let managedRoot = directory.appendingPathComponent("ManagedImages", isDirectory: true)
        let id = UUID()
        let activityAt = Date(timeIntervalSinceReferenceDate: 8_550_000)
        try writeLegacyCapturedAtStore(
            at: storeURL,
            id: id,
            text: "legacy migration recovery",
            activityAt: activityAt
        )
        let imageStore = try ManagedImageAssetStore(rootURL: managedRoot)
        let richTextStore = try HistoryRichTextAssetStore(
            rootURL: directory.appendingPathComponent("RichText", isDirectory: true)
        )
        let originalStore = try Data(contentsOf: storeURL)

        try setPermissions(0o444, at: storeURL)
        try setPermissions(0o555, at: directory)
        defer {
            try? setPermissions(0o755, at: directory)
            try? setPermissions(0o644, at: storeURL)
        }

        XCTAssertThrowsError(try CoreDataHistoryStore(
            storeURL: storeURL, imageStore: imageStore, richTextStore: richTextStore
        )) { error in
            XCTAssertEqual((error as NSError).domain, NSCocoaErrorDomain)
            XCTAssertEqual((error as NSError).code, NSMigrationError)
        }
        XCTAssertEqual(try Data(contentsOf: storeURL), originalStore)

        try setPermissions(0o755, at: directory)
        try setPermissions(0o644, at: storeURL)
        let recoveredStore = try CoreDataHistoryStore(storeURL: storeURL)
        XCTAssertEqual(
            try recoveredStore.fetchCurrent(since: .distantPast),
            [HistoryEntry(id: id, text: "legacy migration recovery", activityAt: activityAt)]
        )
        recoveredStore.close()
    }

    func testTypedHistoryPagesUseBoundedKeysetCursorWithoutDuplicates() throws {
        let store = try makeStore()
        let clock = MutableClock(now: Date(timeIntervalSinceReferenceDate: 8_750_000))
        let service = HistoryService(store: store, clock: clock)
        var expectedIDs = Set<UUID>()
        for index in 0..<1_001 {
            expectedIDs.insert(try XCTUnwrap(service.capture(text: "page entry \(index)")).id)
        }

        var cursor: HistoryPageCursor?
        var observedIDs = [UUID]()
        var pageCount = 0
        var hasMore = true
        while hasMore {
            let page = try store.fetchPage(
                since: Date(timeIntervalSinceReferenceDate: 8_750_000 - 1),
                after: cursor,
                limit: 500
            )
            pageCount += 1
            XCTAssertLessThanOrEqual(page.descriptors.count, 500)
            observedIDs.append(contentsOf: page.descriptors.map(\.id))
            cursor = page.nextCursor
            hasMore = page.hasMore
        }

        XCTAssertEqual(pageCount, 3)
        XCTAssertEqual(observedIDs.count, expectedIDs.count)
        XCTAssertEqual(Set(observedIDs), expectedIDs)
        XCTAssertEqual(observedIDs.count, Set(observedIDs).count)
        XCTAssertNil(try store.fetchPage(
            since: Date(timeIntervalSinceReferenceDate: 8_750_000 - 1),
            after: cursor,
            limit: 500
        ).nextCursor)
        store.close()
    }

    func testDatabaseSearchPagesFullRetentionAndPreservesLocalizedText() throws {
        let store = try makeStore()
        let clock = MutableClock(now: Date(timeIntervalSinceReferenceDate: 8_900_000))
        let service = HistoryService(store: store, clock: clock)
        for index in 0..<501 {
            clock.now = Date(timeIntervalSinceReferenceDate: 8_900_000 + TimeInterval(index))
            _ = try service.capture(text: "Ä MATCH entry \(index)")
        }
        _ = try service.capture(text: "not relevant")

        let first = try store.searchPage(
            query: "ä match",
            since: Date(timeIntervalSinceReferenceDate: 8_900_000 - 1),
            after: nil,
            limit: 500
        )
        XCTAssertEqual(first.descriptors.count, 500)
        XCTAssertTrue(first.hasMore)
        XCTAssertTrue(first.descriptors.allSatisfy { $0.textPreview?.localizedCaseInsensitiveContains("ä match") == true })

        let second = try store.searchPage(
            query: "ä match",
            since: Date(timeIntervalSinceReferenceDate: 8_900_000 - 1),
            after: first.nextCursor,
            limit: 500
        )
        XCTAssertEqual(second.descriptors.count, 1)
        XCTAssertFalse(second.hasMore)
        XCTAssertEqual(Set(first.descriptors.map(\.id)).intersection(second.descriptors.map(\.id)).count, 0)
        store.close()
    }

    func testDatabaseSearchMatchesComposedAndDecomposedUnicodeText() throws {
        let store = try makeStore()
        let clock = MutableClock(now: Date(timeIntervalSinceReferenceDate: 8_950_000))
        let service = HistoryService(store: store, clock: clock)
        let decomposed = "e\u{301}clair"
        let entry = try XCTUnwrap(service.capture(text: decomposed))

        let page = try store.searchPage(
            query: "éCLAIR",
            since: Date(timeIntervalSinceReferenceDate: 8_950_000 - 1),
            after: nil,
            limit: 500
        )

        XCTAssertEqual(page.descriptors.map(\.id), [entry.id])
        store.close()
    }

    func testDatabaseSearchMatchesTheLocalizedMatcherForUnicodeFixtures() throws {
        let store = try makeStore()
        let clock = MutableClock(now: Date(timeIntervalSinceReferenceDate: 8_975_000))
        let service = HistoryService(store: store, clock: clock)
        let fixtures = ["ä", "a", "İstanbul", "istanbul", "Καφές", "καφε"]
        let entries = try fixtures.map { try XCTUnwrap(service.capture(text: $0)) }

        for query in ["ä", "a", "i", "İ", "καφε", "Καφές"] {
            let expected = entries
                .filter { $0.text.localizedCaseInsensitiveContains(query) }
                .sorted {
                    if $0.activityAt != $1.activityAt { return $0.activityAt > $1.activityAt }
                    return $0.id.uuidString > $1.id.uuidString
                }
                .map(\.id)
            let actual = try store.searchPage(
                query: query,
                since: Date(timeIntervalSinceReferenceDate: 8_975_000 - 1),
                after: nil,
                limit: 500
            ).descriptors.map(\.id)
            XCTAssertEqual(actual, expected, "query=\(query)")
        }
        store.close()
    }

    func testPagedDescriptorsHideLegacyBlankRowsAndBoundDisplayText() throws {
        let store = try makeStore()
        let clock = MutableClock(now: Date(timeIntervalSinceReferenceDate: 8_985_000))
        let service = HistoryService(store: store, clock: clock)
        _ = try store.create(text: " \n\t", activityAt: clock.now)
        let marker = "needle after the preview boundary"
        let longText = String(repeating: "🦊", count: HistoryPreview.maximumCharacters + 10) + marker
        let entry = try XCTUnwrap(service.capture(text: longText))

        let page = try store.fetchPage(
            since: Date(timeIntervalSinceReferenceDate: 8_985_000 - 1),
            after: nil,
            limit: 500
        )

        XCTAssertEqual(page.descriptors.map(\.id), [entry.id])
        XCTAssertFalse(page.descriptors[0].textPreview?.contains(marker) == true)
        XCTAssertEqual(try store.fetchEntry(id: entry.id)?.text, longText)
        store.close()
    }

    func testRetentionHidesAndPurgesBoundaryEntries() throws {
        let now = Date(timeIntervalSinceReferenceDate: 9_000_000)
        let clock = MutableClock(now: now)
        let store = try makeStore()
        let service = HistoryService(store: store, clock: clock)
        let cutoff = now.addingTimeInterval(-HistoryService.retention)

        _ = try store.create(text: "old", activityAt: cutoff.addingTimeInterval(-1))
        _ = try store.create(text: "boundary", activityAt: cutoff)
        let recent = try store.create(text: "recent", activityAt: cutoff.addingTimeInterval(1))

        XCTAssertEqual(try service.entries().map(\.id), [recent.id])
        XCTAssertEqual(try store.fetchCurrent(since: cutoff).map(\.id), [recent.id])
        store.close()
    }

    func testFavoriteOccurrenceSurvivesRetentionAndPersistsAcrossRestart() throws {
        let now = Date(timeIntervalSinceReferenceDate: 9_100_000)
        let cutoff = now.addingTimeInterval(-HistoryService.retention)
        let clock = MutableClock(now: now)
        let store = try makeStore()
        let service = HistoryService(store: store, clock: clock)
        let oldFavorite = try store.create(text: "old favorite", activityAt: cutoff.addingTimeInterval(-1))
        let oldRegular = try store.create(text: "old regular", activityAt: cutoff.addingTimeInterval(-2))
        let recent = try store.create(text: "recent", activityAt: now)

        try service.setFavorite(id: oldFavorite.id, isFavorite: true)

        XCTAssertEqual(try service.entries().map(\.id), [recent.id, oldFavorite.id])
        XCTAssertEqual(try service.entries(mode: .favorites).map(\.id), [oldFavorite.id])
        XCTAssertEqual(
            try store.fetchPage(
                since: cutoff,
                after: nil,
                limit: 500,
                favoritesOnly: true
            ).descriptors.map(\.id),
            [oldFavorite.id]
        )
        XCTAssertTrue(try service.entries().contains { $0.id == oldFavorite.id && $0.isFavorite })
        XCTAssertFalse(try service.entries().contains { $0.id == oldRegular.id })

        store.close()
        let restarted = try CoreDataHistoryStore(storeURL: directory.appendingPathComponent("History.sqlite"))
        XCTAssertEqual(try restarted.fetchEntry(id: oldFavorite.id)?.isFavorite, true)
        XCTAssertNil(try restarted.fetchEntry(id: oldRegular.id))
        restarted.close()
    }

    func testFavoriteTypedAssetsAreKeptByCleanupUntilUnfavorited() throws {
        let now = Date(timeIntervalSinceReferenceDate: 9_200_000)
        let old = now.addingTimeInterval(-HistoryService.retention - 1)
        let clock = MutableClock(now: old)
        let store = try makeStore()
        let service = HistoryService(store: store, clock: clock)
        let imageData = try makePNGData()
        let favoriteImage = try XCTUnwrap(try service.capture(imageItems: [
            ManagedImageCaptureItem(order: 0, representations: [
                ManagedImageCaptureRepresentation(typeIdentifier: "public.png", data: imageData)
            ])
        ]))
        let favoriteRich = try XCTUnwrap(try service.capture(
            text: "favorite rich",
            richTextItems: [HistoryRichTextCaptureItem(order: 0, representations: [
                HistoryRichTextCaptureRepresentation(typeIdentifier: "public.rtf", data: Data("{\\rtf1 favorite}".utf8))
            ])]
        ))
        let regularImage = try XCTUnwrap(try service.capture(imageItems: [
            ManagedImageCaptureItem(order: 0, representations: [
                ManagedImageCaptureRepresentation(typeIdentifier: "public.png", data: imageData)
            ])
        ]))
        try service.setFavorite(id: favoriteImage.id, isFavorite: true)
        try service.setFavorite(id: favoriteRich.entry.id, isFavorite: true)

        clock.now = now
        XCTAssertEqual(Set(try service.entries().map(\.id)), Set([favoriteImage.id, favoriteRich.entry.id]))
        XCTAssertNotNil(try service.thumbnailData(id: favoriteImage.id))
        XCTAssertNotNil(try service.pastePayload(id: favoriteRich.entry.id))
        XCTAssertNil(try store.fetchEntry(id: regularImage.id))

        try service.setFavorite(id: favoriteImage.id, isFavorite: false)
        _ = try service.entries()
        XCTAssertNil(try store.fetchEntry(id: favoriteImage.id))
        store.close()
    }

    func testFavoriteSearchPagesUseFavoriteEligibilityBeyondFirstPage() throws {
        let now = Date(timeIntervalSinceReferenceDate: 9_300_000)
        let clock = MutableClock(now: now)
        let store = try makeStore()
        let service = HistoryService(store: store, clock: clock)
        var ids = [UUID]()
        for index in 0..<501 {
            let entry = try store.create(text: "favorite item \(index)", activityAt: now.addingTimeInterval(-TimeInterval(index)))
            ids.append(entry.id)
            try service.setFavorite(id: entry.id, isFavorite: true)
        }

        let firstPage = try service.page(mode: .favorites)
        let secondPage = try service.page(after: firstPage.nextCursor, mode: .favorites)
        XCTAssertEqual(firstPage.descriptors.count, 500)
        XCTAssertEqual(secondPage.descriptors.count, 1)
        XCTAssertEqual(Set(firstPage.descriptors.map(\.id) + secondPage.descriptors.map(\.id)), Set(ids))
        XCTAssertTrue(firstPage.descriptors.allSatisfy(\.isFavorite))
        XCTAssertEqual(
            try service.searchPage(query: "favorite item 500", mode: .favorites).descriptors.map(\.id),
            [ids[500]]
        )
        store.close()
    }

    func testRetentionBatchDeletesLargeExpiredSetWithoutChangingRecentOrdering() throws {
        let now = Date(timeIntervalSinceReferenceDate: 9_250_000)
        let cutoff = now.addingTimeInterval(-HistoryService.retention)
        let store = try makeStore()
        for index in 0..<1_000 {
            _ = try store.create(
                text: "synthetic-expired-\(index)",
                activityAt: cutoff.addingTimeInterval(TimeInterval(-index))
            )
        }
        let first = try store.create(text: "synthetic-recent-first", activityAt: cutoff.addingTimeInterval(1))
        let second = try store.create(text: "synthetic-recent-second", activityAt: cutoff.addingTimeInterval(2))

        XCTAssertEqual(try store.fetchCurrent(since: cutoff).map(\.id), [second.id, first.id])
        XCTAssertEqual(try store.fetchCurrent(since: .distantPast).count, 2)
        store.close()
    }

    func testMarkUsedPromotesExactOccurrenceAndPersistsAcrossRestart() throws {
        let clock = MutableClock(now: Date(timeIntervalSinceReferenceDate: 9_500_000))
        let store = try makeStore()
        let service = HistoryService(store: store, clock: clock)
        let first = try XCTUnwrap(service.capture(text: "same occurrence text"))
        clock.now = clock.now.addingTimeInterval(1)
        let second = try XCTUnwrap(service.capture(text: "same occurrence text"))
        clock.now = clock.now.addingTimeInterval(1)

        try service.markUsed(id: first.id)

        let promoted = try service.entries()
        XCTAssertEqual(promoted.map(\.id), [first.id, second.id])
        XCTAssertEqual(promoted.map(\.text), ["same occurrence text", "same occurrence text"])
        XCTAssertEqual(promoted.first?.activityAt, clock.now)
        XCTAssertEqual(promoted.count, 2)

        let restarted = try CoreDataHistoryStore(storeURL: directory.appendingPathComponent("History.sqlite"))
        let afterRestart = try restarted.fetchCurrent(since: clock.now.addingTimeInterval(-HistoryService.retention))
        XCTAssertEqual(afterRestart.map(\.id), [first.id, second.id])
        XCTAssertEqual(afterRestart.first?.activityAt, clock.now)
        XCTAssertEqual(afterRestart.count, 2)
        restarted.close()
        store.close()
    }

    func testSuccessfulUseExtendsRetentionFromActivityTime() throws {
        let clock = MutableClock(now: Date(timeIntervalSinceReferenceDate: 9_750_000))
        let store = try makeStore()
        let service = HistoryService(store: store, clock: clock)
        let old = try store.create(
            text: "old occurrence",
            activityAt: clock.now.addingTimeInterval(-HistoryService.retention - 1)
        )

        try service.markUsed(id: old.id)
        XCTAssertEqual(try service.entries().map(\.id), [old.id])

        clock.now = clock.now.addingTimeInterval(HistoryService.retention)
        XCTAssertTrue(try service.entries().isEmpty)
        store.close()
    }

    func testDeleteIsDurableAfterRestart() throws {
        let clock = MutableClock(now: Date(timeIntervalSinceReferenceDate: 10_000_000))
        let store = try makeStore()
        let service = HistoryService(store: store, clock: clock)
        let entry = try XCTUnwrap(service.capture(text: "remove only this"))
        try service.delete(id: entry.id)

        let restartedAfterDelete = try CoreDataHistoryStore(storeURL: directory.appendingPathComponent("History.sqlite"))
        XCTAssertTrue(try restartedAfterDelete.fetchCurrent(since: clock.now.addingTimeInterval(-HistoryService.retention)).isEmpty)
        restartedAfterDelete.close()
        store.close()

    }

    func testClearAllDestroysManagedStoreAndPersistsAcrossRestart() throws {
        let storeURL = directory.appendingPathComponent("History.sqlite")
        try clearStoreInSeparateLifetime(at: storeURL)

        let restarted = try CoreDataHistoryStore(storeURL: storeURL)
        XCTAssertTrue(try restarted.fetchCurrent(since: Date.distantPast).isEmpty)
        restarted.close()
    }

    func testRetryingStoreRetriesATransientInitialLoadFailure() throws {
        let underlying = try makeStore()
        var attempts = 0
        let retrying = RetryingHistoryStore {
            attempts += 1
            if attempts == 1 { throw HistoryStoreError.unavailable }
            return underlying
        }

        XCTAssertThrowsError(try retrying.fetchCurrent(since: .distantPast))
        XCTAssertTrue(try retrying.fetchCurrent(since: .distantPast).isEmpty)
        XCTAssertEqual(attempts, 2)

        let initialActivity = Date(timeIntervalSinceReferenceDate: 11_000_000)
        let usedActivity = initialActivity.addingTimeInterval(1)
        let entry = try retrying.create(text: "retrying occurrence", activityAt: initialActivity)
        try retrying.markUsed(id: entry.id, activityAt: usedActivity)
        XCTAssertEqual(try retrying.fetchCurrent(since: .distantPast).first?.activityAt, usedActivity)
        underlying.close()
    }

    private func makeStore() throws -> CoreDataHistoryStore {
        try CoreDataHistoryStore(storeURL: directory.appendingPathComponent("History.sqlite"))
    }

    private func makePNGData() throws -> Data {
        try makeImageData(width: 2, height: 2, format: .png)
    }

    private func makeReferenceItem(
        url: URL,
        kind: HistoryRepresentationKind,
        order: Int
    ) -> HistoryReferenceCaptureItem {
        let name = url.lastPathComponent
        let typeIdentifier = kind == .videoReference ? "public.movie" : "public.data"
        return HistoryReferenceCaptureItem(
            order: order,
            kind: kind,
            typeIdentifier: typeIdentifier,
            url: url,
            metadata: HistoryReferenceMetadata(
                displayName: name,
                fileExtension: url.pathExtension,
                typeIdentifier: typeIdentifier,
                byteCount: nil,
                searchText: [name, url.pathExtension, typeIdentifier].joined(separator: " ")
            )
        )
    }

    private func makeImageData(
        width: Int,
        height: Int,
        format: NSBitmapImageRep.FileType
    ) throws -> Data {
        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: width,
            pixelsHigh: height,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bitmapFormat: [],
            bytesPerRow: 0,
            bitsPerPixel: 0
        ))
        return try XCTUnwrap(bitmap.representation(using: format, properties: [:]))
    }

    private func sqliteOutput(database: URL, sql: String, mode: String = "-readonly") throws -> String {
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        process.arguments = [mode, database.path, sql]
        process.standardOutput = output
        process.standardError = output
        try process.run()
        process.waitUntilExit()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        let text = String(decoding: data, as: UTF8.self)
        guard process.terminationStatus == 0 else {
            throw NSError(
                domain: "HistoryStoreTests.sqlite3",
                code: Int(process.terminationStatus),
                userInfo: [NSLocalizedDescriptionKey: text]
            )
        }
        return text
    }

    private func sqliteExecute(database: URL, sql: String) throws {
        _ = try sqliteOutput(database: database, sql: sql, mode: "-batch")
    }

    private func setPermissions(_ permissions: Int, at url: URL) throws {
        try FileManager.default.setAttributes(
            [.posixPermissions: NSNumber(value: permissions)],
            ofItemAtPath: url.path
        )
    }

    private func clearStoreInSeparateLifetime(at storeURL: URL) throws {
        let store = try CoreDataHistoryStore(storeURL: storeURL)
        let service = HistoryService(store: store)
        _ = try service.capture(text: "clear all")
        try service.clearAll()
        XCTAssertTrue(try service.entries().isEmpty)
        store.close()
    }

    private func writeLegacyCapturedAtStore(
        at storeURL: URL,
        id: UUID,
        text: String,
        activityAt: Date
    ) throws {
        let model = NSManagedObjectModel()
        let entry = NSEntityDescription()
        entry.name = "HistoryEntry"
        entry.managedObjectClassName = NSStringFromClass(NSManagedObject.self)

        let idAttribute = NSAttributeDescription()
        idAttribute.name = "id"
        idAttribute.attributeType = .UUIDAttributeType
        idAttribute.isOptional = false

        let textAttribute = NSAttributeDescription()
        textAttribute.name = "text"
        textAttribute.attributeType = .stringAttributeType
        textAttribute.isOptional = false

        let capturedAtAttribute = NSAttributeDescription()
        capturedAtAttribute.name = "capturedAt"
        capturedAtAttribute.attributeType = .dateAttributeType
        capturedAtAttribute.isOptional = false

        entry.properties = [idAttribute, textAttribute, capturedAtAttribute]
        entry.indexes = [NSFetchIndexDescription(
            name: "capturedAtIndex",
            elements: [NSFetchIndexElementDescription(property: capturedAtAttribute, collationType: .binary)]
        )]
        model.entities = [entry]

        let container = NSPersistentContainer(name: "QipliHistory", managedObjectModel: model)
        let description = NSPersistentStoreDescription(url: storeURL)
        description.type = NSSQLiteStoreType
        container.persistentStoreDescriptions = [description]
        var loadError: Error?
        container.loadPersistentStores { _, error in
            loadError = error
        }
        if let loadError { throw loadError }

        try container.viewContext.performAndWait {
            let object = NSEntityDescription.insertNewObject(forEntityName: "HistoryEntry", into: container.viewContext)
            object.setValue(id, forKey: "id")
            object.setValue(text, forKey: "text")
            object.setValue(activityAt, forKey: "capturedAt")
            try container.viewContext.save()
        }
        for persistentStore in container.persistentStoreCoordinator.persistentStores {
            try container.persistentStoreCoordinator.remove(persistentStore)
        }
    }
}

private final class MutableClock: HistoryClock {
    var now: Date

    init(now: Date) {
        self.now = now
    }
}

@MainActor
final class HistoryViewModelPagingTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: directory)
    }

    func testReloadAndLoadMoreKeepViewModelBoundedToRequestedPages() async throws {
        let store = try CoreDataHistoryStore(storeURL: directory.appendingPathComponent("History.sqlite"))
        let service = HistoryService(store: store)
        for index in 0..<501 {
            _ = try service.capture(text: "bounded entry \(index)")
        }

        let viewModel = HistoryViewModel(service: service)
        await viewModel.reload(selectFirstResult: true)
        XCTAssertEqual(viewModel.visibleEntries.count, 500)

        await viewModel.loadMore()

        XCTAssertEqual(viewModel.visibleEntries.count, 501)
        XCTAssertEqual(Set(viewModel.visibleEntries.map(\.id)).count, 501)
        store.close()
    }

    func testDatabaseSearchAndLoadMoreReachMatchesOutsideFirstPage() async throws {
        let store = try CoreDataHistoryStore(storeURL: directory.appendingPathComponent("History.sqlite"))
        let service = HistoryService(store: store)
        for index in 0..<501 {
            _ = try service.capture(text: "needle entry \(index)")
        }

        let viewModel = HistoryViewModel(service: service)
        await viewModel.reload()
        viewModel.updateQuery("needle")
        await viewModel.waitForPendingSearch()
        XCTAssertEqual(viewModel.visibleEntries.count, 500)

        await viewModel.loadMore()

        XCTAssertEqual(viewModel.visibleEntries.count, 501)
        XCTAssertTrue(viewModel.visibleEntries.allSatisfy { $0.text.contains("needle") })
        store.close()
    }

    func testRankedSearchLoadMoreKeepsCursorRankAfterDeletingVisibleEntry() async throws {
        let base = Date(timeIntervalSinceReferenceDate: 8_390_000)
        let clock = MutableClock(now: base)
        let store = try CoreDataHistoryStore(storeURL: directory.appendingPathComponent("History.sqlite"))
        let service = HistoryService(store: store, clock: clock)
        let exact = try XCTUnwrap(service.capture(referenceItems: [
            makeURLReferenceItem(url: "http://localhost/exact", domain: "localhost")
        ]))
        var typedURLIDs: [UUID] = []
        for index in 0..<500 {
            clock.now = base.addingTimeInterval(TimeInterval(index + 1))
            let entry = try XCTUnwrap(service.capture(referenceItems: [
                makeURLReferenceItem(url: "https://example.com/localhost/\(index)", domain: "example.com")
            ]))
            typedURLIDs.append(entry.id)
        }

        let viewModel = HistoryViewModel(service: service)
        await viewModel.reload()
        viewModel.updateQuery("localhost")
        await viewModel.waitForPendingSearch()
        XCTAssertEqual(viewModel.visibleEntries.count, 500)
        XCTAssertEqual(viewModel.visibleEntries.first?.id, exact.id)

        await viewModel.delete(id: typedURLIDs[250])

        let visibleIDs = viewModel.visibleEntries.map(\.id)
        XCTAssertEqual(visibleIDs.count, 500)
        XCTAssertEqual(Set(visibleIDs).count, 500)
        XCTAssertEqual(visibleIDs.filter { $0 == exact.id }.count, 1)
        XCTAssertFalse(visibleIDs.contains(typedURLIDs[250]))
        store.close()
    }

    func testReloadWhileSearchIsActiveKeepsTheSearchGeneration() async throws {
        let store = try CoreDataHistoryStore(storeURL: directory.appendingPathComponent("History.sqlite"))
        let service = HistoryService(store: store)
        for index in 0..<3 {
            _ = try service.capture(text: index == 1 ? "needle result" : "other result")
        }

        let viewModel = HistoryViewModel(service: service, searchDebounceNanoseconds: 0)
        await viewModel.reload()
        viewModel.updateQuery("needle")
        await viewModel.waitForPendingSearch()
        await viewModel.reload()

        XCTAssertEqual(viewModel.query, "needle")
        XCTAssertEqual(viewModel.visibleEntries.map(\.text), ["needle result"])
        store.close()
    }
}

private func makeURLReferenceItem(url: String, domain: String) -> HistoryReferenceCaptureItem {
    HistoryReferenceCaptureItem(
        order: 0,
        kind: .url,
        typeIdentifier: NSPasteboard.PasteboardType.URL.rawValue,
        urlString: url,
        metadata: HistoryReferenceMetadata(
            displayName: domain,
            typeIdentifier: NSPasteboard.PasteboardType.URL.rawValue,
            domain: domain,
            searchText: url
        )
    )
}
