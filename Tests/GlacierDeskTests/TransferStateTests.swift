import XCTest
@testable import GlacierDesk

final class TransferStateTests: XCTestCase {
    @MainActor func testS3TransferStateOwnsTaskAndRetryAvailability() async {
        let state = S3TransferState()
        var retried = false
        state.start(retry: { retried = true }) {
            try? await Task.sleep(for: .milliseconds(10))
        }

        XCTAssertTrue(state.isActive)
        XCTAssertFalse(state.canRetry)
        while state.isActive { await Task.yield() }
        XCTAssertTrue(state.canRetry)
        state.retry()
        XCTAssertTrue(retried)
    }

    @MainActor func testLegacyTransferStateCancellationEndsOwnedTask() async {
        let state = LegacyTransferState()
        state.start {
            try? await Task.sleep(for: .seconds(30))
        }

        XCTAssertTrue(state.isRunning)
        state.cancelActiveFiles()
        while state.isRunning { await Task.yield() }
        XCTAssertFalse(state.isRunning)
    }

    @MainActor func testLegacyTransferStateResetsStopRequestWhenStartingQueue() async {
        let state = LegacyTransferState()
        state.stopAfterActiveFiles()
        state.start {
            try? await Task.sleep(for: .milliseconds(10))
        }

        XCTAssertFalse(state.stopRequested)
        while state.isRunning { await Task.yield() }
    }
}
