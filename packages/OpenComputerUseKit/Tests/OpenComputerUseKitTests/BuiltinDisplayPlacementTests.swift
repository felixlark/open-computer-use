import AppKit
import CoreGraphics
import XCTest
@testable import OpenComputerUseKit

final class BuiltinDisplayPlacementTests: XCTestCase {
    private let owner = BuiltinDisplayOwner(kind: .task, id: "issue-140")

    func testDisplaySelectionRequiresOneOnlineAwakeNonMirroredBuiltin() throws {
        let good = display()
        XCTAssertEqual(try BuiltinDisplaySelector.select([good]), good)
        XCTAssertThrowsError(try BuiltinDisplaySelector.select([]))
        XCTAssertThrowsError(try BuiltinDisplaySelector.select([good, display(id: 2)]))
        XCTAssertThrowsError(try BuiltinDisplaySelector.select([display(isActive: false)]))
        XCTAssertThrowsError(try BuiltinDisplaySelector.select([display(isAsleep: true)]))
        XCTAssertThrowsError(try BuiltinDisplaySelector.select([display(isInMirrorSet: true)]))
        XCTAssertThrowsError(try BuiltinDisplaySelector.select([display(isInHardwareMirrorSet: true)]))
        XCTAssertThrowsError(try BuiltinDisplaySelector.select([display(bounds: .zero)]))
        XCTAssertNoThrow(try BuiltinDisplaySelector.select([
            good,
            display(id: 3, isBuiltin: false),
            display(id: 4, isBuiltin: false),
        ]))
    }

    func testFittedFrameUsesCurrentBuiltinVisibleArea() {
        let info = display()
        let visible = BuiltinDisplaySelector.visibleFrame(for: info)
        XCTAssertEqual(visible, CGRect(x: 40, y: 40, width: 1432, height: 902))
        let contained = CGRect(x: 100, y: 120, width: 500, height: 300)
        XCTAssertEqual(BuiltinDisplaySelector.fittedFrame(original: contained, visibleFrame: visible), contained)
        let oversized = CGRect(x: 1300, y: 900, width: 900, height: 700)
        let fitted = BuiltinDisplaySelector.fittedFrame(original: oversized, visibleFrame: visible)
        XCTAssertTrue(visible.contains(fitted))
        XCTAssertEqual(fitted.origin, visible.origin)
        XCTAssertEqual(fitted.size, oversized.size)
    }

    func testAppKitVisibleFrameMapsToQuartzForTheMatchingBuiltinDisplay() {
        let displayBounds = CGRect(x: 0, y: 0, width: 1512, height: 982)
        XCTAssertEqual(
            BuiltinDisplaySelector.quartzVisibleFrame(
                appKitVisibleFrame: CGRect(x: 0, y: 74, width: 1512, height: 875),
                primaryFrame: displayBounds,
                displayBounds: displayBounds
            ),
            CGRect(x: 0, y: 33, width: 1512, height: 875)
        )
        XCTAssertNil(
            BuiltinDisplaySelector.quartzVisibleFrame(
                appKitVisibleFrame: CGRect(x: 0, y: 0, width: 1600, height: 1000),
                primaryFrame: displayBounds,
                displayBounds: displayBounds
            )
        )
    }

    func testSchemaAndExactWindowPreconditions() throws {
        let tool = try XCTUnwrap(ToolDefinitions.all.first { $0.name == "get_app_state" })
        let properties = try XCTUnwrap(tool.inputSchema["properties"] as? [String: Any])
        let placement = try XCTUnwrap(properties["window_placement"] as? [String: Any])
        XCTAssertEqual(
            placement["enum"] as? [String],
            ["keep", "right_display", "builtin_display", "restore", "release"]
        )
        XCTAssertThrowsError(try validateExactWindowPlacement(.builtinDisplay, windowID: nil))
        XCTAssertNoThrow(try validateExactWindowPlacement(.builtinDisplay, windowID: 42))
    }

