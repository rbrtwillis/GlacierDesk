import Foundation

struct S3FolderUploadResult: Equatable {
    let succeeded: Int
    let failed: Int
    let cancelled: Bool
    let persistenceFailed: Bool
}

struct S3BatchDownloadResult: Equatable {
    let completed: Int
    let skippedOrFailed: [String]
    let cancelled: Bool
}

enum S3FolderUploadEvent {
    case itemState(index: Int, text: String)
    case progress(Double)
    case status(String)
}

/// Owns S3 folder transfer execution while the model owns app presentation and session setup.
@MainActor struct S3TransferCoordinator {
    func uploadFile(_ item: FolderUploadItem, bucket: String, account: String, storageClass: String,
                    settings: UploadSettings, service: AWSService,
                    progress: @escaping @Sendable (Double) -> Void) async throws {
        let snapshot = try await item.snapshot()
        defer { try? FileManager.default.removeItem(at: snapshot.deletingLastPathComponent()) }
        let current = try await service.identity()
        guard current.account == account else {
            throw DurableTransferQueueError.accountMismatch(expected: account, actual: current.account)
        }
        try Task.checkCancellation()
        try await service.upload(fileURL: snapshot, bucket: bucket, key: item.key, storageClass: storageClass,
                                 settings: settings, progress: progress)
    }

    func downloadFile(_ object: AWSObject, bucket: String, destination: URL,
                      service: AWSService, progress: @escaping @Sendable (Double) -> Void) async throws {
        try await service.download(bucket: bucket, key: object.key, to: destination, progress: progress)
    }

    func downloadBatch(_ objects: [AWSObject], bucket: String, directory: URL, service: AWSService,
                       onProgress: @escaping @MainActor (Double, String) -> Void) async -> S3BatchDownloadResult {
        var completed = 0
        var skipped: [String] = []
        for (index, object) in objects.enumerated() {
            if Task.isCancelled { break }
            let filename = URL(fileURLWithPath: object.key).lastPathComponent
            let destination = directory.appendingPathComponent(filename)
            onProgress(Double(index) / Double(max(1, objects.count)), "Downloading \(index + 1) of \(objects.count): \(filename)")
            if filename.isEmpty || FileManager.default.fileExists(atPath: destination.path) {
                skipped.append("\(object.key): destination already exists or name is invalid")
                continue
            }
            do {
                if ["GLACIER", "DEEP_ARCHIVE"].contains(object.storageClass?.uppercased() ?? "") {
                    let metadata = try await service.headObject(bucket: bucket, key: object.key)
                    guard metadata.restore?.contains("ongoing-request=\"false\"") == true else {
                        skipped.append("\(object.key): restore required or pending")
                        continue
                    }
                }
                try await service.download(bucket: bucket, key: object.key, to: destination, overwrite: false)
                completed += 1
            } catch {
                if Task.isCancelled { break }
                skipped.append("\(object.key): \(error.localizedDescription)")
            }
        }
        return S3BatchDownloadResult(completed: completed, skippedOrFailed: skipped, cancelled: Task.isCancelled)
    }

    func uploadFolder(plan: FolderUploadPlan, session: DurableTransferSession,
                      records: [DurableTransferItem], queue: DurableTransferQueue, service: AWSService,
                      onEvent: @escaping @MainActor (S3FolderUploadEvent) -> Void) async -> S3FolderUploadResult {
        var succeeded = 0, failed = 0, persistenceFailed = false
        for index in plan.items.indices {
            if Task.isCancelled { break }
            let item = plan.items[index]
            onEvent(.itemState(index: index, text: "Preparing secure snapshot"))
            onEvent(.status("Uploading \(index + 1) of \(plan.items.count): \(item.key)"))
            onEvent(.progress(Double(index) / Double(plan.items.count)))
            var submitted = false
            do {
                let snapshot = try await item.snapshot()
                defer { try? FileManager.default.removeItem(at: snapshot.deletingLastPathComponent()) }
                do {
                    try await queue.updateItem(sessionID: session.id, itemID: records[index].id, state: .inProgress,
                                               detail: "Upload started; completion may be uncertain after interruption.")
                } catch { persistenceFailed = true; throw error }
                submitted = true
                onEvent(.itemState(index: index, text: "Uploading"))
                try await service.upload(fileURL: snapshot, bucket: plan.bucket, key: item.key,
                                         storageClass: plan.storageClass, settings: plan.settings,
                    progress: { fraction in
                        Task { @MainActor in onEvent(.progress((Double(index) + fraction) / Double(plan.items.count))) }
                    })
                do { try await queue.updateItem(sessionID: session.id, itemID: records[index].id, state: .completed) }
                catch { persistenceFailed = true; throw error }
                onEvent(.itemState(index: index, text: "Complete"))
                succeeded += 1
            } catch {
                let state: DurableTransferItem.State = submitted ? .interrupted : .failed
                do {
                    try await queue.updateItem(sessionID: session.id, itemID: records[index].id,
                                               state: state, detail: error.localizedDescription)
                } catch {
                    persistenceFailed = true
                    onEvent(.status("Queue persistence failed. Stop and inspect AWS before retrying: \(error.localizedDescription)"))
                    failed += 1
                    break
                }
                if Task.isCancelled {
                    onEvent(.itemState(index: index, text: "Cancelled"))
                    break
                }
                onEvent(.itemState(index: index, text: "Failed: \(error.localizedDescription)"))
                failed += 1
                if persistenceFailed { break }
            }
        }

        if Task.isCancelled && !persistenceFailed {
            for index in plan.items.indices where index < records.count {
                // Pending UI rows remain clearly marked; durable state stays queued for review/resume.
                if index >= succeeded + failed { onEvent(.itemState(index: index, text: "Cancelled")) }
            }
            onEvent(.progress(-1))
            onEvent(.status("Cancelled: \(succeeded) uploaded, \(failed) failed. Incomplete multipart parts may remain in S3."))
        } else if persistenceFailed {
            onEvent(.progress(-1))
            onEvent(.status("Queue stopped because its state could not be saved. Inspect AWS before retrying."))
        } else {
            onEvent(.progress(1))
            onEvent(.status("Upload queue finished: \(succeeded) uploaded, \(failed) failed."))
        }
        return S3FolderUploadResult(succeeded: succeeded, failed: failed, cancelled: Task.isCancelled,
                                    persistenceFailed: persistenceFailed)
    }
}
