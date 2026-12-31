import AppKit
import XCTest
import SwiftUI
@testable import Qipli

final class TopNotchHistoryShelfTests: XCTestCase {
    @MainActor
    func testPresentationResetsNativeScrollEvenWithUnchangedSnapshot() {
        let collectionView = NSCollectionView(frame: NSRect(x: 0, y: 0, width: 3_000, height: 180))
        let scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 600, height: 180))
        scrollView.documentView = collectionView
        let bridge = TopNotchHistoryInteractionBridge()
        bridge.attach(collectionView: collectionView)

        for offset in [600.0, 1_200.0] {
            scrollView.contentView.scroll(to: NSPoint(x: offset, y: 0))
            bridge.applySnapshot(entryIDs: [], selectedEntryID: nil)
            // Ordinary snapshot/thumbnail updates must preserve manual scrolling.
            XCTAssertEqual(scrollView.contentView.bounds.origin.x, offset, accuracy: 0.1)

            bridge.resetViewportToStart()
            XCTAssertEqual(scrollView.contentView.bounds.origin.x, 0, accuracy: 0.1)
        }
    }

    func testPreferredScreenUsesLiveDisplayOrCurrentFallback() {
        final class Screen {
            let id: CGDirectDisplayID?
            init(_ id: CGDirectDisplayID?) { self.id = id }
        }
        let current = Screen(1)
        let connected = Screen(2)
        let unidentified = Screen(nil)
        func resolve(_ preferred: Screen?) -> Screen? {
            TopNotchDisplaySelection.connectedScreen(
                preferred: preferred, screens: [connected, unidentified],
                displayID: { $0.id }, fallback: { current }
            )
        }

        XCTAssertTrue(resolve(nil) === current)
        XCTAssertTrue(resolve(Screen(42)) === current)
        XCTAssertTrue(resolve(Screen(2)) === connected)
        XCTAssertTrue(resolve(unidentified) === unidentified)
        XCTAssertTrue(resolve(Screen(nil)) === current)
    }

    func testCameraSafePlacementKeepsStableTopAnchorAndFitsVisibleWidth() {
        let frame = TopNotchHistoryGeometry.frame(
            screenFrame: NSRect(x: 0, y: 0, width: 1_512, height: 982),
            visibleFrame: NSRect(x: 0, y: 0, width: 1_512, height: 950),
            auxiliaryTopLeftArea: NSRect(x: 0, y: 945, width: 586, height: 37),
            auxiliaryTopRightArea: NSRect(x: 926, y: 945, width: 586, height: 37)
        )

        XCTAssertEqual(frame.maxY, 982, accuracy: 0.001)
        XCTAssertEqual(frame.midX, 756, accuracy: 0.001)
        XCTAssertLessThanOrEqual(frame.maxX, 1_512)
        XCTAssertGreaterThanOrEqual(frame.minY, 0)
    }

    func testCameraSafePlacementCentersExpandedShelfOnAuxiliaryNotchGap() {
        let frame = TopNotchHistoryGeometry.frame(
            screenFrame: NSRect(x: 1_920, y: 78, width: 1_312, height: 848),
            visibleFrame: NSRect(x: 1_920, y: 78, width: 1_312, height: 824),
            auxiliaryTopLeftArea: NSRect(x: 1_920, y: 902, width: 586, height: 24),
            auxiliaryTopRightArea: NSRect(x: 2_646, y: 902, width: 586, height: 24)
        )

        XCTAssertEqual(frame.maxY, 926, accuracy: 0.001)
        XCTAssertEqual(frame.midX, 2_576, accuracy: 0.001)
    }

    func testCompactCameraGeometryUsesContinuousBandWithCameraSafeContent() {
        let screenFrame = NSRect(x: 0, y: 0, width: 1_512, height: 982)
        let left = NSRect(x: 0, y: 945, width: 586, height: 37)
        let right = NSRect(x: 926, y: 945, width: 586, height: 37)
        let geometry = PasteStackCompactGeometry.make(
            screenFrame: screenFrame,
            visibleFrame: NSRect(x: 0, y: 0, width: 1_512, height: 950),
            safeAreaInsets: NSEdgeInsets(top: 37, left: 0, bottom: 0, right: 0),
            auxiliaryTopLeftArea: left,
            auxiliaryTopRightArea: right
        )

        XCTAssertTrue(geometry.isNotched)
        XCTAssertLessThanOrEqual(geometry.leftContentRect.maxX, left.maxX - 8)
        XCTAssertGreaterThanOrEqual(geometry.rightContentRect.minX, right.minX + 8)
        XCTAssertEqual(geometry.panelFrame.maxY, screenFrame.maxY, accuracy: 0.001)
        XCTAssertEqual(geometry.panelFrame.height, 37, accuracy: 0.001)
        XCTAssertEqual(geometry.panelFrame.width, 468, accuracy: 0.001)
        XCTAssertEqual(geometry.panelFrame.midX, screenFrame.midX, accuracy: 0.001)
        XCTAssertTrue(geometry.panelFrame.contains(geometry.leftContentRect))
        XCTAssertTrue(geometry.panelFrame.contains(geometry.rightContentRect))
        let localPanelBounds = NSRect(origin: .zero, size: geometry.panelFrame.size)
        XCTAssertTrue(geometry.localInteractiveRegions.allSatisfy {
            localPanelBounds.contains($0)
        })
        XCTAssertEqual(geometry.localInteractiveRegions, [localPanelBounds])
    }

    func testCompactNotchlessGeometryUsesCenteredSingleBand() {
        let geometry = PasteStackCompactGeometry.make(
            screenFrame: NSRect(x: 100, y: 40, width: 1_000, height: 800),
            visibleFrame: NSRect(x: 100, y: 40, width: 1_000, height: 760),
            safeAreaInsets: NSEdgeInsets()
        )

        XCTAssertFalse(geometry.isNotched)
        XCTAssertEqual(geometry.panelFrame.midX, 600, accuracy: 0.001)
        XCTAssertEqual(geometry.panelFrame.maxY, 840, accuracy: 0.001)
        XCTAssertEqual(geometry.localInteractiveRegions, [CGRect(origin: .zero, size: geometry.panelFrame.size)])
        XCTAssertTrue(geometry.panelFrame.contains(geometry.leftContentRect))
        XCTAssertTrue(geometry.panelFrame.contains(geometry.rightContentRect))
    }

    func testFinderCutFilenameRowExtendsBelowBandWithoutMovingCameraSafeContent() {
        for notched in [false, true] {
            let band = PasteStackCompactGeometry.make(
                screenFrame: NSRect(x: 100, y: 40, width: 1_512, height: 982),
                visibleFrame: NSRect(x: 100, y: 40, width: 1_512, height: 945),
                safeAreaInsets: NSEdgeInsets(top: notched ? 37 : 0, left: 0, bottom: 0, right: 0),
                auxiliaryTopLeftArea: notched ? NSRect(x: 100, y: 985, width: 586, height: 37) : nil,
                auxiliaryTopRightArea: notched ? NSRect(x: 1_026, y: 985, width: 586, height: 37) : nil
            )
            let cut = band.addingFinderCutFilenameRow()
            XCTAssertEqual(cut.panelFrame.maxY, band.panelFrame.maxY)
            XCTAssertEqual(cut.panelFrame.width, band.panelFrame.width)
            XCTAssertEqual(cut.panelFrame.height, band.panelFrame.height + 28)
            XCTAssertEqual(cut.leftContentRect, band.leftContentRect)
            XCTAssertEqual(cut.rightContentRect, band.rightContentRect)
            XCTAssertGreaterThanOrEqual(cut.localLeftContentRect.minY, 28)
            XCTAssertGreaterThanOrEqual(cut.localRightContentRect.minY, 28)
            XCTAssertEqual(cut.localInteractiveRegions, [CGRect(origin: .zero, size: cut.panelFrame.size)])
        }
    }

    @MainActor
    func testCompactPointerReentryReversesCollapseWithoutReturningToCompact() {
        let model = PasteStackPresentationModel()
        var preservesCurrentAlpha = false
        model.onIntent = { intent in
            if case let .expand(_, preservesCurrentAlpha: preserves) = intent {
                preservesCurrentAlpha = preserves
            }
        }
        let geometry = PasteStackCompactGeometry.make(
            screenFrame: NSRect(x: 0, y: 0, width: 1_000, height: 800),
            visibleFrame: NSRect(x: 0, y: 0, width: 1_000, height: 760),
            safeAreaInsets: NSEdgeInsets()
        )
        model.beginSession(geometry: geometry)
        model.requestExpand(source: .click)
        let expansionToken = model.generation
        model.finishExpansion(token: expansionToken)
        model.requestCollapse()
        XCTAssertEqual(model.state, .collapsing)

        model.pointerEntered()

        XCTAssertEqual(model.state, .expanding)
        XCTAssertNotEqual(model.generation, expansionToken)
        XCTAssertTrue(preservesCurrentAlpha)
    }

    @MainActor
    func testGeometryChangeReconcilesEveryActivePresentationTransition() {
        let model = PasteStackPresentationModel()
        let firstGeometry = PasteStackCompactGeometry.make(
            screenFrame: NSRect(x: 0, y: 0, width: 1_000, height: 800),
            visibleFrame: NSRect(x: 0, y: 0, width: 1_000, height: 760),
            safeAreaInsets: NSEdgeInsets()
        )
        let secondGeometry = PasteStackCompactGeometry.make(
            screenFrame: NSRect(x: 1_000, y: 0, width: 1_000, height: 800),
            visibleFrame: NSRect(x: 1_000, y: 0, width: 1_000, height: 760),
            safeAreaInsets: NSEdgeInsets()
        )
        let thirdGeometry = PasteStackCompactGeometry.make(
            screenFrame: NSRect(x: -1_000, y: 0, width: 1_000, height: 800),
            visibleFrame: NSRect(x: -1_000, y: 0, width: 1_000, height: 760),
            safeAreaInsets: NSEdgeInsets()
        )
        let fourthGeometry = PasteStackCompactGeometry.make(
            screenFrame: NSRect(x: 2_000, y: 0, width: 1_000, height: 800),
            visibleFrame: NSRect(x: 2_000, y: 0, width: 1_000, height: 760),
            safeAreaInsets: NSEdgeInsets()
        )
        model.beginSession(geometry: firstGeometry)

        model.requestExpand(source: .click)
        let staleExpansionToken = model.generation
        model.updateGeometry(secondGeometry)
        XCTAssertEqual(model.state, .expanding)
        XCTAssertNotEqual(model.generation, staleExpansionToken)
        model.finishExpansion(token: model.generation)
        XCTAssertEqual(model.state, .expanded)

        model.requestCollapse()
        let staleCollapseToken = model.generation
        model.updateGeometry(thirdGeometry)
        XCTAssertEqual(model.state, .compact)
        XCTAssertNotEqual(model.generation, staleCollapseToken)
        model.finishCollapse(token: staleCollapseToken)
        XCTAssertEqual(model.state, .compact)

        model.requestDismissal()
        let staleDismissalToken = model.generation
        model.updateGeometry(fourthGeometry)
        XCTAssertEqual(model.state, .dismissing)
        XCTAssertNotEqual(model.generation, staleDismissalToken)
        model.finishDismissal(token: model.generation)
        XCTAssertEqual(model.state, .hidden)
    }

    @MainActor
    func testCompactGeometryChangeCancelsPendingHoverAndRequiresFreshEntry() async {
        let model = PasteStackPresentationModel()
        let initialGeometry = PasteStackCompactGeometry.make(
            screenFrame: NSRect(x: 0, y: 0, width: 1_000, height: 800),
            visibleFrame: NSRect(x: 0, y: 0, width: 1_000, height: 760),
            safeAreaInsets: NSEdgeInsets()
        )
        let changedGeometry = PasteStackCompactGeometry.make(
            screenFrame: NSRect(x: 1_000, y: 0, width: 1_000, height: 800),
            visibleFrame: NSRect(x: 1_000, y: 0, width: 1_000, height: 760),
            safeAreaInsets: NSEdgeInsets()
        )
        model.beginSession(geometry: initialGeometry)
        model.pointerEntered()
        model.updateGeometry(changedGeometry)

        await drainPresentationWork()

        XCTAssertEqual(model.state, .compact)
        model.pointerEntered()
        await drainPresentationWork()
        XCTAssertEqual(model.state, .expanding)
        model.finishExpansion(token: model.generation)
        XCTAssertEqual(model.state, .expanded)
    }

    @MainActor
    func testMouseInteractionHoldPreventsCollapseUntilRelease() async {
        let model = PasteStackPresentationModel()
        let geometry = PasteStackCompactGeometry.make(
            screenFrame: NSRect(x: 0, y: 0, width: 1_000, height: 800),
            visibleFrame: NSRect(x: 0, y: 0, width: 1_000, height: 760),
            safeAreaInsets: NSEdgeInsets()
        )
        model.beginSession(geometry: geometry)
        model.requestExpand(source: .click)
        let expansionToken = model.generation
        model.finishExpansion(token: expansionToken)
        model.beginInteractionHold()
        model.pointerExited()
        model.requestCollapse()
        await drainPresentationWork()
        XCTAssertEqual(model.state, .expanded)

        model.endInteractionHold()

        await drainPresentationWork()
        XCTAssertEqual(model.state, .collapsing)
        model.finishCollapse(token: model.generation)
        XCTAssertEqual(model.state, .compact)
    }

    private func drainPresentationWork() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    func testNotchlessPlacementAnchorsToPhysicalScreenTop() {
        let frame = TopNotchHistoryGeometry.frame(
            screenFrame: NSRect(x: 100, y: 40, width: 1_000, height: 800),
            visibleFrame: NSRect(x: 100, y: 40, width: 1_000, height: 760)
        )

        XCTAssertEqual(frame.maxY, 840, accuracy: 0.001)
        XCTAssertGreaterThanOrEqual(frame.minY, 40)
        XCTAssertGreaterThanOrEqual(frame.minX, 100)
        XCTAssertLessThanOrEqual(frame.maxX, 1_100)
    }

    func testNarrowDisplayClampsPanelWithoutHardcodedNotchDimensions() {
        let frame = TopNotchHistoryGeometry.frame(
            screenFrame: NSRect(x: -200, y: 0, width: 400, height: 300),
            visibleFrame: NSRect(x: -200, y: 0, width: 400, height: 280),
            panelSize: NSSize(width: 960, height: 276)
        )

        XCTAssertEqual(frame.width, 400, accuracy: 0.001)
        XCTAssertLessThanOrEqual(frame.maxX, 200)
        XCTAssertGreaterThanOrEqual(frame.minX, -200)
        XCTAssertGreaterThanOrEqual(frame.minY, 0)
    }

    func testNotchlessCollapsedFrameStartsInvisibleAtTopCenter() {
        let expanded = NSRect(x: 100, y: 400, width: 800, height: 276)
        let collapsed = TopNotchHistoryGeometry.collapsedFrame(from: expanded)

        XCTAssertEqual(collapsed.maxY, expanded.maxY, accuracy: 0.001)
        XCTAssertEqual(collapsed.midX, expanded.midX, accuracy: 0.001)
        XCTAssertEqual(collapsed.width, 160, accuracy: 0.001)
        XCTAssertEqual(collapsed.height, 1, accuracy: 0.001)
    }

    func testCameraCollapsedFrameHidesInsideNotchGapAndSafeAreaBand() {
        let expanded = NSRect(x: 276, y: 669, width: 960, height: 313)
        let auxiliaryTopLeftArea = NSRect(x: 0, y: 945, width: 586, height: 37)
        let auxiliaryTopRightArea = NSRect(x: 926, y: 945, width: 586, height: 37)
        let collapsed = TopNotchHistoryGeometry.collapsedFrame(
            from: expanded,
            safeAreaInsets: NSEdgeInsets(top: 37, left: 0, bottom: 0, right: 0),
            auxiliaryTopLeftArea: auxiliaryTopLeftArea,
            auxiliaryTopRightArea: auxiliaryTopRightArea
        )

        XCTAssertEqual(collapsed.maxY, expanded.maxY, accuracy: 0.001)
        XCTAssertEqual(collapsed.midX, expanded.midX, accuracy: 0.001)
        XCTAssertEqual(collapsed.minX, auxiliaryTopLeftArea.maxX, accuracy: 0.001)
        XCTAssertEqual(collapsed.maxX, auxiliaryTopRightArea.minX, accuracy: 0.001)
        XCTAssertEqual(collapsed.width, 340, accuracy: 0.001)
        XCTAssertEqual(collapsed.height, 37, accuracy: 0.001)
    }

    func testSurfaceBottomCornersContinueInwardFromSideWalls() {
        let bounds = CGRect(x: 0, y: 0, width: 960, height: 313)
        let path = TopNotchHistorySurfaceView.surfacePath(in: bounds)

        XCTAssertFalse(path.contains(CGPoint(x: 40, y: 312)))
        XCTAssertTrue(path.contains(CGPoint(x: 72, y: 312)))
        XCTAssertFalse(path.contains(CGPoint(x: 920, y: 312)))
        XCTAssertTrue(path.contains(CGPoint(x: 888, y: 312)))
    }

    func testCompactSurfacePathStaysCenteredInsideExpandedLayout() {
        let compactRect = CGRect(x: 370, y: 0, width: 340, height: 37)
        let path = TopNotchHistorySurfaceView.surfacePath(in: compactRect)

        XCTAssertFalse(path.contains(CGPoint(x: 369, y: 1)))
        XCTAssertTrue(path.contains(CGPoint(x: 540, y: 20)))
        XCTAssertFalse(path.contains(CGPoint(x: 711, y: 1)))
    }

    func testRevealAnimationStartsFromPreparedCompactMaskInsteadOfStalePresentationPath() {
        let bounds = CGRect(x: 0, y: 0, width: 960, height: 313)
        let compactRect = CGRect(x: 310, y: 0, width: 340, height: 37)
        let compactPath = TopNotchHistorySurfaceView.surfacePath(in: compactRect)
        let staleExpandedPath = TopNotchHistorySurfaceView.surfacePath(in: bounds)

        let startPath = TopNotchHistorySurfaceView.animationStartPath(
            modelPath: compactPath,
            presentationPath: staleExpandedPath,
            startsFromPresentation: false
        )

        XCTAssertEqual(startPath.boundingBoxOfPath, compactRect)
    }

    func testContentInsetClearsConcaveTopCorner() {
        XCTAssertGreaterThan(
            TopNotchHistoryGeometry.contentHorizontalInset,
            TopNotchHistoryGeometry.topCornerRadius
        )
        XCTAssertEqual(TopNotchHistoryGeometry.contentHorizontalInset - TopNotchHistoryGeometry.topCornerRadius, 14, accuracy: 0.001)
    }

    func testPresentationStateMachineHandlesShowDismissAndInterruption() {
        var state = TopNotchPresentationState.hidden
        state = TopNotchPresentationStateMachine.transition(state, event: .show)
        XCTAssertEqual(state, .appearing)
        state = TopNotchPresentationStateMachine.transition(state, event: .appearanceFinished)
        XCTAssertEqual(state, .visible)
        state = TopNotchPresentationStateMachine.transition(state, event: .dismiss)
        XCTAssertEqual(state, .dismissing)
        state = TopNotchPresentationStateMachine.transition(state, event: .show)
        XCTAssertEqual(state, .appearing)
    }

    @MainActor
    func testPasteStackPresentationKeepsAccessibilityExpansionUntilExplicitCollapse() {
        let geometry = PasteStackCompactGeometry.make(
            screenFrame: NSRect(x: 0, y: 0, width: 1_512, height: 982),
            visibleFrame: NSRect(x: 0, y: 0, width: 1_512, height: 950),
            safeAreaInsets: NSEdgeInsets(top: 37, left: 0, bottom: 0, right: 0),
            auxiliaryTopLeftArea: NSRect(x: 0, y: 945, width: 586, height: 37),
            auxiliaryTopRightArea: NSRect(x: 926, y: 945, width: 586, height: 37)
        )
        let model = PasteStackPresentationModel()
        model.beginSession(geometry: geometry)
        XCTAssertEqual(model.state, .compact)

        model.requestExpand(source: .accessibility)
        let expansionToken = model.generation
        XCTAssertEqual(model.state, .expanding)
        model.finishExpansion(token: expansionToken)
        XCTAssertEqual(model.state, .expanded)

        model.pointerExited()
        model.requestCollapse()
        XCTAssertEqual(model.state, .expanded)

        model.requestExplicitCollapse()
        XCTAssertEqual(model.state, .collapsing)
        model.finishCollapse(token: model.generation)
        XCTAssertEqual(model.state, .compact)
    }

    func testCardDescriptorUsesBoundedTypeAwareMetadata() {
        let entry = HistoryEntry(
            id: UUID(),
            text: String(repeating: "x", count: 500),
            activityAt: Date(),
            representations: [HistoryRepresentationDescriptor(kind: .text, typeIdentifier: "public.utf8-plain-text")],
            isFavorite: true
        )

        let descriptor = TopNotchHistoryCardDescriptor.make(
            descriptor: HistoryDisplayMetadata(entry: entry).descriptor(id: entry.id, activityAt: entry.activityAt)
        )

        XCTAssertEqual(descriptor.kind, .text)
        XCTAssertTrue(descriptor.isFavorite)
        XCTAssertEqual(descriptor.detail.count, HistoryPreview.maximumCharacters + 1)
        XCTAssertTrue(descriptor.detail.hasSuffix("…"))
    }

    func testCardDescriptorSurfacesUnavailableReferenceState() {
        let descriptor = HistoryOccurrenceDescriptor(
            id: UUID(),
            activityAt: Date(),
            textPreview: nil,
            representations: [HistoryRepresentationDescriptor(
                kind: .fileReference,
                typeIdentifier: "public.file-url"
            )],
            referenceMetadata: [HistoryReferenceMetadata(
                displayName: "report.pdf",
                typeIdentifier: "com.adobe.pdf",
                searchText: "report.pdf",
                availability: .unavailable
            )]
        )

        let card = TopNotchHistoryCardDescriptor.make(descriptor: descriptor)

        XCTAssertEqual(card.detail, "Unavailable: report.pdf")
        XCTAssertTrue(card.accessibilityLabel.contains("Unavailable"))
    }

    func testCardTextLayoutWrapsAndTruncatesOnlyTheLastVisibleLine() throws {
        let label = NSTextField(wrappingLabelWithString: "")

        TopNotchHistoryCardTextLayout.configure(label)

        let cell = try XCTUnwrap(label.cell as? NSTextFieldCell)
        XCTAssertEqual(label.maximumNumberOfLines, 5)
        XCTAssertEqual(label.lineBreakMode, .byWordWrapping)
        XCTAssertTrue(cell.wraps)
        XCTAssertTrue(cell.truncatesLastVisibleLine)
    }

    func testImageScrimFadesFromTransparentTopToReadableBottom() throws {
        let scrim = TopNotchHistoryImageScrimView(
            frame: NSRect(x: 0, y: 0, width: 220, height: 66)
        )
        scrim.layoutSubtreeIfNeeded()

        let colors = try XCTUnwrap(scrim.gradientLayer.colors as? [CGColor])
        let topColor = try XCTUnwrap(colors.first)
        let bottomColor = try XCTUnwrap(colors.last)
        XCTAssertTrue(scrim.isFlipped)
        XCTAssertEqual(scrim.gradientLayer.startPoint, CGPoint(x: 0.5, y: 0))
        XCTAssertEqual(scrim.gradientLayer.endPoint, CGPoint(x: 0.5, y: 1))
        XCTAssertEqual(scrim.gradientLayer.locations, [0, 0.55, 1])
        XCTAssertEqual(topColor.alpha, 0, accuracy: 0.001)
        XCTAssertEqual(bottomColor.alpha, 0.68, accuracy: 0.001)
        XCTAssertEqual(scrim.gradientLayer.frame, scrim.bounds)
    }

    func testHistorySearchRankKeepsTypedURLAheadOfIncidentalText() {
        let oldURL = HistoryEntry(
            id: UUID(),
            text: "http://localhost/old",
            activityAt: Date(timeIntervalSinceReferenceDate: 1),
            representations: [HistoryRepresentationDescriptor(kind: .url, typeIdentifier: "public.url")],
            referenceMetadata: [HistoryReferenceMetadata(
                displayName: "localhost",
                typeIdentifier: "public.url",
                domain: "localhost",
                searchText: "http://localhost/old"
            )]
        )
        let text = HistoryEntry(id: UUID(), text: "new localhost note", activityAt: Date(timeIntervalSinceReferenceDate: 2))

        XCTAssertEqual(HistorySearchRank.classify(entry: oldURL, query: "localhost"), .exactOrPrefixURL)
        XCTAssertEqual(HistorySearchRank.classify(entry: text, query: "localhost"), .otherMatch)
    }

    func testCollectionReconcilerSeparatesSnapshotSelectionAndThumbnailUpdates() {
        let firstID = UUID()
        let secondID = UUID()
        let unchanged = TopNotchHistoryCollectionReconciler.plan(
            force: false,
            lastIDs: [firstID, secondID],
            ids: [firstID, secondID],
            thumbnailUpdateRevisionsByEntryID: [:],
            lastThumbnailUpdateRevisionsByEntryID: [:],
            visibleEntryIDs: [firstID, secondID]
        )
        XCTAssertEqual(
            unchanged,
            TopNotchHistoryCollectionApplyPlan(reloadData: false, thumbnailEntryIDs: [])
        )

        let targeted = TopNotchHistoryCollectionReconciler.plan(
            force: false,
            lastIDs: [firstID, secondID],
            ids: [firstID, secondID],
            thumbnailUpdateRevisionsByEntryID: [secondID: 3],
            lastThumbnailUpdateRevisionsByEntryID: [secondID: 2],
            visibleEntryIDs: [firstID, secondID]
        )
        XCTAssertEqual(
            targeted,
            TopNotchHistoryCollectionApplyPlan(reloadData: false, thumbnailEntryIDs: [secondID])
        )

        XCTAssertEqual(
            TopNotchHistoryCollectionReconciler.plan(
                force: false,
                lastIDs: [firstID, secondID],
                ids: [firstID, secondID],
                thumbnailUpdateRevisionsByEntryID: [secondID: 4],
                lastThumbnailUpdateRevisionsByEntryID: [secondID: 3],
                visibleEntryIDs: [firstID]
            ),
            TopNotchHistoryCollectionApplyPlan(reloadData: false, thumbnailEntryIDs: [])
        )
    }

    func testCollectionReconcilerUpdatesFavoriteCardWithoutReloadingAllCards() {
        let id = UUID()
        let base = TopNotchHistoryCardDescriptor(
            id: id,
            isFavorite: false,
            kind: .text,
            title: "Text",
            detail: "favorite fixture",
            accessibilityLabel: "Text: favorite fixture"
        )
        let favorite = TopNotchHistoryCardDescriptor(
            id: id,
            isFavorite: true,
            kind: .text,
            title: "Text",
            detail: "favorite fixture",
            accessibilityLabel: "Text: favorite fixture"
        )

        let plan = TopNotchHistoryCollectionReconciler.plan(
            force: false,
            lastIDs: [id],
            ids: [id],
            thumbnailUpdateRevisionsByEntryID: [:],
            lastThumbnailUpdateRevisionsByEntryID: [:],
            visibleEntryIDs: [id],
            lastCards: [base],
            cards: [favorite]
        )

        XCTAssertFalse(plan.reloadData)
        XCTAssertEqual(plan.cardEntryIDs, [id])
    }

    func testCollectionSelectionReconcilerIsNoOpForAlreadyAppliedSelection() {
        let selected = IndexPath(item: 1, section: 0)
        XCTAssertFalse(TopNotchHistoryCollectionReconciler.selectionNeedsUpdate(
            current: [selected],
            target: selected
        ))
        XCTAssertTrue(TopNotchHistoryCollectionReconciler.selectionNeedsUpdate(
            current: [selected],
            target: IndexPath(item: 0, section: 0)
        ))
        XCTAssertTrue(TopNotchHistoryCollectionReconciler.selectionNeedsUpdate(
            current: [selected],
            target: nil
        ))
    }

    func testDeleteAdmissionRequiresExactShiftBackspaceInFocusedHistorySearchWithSelection() {
        let id = UUID()
        func admitted(
            _ selection: UUID?, key: HistoryDeletePhysicalKey = .backspace, shiftOnly: Bool = true,
            isRepeat: Bool = false, inHistory: Bool = true, focused: Bool = true
        ) -> UUID? {
            HistoryDeleteKeyAdmission.selectedEntryID(
                for: HistoryDeleteKeyEvent(key: key, hasOnlyShiftModifier: shiftOnly, isRepeat: isRepeat),
                isEventInHistoryWindow: inHistory, isSearchFocused: focused, selectedEntryID: selection
            )
        }

        XCTAssertEqual(admitted(id), id)
        XCTAssertNil(admitted(nil))
        XCTAssertNil(admitted(id, key: .forwardDelete))
        XCTAssertNil(admitted(id, key: .other))
        XCTAssertNil(admitted(id, shiftOnly: false))
        XCTAssertNil(admitted(id, isRepeat: true))
        XCTAssertNil(admitted(id, inHistory: false))
        XCTAssertNil(admitted(id, focused: false))
    }
}

