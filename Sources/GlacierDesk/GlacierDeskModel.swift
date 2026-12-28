import Combine
import SwiftUI

struct ReviewedUpload {
    let item: FolderUploadItem
    let profile, account, bucket, prefix, storageClass: String
    let settings: UploadSettings
}

struct RestoreRecord: Codable, Identifiable {
    var id = UUID()
    var profile: String
    var account: String
    var bucket: String
    var key: String
    var requested: Date
    var status: String
}

@MainActor
final class GlacierDeskModel: ObservableObject {
    @Published var profiles: [String] = []
    @Published var selectedProfile = ""
    @Published var identity: AWSIdentity?
    @Published var buckets: [AWSBucket] = []
    @Published var selectedBucket: AWSBucket?
    @Published var objects: [AWSObject] = []
    @Published var prefixes: [AWSCommonPrefix] = []
    @Published var prefix = ""
    @Published var continuationToken: String?
    @Published var canLoadMore = false
    private var inspectionID = UUID()
    @Published var selectedObject: AWSObject? {
        didSet { inspectionID = UUID(); metadata = nil }
    }
    @Published var metadata: AWSObjectMetadata?
    @Published var isBusy = false
    @Published var errorMessage: String?
    @Published var notice: String?
    @Published var activity: [String] = []
    @Published var storageClass = "STANDARD"
    @Published var restoreTier: RestoreTier = .standard
    @Published var connectedProfile: String?
    @Published var restores: [RestoreRecord] = []
    let transfers = S3TransferState()
    private var transferObservation: AnyCancellable?
    var transferProgress: Double? { get { transfers.progress } set { transfers.progress = newValue } }
    var transferStatus: String? { get { transfers.status } set { transfers.status = newValue } }
    var uploadQueue: [QueuedUpload] { get { transfers.uploadQueue } set { transfers.uploadQueue = newValue } }
    var savedTransfers: [DurableTransferSession] { get { transfers.savedTransfers } set { transfers.savedTransfers = newValue } }
    @AppStorage("restoreRecords") private var restoreData = Data()
    @AppStorage("uploadThresholdMiB") var uploadThresholdMiB = 64
    @AppStorage("uploadPartSizeMiB") var uploadPartSizeMiB = 16
    @AppStorage("uploadConnections") var uploadConnections = 4
    @AppStorage("legacyParallelFiles") var legacyParallelFiles = 1

    init() {
        transferObservation = transfers.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
    }

    private var service: AWSService? {
        let profile = connectedProfile ?? selectedProfile
        return profile.isEmpty ? nil : AWSService(profile: profile)
    }

    func loadRestores() { restores = (try? JSONDecoder().decode([RestoreRecord].self, from: restoreData)) ?? [] }
    private func saveRestores() { if let data = try? JSONEncoder().encode(restores) { restoreData = data } }

    func refreshRestores() async {
        guard let service, let account = identity?.account, let profile = connectedProfile else { return }
        for record in restores where record.account == account && record.profile == profile {
            do {
                let metadata = try await service.headObject(bucket: record.bucket, key: record.key)
                if let index = restores.firstIndex(where: { $0.id == record.id }) {
                    restores[index].status = metadata.restore ?? "Archived or restore expired"
                }
            } catch {
                if let index = restores.firstIndex(where: { $0.id == record.id }) { restores[index].status = "Refresh failed: \(error.localizedDescription)" }
            }
        }
        saveRestores()
    }

    func cancelTransfer() { transfers.cancel() }
    func retryLastTransfer() { transfers.retry() }
    var canRetryTransfer: Bool { transfers.canRetry }
    var transferActive: Bool { transfers.isActive }
    private var uploadSettings: UploadSettings {
        var settings = UploadSettings()
        settings.thresholdMiB = uploadThresholdMiB
        settings.partSizeMiB = uploadPartSizeMiB
        settings.connections = uploadConnections
        return settings
    }

    func reviewUpload(_ url: URL) throws -> ReviewedUpload {
        guard let profile = connectedProfile, let account = identity?.account, let bucket = selectedBucket else {
            throw FolderUploadError.message("Connect a profile and select a bucket first.")
        }
        try uploadSettings.validate()
        return ReviewedUpload(item: try .single(url, prefix: prefix), profile: profile, account: account,
                              bucket: bucket.name, prefix: prefix, storageClass: storageClass, settings: uploadSettings)
    }

