import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    @StateObject private var model = GlacierDeskModel()
    @State private var showUpload = false
    @State private var pendingUpload: ReviewedUpload?
    @State private var uploadURLAccess = false
    @State private var pendingRestore: AWSObject?
    @State private var showUploadConfirmation = false
    @State private var showRestoreConfirmation = false
    @State private var selectedSection = "Browse"
    @State private var showTransferSettings = false
    @State private var showLifecycle = false
    @State private var selectedKeys: Set<String> = []
    @State private var pendingRecovery: DurableTransferSession?
    @State private var showRecoveryConfirmation = false
    @State private var folderPlan: FolderUploadPlan?
    @State private var showFolderReview = false
    @State private var showTransferQueue = false
    @State private var showSpeedTest = false
    @State private var openQueueAfterReview = false
    @State private var queueRetryConfirmation = false
    @State private var selectedLegacyVault: LegacyVault?
    @State private var selectedLegacyVaultRegion = "us-east-1"
    @State private var legacyVaults: [LegacyVault] = []
    @State private var legacyVaultsLoadedRegion: String?
    @State private var legacyVaultsBusy = false
    @State private var legacyVaultsError: String?

    @State private var folderScopes: [URL] = []
    @State private var preparingDrop = false
    @State private var dropTargeted = false
    @AppStorage("bucketsExpanded") private var bucketsExpanded = true
    @AppStorage("legacyVaultsExpanded") private var legacyVaultsExpanded = true
    @AppStorage("legacyVaultRegion") private var legacyVaultRegion = "us-east-1"

    var body: some View {
        NavigationSplitView {
            ScrollView { sidebar }
                .frame(maxHeight: .infinity, alignment: .top)
                .background(GlacierTheme.sidebar)
        } detail: {
            Group {
                switch selectedSection {
                case "Activity": activityView
                case "Restores": restoresView
                case "Vaults":
                    if let profile = model.connectedProfile, let account = model.identity?.account,
                       let vault = selectedLegacyVault {
                        let region = selectedLegacyVaultRegion
                        LegacyVaultDetailView(profile: profile, accountID: account, region: region, vault: vault,
                                              externalBusy: $model.isBusy) { selectedLegacyVault = nil; selectedSection = "Browse" }
                    } else if model.identity == nil {
                        EmptyState(title: "Connect to AWS", icon: "link", detail: "Connect a profile to find legacy Glacier vaults.")
                    } else {
                        EmptyState(title: "Choose a legacy vault", icon: "archivebox",
                                   detail: "Expand Legacy Glacier in the sidebar, choose a Region, then load and select a vault.")
                    }
                default: browser
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(GlacierTheme.background)
        }
        .toolbar { toolbar }
        .onChange(of: model.selectedBucket?.name) { _ in selectedKeys = [] }
        .onChange(of: model.prefix) { _ in selectedKeys = [] }
        .onChange(of: model.connectedProfile) { _ in
            legacyVaults = []; legacyVaultsLoadedRegion = nil; selectedLegacyVault = nil; legacyVaultsError = nil
        }
        .onChange(of: legacyVaultRegion) { _ in
            legacyVaults = []; legacyVaultsLoadedRegion = nil; selectedLegacyVault = nil; legacyVaultsError = nil
        }
        .onChange(of: selectedKeys) { keys in
            if keys.count == 1, let key = keys.first, let object = model.objects.first(where: { $0.key == key }) { Task { await model.inspect(object) } }
            else { model.selectedObject = nil; model.metadata = nil }
        }
        .sheet(isPresented: $showLifecycle) {
            if let bucket = model.selectedBucket, let account = model.identity?.account, let profile = model.connectedProfile {
                LifecycleView(service: AWSService(profile: profile), bucket: bucket.name, account: account)
            }
        }
        .sheet(isPresented: $showFolderReview, onDismiss: {
            releaseFolderScopes()
            if openQueueAfterReview { openQueueAfterReview = false; showTransferQueue = true }
        }) {
            if let plan = folderPlan { folderReview(plan) }
        }
        .sheet(isPresented: $showTransferQueue) { transferQueueWindow }
        .sheet(isPresented: $showSpeedTest) {
            if let profile = model.connectedProfile, let account = model.identity?.account, let bucket = model.selectedBucket {
                UploadSpeedTestView(profile: profile, account: account, bucket: bucket.name, settings: speedTestSettings)
            }
        }
        .tint(GlacierTheme.accent)
        .task {
            model.loadRestores()
            await model.loadTransferHistory()
            await model.loadProfiles()
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 60_000_000_000)
                guard !Task.isCancelled else { break }
                await model.refreshRestores()
                if let profile = model.connectedProfile, let account = model.identity?.account {
                    await InventoryCaptureCoordinator.shared.poll(profile: profile, account: account)
                }
            }
        }
        .fileImporter(isPresented: $showUpload, allowedContentTypes: [.item], allowsMultipleSelection: false) { result in
            if case .success(let urls) = result, let url = urls.first {
                uploadURLAccess = url.startAccessingSecurityScopedResource()
                do {
                    pendingUpload = try model.reviewUpload(url)
                    showUploadConfirmation = true
                } catch {
                    if uploadURLAccess { url.stopAccessingSecurityScopedResource() }
                    uploadURLAccess = false
                    model.errorMessage = error.localizedDescription
                }
            } else if case .failure(let error) = result { model.errorMessage = error.localizedDescription }
        }
        .alert("GlacierDesk", isPresented: alertShown) {
            Button("OK", role: .cancel) { model.errorMessage = nil; model.notice = nil }
        } message: { Text(model.errorMessage ?? model.notice ?? "") }
        .confirmationDialog("Upload to S3?", isPresented: $showUploadConfirmation, titleVisibility: .visible) {
            Button("Upload \(pendingUpload?.item.file.lastPathComponent ?? "file")") {
                guard let plan = pendingUpload else { return }
                let url = plan.item.file
                model.startUpload(plan)
                if uploadURLAccess { url.stopAccessingSecurityScopedResource() }
                uploadURLAccess = false
                pendingUpload = nil
            }
            Button("Cancel", role: .cancel) {
                if let url = pendingUpload?.item.file, uploadURLAccess { url.stopAccessingSecurityScopedResource() }
                uploadURLAccess = false
                pendingUpload = nil
            }
        } message: {
            if let plan = pendingUpload {
                Text("s3://\(plan.bucket)/\(plan.item.key) · \(plan.storageClass) · \(plan.profile) (\(plan.account))\nAn existing key may be replaced. Storage and request charges may apply.")
            }
        }
        .confirmationDialog("Request archive restore?", isPresented: $showRestoreConfirmation, titleVisibility: .visible) {
            Button("Request \(model.restoreTier.rawValue) restore") {
                if let object = pendingRestore { Task { await model.restore(object) } }
            }
            Button("Cancel", role: .cancel) { pendingRestore = nil }
        } message: {
            Text("AWS may charge for retrieval and for the temporary restored copy. The request lasts 3 days. Check current S3 pricing before proceeding.")
        }
        .confirmationDialog("Retry saved S3 queue?", isPresented: $showRecoveryConfirmation, titleVisibility: .visible) {
            Button("Retry unfinished files") {
                if let session = pendingRecovery { Task { await model.resumeS3Transfer(session) } }
            }
            Button("Cancel", role: .cancel) { pendingRecovery = nil }
        } message: {
            Text("Interrupted uploads may already have completed in AWS. Inspect the destination first. Retrying starts those files again and can overwrite objects and incur charges; completed files are not retried.")
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                if let icon = NSImage(contentsOf: Bundle.main.bundleURL.appendingPathComponent("Contents/Resources/GlacierDesk.png")) {
                    Image(nsImage: icon).resizable().interpolation(.high).frame(width: 40, height: 40).clipShape(RoundedRectangle(cornerRadius: 9))
                } else {
                    Image(systemName: "snowflake").font(.title2).foregroundStyle(GlacierTheme.accent).frame(width: 40, height: 40)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text("GlacierDesk").font(.headline)
                    Text("S3 archive browser").font(.caption).foregroundStyle(.secondary)
                }
            }.padding(.horizontal, 14).padding(.top, 12)

            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("AWS profile").font(.callout.weight(.semibold))
                    Spacer()
                    if model.identity != nil {
                        Label("Connected", systemImage: "checkmark.circle.fill")
                            .font(.caption2.weight(.medium)).foregroundStyle(.green)
                    }
                }.padding(.horizontal, 14)
                HStack(spacing: 8) {
                    Picker("Profile", selection: $model.selectedProfile) {
                        if model.profiles.isEmpty { Text("No profiles found").tag("") }
                        ForEach(model.profiles, id: \.self) { Text($0).tag($0) }
                    }.labelsHidden().disabled(model.isBusy || model.identity != nil).frame(maxWidth: .infinity)
                    Button { Task { await model.loadProfiles() } } label: {
                        Image(systemName: "arrow.clockwise")
                    }.help("Reload AWS profiles")
                }.padding(.horizontal, 12)
                Button { Task { await model.connect() } } label: {
                    HStack { Image(systemName: model.identity == nil ? "link" : "checkmark.circle.fill"); Text(model.identity == nil ? "Connect" : "Reconnect") }
                        .frame(maxWidth: .infinity)
                }.buttonStyle(.borderedProminent).disabled(model.selectedProfile.isEmpty || model.isBusy).padding(.horizontal, 12)
                if let identity = model.identity {
                    HStack(alignment: .top, spacing: 8) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Account \(identity.account)").font(.caption.monospaced())
                            Text(identity.arn).font(.caption2).foregroundStyle(.secondary).lineLimit(2).textSelection(.enabled)
                        }.frame(maxWidth: .infinity, alignment: .leading)
                        Button { model.disconnect() } label: {
                            Image(systemName: "rectangle.portrait.and.arrow.right")
                        }
                        .buttonStyle(.borderless)
                        .help("Disconnect from AWS")
                        .accessibilityLabel("Disconnect from AWS")
                        .disabled(model.isBusy)
                    }.padding(10).background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
                        .padding(.horizontal, 12)
                } else {
                    Text("Confirm the account and principal before browsing or transferring objects.")
                        .font(.caption).foregroundStyle(.secondary).padding(.horizontal, 14)
                }
            }

            Divider().padding(.horizontal, 12)
            VStack(spacing: 2) {
                SidebarNavigationRow(title: "Browse", symbol: "externaldrive", isSelected: selectedSection == "Browse") { selectedSection = "Browse" }
                SidebarNavigationRow(title: "Activity", symbol: "clock.arrow.circlepath", isSelected: selectedSection == "Activity") { selectedSection = "Activity" }
                SidebarNavigationRow(title: "Restores", symbol: "archivebox", isSelected: selectedSection == "Restores") { selectedSection = "Restores" }
            }.padding(.horizontal, 12)

            VStack(alignment: .leading, spacing: 12) {
                StorageSidebarSection(title: "S3 buckets", symbol: "shippingbox.fill",
                                      summary: model.identity == nil ? "Connect to browse" : "\(model.buckets.count) available",
                                      isExpanded: $bucketsExpanded, isBusy: model.isBusy) {
                    if model.identity == nil {
                        Text("Connect to load buckets.").font(.caption).foregroundStyle(.secondary).padding(.vertical, 6).padding(.horizontal, 10)
                    } else if model.buckets.isEmpty {
                        Text("No buckets available.").font(.caption).foregroundStyle(.secondary).padding(.vertical, 6).padding(.horizontal, 10)
                    } else {
                        LazyVStack(spacing: 2) {
                            ForEach(model.buckets) { bucket in
                                StorageResourceRow(title: bucket.name, symbol: "bucket",
                                                   isSelected: model.selectedBucket?.id == bucket.id) {
                                    selectedSection = "Browse"; Task { await model.openBucket(bucket) }
                                }.disabled(model.isBusy)
                            }
                        }.padding(.leading, 8)
                    }
            }

                StorageSidebarSection(title: "Legacy Glacier", symbol: "archivebox.fill",
                                      summary: legacyVaultsLoadedRegion.map { "\(legacyVaults.count) in \($0)" } ?? "Region-based vaults",
                                      isExpanded: $legacyVaultsExpanded, isBusy: legacyVaultsBusy) {
                    if model.identity == nil, !legacyVaultsBusy {
                        Text("Connect to browse legacy vaults.").font(.caption).foregroundStyle(.secondary)
                            .padding(.vertical, 6).padding(.horizontal, 10)
                    } else {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 6) {
                                Picker("Region", selection: $legacyVaultRegion) {
                                    ForEach(LegacyVaultRegions.all, id: \.code) { item in
                                        Text("\(item.name) — \(item.code)").tag(item.code)
                                    }
                                }
                                .labelsHidden()
                                .frame(maxWidth: .infinity)
                                .disabled(legacyVaultsBusy || model.identity == nil)

                                Button { Task { await loadLegacyVaults() } } label: {
                                    Label(legacyVaultsLoadedRegion == legacyVaultRegion ? "Reload" : "Load", systemImage: "arrow.clockwise")
                                }.buttonStyle(.bordered).controlSize(.small)
                                .disabled(legacyVaultsBusy || model.connectedProfile == nil)
                                .help("Load vaults in the selected Region")
                            }

                            if let legacyVaultsError {
                                Text(legacyVaultsError).font(.caption2).foregroundStyle(.red).textSelection(.enabled)
                                    .padding(.horizontal, 10)
                            } else if legacyVaultsLoadedRegion == nil {
                                Text("Choose a Region, then load its vaults.").font(.caption).foregroundStyle(.secondary)
                                    .padding(.vertical, 6).padding(.horizontal, 10)
                            } else if legacyVaults.isEmpty {
                                Text("No vaults found in this Region.").font(.caption).foregroundStyle(.secondary)
                                    .padding(.vertical, 6).padding(.horizontal, 10)
                            } else {
                                LazyVStack(spacing: 2) {
                                    ForEach(legacyVaults) { vault in
                                        StorageResourceRow(title: vault.vaultName,
                                                           subtitle: "\(vault.numberOfArchives.map(String.init) ?? "—") archives",
                                                           symbol: "archivebox",
                                                           isSelected: selectedLegacyVault?.id == vault.id) {
                                            selectedLegacyVault = vault
                                            selectedLegacyVaultRegion = legacyVaultsLoadedRegion ?? legacyVaultRegion
                                            selectedSection = "Vaults"
                                        }
                                    }
                                }
                                .padding(.leading, 8)
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, 12)
            Spacer(minLength: 4)
            Text("AWS CLI profile selection is explicit. Choose a vault to manage its archives.")
                .font(.caption2).foregroundStyle(.tertiary).padding(14)
        }
        .frame(minWidth: 250, idealWidth: 320)
        .navigationSplitViewColumnWidth(min: 250, ideal: 320, max: 600)
        .background(GlacierTheme.sidebar)
    }

    @MainActor private func loadLegacyVaults() async {
        guard let profile = model.connectedProfile, model.identity != nil else { return }
        legacyVaultsBusy = true
        legacyVaultsError = nil
        legacyVaults = []
        legacyVaultsLoadedRegion = nil
        defer { legacyVaultsBusy = false }
        do {
            let region = legacyVaultRegion
            let result = try await AWSService(profile: profile).listLegacyVaults(region: region)
            guard model.connectedProfile == profile, legacyVaultRegion == region else { return }
            legacyVaults = result
            legacyVaultsLoadedRegion = region
            if let selectedLegacyVault, !result.contains(where: { $0.id == selectedLegacyVault.id }) {
                self.selectedLegacyVault = nil
            }
        } catch {
            legacyVaultsError = error.localizedDescription
        }
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            Button { showTransferQueue = true; Task { await model.loadTransferHistory() } } label: { Image(systemName: "list.bullet.rectangle") }
                .help("Transfer queue")
            Button { showTransferSettings.toggle() } label: { Image(systemName: "slider.horizontal.3") }
                .help("Upload settings")
                .disabled(model.isBusy)
                .popover(isPresented: $showTransferSettings) {
                    VStack(alignment: .leading, spacing: 14) {
                        Text("Upload settings").font(.headline)
                        Stepper("Multipart threshold: \(model.uploadThresholdMiB) MiB", value: $model.uploadThresholdMiB, in: 1...5120)
                        Stepper("Part size: \(model.uploadPartSizeMiB) MiB", value: $model.uploadPartSizeMiB, in: 5...5120)
                        Stepper("Multipart requests per file: \(model.uploadConnections)", value: $model.uploadConnections, in: 1...32)
                        Stepper("Legacy files at once: \(model.legacyParallelFiles)", value: $model.legacyParallelFiles, in: 1...16)
                        Text("Up to the file limit × multipart requests may run at once. Each active file uses temporary disk space.").font(.caption).foregroundStyle(.secondary)
                        Text("Files above the threshold use multipart upload. AWS may increase the part size for very large files. Settings apply to new uploads.")
                            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }.padding(18).frame(width: 340)
                }
            if model.selectedBucket != nil && selectedSection == "Browse" {
                Button { chooseBatchDirectory() } label: { Label("Download selected (\(selectedKeys.count))", systemImage: "arrow.down.doc") }
                    .disabled(selectedKeys.isEmpty || model.isBusy)
                Button { showLifecycle = true } label: { Image(systemName: "clock.badge.checkmark") }
                    .help("Configure incomplete upload cleanup").disabled(model.isBusy || model.identity == nil)
                Picker("Storage class", selection: $model.storageClass) {
                    Text("Standard").tag("STANDARD")
                    Text("Intelligent Tiering").tag("INTELLIGENT_TIERING")
                    Text("Glacier Instant").tag("GLACIER_IR")
                    Text("Glacier Flexible").tag("GLACIER")
                    Text("Deep Archive").tag("DEEP_ARCHIVE")
                }.frame(width: 175).help("Storage class for the next upload")
                Button { showSpeedTest = true } label: { Image(systemName: "speedometer") }
                    .help("Upload speed test").disabled(model.identity == nil || model.isBusy)
                Button { chooseBucketUpload() } label: { Label("Upload", systemImage: "arrow.up.doc") }
                    .disabled(model.identity == nil || model.selectedBucket == nil || model.isBusy)
            }
            Button { Task { await model.loadPage(reset: true) } } label: { Image(systemName: "arrow.clockwise") }
                .help("Refresh current location").disabled(selectedSection != "Browse" || model.selectedBucket == nil || model.isBusy)
        }
    }

    private var browser: some View {
        VStack(spacing: 0) {
            if model.identity == nil {
                welcome
            } else if model.selectedBucket == nil {
                EmptyState(title: "Choose a bucket", icon: "externaldrive", detail: "Select a bucket from the sidebar to browse its objects.")
            } else {
                locationHeader
                Divider()
                HStack(spacing: 0) {
                    objectBrowser
                    Divider()
                    inspector.frame(width: 290)
                }
            }
        }
        .overlay(alignment: .bottom) {
            if model.identity != nil && model.selectedBucket != nil {
                Text(dropTargeted ? "Drop to prepare upload" : "Drag files or folders here to upload")
                    .font(.caption).padding(8).background(.regularMaterial, in: Capsule()).padding(10)
                    .allowsHitTesting(false)
            }
        }
        .onDrop(of: [UTType.fileURL.identifier], isTargeted: $dropTargeted, perform: acceptDrop)
    }

    private var welcome: some View {
        VStack(spacing: 18) {
            Image(systemName: "snowflake").font(.system(size: 42, weight: .light)).foregroundStyle(GlacierTheme.accent)
            VStack(spacing: 6) {
                Text("Explore your S3 archives").font(.title2.weight(.semibold))
                Text("Choose a shared AWS profile, connect, and browse buckets and prefixes.")
                    .foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 420)
            }
            Button { Task { await model.connect() } } label: { Label("Connect to AWS", systemImage: "link") }
                .buttonStyle(.borderedProminent).disabled(model.selectedProfile.isEmpty || model.isBusy)
            if model.profiles.isEmpty {
                Text("No profiles detected yet. Set up an AWS profile with the AWS CLI, then reload.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var locationHeader: some View {
        HStack(spacing: 8) {
            Image(systemName: "bucket.fill").foregroundStyle(GlacierTheme.accent)
            Text(model.selectedBucket?.name ?? "").font(.headline).lineLimit(2).textSelection(.enabled).help(model.selectedBucket?.name ?? "")
            if !model.prefix.isEmpty {
                Text("/").foregroundStyle(.tertiary)
                Text(model.prefix).font(.callout.monospaced()).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            Text("\(model.objects.count) objects").font(.caption).foregroundStyle(.secondary)
        }.padding(.horizontal, 20).padding(.vertical, 14)
    }

    private var objectBrowser: some View {
        VStack(spacing: 0) {
            HStack {
                Text("NAME").frame(maxWidth: .infinity, alignment: .leading)
                Text("SIZE").frame(width: 90, alignment: .trailing)
                Text("STORAGE CLASS").frame(width: 150, alignment: .trailing)
            }.font(.caption2.weight(.semibold)).foregroundStyle(.secondary).padding(.horizontal, 16).padding(.vertical, 9)
            Divider()
            HStack {
                Button("← Parent folder") { Task { await model.openPrefix(parentPrefix(model.prefix)) } }
                    .disabled(model.prefix.isEmpty || model.isBusy)
                Button("Bucket root") { Task { await model.openPrefix("") } }
                    .disabled(model.prefix.isEmpty || model.isBusy)
                Text(model.prefix.isEmpty ? "/" : "/" + model.prefix)
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1).textSelection(.enabled)
                Spacer()
            }.padding(.horizontal, 16).padding(.vertical, 8)
            Divider()
            if model.objects.filter({ $0.key != model.prefix }).isEmpty && model.prefixes.isEmpty && !model.isBusy && !model.canLoadMore {
                EmptyState(title: "This folder is empty", icon: "folder", detail: "Upload a file or navigate to another folder.")
            } else {
                List(selection: $selectedKeys) {
                    ForEach(model.prefixes) { folder in
                        Button { Task { await model.openPrefix(folder.prefix) } } label: {
                            HStack { Label(folderName(folder.prefix), systemImage: "folder.fill").foregroundStyle(GlacierTheme.accent); Spacer(); Text("Folder").font(.caption).foregroundStyle(.secondary) }
                        }.buttonStyle(.plain)
                    }
                    ForEach(model.objects.filter { $0.key != model.prefix }) { object in
                        HStack {
                            Label(objectName(object.key), systemImage: archiveIcon(object.storageClass))
                                .lineLimit(2).help(object.key).frame(maxWidth: .infinity, alignment: .leading)
                            Text(formatSize(object.size)).font(.caption.monospacedDigit()).foregroundStyle(.secondary).frame(width: 90, alignment: .trailing)
                            Text(object.storageClass ?? "STANDARD").font(.caption).foregroundStyle(.secondary).frame(width: 150, alignment: .trailing).lineLimit(1)
                        }.tag(object.key).contentShape(Rectangle())
                    }
                }.listStyle(.plain)
                if model.canLoadMore {
                    Button { Task { await model.loadPage() } } label: {
                        HStack { Spacer(); Text("Load next page"); Image(systemName: "chevron.down"); Spacer() }.padding(9)
                    }.buttonStyle(.plain).background(Color(nsColor: .controlBackgroundColor))
                }
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var inspector: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if let object = model.selectedObject {
                    VStack(alignment: .leading, spacing: 5) {
                        Text("OBJECT DETAILS").font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                        Text(objectName(object.key)).font(.headline).lineLimit(3).textSelection(.enabled)
                    }
                    Divider()
                    detailRow("Key", object.key)
                    detailRow("Size", formatSize(model.metadata?.contentLength ?? object.size))
                    detailRow("Storage class", model.metadata?.storageClass ?? object.storageClass ?? "STANDARD")
                    detailRow("Modified", dateString(model.metadata?.lastModified ?? object.lastModified))
                    if let restore = model.metadata?.restore { restoreStatus(restore) }
                    else if isArchive(object.storageClass) {
                        Text("Archived object").font(.caption.weight(.medium)).padding(8).frame(maxWidth: .infinity, alignment: .leading)
                            .background(.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 7))
                        Text("Restore it before downloading. Retrieval charges may apply.").font(.caption).foregroundStyle(.secondary)
                    }
                    Divider()
                    if isArchive(object.storageClass) {
                        Picker("Retrieval tier", selection: $model.restoreTier) {
                            ForEach(availableRestoreTiers(for: model.selectedObject), id: \.self) { Text($0.rawValue).tag($0) }
                        }.pickerStyle(.menu)
                        Button { pendingRestore = object; showRestoreConfirmation = true } label: { Label("Request restore", systemImage: "shippingbox") }
                            .buttonStyle(.borderedProminent).frame(maxWidth: .infinity).disabled(model.isBusy || model.metadata == nil || isRestorePending(model.metadata?.restore))
                        Button { Task { await model.inspect(object) } } label: { Label("Refresh restore status", systemImage: "arrow.clockwise") }
                            .buttonStyle(.bordered).frame(maxWidth: .infinity).disabled(model.isBusy)
                    }
                    Button { chooseDownloadDestination(for: object) } label: { Label("Download…", systemImage: "arrow.down.doc") }
                        .buttonStyle(.bordered).frame(maxWidth: .infinity)
                        .disabled(model.isBusy || (isArchive(object.storageClass) && !isRestored(model.metadata?.restore)))
                    Link("S3 Glacier pricing", destination: URL(string: "https://aws.amazon.com/s3/pricing/")!)
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    EmptyState(title: "Select an object", icon: "doc.text.magnifyingglass", detail: "Details and archive actions will appear here.")
                }
            }
            .padding(16).frame(maxWidth: .infinity, alignment: .topLeading)
        }
    }

    private var activityView: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text("Activity").font(.title2.weight(.semibold))
                    Spacer()
                    Button("Transfer queue…") { showTransferQueue = true; Task { await model.loadTransferHistory() } }
                }.padding(20)
                Divider()
                if let status = model.transferStatus {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(status).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                        if let progress = model.transferProgress { ProgressView(value: progress) }
                        HStack {
                            if model.isBusy { Button("Cancel transfer") { model.cancelTransfer() } }
                            if model.canRetryTransfer { Button("Retry transfer") { model.retryLastTransfer() } }
                        }
                    }.padding(16)
                    Divider()
                }
                if !model.uploadQueue.isEmpty {
                    Text("Upload queue").font(.headline).padding(.horizontal, 20).padding(.top, 12)
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach(model.uploadQueue) { entry in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(entry.item.key).font(.callout).textSelection(.enabled)
                                Text(entry.state).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                            }.frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }.padding(16)
                    Divider()
                }
                let savedS3 = model.savedTransfers.filter { $0.kind == .s3Upload }
                if !savedS3.isEmpty {
                    Text("Saved upload queues").font(.headline).padding(.horizontal, 20).padding(.top, 12)
                    LazyVStack(alignment: .leading, spacing: 12) {
                        ForEach(savedS3) { session in
                            VStack(alignment: .leading, spacing: 4) {
                                Text(session.destination).font(.callout).textSelection(.enabled)
                                Text("Account \(session.accountID) · \(session.profile) · \(session.items.filter { $0.state == .completed }.count)/\(session.items.count) complete")
                                    .font(.caption).foregroundStyle(.secondary)
                                if session.items.contains(where: { [.queued, .failed, .interrupted].contains($0.state) }) {
                                    Button("Review and retry unfinished…") { pendingRecovery = session; showRecoveryConfirmation = true }
                                        .disabled(model.isBusy || model.connectedProfile != session.profile || model.identity?.account != session.accountID)
                                }
                            }.frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }.padding(16)
                    Divider()
                }
                if model.activity.isEmpty {
                    EmptyState(title: "No activity yet", icon: "clock.arrow.circlepath", detail: "Uploads, downloads, and restore requests will appear here.")
                        .padding(20)
                } else {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        ForEach(Array(model.activity.enumerated()), id: \.offset) { entry in
                            Label(entry.element, systemImage: "checkmark.circle")
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.vertical, 5)
                                .padding(.horizontal, 16)
                        }
                    }.padding(.vertical, 12)
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var speedTestSettings: UploadSettings {
        var settings = UploadSettings()
        settings.thresholdMiB = model.uploadThresholdMiB; settings.partSizeMiB = model.uploadPartSizeMiB; settings.connections = model.uploadConnections
        return settings
    }

    private var transferQueueWindow: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Transfer queue").font(.title2.weight(.semibold))
            if let status = model.transferStatus { Text(status).textSelection(.enabled) }
            if let progress = model.transferProgress { ProgressView(value: progress) }
            HStack {
                if model.transferActive { Button("Cancel transfer") { model.cancelTransfer() } }
                if model.canRetryTransfer { Button("Retry transfer") { model.retryLastTransfer() } }
                Spacer()
                Button("Refresh history") { Task { await model.loadTransferHistory() } }
            }
            List {
                if !model.uploadQueue.isEmpty {
                    Section("Current queue") {
                        ForEach(model.uploadQueue) { entry in
                            VStack(alignment: .leading) {
                                Text(entry.item.key).textSelection(.enabled)
                                Text(entry.state).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                            }
                        }
                    }
                }
                ForEach(model.savedTransfers.filter { $0.kind == .s3Upload }) { session in
                    Section("\(session.destination) · \(session.createdAt.formatted(date: .abbreviated, time: .shortened))") {
                        if session.items.contains(where: { [.queued, .failed, .interrupted].contains($0.state) }) {
                            Button("Review and retry unfinished…") { pendingRecovery = session; queueRetryConfirmation = true }
                                .disabled(model.transferActive || model.isBusy || model.connectedProfile != session.profile || model.identity?.account != session.accountID)
                        }
                        ForEach(session.items) { item in
                            VStack(alignment: .leading) {
                                Text(item.target).font(.caption.monospaced()).textSelection(.enabled)
                                Text(item.detail.map { "\(item.state.rawValue) · \($0)" } ?? item.state.rawValue).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                            }
                        }
                    }
                }
            }
            HStack { Spacer(); Button("Close") { showTransferQueue = false } }
        }.padding(18).frame(minWidth: 680, minHeight: 480)
        .task { await model.loadTransferHistory() }
        .confirmationDialog("Retry saved S3 queue?", isPresented: $queueRetryConfirmation, titleVisibility: .visible) {
            Button("Retry unfinished files") { if let session = pendingRecovery { Task { await model.resumeS3Transfer(session) } } }
            Button("Cancel", role: .cancel) { pendingRecovery = nil }
        } message: { Text("Interrupted uploads may already have completed in AWS. Inspect the destination first. Retrying starts those files again and can overwrite objects and incur charges; completed files are not retried.") }
    }

    private func folderReview(_ plan: FolderUploadPlan) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Review upload queue").font(.title2.weight(.semibold))
            Text("\(plan.items.count) files → s3://\(plan.bucket)/\(plan.prefix)").textSelection(.enabled)
            Text("Storage class: \(plan.storageClass) · Multipart threshold: \(plan.settings.thresholdMiB) MiB · Part size: \(plan.settings.partSizeMiB) MiB · Parallel requests: \(plan.settings.connections)").font(.caption)
            Text("Folders and subfolders are preserved. Existing objects with the same keys will be replaced; storage and request charges may apply. Empty folders and symbolic links are skipped. Each file is copied to private temporary storage before upload.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            List(plan.items) { item in Text(item.key).font(.caption.monospaced()).textSelection(.enabled) }
            HStack {
                Spacer()
                Button("Cancel") { showFolderReview = false }
                Button("Upload \(plan.items.count) files") {
                    model.startFolderUpload(plan)
                    openQueueAfterReview = true
                    showFolderReview = false
                    selectedSection = "Activity"
                }.buttonStyle(.borderedProminent)
            }
        }.padding(20).frame(width: 680, height: 520)
    }

    private func releaseFolderScopes() {
        for url in folderScopes { url.stopAccessingSecurityScopedResource() }
        folderScopes = []
        folderPlan = nil
    }

    @MainActor private func chooseBucketUpload() {
        guard selectedSection == "Browse", model.identity != nil, let bucket = model.selectedBucket?.name,
              let profile = model.connectedProfile, !model.isBusy, !preparingDrop else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = true; panel.canChooseDirectories = true; panel.allowsMultipleSelection = true
        panel.prompt = "Choose"
        guard panel.runModal() == .OK else { return }
        let roots = panel.urls, prefix = model.prefix, storageClass = model.storageClass
        for url in roots where url.startAccessingSecurityScopedResource() { folderScopes.append(url) }
        var settings = UploadSettings(); settings.thresholdMiB = model.uploadThresholdMiB; settings.partSizeMiB = model.uploadPartSizeMiB; settings.connections = model.uploadConnections
        preparingDrop = true
        Task { @MainActor in
            defer { preparingDrop = false }
            do {
                let plan = try await Task.detached(priority: .userInitiated) {
                    try FolderUploadPlan.build(roots: roots, bucket: bucket, prefix: prefix, profile: profile, storageClass: storageClass, settings: settings)
                }.value
                guard model.connectedProfile == profile, model.selectedBucket?.name == bucket, model.prefix == prefix, !model.isBusy else { throw FolderUploadError.message("The destination changed while preparing the queue. Choose the files again.") }
                folderPlan = plan; showFolderReview = true
            } catch { releaseFolderScopes(); model.errorMessage = error.localizedDescription }
        }
    }

    private func acceptDrop(_ providers: [NSItemProvider]) -> Bool {
        guard selectedSection == "Browse", model.identity != nil, let bucket = model.selectedBucket?.name,
              let profile = model.connectedProfile, !model.isBusy, !preparingDrop else { return false }
        let prefix = model.prefix, storageClass = model.storageClass
        var settings = UploadSettings()
        settings.thresholdMiB = model.uploadThresholdMiB
        settings.partSizeMiB = model.uploadPartSizeMiB
        settings.connections = model.uploadConnections
        preparingDrop = true
        Task { @MainActor in
            defer { preparingDrop = false }
            do {
                var roots: [URL] = []
                for provider in providers {
                    let url: URL = try await withCheckedThrowingContinuation { continuation in
                        provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, error in
                            if let error { continuation.resume(throwing: error); return }
                            if let url = item as? URL { continuation.resume(returning: url); return }
                            if let data = item as? Data, let url = URL(dataRepresentation: data, relativeTo: nil) { continuation.resume(returning: url); return }
                            continuation.resume(throwing: FolderUploadError.message("Could not read a Finder item."))
                        }
                    }
                    guard url.isFileURL else { throw FolderUploadError.message("Only local files and folders can be uploaded.") }
                    roots.append(url)
                    if url.startAccessingSecurityScopedResource() { folderScopes.append(url) }
                }
                let plan = try await Task.detached(priority: .userInitiated) {
                    try FolderUploadPlan.build(roots: roots, bucket: bucket, prefix: prefix, profile: profile, storageClass: storageClass, settings: settings)
                }.value
                guard model.connectedProfile == profile, model.selectedBucket?.name == bucket, model.prefix == prefix, !model.isBusy else {
                    throw FolderUploadError.message("The destination changed while preparing the queue. Drop the folder again.")
                }
                folderPlan = plan
                showFolderReview = true
            } catch {
                releaseFolderScopes()
                model.errorMessage = error.localizedDescription
            }
        }
        return true
    }

    private var restoresView: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Restores").font(.title2.weight(.semibold))
                Spacer()
                Button("Refresh") { Task { await model.refreshRestores() } }.disabled(model.identity == nil)
            }.padding(20)
            Divider()
            if model.restores.isEmpty {
                EmptyState(title: "No restore requests", icon: "archivebox", detail: "Requests made in GlacierDesk appear here and are refreshed when connected.")
            } else {
                List(model.restores) { record in
                    VStack(alignment: .leading, spacing: 5) {
                        Text("\(record.bucket) / \(record.key)").font(.headline).textSelection(.enabled)
                        Text("Account \(record.account) · \(record.profile) · requested \(record.requested.formatted(date: .abbreviated, time: .shortened))").font(.caption).foregroundStyle(.secondary)
                        Text(record.status).font(.caption).textSelection(.enabled)
                    }.padding(.vertical, 5)
                }.listStyle(.plain)
            }
        }
    }

    private var alertShown: Binding<Bool> {
        Binding(get: { model.errorMessage != nil || model.notice != nil }, set: { if !$0 { model.errorMessage = nil; model.notice = nil } })
    }

    private func detailRow(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title.uppercased()).font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
            Text(value).font(.caption).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
        }
    }
    private func restoreStatus(_ value: String) -> some View {
        let restored = value.contains("ongoing-request=\"false\"")
        return VStack(alignment: .leading, spacing: 5) {
            Label(restored ? "Restore available" : "Restore in progress", systemImage: restored ? "checkmark.circle.fill" : "clock")
                .font(.caption.weight(.semibold)).foregroundColor(restored ? .green : .orange)
            Text(value.replacingOccurrences(of: "\"", with: "")).font(.caption2).foregroundStyle(.secondary).textSelection(.enabled)
        }.padding(9).frame(maxWidth: .infinity, alignment: .leading).background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
    }
    private func chooseDownloadDestination(for object: AWSObject) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = URL(fileURLWithPath: object.key).lastPathComponent
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        model.startDownload(object, to: url)
        showTransferQueue = true
    }
    private func chooseBatchDirectory() {
        let objects = model.objects.filter { selectedKeys.contains($0.key) }
        guard !objects.isEmpty else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true; panel.canChooseFiles = false; panel.allowsMultipleSelection = false
        panel.prompt = "Download here"
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        model.startBatchDownload(objects, to: folder)
        showTransferQueue = true
        selectedSection = "Activity"
    }
    private func availableRestoreTiers(for object: AWSObject?) -> [RestoreTier] {
        object?.storageClass?.uppercased() == "DEEP_ARCHIVE" ? [.standard, .bulk] : RestoreTier.allCases
    }
    private func folderName(_ value: String) -> String { String(value.dropLast().split(separator: "/").last ?? "") }
    private func objectName(_ value: String) -> String { URL(fileURLWithPath: value).lastPathComponent }
    private func parentPrefix(_ value: String) -> String {
        let trimmed = String(value.dropLast())
        guard let slash = trimmed.lastIndex(of: "/") else { return "" }
        return String(trimmed[...slash])
    }
    private func formatSize(_ bytes: Int64?) -> String {
        guard let bytes else { return "—" }
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
    private func dateString(_ date: Date?) -> String {
        guard let date else { return "—" }
        return date.formatted(date: .abbreviated, time: .shortened)
    }
    private func isArchive(_ storageClass: String?) -> Bool { ["GLACIER", "DEEP_ARCHIVE"].contains(storageClass?.uppercased() ?? "") }
    private func archiveIcon(_ storageClass: String?) -> String { isArchive(storageClass) ? "archivebox.fill" : "doc" }
    private func isRestored(_ value: String?) -> Bool { value?.contains("ongoing-request=\"false\"") == true }
    private func isRestorePending(_ value: String?) -> Bool { value?.contains("ongoing-request=\"true\"") == true }
}

private struct EmptyState: View {
    let title: String
    let icon: String
    let detail: String
    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: icon).font(.system(size: 30, weight: .light)).foregroundStyle(.secondary)
            Text(title).font(.headline)
            Text(detail).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 340)
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