@MainActor
final class LayoutCorrectionNoticeTests: XCTestCase {
    func testNewErrorSurvivesOldTimerAndAnimationCompletion() {
        let model = LayoutCorrectionNoticeModel()
        var expired: [Int] = []
        model.onDismiss = { expired.append($0) }
        XCTAssertTrue(model.show(.failed("The focused text field is unavailable.")))
        let first = model.generation
        model.expire(token: first)
        XCTAssertEqual(expired, [first])
        XCTAssertTrue(model.show(.denied("Another Qipli input action is active.")))
        let second = model.generation
        model.finishDismissal(token: first)
        model.expire(token: first)
        XCTAssertNotNil(model.message)
        XCTAssertFalse(model.isDismissing)
        model.expire(token: second)
        XCTAssertEqual(expired, [first, second])
        model.finishDismissal(token: second)
        XCTAssertNil(model.message)
    }

    func testNoticeTimerRequestsDismissalAfterThreeSeconds() async {
        let model = LayoutCorrectionNoticeModel()
        let start = DispatchTime.now().uptimeNanoseconds
        let done = expectation(description: "notice expired")
        model.onDismiss = { token in
            XCTAssertEqual(token, model.generation)
            XCTAssertGreaterThanOrEqual(DispatchTime.now().uptimeNanoseconds - start, 3_000_000_000)
            done.fulfill()
        }
        model.show(.failed("The focused text field is unavailable."))
        await fulfillment(of: [done], timeout: 5)
        XCTAssertTrue(model.isDismissing)
        model.close()
    }

