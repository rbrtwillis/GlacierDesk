import XCTest
@testable import GlacierDesk

final class ReliabilityTests: XCTestCase {
    private func fixture() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    func testConfigCopyDoesNotModifySymlinkTarget() throws {
        let dir = try fixture()
        let target = dir.appendingPathComponent("original")
        let link = dir.appendingPathComponent("link")
        let config = dir.appendingPathComponent("private")
        let fm = FileManager.default
        try Data("original".utf8).write(to: target)
        try fm.setAttributes([.posixPermissions: 0o640], ofItemAtPath: target.path)
        try fm.createSymbolicLink(at: link, withDestinationURL: target)
        try AWSService.prepareConfig(from: link, at: config)
        let attributes = try fm.attributesOfItem(atPath: config.path)
        XCTAssertEqual(attributes[.type] as? FileAttributeType, .typeRegular)
        XCTAssertEqual(attributes[.posixPermissions] as? Int, 0o600)
        XCTAssertEqual(try Data(contentsOf: config), Data("original".utf8))
        try Data("changed".utf8).write(to: config)
        XCTAssertEqual(try Data(contentsOf: target), Data("original".utf8))
        XCTAssertEqual(try fm.attributesOfItem(atPath: target.path)[.posixPermissions] as? Int, 0o640)
    }

    @MainActor func testReplacedSingleFileNeverReachesCLI() async throws {
        let dir = try fixture()
        let file = dir.appendingPathComponent("photo.jpg")
        let executable = dir.appendingPathComponent("aws")
        try Data("#!/bin/sh\ntouch \"$0.invoked\"\nexit 1\n".utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        try Data("original".utf8).write(to: file)
        let item = try FolderUploadItem.single(file, prefix: "photos/")
        try Data("replacement".utf8).write(to: file, options: .atomic)
        do {
            try await S3TransferCoordinator().uploadFile(item, bucket: "test", account: "123", storageClass: "STANDARD",
                settings: UploadSettings(), service: AWSService(profile: "fake", executableURL: executable), progress: { _ in })
            XCTFail("Accepted replacement")
        } catch is FolderUploadError {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: executable.path + ".invoked"))
    }

    func testMutationDuringSnapshotAndRetryRejected() throws {
        let file = try fixture().appendingPathComponent("source")
        try Data("original".utf8).write(to: file)
        let item = try FolderUploadItem.single(file, prefix: "")
        XCTAssertThrowsError(try item.snapshotSynchronously {
            try Data("new".utf8).write(to: file)
        })
        XCTAssertThrowsError(try item.snapshotSynchronously())
    }

    @MainActor func testChangedDestinationAndSettingsRequireReview() throws {
        let model = GlacierDeskModel()
        model.connectedProfile = "test"
        model.identity = AWSIdentity(userId: "user", account: "123", arn: "arn")
        model.selectedBucket = AWSBucket(name: "bucket", creationDate: nil)
        let file = try fixture().appendingPathComponent("source")
        try Data().write(to: file)
        let plan = try model.reviewUpload(file)
        model.prefix = "other/"
        model.startUpload(plan)
        XCTAssertFalse(model.transferActive)
        model.prefix = ""
        model.storageClass = "GLACIER"
        model.startUpload(plan)
        XCTAssertFalse(model.transferActive)
        XCTAssertFalse(model.canRetryTransfer)
    }

    @MainActor func testOlderInspectionCannotOverwriteLatest() async throws {
        let model = GlacierDeskModel()
        model.connectedProfile = "fake"
        model.selectedBucket = AWSBucket(name: "test", creationDate: nil)
        let decoder = JSONDecoder()
        let first = try decoder.decode(AWSObject.self, from: Data(#"{"Key":"a"}"#.utf8))
        let last = try decoder.decode(AWSObject.self, from: Data(#"{"Key":"b"}"#.utf8))
        await model.inspect(first) {
            await model.inspect(last) {
                try decoder.decode(AWSObjectMetadata.self, from: Data(#"{"Restore":"latest"}"#.utf8))
            }
            return try decoder.decode(AWSObjectMetadata.self, from: Data(#"{"Restore":"old"}"#.utf8))
        }
        XCTAssertEqual(model.metadata?.restore, "latest")
        XCTAssertEqual(model.selectedObject?.key, "b")
    }

    @MainActor func testFailedCompletionStillDeliversArchiveIDAndStopsQueue() async throws {
        let dir = try fixture()
        let queue = try DurableTransferQueue(fileURL: dir.appendingPathComponent("queue.sqlite"))
        let coordinator = LegacyUploadCoordinator(sessionID: UUID(), settings: UploadSettings(), queue: queue,
            service: AWSService(profile: "test", executableURL: dir.appendingPathComponent("unused")), vault: "v", region: "r")
        var delivered: String?
        let result = await coordinator.recordCompletion(index: 0, itemID: UUID(), archiveID: "archive-1", bytes: 42,
            onEvent: { event in
                if case let .completed(_, _, id, _, false) = event { delivered = id }
            }, persist: { throw CocoaError(.fileWriteOutOfSpace) })
        XCTAssertEqual(delivered, "archive-1")
        XCTAssertTrue(result.success)
        XCTAssertTrue(result.uncertain)
    }

    @MainActor func testMissingQueueStopsAfterSnapshotError() async throws {
        let dir = try fixture()
        let files = ["a","b"].map { dir.appendingPathComponent($0) }
        for file in files { try Data().write(to: file) }
        let plan = try FolderUploadPlan.build(roots: files, bucket: "bucket", prefix: "", profile: "fake",
                                              storageClass: "STANDARD", settings: UploadSettings())
        let session = try DurableTransferSession.s3Upload(from: plan, accountID: "123", storageClass: "STANDARD")
        let queue = try DurableTransferQueue(fileURL: dir.appendingPathComponent("queue.sqlite"))
        try FileManager.default.removeItem(at: files[0])
        var status = ""
        let result = await S3TransferCoordinator().uploadFolder(plan: plan, session: session, records: session.items,
            queue: queue, service: AWSService(profile: "fake", executableURL: dir.appendingPathComponent("unused"))) {
                if case let .status(text) = $0 { status = text }
            }
        XCTAssertTrue(result.persistenceFailed)
        XCTAssertEqual(result.failed, 1)
        XCTAssertTrue(status.contains("could not be saved"))
    }

    func testTimeoutAndCancellationOfUncooperativeCLI() async throws {
        let executable = try fixture().appendingPathComponent("aws")
        try Data("#!/bin/sh\ntrap '' INT TERM\nexec /bin/sleep 15\n".utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let runner = AWSCLICommandRunner(executableURL: executable, profile: "test")
        let start = ContinuousClock.now
        let cancelled = Task { try await runner.run(["sts"]) }
        try await Task.sleep(for: .milliseconds(200))
        cancelled.cancel()
        do { _ = try await runner.run(["sts"], timeout: 0.2); XCTFail("No timeout") }
        catch { XCTAssertTrue(error.localizedDescription.contains("timed out")) }
        do { _ = try await cancelled.value; XCTFail("No cancellation") }
        catch is CancellationError {}
        XCTAssertLessThan(start.duration(to: .now), .seconds(8))
    }
}
