import Combine
import Foundation

@MainActor final class LegacyTransferState: ObservableObject {
    @Published var uploadQueue: [QueuedUpload] = []
    @Published var stopRequested = false
    @Published var queueProgress: Double = 0
    @Published var uploadStartedAt: Date?
    @Published var uploadBytesByItem: [UUID: Int64] = [:]
    @Published var uploadTimeByItem: [UUID: Date] = [:]
    @Published var uploadChecksumStart: [UUID: Date] = [:]
    @Published var uploadStageSummary: [UUID: String] = [:]
    @Published var activeUploadDetail: String?
    @Published var activeUploadToken: UUID?
    @Published var currentQueueIDs: [UUID: UUID] = [:]
    @Published private(set) var isRunning = false

    private var task: Task<Void, Never>?

    func start(_ operation: @escaping @MainActor () async -> Void) {
        guard task == nil else { return }
        stopRequested = false
        isRunning = true
        task = Task { [weak self] in
            await operation()
            self?.task = nil
            self?.isRunning = false
        }
    }

    func stopAfterActiveFiles() { stopRequested = true }
    func cancelActiveFiles() { task?.cancel() }
}