    func testSuccessDoesNotOpenNoticeAndCloseInvalidatesTimer() {
        let model = LayoutCorrectionNoticeModel()
        XCTAssertFalse(model.show(.completed(sourceID: "fixture")))
        XCTAssertNil(model.message)
        model.show(.failed("The text field did not respond in time."))
        let token = model.generation
        model.close()
        model.expire(token: token)
        XCTAssertNil(model.message)
        XCTAssertFalse(model.isDismissing)
    }

    func testNoticeRendersWithLongestFixedMessage() throws {
        let model = LayoutCorrectionNoticeModel()
        model.show(.failed("Text corrected, but the input context changed before layout switching."))
        model.setGeometry(width: 440, topInset: 32)
        let view = NSHostingView(rootView: LayoutCorrectionNoticeView(model: model))
        view.frame = NSRect(x: 0, y: 0, width: 440, height: 108)
        let window = NSWindow(contentRect: view.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.backgroundColor = .black
        window.contentView = view
        view.layoutSubtreeIfNeeded()
        XCTAssertEqual(view.bounds.size, NSSize(width: 440, height: 108))
        XCTAssertLessThanOrEqual(view.fittingSize.height, 108)
        if let path = ProcessInfo.processInfo.environment["QIPLI_NOTICE_PREVIEW_PATH"],
           let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
            view.cacheDisplay(in: view.bounds, to: bitmap)
            try bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
        }
        model.close()
        window.close()
    }

