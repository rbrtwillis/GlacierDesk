import Combine
import Foundation

@MainActor final class S3TransferState: ObservableObject {
    @Published var progress: Double?
    @Published var status: String?
    @Published var uploadQueue: [QueuedUpload] = []
    @Published var savedTransfers: [DurableTransferSession] = []
    @Published private(set) var isActive = false

    private var task: Task<Void, Never>?
    private var retryAction: (() -> Void)?

    var canRetry: Bool { !isActive && retryAction != nil }

    func start(retry: (() -> Void)? = nil, operation: @escaping @MainActor () async -> Void) {
        guard task == nil else { return }
        retryAction = retry
        isActive = true
        task = Task { [weak self] in
            await operation()
            self?.task = nil
            self?.isActive = false
        }
    }

    func cancel() {
        task?.cancel()
        status = "Cancelling…"
    }

    func retry() { retryAction?() }
    func clearRetry() { retryAction = nil }
}
