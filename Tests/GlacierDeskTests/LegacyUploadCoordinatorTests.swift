import XCTest
@testable import GlacierDesk

final class LegacyUploadCoordinatorTests: XCTestCase {
    @MainActor private func makeCoordinator() throws -> LegacyUploadCoordinator {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let queue = try DurableTransferQueue(fileURL: directory.appendingPathComponent("queue.sqlite"))
        return LegacyUploadCoordinator(sessionID: UUID(), settings: UploadSettings(), queue: queue,
                                       service: AWSService(profile: "test", executableURL: directory.appendingPathComponent("unused")),
                                       vault: "vault", region: "region")
    }

    @MainActor func testConcurrencyLimitAndAggregatesResults() async throws {
        let coordinator = try makeCoordinator()
        var active = 0, maximumActive = 0
        let result = await coordinator.run(total: 8, concurrency: 3, isStopRequested: { false }, operation: { index in
            active += 1
            maximumActive = max(maximumActive, active)
            try? await Task.sleep(for: .milliseconds(5))
            active -= 1
            return (success: index % 2 == 0, uncertain: false)
        }, onProgress: { _, _, _, _ in })

        XCTAssertLessThanOrEqual(maximumActive, 3)
        XCTAssertEqual(result, LegacyUploadRunResult(succeeded: 4, failed: 4, processed: 8, total: 8, stopReason: .finished))
    }

    @MainActor func testUncertainOutcomeStopsSchedulingPendingFiles() async throws {
        let coordinator = try makeCoordinator()
        var started: [Int] = []
        let result = await coordinator.run(total: 5, concurrency: 1, isStopRequested: { false }, operation: { index in
            started.append(index)
            return (success: false, uncertain: true)
        }, onProgress: { _, _, _, _ in })

        XCTAssertEqual(started, [0])
        XCTAssertEqual(result.stopReason, .uncertainOutcome)
        XCTAssertEqual(result.processed, 1)
    }

    @MainActor func testRequestedStopDrainsStartedItemsAndLeavesPending() async throws {
        let coordinator = try makeCoordinator()
        var shouldStop = false
        var started: [Int] = []
        let result = await coordinator.run(total: 5, concurrency: 1, isStopRequested: { shouldStop }, operation: { index in
            started.append(index)
            return (success: true, uncertain: false)
        }, onProgress: { processed, _, _, _ in if processed == 1 { shouldStop = true } })

        XCTAssertEqual(started, [0])
        XCTAssertEqual(result.stopReason, .requested)
        XCTAssertEqual(result.succeeded, 1)
    }
}