    func testRealCardMouseUpPreservesShiftThroughCallback() throws {
        let item = TopNotchHistoryCollectionItem()
        _ = item.view
        var modes: [HistoryPasteMode] = []
        item.configure(card: TopNotchHistoryCardDescriptor(id: UUID(), isFavorite: false,
            kind: .text, title: "Text", detail: "synthetic fixture", accessibilityLabel: "Text"),
            thumbnailData: nil, isSelected: true, requestThumbnail: {},
            doubleClick: { modes.append($0) }, toggleFavorite: { _ in })
        for (count, flags) in [(1, NSEvent.ModifierFlags.shift), (2, .shift), (2, [])] {
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseUp, location: .zero,
                modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
                eventNumber: 1, clickCount: count, pressure: 0))
            item.view.mouseUp(with: event)
        }
        XCTAssertEqual(modes, [.plainText, .rich])
    }

    func testShiftMousePasteSelectsPlainText() {
        XCTAssertEqual(HistoryCardPasteAdmission.mode(for: .shift), .plainText)
        XCTAssertEqual(HistoryCardPasteAdmission.mode(for: [.shift, .capsLock]), .plainText)
        XCTAssertEqual(HistoryCardPasteAdmission.mode(for: []), .rich)
        XCTAssertEqual(HistoryCardPasteAdmission.mode(for: .capsLock), .rich)
    }
}

