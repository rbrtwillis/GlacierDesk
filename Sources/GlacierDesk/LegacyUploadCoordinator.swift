import Foundation

struct LegacyUploadRunResult: Equatable {
    enum StopReason: Equatable { case finished, requested, uncertainOutcome, cancelled }
    let succeeded: Int
    let failed: Int
    let processed: Int
    let total: Int
    let stopReason: StopReason
}

enum LegacyUploadEvent {
    case itemState(index: Int, text: String)
    case started(itemID: UUID, at: Date)
    case serviceStatus(index: Int, itemID: UUID, status: LegacyUploadStatus, startedAt: Date)
    case completed(index: Int, itemID: UUID, archiveID: String, bytes: Int64, persisted: Bool)
    case failed(index: Int, text: String)
}

/// Coordinates bounded parallel legacy file uploads and queue stop policy.
/// UI state and the operation for one file remain owned by the caller.
@MainActor struct LegacyUploadCoordinator {
    private let sessionID: UUID
    private let settings: UploadSettings
    private let queue: DurableTransferQueue
    private let service: AWSService
    private let vault: String
    private let region: String

    init(sessionID: UUID, settings: UploadSettings, queue: DurableTransferQueue,
         service: AWSService, vault: String, region: String) {
        self.sessionID = sessionID
        self.settings = settings
        self.queue = queue
        self.service = service
        self.vault = vault
        self.region = region
    }

    func upload(index: Int, item: FolderUploadItem, record: DurableTransferItem,
                onEvent: @escaping @MainActor (LegacyUploadEvent) -> Void) async -> (success: Bool, uncertain: Bool) {
        guard !Task.isCancelled else { return (false, false) }
        do {
            guard try await queue.claimLegacyItem(sessionID: sessionID, itemID: record.id) else {
                onEvent(.itemState(index: index, text: "Cancelled"))
                return (false, false)
            }
        } catch {
            onEvent(.itemState(index: index, text: "Queue error: \(error.localizedDescription)"))
            return (false, true)
        }

        onEvent(.itemState(index: index, text: "Preparing private snapshot"))
        let startedAt = Date()
        onEvent(.started(itemID: item.id, at: startedAt))
        var snapshotURL: URL?
        var submitted = false
        defer { if let snapshotURL { try? FileManager.default.removeItem(at: snapshotURL.deletingLastPathComponent()) } }
        do {
            let snapshot = try await item.snapshot()
            snapshotURL = snapshot
            try Task.checkCancellation()
            try await queue.updateItem(sessionID: sessionID, itemID: record.id, state: .inProgress,
                                       detail: "Upload request is starting; an interrupted result may be unknown.")
            submitted = true
            onEvent(.itemState(index: index, text: "Uploading"))
            let archiveID = try await service.uploadLegacyArchive(vault: vault, region: region, file: snapshot,
                description: item.key, settings: settings,
                status: { update in
                    Task { @MainActor in onEvent(.serviceStatus(index: index, itemID: item.id, status: update, startedAt: startedAt)) }
                })
            let bytes = ((try? FileManager.default.attributesOfItem(atPath: snapshot.path)[.size]) as? NSNumber)?.int64Value ?? 0
            return await recordCompletion(index: index, itemID: item.id, archiveID: archiveID, bytes: bytes,
                                          onEvent: onEvent) {
                try await queue.updateItem(sessionID: sessionID, itemID: record.id, state: .completed, detail: "Archive ID: \(archiveID)")
            }
        } catch {
            let state: DurableTransferItem.State = submitted ? .outcomeUnknown : .failed
            let detail = submitted
                ? "Outcome unknown: \(error.localizedDescription). Inspect Glacier before retrying."
                : "Upload did not reach AWS: \(error.localizedDescription)"
            do {
                try await queue.updateItem(sessionID: sessionID, itemID: record.id, state: state, detail: detail)
            } catch {
                onEvent(.failed(index: index, text: "Queue persistence failed; inspect AWS before retrying."))
                return (false, true)
            }
            onEvent(.failed(index: index, text: detail))
            return (false, submitted)
        }
    }

    // A failed write leaves the claimed row in progress, excluded from retry.
    func recordCompletion(index: Int, itemID: UUID, archiveID: String, bytes: Int64,
                          onEvent: @MainActor (LegacyUploadEvent) -> Void,
                          persist: () async throws -> Void) async -> (success: Bool, uncertain: Bool) {
        let persisted: Bool
        do { try await persist(); persisted = true }
        catch { persisted = false }
        onEvent(.completed(index: index, itemID: itemID, archiveID: archiveID, bytes: bytes, persisted: persisted))
        return (true, !persisted)
    }

    func run(total: Int, concurrency: Int, isStopRequested: @escaping @MainActor () -> Bool,
             operation: @escaping @MainActor (Int) async -> (success: Bool, uncertain: Bool),
             onProgress: @escaping @MainActor (Int, Int, Int, Int) -> Void) async -> LegacyUploadRunResult {
        let count = max(0, total)
        var scheduler = UploadScheduler(total: count, limit: min(16, max(1, concurrency)))
        var processed = 0, succeeded = 0, failed = 0
        var stopForUncertainOutcome = false

        await withTaskGroup(of: (Bool, Bool).self) { group in
            func schedule(_ index: Int) {
                group.addTask { @MainActor in await operation(index) }
            }
            while let index = scheduler.takeNext() { schedule(index) }
            while let (success, uncertain) = await group.next() {
                scheduler.finishOne()
                processed += 1
                if success { succeeded += 1 } else { failed += 1 }
                if uncertain { stopForUncertainOutcome = true; scheduler.stop() }
                onProgress(processed, count, succeeded, failed)

                if Task.isCancelled {
                    group.cancelAll()
                    scheduler.stop()
                } else if isStopRequested() {
                    scheduler.stop()
                }
                if let index = scheduler.takeNext() { schedule(index) }
            }
        }

        let reason: LegacyUploadRunResult.StopReason
        if Task.isCancelled { reason = .cancelled }
        else if isStopRequested() { reason = .requested }
        else if stopForUncertainOutcome { reason = .uncertainOutcome }
        else { reason = .finished }
        return LegacyUploadRunResult(succeeded: succeeded, failed: failed, processed: processed,
                                     total: count, stopReason: reason)
    }
}