    func testSheetParentMustBeUniqueConfirmedWindow() throws {
        XCTAssertEqual(
            try BuiltinDisplaySheetParent.resolve(
                requestedWindowID: 10,
                parentWindowID: 20,
                parentRole: kAXWindowRole as String,
                resolvedParentID: 20,
                resolvedElementMatches: true
            ),
            20
        )
        for result in [
            try? BuiltinDisplaySheetParent.resolve(
                requestedWindowID: 10,
                parentWindowID: nil,
                parentRole: kAXWindowRole as String,
                resolvedParentID: nil,
                resolvedElementMatches: true
            ),
            try? BuiltinDisplaySheetParent.resolve(
                requestedWindowID: 10,
                parentWindowID: 10,
                parentRole: kAXWindowRole as String,
                resolvedParentID: 10,
                resolvedElementMatches: true
            ),
            try? BuiltinDisplaySheetParent.resolve(
                requestedWindowID: 10,
                parentWindowID: 20,
                parentRole: kAXGroupRole as String,
                resolvedParentID: 20,
                resolvedElementMatches: true
            ),
            try? BuiltinDisplaySheetParent.resolve(
                requestedWindowID: 10,
                parentWindowID: 20,
                parentRole: kAXWindowRole as String,
                resolvedParentID: 21,
                resolvedElementMatches: true
            ),
            try? BuiltinDisplaySheetParent.resolve(
                requestedWindowID: 10,
                parentWindowID: 20,
                parentRole: kAXWindowRole as String,
                resolvedParentID: 20,
                resolvedElementMatches: false
            ),
        ] {
            XCTAssertNil(result)
        }
    }