@MainActor
final class PanelEdgePresentationTests: XCTestCase {
    func testStackDragMovesExactOccurrenceOnEachAxisUntilTraversalStarts() throws {
        let session = StackSession(captureAfterChangeCount: 0)
        let ids = (0..<3).map { _ in
            session.append(historyEntry: HistoryEntry(id: UUID(), text: "duplicate", activityAt: Date())).id
        }
        let executor = PasteStackPanelIntentExecutor(
            occurrences: { session.occurrences },
            canAdjustTraversal: { session.canAdjustTraversal },
            setTraversalDirection: session.setTraversalDirection,
            reorder: session.reorder,
            schedule: { $0() }
        )
        let horizontal = try XCTUnwrap(PasteStackOrdering.drag(
            from: 0, translation: CGSize(width: 460, height: 10), isVertical: false
        ))
        executor.execute(horizontal)
        XCTAssertEqual(session.occurrences.map(\.id), [ids[1], ids[2], ids[0]])
        let vertical = try XCTUnwrap(PasteStackOrdering.drag(
            from: 2, translation: CGSize(width: 10, height: -330), isVertical: true
        ))
        executor.execute(vertical)
        XCTAssertEqual(session.occurrences.map(\.id), ids)
        XCTAssertNil(PasteStackOrdering.drag(from: 1, translation: CGSize(width: 10, height: 200), isVertical: false))

        XCTAssertTrue(session.markTraversalStarted())
        executor.execute(horizontal)
        XCTAssertEqual(session.occurrences.map(\.id), ids)
    }