    func startUpload(_ plan: ReviewedUpload) {
        guard !transfers.isActive, !isBusy else { return }
        guard connectedProfile == plan.profile, identity?.account == plan.account, selectedBucket?.name == plan.bucket,
              prefix == plan.prefix, storageClass == plan.storageClass, uploadSettings == plan.settings else {
            transfers.clearRetry()
            errorMessage = "Account, destination or settings changed. Review the upload again."
            return
        }
        let url = plan.item.file
        let access = url.startAccessingSecurityScopedResource()
        transfers.start(retry: { [weak self] in self?.startUpload(plan) }) { [self] in
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            await upload(plan)
        }
    }

    private func transferStore() throws -> DurableTransferQueue {
        guard let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            throw DurableTransferQueueError.database("Application Support directory is unavailable.")
        }
        return try DurableTransferQueue.shared(fileURL: root.appendingPathComponent("GlacierDesk/transfers.sqlite"))
    }

    func loadTransferHistory() async {
        do { savedTransfers = try await transferStore().allSessions() }
        catch { errorMessage = "Could not load transfer history: \(error.localizedDescription)" }
    }

    func startFolderUpload(_ plan: FolderUploadPlan, resuming: (DurableTransferSession, [DurableTransferItem])? = nil) {
        guard !transfers.isActive, !isBusy, let account = identity?.account, connectedProfile == plan.profile,
              (resuming.map { $0.0.accountID == account } ?? (selectedBucket?.name == plan.bucket && prefix == plan.prefix)) else {
            errorMessage = "The selected account or destination changed. Prepare the upload again."
            return
        }
        let access = plan.roots.map { ($0, $0.startAccessingSecurityScopedResource()) }
        let uploadService = AWSService(profile: plan.profile)
        uploadQueue = plan.items.map { QueuedUpload(item: $0) }
        transfers.clearRetry()
        isBusy = true
        transfers.start { [self] in
            defer {
                for (url, granted) in access where granted { url.stopAccessingSecurityScopedResource() }
                isBusy = false
            }
            let queue: DurableTransferQueue
            let session: DurableTransferSession
            let durableItems: [DurableTransferItem]
            do {
                queue = try transferStore()
                if let resumed = resuming {
                    session = resumed.0; durableItems = resumed.1
                } else {
                    session = try await Task.detached(priority: .utility) {
                        try DurableTransferSession.s3Upload(from: plan, accountID: account, storageClass: plan.storageClass)
                    }.value
                    try await queue.add(session)
                    durableItems = session.items
                }
            } catch {
                transferStatus = "Could not save transfer queue; no upload started: \(error.localizedDescription)"
                await loadTransferHistory()
                return
            }
            let result = await S3TransferCoordinator().uploadFolder(plan: plan, session: session, records: durableItems,
                queue: queue, service: uploadService, onEvent: { [weak self] event in
                    guard let self else { return }
                    switch event {
                    case let .itemState(index, text):
                        guard self.uploadQueue.indices.contains(index) else { return }
                        self.uploadQueue[index].state = text
                    case let .progress(value): self.transferProgress = value < 0 ? nil : value
                    case let .status(text): self.transferStatus = text
                    }
                })
            activity.insert("Folder upload: \(result.succeeded) uploaded, \(result.failed) failed to \(plan.bucket)", at: 0)
            await loadTransferHistory()
        }
    }

    func resumeS3Transfer(_ session: DurableTransferSession) async {
        guard !transfers.isActive, !isBusy, let profile = connectedProfile, let account = identity?.account,
              session.kind == .s3Upload, let bucket = session.bucket, let prefix = session.prefix,
              let storage = session.storageClass, let threshold = session.thresholdMiB,
              let partSize = session.partSizeMiB, let connections = session.connections else {
            errorMessage = "Connect the original profile and account before retrying this queue."
            return
        }
        isBusy = true
        var scopes: [(URL, Bool)] = []
        var handedOff = false
        defer {
            for (url, active) in scopes where active { url.stopAccessingSecurityScopedResource() }
            if !handedOff { isBusy = false }
        }
        do {
            let current = try await AWSService(profile: profile).identity()
            guard current.account == account else { throw DurableTransferQueueError.accountMismatch(expected: account, actual: current.account) }
            let queue = try transferStore()
            let records = try await queue.retryableItems(sessionID: session.id, selectedProfile: profile, currentAccountID: current.account, confirmInterruptedS3: true)
            var seen = Set<String>()
            for record in records {
                guard let bookmark = record.rootBookmark else { throw DurableTransferQueueError.invalidSource("The saved folder bookmark is missing.") }
                var stale = false
                let root: URL
                do { root = try URL(resolvingBookmarkData: bookmark, options: [.withSecurityScope], relativeTo: nil, bookmarkDataIsStale: &stale) }
                catch { root = try URL(resolvingBookmarkData: bookmark, options: [], relativeTo: nil, bookmarkDataIsStale: &stale) }
                guard !stale else { throw DurableTransferQueueError.invalidSource("A saved folder bookmark is stale; prepare the queue again.") }
                if seen.insert(root.path).inserted { scopes.append((root, root.startAccessingSecurityScopedResource())) }
            }
            let items = try await queue.reconstructFolderItems(records)
            var settings = UploadSettings(); settings.thresholdMiB = threshold; settings.partSizeMiB = partSize; settings.connections = connections
            let plan = FolderUploadPlan(bucket: bucket, prefix: prefix, profile: profile, storageClass: storage,
                                        settings: settings, roots: scopes.map(\.0), items: items)
            isBusy = false
            startFolderUpload(plan, resuming: (session, records))
            handedOff = transfers.isActive
        } catch { errorMessage = "Could not retry saved queue: \(error.localizedDescription)" }
    }
    func startDownload(_ object: AWSObject, to destination: URL) {
        guard !transfers.isActive else { return }
        transfers.start(retry: { [weak self] in self?.startDownload(object, to: destination) }) { [self] in
            await download(object, to: destination)
        }
    }
    func startBatchDownload(_ objects: [AWSObject], to directory: URL) {
        guard !transfers.isActive, let service, let bucket = selectedBucket else { return }
        transfers.clearRetry()
        transfers.start { [self] in
            isBusy = true
            defer { isBusy = false }
            let result = await S3TransferCoordinator().downloadBatch(objects, bucket: bucket.name, directory: directory,
                service: service, onProgress: { [self] progress, status in
                    self.transferProgress = progress
                    self.transferStatus = status
                })
            transferProgress = result.cancelled ? nil : 1
            transferStatus = "\(result.cancelled ? "Cancelled. " : "")Downloaded \(result.completed) of \(objects.count)." +
                (result.skippedOrFailed.isEmpty ? "" : " Skipped or failed:\n" + result.skippedOrFailed.joined(separator: "\n"))
            activity.insert("Downloaded \(result.completed) of \(objects.count) selected objects", at: 0)
        }
    }

    func disconnect() {
        transfers.clearRetry()
        identity = nil; connectedProfile = nil; buckets = []; selectedBucket = nil
        objects = []; prefixes = []; selectedObject = nil; metadata = nil; prefix = ""
    }

    func loadProfiles() async {
        isBusy = true
        defer { isBusy = false }
        do {
            let found = try await AWSService(profile: "default").listProfiles()
            profiles = found
            if selectedProfile.isEmpty { selectedProfile = found.first ?? "" }
            if found.isEmpty { notice = "No shared AWS profiles were found. Configure one with `aws configure` or `aws configure sso`." }
        } catch { errorMessage = error.localizedDescription }
    }

    func connect() async {
        guard let service else { return }
        transfers.clearRetry()
        isBusy = true; errorMessage = nil; identity = nil; connectedProfile = nil; buckets = []; selectedBucket = nil
        defer { isBusy = false }
        do {
            let who = try await service.identity()
            identity = who
            connectedProfile = selectedProfile
            buckets = try await service.listBuckets()
            activity.insert("Connected as \(who.arn)", at: 0)
            await refreshRestores()
        } catch { errorMessage = error.localizedDescription }
    }

    func openBucket(_ bucket: AWSBucket) async {
        transfers.clearRetry()
        selectedBucket = bucket; prefix = ""; continuationToken = nil; objects = []; prefixes = []; selectedObject = nil
        await loadPage(reset: true)
    }

    func openPrefix(_ value: String) async {
        transfers.clearRetry()
        prefix = value; continuationToken = nil; objects = []; prefixes = []; selectedObject = nil
        await loadPage(reset: true)
    }

    func loadPage(reset: Bool = false) async {
        guard let service, let selectedBucket else { return }
        isBusy = true; errorMessage = nil
        defer { isBusy = false }
        do {
            let page = try await service.listObjects(bucket: selectedBucket.name,
                                                     prefix: prefix.isEmpty ? nil : prefix,
                                                     continuationToken: reset ? nil : continuationToken,
                                                     maxKeys: 500)
            if reset { objects = []; prefixes = [] }
            objects += page.contents ?? []
            prefixes += page.commonPrefixes ?? []
            continuationToken = page.nextContinuationToken
            canLoadMore = page.isTruncated == true && continuationToken != nil
        } catch { errorMessage = error.localizedDescription }
    }

    func inspect(_ object: AWSObject, fetch: (() async throws -> AWSObjectMetadata)? = nil) async {
        selectedObject = object
        let request = inspectionID
        guard let service, let bucket = selectedBucket else { return }
        do {
            let result: AWSObjectMetadata
            if let fetch { result = try await fetch() }
            else { result = try await service.headObject(bucket: bucket.name, key: object.key) }
            if request == inspectionID { metadata = result }
        } catch {
            if request == inspectionID { errorMessage = error.localizedDescription }
        }
    }

    private func upload(_ plan: ReviewedUpload) async {
        let url = plan.item.file
        isBusy = true
        transferStatus = "Uploading \(url.lastPathComponent)"; transferProgress = 0
        defer { isBusy = false }
        do {
            try await S3TransferCoordinator().uploadFile(plan.item, bucket: plan.bucket, account: plan.account,
                                     storageClass: plan.storageClass, settings: plan.settings,
                                     service: AWSService(profile: plan.profile),
                                     progress: { [weak self] value in Task { @MainActor in self?.transferProgress = value } })
            activity.insert("Uploaded \(url.lastPathComponent) to \(plan.bucket)", at: 0)
            transferStatus = "Upload complete"; transferProgress = 1; transfers.clearRetry()
            notice = "Upload complete."
            await loadPage(reset: true)
        } catch { transferStatus = Task.isCancelled ? "Upload cancelled; incomplete parts may remain in S3." : "Upload failed: \(error.localizedDescription)" }
    }

    func download(_ object: AWSObject, to destination: URL) async {
        guard let service, let bucket = selectedBucket else { return }
        isBusy = true
        transferStatus = "Downloading \(object.key)"; transferProgress = 0
        defer { isBusy = false }
        do {
            try await S3TransferCoordinator().downloadFile(object, bucket: bucket.name, destination: destination,
                                       service: service,
                                       progress: { [weak self] value in Task { @MainActor in self?.transferProgress = value } })
            transferStatus = "Download complete"; transferProgress = 1; transfers.clearRetry()
            activity.insert("Downloaded \(object.key)", at: 0); notice = "Download complete."
        } catch { transferStatus = Task.isCancelled ? "Download cancelled" : "Download failed: \(error.localizedDescription)" }
    }

    func restore(_ object: AWSObject) async {
        guard let service, let bucket = selectedBucket else { return }
        isBusy = true; errorMessage = nil
        defer { isBusy = false }
        do {
            try await service.restore(bucket: bucket.name, key: object.key, days: 3, tier: restoreTier)
            if let account = identity?.account, let profile = connectedProfile {
                restores.removeAll { $0.account == account && $0.bucket == bucket.name && $0.key == object.key }
                restores.insert(RestoreRecord(profile: profile, account: account, bucket: bucket.name, key: object.key, requested: Date(), status: "Restore requested; awaiting AWS status"), at: 0)
                saveRestores()
            }
            activity.insert("Restore requested for \(object.key) (\(restoreTier.rawValue))", at: 0)
            notice = "Restore request submitted. Refresh object details to check its status. AWS retrieval and temporary-copy charges may apply."
            if selectedBucket?.name == bucket.name, selectedObject?.key == object.key { await inspect(object) }
        } catch { errorMessage = error.localizedDescription }
    }
}