    func testRecoveryRecordUsesFixedSnakeCaseSchema() throws {
        let record = BuiltinDisplayRecoveryRecord(
            owner: owner,
            pid: 42,
            processStart: .init(seconds: 1_700_000_000, microseconds: 17),
            windowID: 100,
            parentWindowID: 100,
            requestedWindowID: 100,
            phase: .prepared,
            originalFrame: CGRect(x: 1300, y: 100, width: 300, height: 200),
            display: display()
        )
        let object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(record)) as? [String: Any]
        )
        for key in [
            "schema", "protocol_version", "owner", "pid", "process_start", "window_id",
            "parent_window_id", "requested_window_id", "phase", "original_frame",
            "builtin_frame", "visible_frame", "display_id", "is_builtin",
        ] {
            XCTAssertNotNil(object[key], "missing recovery receipt key \(key)")
        }
        XCTAssertEqual(object["protocol_version"] as? Int, 1)
        XCTAssertEqual(object["is_builtin"] as? Bool, true)
    }

    func testFileStoreUsesOnlyTargetWindowIDForMutations() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ocu-builtin-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try FileBuiltinDisplayRecoveryStore(directory: directory)
        var record = BuiltinDisplayRecoveryRecord(
            owner: owner,
            pid: 42,
            processStart: .init(seconds: 1_700_000_000, microseconds: 17),
            windowID: 202,
            parentWindowID: 202,
            requestedWindowID: 101,
            phase: .placed,
            originalFrame: CGRect(x: 100, y: 100, width: 300, height: 200),
            display: display()
        )
        try store.save(record)
        XCTAssertNil(try store.find(windowID: 101), "requested sheet IDs must not alias the parent record")
        XCTAssertEqual(try store.find(windowID: 202)?.requestedWindowID, 101)
        let attributes = try FileManager.default.attributesOfItem(
            atPath: directory.appendingPathComponent("202.json").path
        )
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        record.phase = .restoring
        try store.save(record)
        XCTAssertEqual(try store.find(windowID: 202)?.phase, .restoring)
        try store.remove(windowID: 202)
        XCTAssertNil(try store.find(windowID: 202))
    }

    func testServiceRejectsNameResolutionForBuiltinPlacement() throws {
        let dispatcher = ComputerUseToolDispatcher()
        XCTAssertThrowsError(
            try dispatcher.callTool(
                name: "get_app_state",
                arguments: ["app": "Text", "window_id": 1, "window_placement": "builtin_display"]
            )
        ) { error in
            XCTAssertTrue(error.localizedDescription.contains("exact positive running PID"))
        }
    }

    func testExactPlacementThenRestoreRemovesRecord() throws {
        let store = MemoryStore()
        let fake = FakeWindow(frame: CGRect(x: 1300, y: 100, width: 300, height: 200))
        let receipt = try BuiltinDisplayPlacementTransaction.place(
            window: fake.handle(owner: owner),
            display: display(),
            owner: owner,
            store: store
        )
        XCTAssertEqual(receipt.result, "placed")
        XCTAssertEqual(receipt.windowID, 101)
        XCTAssertTrue(receipt.isBuiltin)
        XCTAssertEqual(store.records.count, 1)
        XCTAssertEqual(store.records[101]?.phase, .placed)
        XCTAssertTrue(BuiltinDisplaySelector.visibleFrame(for: display()).contains(fake.frame))

        let record = try XCTUnwrap(store.find(windowID: 101))
        let restored = try BuiltinDisplayPlacementTransaction.restore(
            record: record,
            window: fake.handle(owner: owner),
            owner: owner,
            store: store
        )
        XCTAssertEqual(restored.result, "restored")
        XCTAssertEqual(restored.phase, .restored)
        XCTAssertEqual(fake.frame, CGRect(x: 1300, y: 100, width: 300, height: 200))
        XCTAssertTrue(store.records.isEmpty)
    }

    func testAlreadyContainedStillOwnsRecordAndRestoreIsNoOp() throws {
        let store = MemoryStore()
        let fake = FakeWindow(frame: CGRect(x: 100, y: 100, width: 300, height: 200))
        let placed = try BuiltinDisplayPlacementTransaction.place(
            window: fake.handle(owner: owner),
            display: display(),
            owner: owner,
            store: store
        )
        XCTAssertEqual(placed.result, "already_contained")
        XCTAssertEqual(store.records[101]?.phase, .placed)
        XCTAssertEqual(fake.positionWrites, 0)
        let record = try XCTUnwrap(store.find(windowID: 101))
        XCTAssertThrowsError(
            try BuiltinDisplayPlacementTransaction.release(
                record: record,
                window: fake.handle(owner: owner),
                owner: owner,
                store: store
            )
        ) { error in
            XCTAssertEqual((error as? BuiltinDisplayPlacementFailure)?.receipt?.result, "release_refused")
        }
        let restored = try BuiltinDisplayPlacementTransaction.restore(
            record: record,
            window: fake.handle(owner: owner),
            owner: owner,
            store: store
        )
        XCTAssertEqual(restored.result, "already_restored")
        XCTAssertEqual(restored.phase, .restored)
        XCTAssertTrue(store.records.isEmpty)
    }

    func testPartialWriteRollsBackBeforeRetry() throws {
        let store = MemoryStore()
        let fake = FakeWindow(frame: CGRect(x: 1300, y: 100, width: 300, height: 200))
        fake.failNextPositionAfterMove = true

        XCTAssertThrowsError(
            try BuiltinDisplayPlacementTransaction.place(
                window: fake.handle(owner: owner),
                display: display(),
                owner: owner,
                store: store
            )
        ) { error in
            XCTAssertEqual((error as? BuiltinDisplayPlacementFailure)?.receipt?.result, "rolled_back")
        }
        XCTAssertEqual(fake.frame, fake.originalFrame)
        XCTAssertTrue(store.records.isEmpty)
        XCTAssertEqual(fake.positionWrites, 2, "target and rollback position only")
    }

    func testAXAndWindowServerFrameMismatchFailsBeforeAnyWrite() throws {
        let store = MemoryStore()
        let fake = FakeWindow(frame: CGRect(x: 1300, y: 100, width: 300, height: 200))
        fake.axFrame = fake.frame.offsetBy(dx: 5, dy: 0)

        XCTAssertThrowsError(
            try BuiltinDisplayPlacementTransaction.place(
                window: fake.handle(owner: owner),
                display: display(),
                owner: owner,
                store: store
            )
        ) { error in
            XCTAssertTrue(error.localizedDescription.contains("consistent live AX/WindowServer frame"))
        }
        XCTAssertEqual(fake.positionWrites, 0)
        XCTAssertEqual(fake.sizeWrites, 0)
        XCTAssertTrue(store.records.isEmpty)
    }

    func testRequestedSheetIdentityLossStopsBeforeGeometryWrite() throws {
        let store = MemoryStore()
        let fake = FakeWindow(frame: CGRect(x: 1300, y: 100, width: 300, height: 200))
        fake.placementIdentity = .gone

        XCTAssertThrowsError(
            try BuiltinDisplayPlacementTransaction.place(
                window: fake.handle(owner: owner),
                display: display(),
                owner: owner,
                store: store
            )
        ) { error in
            XCTAssertEqual((error as? BuiltinDisplayPlacementFailure)?.receipt?.result, "rolled_back")
        }
        XCTAssertEqual(fake.positionWrites, 0)
        XCTAssertEqual(fake.sizeWrites, 0)
        XCTAssertTrue(store.records.isEmpty)
    }

    func testRollbackFailureRetainsRestoreUncertainRecord() throws {
        let store = MemoryStore()
        let fake = FakeWindow(frame: CGRect(x: 1300, y: 100, width: 300, height: 200))
        fake.failAllPositionWrites = true

        XCTAssertThrowsError(
            try BuiltinDisplayPlacementTransaction.place(
                window: fake.handle(owner: owner),
                display: display(),
                owner: owner,
                store: store
            )
        ) { error in
            XCTAssertEqual((error as? BuiltinDisplayPlacementFailure)?.receipt?.result, "restore_uncertain")
        }
        XCTAssertEqual(store.records[101]?.phase, .restoreUncertain)
    }

    func testIdentityUnknownRetainsRecoveryRecord() throws {
        let store = MemoryStore()
        let fake = FakeWindow(frame: CGRect(x: 1300, y: 100, width: 300, height: 200))
        fake.failNextPositionAfterMove = true
        fake.identityAfterNextPositionFailure = .unknown

        XCTAssertThrowsError(
            try BuiltinDisplayPlacementTransaction.place(
                window: fake.handle(owner: owner),
                display: display(),
                owner: owner,
                store: store
            )
        ) { error in
            XCTAssertEqual((error as? BuiltinDisplayPlacementFailure)?.receipt?.result, "identity_unknown")
        }
        XCTAssertEqual(store.records[101]?.phase, .identityUnknown)
    }

    func testDisplayTopologyChangeAfterPersistedSizePhaseStopsBeforeSizeWrite() throws {
        let store = MemoryStore()
        let fake = FakeWindow(frame: CGRect(x: 1300, y: 100, width: 300, height: 200))
        var refreshes = 0
        XCTAssertThrowsError(
            try BuiltinDisplayPlacementTransaction.place(
                window: fake.handle(owner: owner),
                display: display(),
                owner: owner,
                store: store,
                displayRefresh: {
                    refreshes += 1
                    return refreshes == 1 ? self.display() : self.display(id: 7)
                }
            )
        ) { error in
            XCTAssertEqual((error as? BuiltinDisplayPlacementFailure)?.receipt?.result, "rolled_back")
        }
        XCTAssertEqual(refreshes, 2)
        XCTAssertEqual(fake.positionWrites, 0)
        XCTAssertEqual(fake.sizeWrites, 0)
        XCTAssertTrue(store.records.isEmpty)
    }

    func testDisplayTopologyChangeAfterSizeWriteRollsBack() throws {
        let store = MemoryStore()
        let fake = FakeWindow(frame: CGRect(x: 0, y: 100, width: 1600, height: 300))
        var refreshes = 0
        XCTAssertThrowsError(
            try BuiltinDisplayPlacementTransaction.place(
                window: fake.handle(owner: owner),
                display: display(),
                owner: owner,
                store: store,
                displayRefresh: {
                    refreshes += 1
                    return refreshes <= 2 ? self.display() : self.display(id: 7)
                }
            )
        ) { error in
            XCTAssertEqual((error as? BuiltinDisplayPlacementFailure)?.receipt?.result, "rolled_back")
        }
        XCTAssertEqual(refreshes, 3)
        XCTAssertEqual(fake.sizeWrites, 2, "one placement resize and one rollback resize")
        XCTAssertEqual(fake.frame, fake.originalFrame)
        XCTAssertTrue(store.records.isEmpty)
    }

    func testForeignOwnerCannotRestoreOrRelease() throws {
        let store = MemoryStore()
        let fake = FakeWindow(frame: CGRect(x: 1300, y: 100, width: 300, height: 200))
        _ = try BuiltinDisplayPlacementTransaction.place(
            window: fake.handle(owner: owner),
            display: display(),
            owner: owner,
            store: store
        )
        let record = try XCTUnwrap(store.find(windowID: 101))
        let foreign = BuiltinDisplayOwner(kind: .task, id: "issue-141")

        XCTAssertThrowsError(
            try BuiltinDisplayPlacementTransaction.restore(
                record: record,
                window: fake.handle(owner: foreign),
                owner: foreign,
                store: store
            )
        ) { error in
            XCTAssertEqual((error as? BuiltinDisplayPlacementFailure)?.receipt?.result, "foreign_owner")
        }
        XCTAssertThrowsError(
            try BuiltinDisplayPlacementTransaction.release(
                record: record,
                window: fake.handle(owner: foreign),
                owner: foreign,
                store: store
            )
        ) { error in
            XCTAssertEqual((error as? BuiltinDisplayPlacementFailure)?.receipt?.result, "foreign_owner")
        }
        XCTAssertEqual(store.records.count, 1)
    }

    func testReleaseRejectsLiveWindowAndAllowsClosedWindow() throws {
        let store = MemoryStore()
        let fake = FakeWindow(frame: CGRect(x: 1300, y: 100, width: 300, height: 200))
        _ = try BuiltinDisplayPlacementTransaction.place(
            window: fake.handle(owner: owner),
            display: display(),
            owner: owner,
            store: store
        )
        let record = try XCTUnwrap(store.find(windowID: 101))
        XCTAssertThrowsError(
            try BuiltinDisplayPlacementTransaction.release(
                record: record,
                window: fake.handle(owner: owner),
                owner: owner,
                store: store
            )
        ) { error in
            XCTAssertEqual((error as? BuiltinDisplayPlacementFailure)?.receipt?.result, "release_refused")
        }
        XCTAssertEqual(store.records.count, 1)

        fake.identity = .gone
        let released = try BuiltinDisplayPlacementTransaction.release(
            record: record,
            window: fake.handle(owner: owner),
            owner: owner,
            store: store
        )
        XCTAssertEqual(released.result, "released")
        XCTAssertEqual(released.phase, .released)
        XCTAssertTrue(store.records.isEmpty)
    }

    func testReleaseRetainsRecordWhenIdentityIsUnknown() throws {
        let store = MemoryStore()
        let fake = FakeWindow(frame: CGRect(x: 1300, y: 100, width: 300, height: 200))
        _ = try BuiltinDisplayPlacementTransaction.place(
            window: fake.handle(owner: owner),
            display: display(),
            owner: owner,
            store: store
        )
        let record = try XCTUnwrap(store.find(windowID: 101))
        fake.identity = .unknown
        XCTAssertThrowsError(
            try BuiltinDisplayPlacementTransaction.release(
                record: record,
                window: fake.handle(owner: owner),
                owner: owner,
                store: store
            )
        ) { error in
            XCTAssertEqual((error as? BuiltinDisplayPlacementFailure)?.receipt?.result, "identity_unknown")
        }
        XCTAssertEqual(store.records[101]?.phase, .identityUnknown)
    }

    func testReleaseRetainsRecordWhenOldHandleIsGoneAndServerIdentityIsUnknown() throws {
        let store = MemoryStore()
        let fake = FakeWindow(frame: CGRect(x: 1300, y: 100, width: 300, height: 200))
        _ = try BuiltinDisplayPlacementTransaction.place(
            window: fake.handle(owner: owner),
            display: display(),
            owner: owner,
            store: store
        )
        let record = try XCTUnwrap(store.find(windowID: 101))
        fake.identity = .gone
        fake.serverIdentity = .unknown
        XCTAssertThrowsError(
            try BuiltinDisplayPlacementTransaction.release(
                record: record,
                window: fake.handle(owner: owner),
                owner: owner,
                store: store
            )
        ) { error in
            XCTAssertEqual((error as? BuiltinDisplayPlacementFailure)?.receipt?.result, "identity_unknown")
        }
        XCTAssertEqual(store.records[101]?.phase, .identityUnknown)
    }

    func testReleaseDoesNotDeleteRecordWhenOldHandleIsGoneButWindowIDIsLive() throws {
        let store = MemoryStore()
        let fake = FakeWindow(frame: CGRect(x: 1300, y: 100, width: 300, height: 200))
        _ = try BuiltinDisplayPlacementTransaction.place(
            window: fake.handle(owner: owner),
            display: display(),
            owner: owner,
            store: store
        )
        let record = try XCTUnwrap(store.find(windowID: 101))
        fake.identity = .gone
        fake.serverIdentity = .live
        XCTAssertThrowsError(
            try BuiltinDisplayPlacementTransaction.release(
                record: record,
                window: fake.handle(owner: owner),
                owner: owner,
                store: store
            )
        ) { error in
            XCTAssertEqual((error as? BuiltinDisplayPlacementFailure)?.receipt?.result, "identity_unknown")
        }
        XCTAssertEqual(store.records[101]?.phase, .identityUnknown)
    }

    func testReusedWindowIDCannotJoinTheOldRecord() throws {
        let store = MemoryStore()
        let original = FakeWindow(frame: CGRect(x: 1300, y: 100, width: 300, height: 200))
        _ = try BuiltinDisplayPlacementTransaction.place(
            window: original.handle(owner: owner),
            display: display(),
            owner: owner,
            store: store
        )
        let record = try XCTUnwrap(store.find(windowID: 101))
        original.identity = .gone
        let reopened = FakeWindow(
            windowID: 101,
            frame: CGRect(x: 1300, y: 100, width: 300, height: 200)
        )
        XCTAssertThrowsError(
            try BuiltinDisplayPlacementTransaction.restore(
                record: record,
                window: reopened.handle(
                    owner: owner,
                    processStart: .init(seconds: 1_700_000_009, microseconds: 9)
                ),
                owner: owner,
                store: store
            )
        ) { error in
            XCTAssertEqual((error as? BuiltinDisplayPlacementFailure)?.receipt?.result, "identity_unknown")
        }
        XCTAssertEqual(store.records[101]?.phase, .placed)
    }

    func testRegistryRejectsRecordChangedAfterLookup() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ocu-builtin-registry-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let fileStore = try FileBuiltinDisplayRecoveryStore(directory: directory)
        let record = BuiltinDisplayRecoveryRecord(
            owner: owner,
            pid: 42,
            processStart: .init(seconds: 1_700_000_000, microseconds: 17),
            windowID: 101,
            parentWindowID: 101,
            requestedWindowID: 101,
            phase: .placed,
            originalFrame: CGRect(x: 1300, y: 100, width: 300, height: 200),
            display: display()
        )
        try fileStore.save(record)
        let registry = BuiltinDisplayPlacementRegistry(store: fileStore)
        XCTAssertThrowsError(
            try registry.release(
                windowID: 101,
                window: nil,
                owner: owner,
                expectedRecord: record.withPhase(.writingPosition)
            )
        ) { error in
            XCTAssertTrue(error.localizedDescription.contains("changed before release"))
        }
        XCTAssertEqual(try fileStore.find(windowID: 101)?.phase, .placed)
    }

    func testPIDReuseStopsBeforeAnotherWrite() throws {
        let store = MemoryStore()
        let fake = FakeWindow(frame: CGRect(x: 1300, y: 100, width: 300, height: 200))
        _ = try BuiltinDisplayPlacementTransaction.place(
            window: fake.handle(owner: owner),
            display: display(),
            owner: owner,
            store: store
        )
        let writes = fake.positionWrites
        let reused = fake.handle(
            owner: owner,
            processStart: .init(seconds: 1_700_000_001, microseconds: 1)
        )
        XCTAssertThrowsError(
            try BuiltinDisplayPlacementTransaction.place(
                window: reused,
                display: display(),
                owner: owner,
                store: store
            )
        ) { error in
            XCTAssertEqual((error as? BuiltinDisplayPlacementFailure)?.receipt?.result, "identity_unknown")
        }
        XCTAssertEqual(fake.positionWrites, writes)
        XCTAssertEqual(store.records.count, 1)
    }

    func testConcurrentWindowsRemainIndependentlyScoped() throws {
        let store = MemoryStore()
        let first = FakeWindow(windowID: 101, frame: CGRect(x: 1300, y: 100, width: 300, height: 200))
        let second = FakeWindow(windowID: 202, frame: CGRect(x: 1300, y: 320, width: 300, height: 200))
        _ = try BuiltinDisplayPlacementTransaction.place(
            window: first.handle(owner: owner),
            display: display(),
            owner: owner,
            store: store
        )
        _ = try BuiltinDisplayPlacementTransaction.place(
            window: second.handle(owner: owner),
            display: display(),
            owner: owner,
            store: store
        )
        XCTAssertEqual(Set(store.records.keys), [101, 202])

        let firstRecord = try XCTUnwrap(store.find(windowID: 101))
        _ = try BuiltinDisplayPlacementTransaction.restore(
            record: firstRecord,
            window: first.handle(owner: owner),
            owner: owner,
            store: store
        )
        XCTAssertEqual(Set(store.records.keys), [202])
        XCTAssertEqual(second.frame.origin, CGPoint(x: 40, y: 40))
    }

    private func display(
        id: CGDirectDisplayID = 1,
        bounds: CGRect = CGRect(x: 0, y: 0, width: 1512, height: 982),
        visibleBounds: CGRect = CGRect(x: 40, y: 40, width: 1432, height: 902),
        isBuiltin: Bool = true,
        isActive: Bool = true,
        isAsleep: Bool = false,
        isInMirrorSet: Bool = false,
        isInHardwareMirrorSet: Bool = false
    ) -> BuiltinDisplayInfo {
        .init(
            id: id,
            bounds: bounds,
            visibleBounds: visibleBounds,
            isBuiltin: isBuiltin,
            isOnline: true,
            isActive: isActive,
            isAsleep: isAsleep,
            isInMirrorSet: isInMirrorSet,
            isInHardwareMirrorSet: isInHardwareMirrorSet
        )
    }

    private final class MemoryStore: BuiltinDisplayRecoveryStoring {
        var records: [CGWindowID: BuiltinDisplayRecoveryRecord] = [:]

        func all() throws -> [BuiltinDisplayRecoveryRecord] {
            Array(records.values)
        }

        func find(windowID: CGWindowID) throws -> BuiltinDisplayRecoveryRecord? {
            records[windowID]
        }

        func save(_ record: BuiltinDisplayRecoveryRecord) throws {
            records[record.windowID] = record
        }

        func remove(windowID: CGWindowID) throws {
            records.removeValue(forKey: windowID)
        }
    }

    private final class FakeWindow {
        let windowID: CGWindowID
        let originalFrame: CGRect
        var frame: CGRect
        var identity: BuiltinWindowIdentity = .live
        var placementIdentity: BuiltinWindowIdentity?
        var failNextPositionAfterMove = false
        var failAllPositionWrites = false
        var identityAfterNextPositionFailure: BuiltinWindowIdentity?
        var positionWrites = 0
        var sizeWrites = 0
        var serverIdentity: BuiltinWindowIdentity = .gone
        var axFrame: CGRect?
        private var movedForFailedPosition = false

        init(windowID: CGWindowID = 101, frame: CGRect) {
            self.windowID = windowID
            originalFrame = frame
            self.frame = frame
        }

        func handle(
            owner: BuiltinDisplayOwner,
            processStart: ProcessStartIdentity = .init(seconds: 1_700_000_000, microseconds: 17)
        ) -> BuiltinDisplayWindowHandle {
            .init(
                requestedWindowID: windowID,
                windowID: windowID,
                parentWindowID: windowID,
                pid: 42,
                processStart: processStart,
                readIdentity: { self.identity },
                readPlacementIdentity: { self.placementIdentity ?? self.identity },
                readServerIdentity: { self.serverIdentity },
                readAXFrame: { self.identity == .live ? self.axFrame ?? self.frame : nil },
                readFrame: { self.identity == .live ? self.frame : nil },
                setPosition: { point in
                    self.positionWrites += 1
                    if self.failAllPositionWrites {
                        if !self.movedForFailedPosition {
                            self.frame.origin = CGPoint(x: 1300, y: point.y)
                            self.movedForFailedPosition = true
                        }
                        throw CocoaError(.fileWriteUnknown)
                    }
                    if self.failNextPositionAfterMove {
                        self.frame.origin = CGPoint(x: 1300, y: point.y)
                        self.failNextPositionAfterMove = false
                        if let next = self.identityAfterNextPositionFailure {
                            self.identity = next
                        }
                        throw CocoaError(.fileWriteUnknown)
                    }
                    self.frame.origin = point
                },
                setSize: { size in
                    self.sizeWrites += 1
                    self.frame.size = size
                },
                setPlacementPosition: { point in
                    self.positionWrites += 1
                    if self.failAllPositionWrites {
                        if !self.movedForFailedPosition {
                            self.frame.origin = CGPoint(x: 1300, y: point.y)
                            self.movedForFailedPosition = true
                        }
                        throw CocoaError(.fileWriteUnknown)
                    }
                    if self.failNextPositionAfterMove {
                        self.frame.origin = CGPoint(x: 1300, y: point.y)
                        self.failNextPositionAfterMove = false
                        if let next = self.identityAfterNextPositionFailure {
                            self.identity = next
                        }
                        throw CocoaError(.fileWriteUnknown)
                    }
                    self.frame.origin = point
                },
                setPlacementSize: { size in
                    self.sizeWrites += 1
                    self.frame.size = size
                },
                settle: { $0() }
            )
        }
    }
}