    func testHorizontalStackDirectionAndMoveActionsMatchTheArrows() {
        let direct = PasteStackDirectionToggleConfiguration.resolve(direction: .direct, isVertical: false)
        XCTAssertEqual(direct.iconSystemName, "arrow.right")
        XCTAssertEqual(direct.accessibilityValue, "Left to right")
        XCTAssertEqual(direct.accessibilityHint, "Switches to right to left")
        let reverse = PasteStackDirectionToggleConfiguration.resolve(direction: direct.nextDirection, isVertical: false)
        XCTAssertEqual(reverse.iconSystemName, "arrow.left")
        XCTAssertEqual(reverse.accessibilityValue, "Right to left")
        XCTAssertEqual(reverse.accessibilityHint, "Switches to left to right")
        XCTAssertEqual(PasteStackPanelAccessibility.moveActionLabel(direction: .up, isVertical: false), "Move Left")
        XCTAssertEqual(PasteStackPanelAccessibility.moveActionLabel(direction: .down, isVertical: false), "Move Right")
    }

    func testSharedPreferenceDefaultsPersistsAndRecoversUnknownValue() throws {
        let suite = "Qipli.PanelEdgeTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = PanelPreferences(defaults: defaults)
        XCTAssertEqual(preferences.edge, .top)
        for edge in PanelEdge.allCases {
            preferences.setEdge(edge)
            XCTAssertEqual(PanelPreferences(defaults: defaults).edge, edge)
        }
        defaults.set("future-edge", forKey: PanelPreferences.edgeKey)
        XCTAssertEqual(PanelPreferences(defaults: defaults).edge, .top)
    }

    func testPanelsMeetPhysicalEdgeWhileControlsClearDockAndContainCompactEndpoint() {
        // Dock on either side/bottom, a secondary display with negative origin,
        // and a small display. The available frame is supplied by NSScreen.
        let frames = [
            (NSRect(x: 0, y: 0, width: 1512, height: 982), NSRect(x: 80, y: 0, width: 1432, height: 945)),
            (NSRect(x: 0, y: 0, width: 1512, height: 982), NSRect(x: 0, y: 0, width: 1432, height: 945)),
            (NSRect(x: 0, y: 0, width: 1512, height: 982), NSRect(x: 0, y: 80, width: 1512, height: 865)),
            (NSRect(x: -1920, y: -200, width: 1920, height: 1080), NSRect(x: -1920, y: -200, width: 1920, height: 1056)),
            (NSRect(x: 100, y: 50, width: 480, height: 384), NSRect(x: 100, y: 50, width: 480, height: 360))
        ]
        for edge in [PanelEdge.left, .right, .bottom] {
            for (screen, frame) in frames {
                for stack in [false, true] {
                    let expanded = PanelEdgeGeometry.expandedFrame(edge: edge, screenFrame: screen, visibleFrame: frame, isStack: stack)
                    let compact = PanelEdgeGeometry.compactGeometry(edge: edge, screenFrame: screen, visibleFrame: frame)
                    XCTAssertTrue(screen.contains(expanded), "\(edge)")
                    for attached in [expanded, compact.panelFrame] {
                        switch edge {
                        case .left: XCTAssertEqual(attached.minX, screen.minX)
                        case .right: XCTAssertEqual(attached.maxX, screen.maxX)
                        case .bottom: XCTAssertEqual(attached.minY, screen.minY)
                        case .top: break
                        }
                    }
                    XCTAssertTrue(expanded.contains(compact.panelFrame), "\(edge)")
                    XCTAssertTrue(CGRect(origin: .zero, size: expanded.size).contains(
                        PanelEdgeGeometry.localRect(compact.panelFrame, in: expanded)))
                    XCTAssertTrue(compact.panelFrame.contains(compact.leftContentRect))
                    XCTAssertTrue(compact.panelFrame.contains(compact.rightContentRect))
                    XCTAssertTrue(frame.contains(compact.leftContentRect))
                    XCTAssertTrue(frame.contains(compact.rightContentRect))
                }
            }
        }
    }

    func testRevealEndpointUsesChosenEdgeInFlippedSurfaceCoordinates() {
        let expanded = NSRect(x: -500, y: 120, width: 360, height: 640)
        for edge in PanelEdge.allCases {
            let collapsed = PanelEdgeGeometry.collapsedFrame(edge: edge, expandedFrame: expanded)
            let local = PanelEdgeGeometry.localRect(collapsed, in: expanded)
            XCTAssertTrue(CGRect(origin: .zero, size: expanded.size).contains(local))
            switch edge {
            case .top: XCTAssertEqual(local.minY, 0)
            case .bottom: XCTAssertEqual(local.maxY, expanded.height)
            case .left: XCTAssertEqual(local.minX, 0)
            case .right: XCTAssertEqual(local.maxX, expanded.width)
            }
        }
    }

    func testRelocatingStackDuringCollapseInvalidatesOldCompletion() {
        let model = PasteStackPresentationModel()
        let visible = NSRect(x: 0, y: 0, width: 1200, height: 800)
        model.beginSession(geometry: PanelEdgeGeometry.compactGeometry(edge: .left, visibleFrame: visible))
        model.requestExpand(source: .accessibility)
        model.finishExpansion(token: model.generation)
        model.requestExplicitCollapse()
        let oldToken = model.generation
        model.edge = .right
        model.updateGeometry(PanelEdgeGeometry.compactGeometry(edge: .right, visibleFrame: visible))
        XCTAssertEqual(model.state, .compact)
        XCTAssertFalse(model.isCurrent(token: oldToken, state: .collapsing))
        model.finishCollapse(token: oldToken)
        XCTAssertEqual(model.state, .compact)
        XCTAssertEqual(model.compactGeometry?.panelFrame.maxX, visible.maxX)
    }

    func testRelocatingExpandedStackPreservesAccessibilityHold() {
        let model = PasteStackPresentationModel()
        let visible = NSRect(x: 0, y: 0, width: 1200, height: 800)
        model.beginSession(geometry: PanelEdgeGeometry.compactGeometry(edge: .left, visibleFrame: visible))
        model.requestExpand(source: .accessibility)
        model.finishExpansion(token: model.generation)
        model.edge = .bottom
        model.updateGeometry(PanelEdgeGeometry.compactGeometry(edge: .bottom, visibleFrame: visible))
        model.pointerExited()
        XCTAssertEqual(model.state, .expanded)
        model.requestExplicitCollapse()
        XCTAssertEqual(model.state, .collapsing)
    }

    func testVerticalCollectionUsesOneColumnAndTracksResize() {
        let layout = HistoryCardFlowLayout()
        layout.scrollDirection = .vertical
        layout.sectionInset = NSEdgeInsets(top: 2, left: 2, bottom: 2, right: 2)
        let collection = NSCollectionView()
        collection.collectionViewLayout = layout
        let scroll = HistoryCardsScrollView(frame: .zero)
        scroll.documentView = collection
        layout.prepare()
        scroll.setFrameSize(NSSize(width: 320, height: 480))
        scroll.tile()
        layout.prepare()
        XCTAssertEqual(layout.itemSize.width, scroll.contentSize.width - 4, accuracy: 0.01)
        scroll.setFrameSize(NSSize(width: 280, height: 480))
        layout.prepare()
        XCTAssertEqual(layout.itemSize.width, scroll.contentSize.width - 4, accuracy: 0.01)
        layout.scrollDirection = .horizontal
        layout.updateItemSize(viewport: scroll.contentSize)
        layout.prepare()
        XCTAssertEqual(layout.itemSize.width, 220)
    }

    func testSameIDFileChangesRefreshVisibleAndAccessibleText() throws {
        let id = UUID()
        let bridge = TopNotchHistoryInteractionBridge()
        let layout = TopNotchHistoryLayoutModel()
        func fixture(_ detail: String) -> HistoryEdgeCollectionFixture {
            let card = TopNotchHistoryCardDescriptor(
                id: id, isFavorite: false, kind: .file, title: "File", detail: detail,
                accessibilityLabel: "File: \(detail)"
            )
            return HistoryEdgeCollectionFixture(layout: layout, cards: [card], imageData: Data(), bridge: bridge)
        }

        let host = NSHostingView(rootView: fixture("Original"))
        let window = NSWindow(contentRect: .zero, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        window.setContentSize(NSSize(width: 720, height: 296))
        window.orderFrontRegardless()
        host.layoutSubtreeIfNeeded()
        let scroll = try XCTUnwrap(descendants(of: host).compactMap { $0 as? HistoryCardsScrollView }.first)
        let collection = try XCTUnwrap(scroll.documentView as? NSCollectionView)
        let item = try XCTUnwrap(collection.item(at: IndexPath(item: 0, section: 0)))
        let label = try XCTUnwrap(item.view.subviews.compactMap { $0 as? NSTextField }.first)
        XCTAssertEqual(label.stringValue, "Original")
        for detail in ["Renamed", "Unavailable: Renamed"] {
            host.rootView = fixture(detail)
            host.layoutSubtreeIfNeeded()
            XCTAssertEqual(label.stringValue, detail)
            XCTAssertEqual(item.view.accessibilityLabel(), "File: \(detail)")
        }
    }

    func testHistoryCardFramesAndContentsSurviveEveryEdgeTransition() throws {
        let cards = (0..<8).map { index in
            TopNotchHistoryCardDescriptor(
                id: UUID(), isFavorite: false, kind: index == 1 ? .image : .text,
                title: index == 1 ? "Image" : "Text",
                detail: index == 0 ? String(repeating: "Synthetic wrapping text. ", count: 20) : "Synthetic preview",
                accessibilityLabel: "Synthetic card"
            )
        }
        let image = NSImage(size: NSSize(width: 800, height: 450), flipped: false) { rect in
            NSColor.orange.setFill()
            rect.fill()
            NSColor.blue.setFill()
            rect.insetBy(dx: rect.width / 4, dy: rect.height / 4).fill()
            return true
        }
        let imageData = try XCTUnwrap(image.tiffRepresentation)

        for source in PanelEdge.allCases {
            let model = TopNotchHistoryLayoutModel()
            model.edge = source
            let bridge = TopNotchHistoryInteractionBridge()
            let host = NSHostingView(rootView: HistoryEdgeCollectionFixture(
                layout: model, cards: cards, imageData: imageData, bridge: bridge
            ))
            let window = NSWindow(contentRect: .zero, styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            defer { window.close() }

            func show(_ edge: PanelEdge) {
                model.edge = edge
                window.setContentSize(edge.isVertical ? NSSize(width: 360, height: 640) : NSSize(width: 1080, height: 296))
                window.orderFrontRegardless()
                host.layoutSubtreeIfNeeded()
                RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            }

            show(source)
            for target in PanelEdge.allCases where target != source {
                show(target)
                let context = "\(source) → \(target)"
                let scroll = try XCTUnwrap(descendants(of: host).compactMap { $0 as? HistoryCardsScrollView }.first)
                let collection = try XCTUnwrap(scroll.documentView as? NSCollectionView)
                let flow = try XCTUnwrap(collection.collectionViewLayout as? HistoryCardFlowLayout)
                XCTAssertEqual(flow.scrollDirection, target.isVertical ? .vertical : .horizontal, context)
                for index in 0..<2 {
                    let path = IndexPath(item: index, section: 0)
                    let attributes = try XCTUnwrap(flow.layoutAttributesForItem(at: path))
                    let item = try XCTUnwrap(collection.item(at: path))
                    XCTAssertEqual(attributes.size.width, flow.itemSize.width, accuracy: 0.01, context)
                    XCTAssertEqual(attributes.size.height, flow.itemSize.height, accuracy: 0.01, context)
                    XCTAssertEqual(item.view.frame, attributes.frame, context)
                    if target.isVertical {
                        XCTAssertGreaterThanOrEqual(attributes.frame.minX, 0, context)
                        XCTAssertLessThanOrEqual(attributes.frame.maxX, scroll.contentSize.width, context)
                    } else {
                        XCTAssertGreaterThanOrEqual(attributes.frame.minY, 0, context)
                        XCTAssertLessThanOrEqual(attributes.frame.maxY, scroll.contentSize.height, context)
                    }
                    let label = try XCTUnwrap(item.view.subviews.compactMap { $0 as? NSTextField }.first)
                    XCTAssertEqual(label.stringValue, cards[index].detail, context)
                    XCTAssertTrue(item.view.bounds.contains(label.frame), context)
                    XCTAssertGreaterThan(label.frame.height, 0, context)
                    if index == 1 {
                        let thumbnail = try XCTUnwrap(item.view.subviews.compactMap { $0 as? NSImageView }
                            .first { !$0.isHidden && $0.image?.size == image.size })
                        XCTAssertEqual(thumbnail.frame, item.view.bounds, context)
                    }
                }
                XCTAssertEqual(collection.selectionIndexPaths, [IndexPath(item: 0, section: 0)], context)
                show(source)
            }
        }
    }

    private func descendants(of view: NSView) -> [NSView] {
        view.subviews.flatMap { [$0] + descendants(of: $0) }
    }

    func testMaskOnlyOverscansAttachmentAcrossCompactAndExpandedStates() throws {
        let surface = TopNotchHistorySurfaceView(frame: NSRect(x: 0, y: 0, width: 360, height: 640))
        for edge in [PanelEdge.left, .right, .bottom] {
            surface.edge = edge
            surface.prepareForExpandedPresentation()
            let mask = try XCTUnwrap(surface.layer?.mask as? CAShapeLayer)
            let actual = try XCTUnwrap(mask.path).boundingBoxOfPath.intersection(surface.bounds)
            let expected = PanelLiquidMotion.restingRect(in: surface.bounds, edge: edge)
            XCTAssertEqual(actual.minX, expected.minX, accuracy: 0.001)
            XCTAssertEqual(actual.minY, expected.minY, accuracy: 0.001)
            XCTAssertEqual(actual.width, expected.width, accuracy: 0.001)
            XCTAssertEqual(actual.height, expected.height, accuracy: 0.001)
            let compact = PanelEdgeGeometry.localRect(
                PanelEdgeGeometry.collapsedFrame(edge: edge, expandedFrame: surface.bounds), in: surface.bounds)
            surface.prepareForReveal(from: compact)
            XCTAssertEqual(try XCTUnwrap(mask.path).boundingBoxOfPath.intersection(surface.bounds), compact)
        }
    }

    func testLiquidRevealAndInterruptedReturnNeverDetachFromAnyEdge() throws {
        let bounds = CGRect(x: 0, y: 0, width: 360, height: 640)
        for edge in PanelEdge.allCases {
            let compact = PanelEdgeGeometry.localRect(
                PanelEdgeGeometry.collapsedFrame(edge: edge, expandedFrame: bounds), in: bounds)
            let start = PanelLiquidContour.path(in: compact, edge: edge, compact: true)
            let end = PanelLiquidContour.path(in: PanelLiquidMotion.restingRect(in: bounds, edge: edge), edge: edge)
            let entry = PanelLiquidMotion.paths(from: start, to: end, edge: edge, expanding: true)
            let interrupted = entry[19]
            let exit = PanelLiquidMotion.paths(from: interrupted, to: start, edge: edge, expanding: false)
            XCTAssertEqual(entry.first, start)
            XCTAssertEqual(entry.last, end)
            XCTAssertEqual(exit.first, interrupted)
            XCTAssertEqual(exit.last, start)
            for path in entry + exit {
                let outline = path.boundingBoxOfPath.intersection(bounds)
                for fraction in [CGFloat(0.25), 0.5, 0.75] {
                    let contact: CGPoint
                    switch edge {
                    case .top: contact = CGPoint(x: outline.minX + outline.width * fraction, y: 0)
                    case .bottom: contact = CGPoint(x: outline.minX + outline.width * fraction, y: bounds.maxY)
                    case .left: contact = CGPoint(x: 0, y: outline.minY + outline.height * fraction)
                    case .right: contact = CGPoint(x: bounds.maxX, y: outline.minY + outline.height * fraction)
                    }
                    XCTAssertTrue(path.contains(contact), "Gap at \(edge), \(contact)")
                }
            }
        }
    }

    func testLiquidSpreadLeadsDepthAndSurfaceInstallsKeyframes() throws {
        let bounds = CGRect(x: 0, y: 0, width: 1080, height: 328)
        let seed = CGRect(x: 430, y: 0, width: 220, height: 38)
        let surface = TopNotchHistorySurfaceView(frame: bounds)
        surface.prepareForReveal(from: seed)
        surface.animateReveal(duration: PanelDesign.revealDuration)
        let mask = try XCTUnwrap(surface.layer?.mask as? CAShapeLayer)
        let animation = try XCTUnwrap(mask.animation(forKey: "topNotchMaskTransition") as? CAKeyframeAnimation)
        let paths = try XCTUnwrap(animation.values as? [CGPath])
        XCTAssertGreaterThan(paths.count, 30)
        let early = paths[paths.count / 4].boundingBoxOfPath.intersection(bounds)
        let widthProgress = (early.width - seed.width) / (bounds.width - seed.width)
        let depthProgress = (early.height - seed.height) / (bounds.height - seed.height)
        XCTAssertGreaterThan(widthProgress, depthProgress + 0.1)
        surface.restoreExpandedPresentation()
        XCTAssertNil(mask.animation(forKey: "topNotchMaskTransition"))
    }

    func testLiquidRevealHasOneSmallSettlingReturnWithoutClipping() {
        for edge in PanelEdge.allCases {
            let bounds = edge.isVertical ? CGRect(x: 0, y: 0, width: 360, height: 640)
                : CGRect(x: 0, y: 0, width: 1080, height: 328)
            let seed = PanelEdgeGeometry.localRect(PanelEdgeGeometry.collapsedFrame(edge: edge, expandedFrame: bounds), in: bounds)
            let start = PanelLiquidContour.path(in: seed, edge: edge, compact: true)
            let target = PanelLiquidContour.path(in: PanelLiquidMotion.restingRect(in: bounds, edge: edge), edge: edge)
            let paths = PanelLiquidMotion.paths(from: start, to: target, edge: edge, expanding: true)
            let depths = paths.map { edge.isVertical ? $0.boundingBoxOfPath.width : $0.boundingBoxOfPath.height }
            let rest = depths.last!
            let peak = depths.max()!
            XCTAssertGreaterThan(peak - rest, 1, "The settling should be perceptible")
            XCTAssertLessThan(peak / rest, 1.016, "No strong bounce")
            let peakIndex = depths.firstIndex(of: peak)!
            XCTAssertGreaterThan(peakIndex, depths.count / 2)
            XCTAssertTrue(zip(depths[peakIndex...], depths[(peakIndex + 1)...]).allSatisfy { $0 >= $1 }, "Only one return, without oscillation")
            for path in paths {
                let rect = path.boundingBoxOfPath
                switch edge {
                case .top: XCTAssertLessThanOrEqual(rect.maxY, bounds.maxY); XCTAssertLessThan(rect.minY, bounds.minY)
                case .bottom: XCTAssertGreaterThanOrEqual(rect.minY, bounds.minY); XCTAssertGreaterThan(rect.maxY, bounds.maxY)
                case .left: XCTAssertLessThanOrEqual(rect.maxX, bounds.maxX); XCTAssertLessThan(rect.minX, bounds.minX)
                case .right: XCTAssertGreaterThanOrEqual(rect.minX, bounds.minX); XCTAssertGreaterThan(rect.maxX, bounds.maxX)
                }
            }
        }
    }
}

private struct HistoryEdgeCollectionFixture: View {
    @ObservedObject var layout: TopNotchHistoryLayoutModel
    let cards: [TopNotchHistoryCardDescriptor]
    let imageData: Data
    let bridge: TopNotchHistoryInteractionBridge

    var body: some View {
        VStack {
            Text("History").frame(height: 50)
            TopNotchHistoryCollectionView(
                cards: cards, thumbnailUpdateRevisionsByEntryID: [:],
                selectedEntryID: cards[0].id, interactionBridge: bridge,
                thumbnailData: { _ in imageData }, requestThumbnail: { _ in },
                selectEntry: { _ in }, pasteEntry: { _, _ in }, toggleFavorite: { _, _ in },
                loadMore: {}, isVertical: layout.edge.isVertical
            )
            Text("Footer").frame(height: 30)
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
