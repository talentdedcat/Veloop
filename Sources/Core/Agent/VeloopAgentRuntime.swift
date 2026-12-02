import AppKit
import Foundation

public final class VeloopAgentRuntime {
    private let paths: StoragePaths
    private let configurationStore: ConfigurationStore
    private let historyStore: HistoryStore
    private let capturer: PasteboardCapturer
    private let permissions: EventPermissionController
    private let monitor: PasteboardMonitor
    private let processLock: ProcessLock
    private let previewPreference: PreviewContentPreference
    private let livePasteboardBinding = LivePasteboardBinding()
    private let caretLocator: CaretLocator
    private var inputSubsystem: InputSubsystemCoordinator!
    private var permissionRecoveryMonitor: PermissionRecoveryMonitor!
    private let stateLock = NSLock()
    private var activeServer: AgentServer?
    private var workspaceObservers: [NSObjectProtocol] = []
    private var configuration: Configuration
    private var enabled: Bool
    private var started = false

    public init() throws {
        let paths = try StoragePaths.userDefault()
        try paths.createDirectories()
        let configurationStore = ConfigurationStore(url: paths.configuration)
        let configuration: Configuration
        do {
            configuration = try configurationStore.load()
        } catch {
            AppLogger.failure(category: "configuration-load", error: error)
            try? FileManager.default.moveItem(
                at: paths.configuration,
                to: paths.corrupted.appendingPathComponent("config-\(UUID().uuidString).json")
            )
            try configurationStore.save(.default)
            configuration = .default
        }

        let blobStore = try BlobStore(rootURL: paths.blobs)
        let fileStore = try FileSnapshotStore(rootURL: paths.files)
        let historyStore = try HistoryStore(
            paths: paths,
            configuration: configuration,
            blobStore: blobStore,
            fileStore: fileStore
        )
        // Synthetic events stop key recursion, while this transaction stops pasteboard recapture;
        // neither mechanism alone covers both independent system event streams.
        let transaction = RestorationTransaction()
        let capturer = PasteboardCapturer(
            blobStore: blobStore,
            fileStore: fileStore,
            policy: PasteboardCapturePolicy(configuration: configuration),
            maximumSingleSnapshotBytes: configuration.effectiveMaximumSnapshotBytes
        )
        let restorer = PasteboardRestorer(
            blobStore: blobStore,
            fileStore: fileStore,
            transaction: transaction
        )
        let permissions = EventPermissionController()
        let injector = PasteEventInjector()
        let previewPreference = PreviewContentPreference(value: configuration.showContentPreviews)
        let languageStore = AppLanguageStore()
        var recoverPaletteSelection: (() -> Void)?
        let caretLocator = CaretLocator(
            query: PaletteCaretClient(onPortUnavailable: {
                recoverPaletteSelection?()
            })
        )
        let placementResolver = FocusStackPlacementResolver(caretBounds: {
            caretLocator.currentCaretLocation()?.globalRect
        })
        let placementSession = FocusStackPlacementSession {
            placementResolver.frame(panelSize: FocusStackPanelSurface.size)
        }
        let focusStackPresenter = FocusStackPresenter(
            surface: FocusStackPanelSurface(imageLoader: ImagePreviewLoader(blobReader: blobStore)),
            frameBuilder: FocusStackFrameBuilder(
                previewBuilder: PastePreviewBuilder(
                    blobReader: blobStore,
                    language: { languageStore.language }
                ),
                snapshot: { historyStore.snapshot(id: $0) },
                acquireLease: { historyStore.acquireLease(for: $0) }
            ),
            showContent: { previewPreference.value },
            placement: {
                placementSession.frame()
            }
        )
        let presentationRelay = CyclePresentationRelay { event in
            focusStackPresenter.handle(event)
            switch event {
            case .selected:
                break
            case .cancelled, .committing, .interrupted:
                placementSession.reset()
            }
        }

        self.paths = paths
        self.configurationStore = configurationStore
        self.historyStore = historyStore
        self.capturer = capturer
        self.permissions = permissions
        self.previewPreference = previewPreference
        self.caretLocator = caretLocator
        self.configuration = configuration
        self.enabled = configuration.startEnabled
        self.processLock = ProcessLock(url: paths.processLock)
        let livePasteboardBinding = self.livePasteboardBinding
        self.monitor = PasteboardMonitor(
            capturer: capturer,
            historyStore: historyStore,
            transaction: transaction,
            pollIntervalMilliseconds: configuration.pollIntervalMilliseconds,
            onLiveSnapshotRecorded: { snapshotID, changeCount in
                livePasteboardBinding.record(snapshotID: snapshotID, changeCount: changeCount)
            }
        )
        let postPaste = { injector.postPaste() }
        let cyclePreparationQueue = DispatchQueue(
            label: "com.veloop.cycle-preparation",
            qos: .userInteractive
        )

        let cycleController = PasteCycleController(
            historyIDs: { historyStore.snapshotIDs() },
            canCycle: { [weak self] in
                self?.isEnabled == true
            },
            canContinueCycle: { [weak self] in
                self?.isEnabled == true
            },
            prepareCycle: { [weak permissions] completion in
                if Thread.isMainThread {
                    caretLocator.captureMainThreadContext()
                    placementResolver.captureMainThreadScreens()
                }
                let preparePlacement = placementSession.makePreparation()
                cyclePreparationQueue.async {
                    guard permissions?.status().canCycle == true,
                          preparePlacement() else {
                        completion(nil)
                        return
                    }
                    let ids = historyStore.snapshotIDs()
                    completion(ids.isEmpty ? nil : ids)
                }
            },
            present: presentationRelay.publish,
            fallbackPaste: {
                _ = postPaste()
            },
            commit: { snapshotID in
                guard let lease = historyStore.acquireLease(for: snapshotID) else {
                    _ = postPaste()
                    return
                }
                defer { lease.release() }
                guard let snapshot = historyStore.snapshot(id: snapshotID) else {
                    _ = postPaste()
                    return
                }
                let shouldSkipRestore = livePasteboardBinding.matches(
                    snapshotID: snapshotID,
                    changeCount: NSPasteboard.general.changeCount
                ) && !Self.livePasteboardNeedsIconCleanup(
                    pasteboard: .general,
                    snapshot: snapshot
                )
                if !shouldSkipRestore {
                    do {
                        let receipt = try restorer.restore(snapshot, to: .general)
                        livePasteboardBinding.record(
                            snapshotID: snapshotID,
                            changeCount: receipt.changeCount
                        )
                    } catch {
                        AppLogger.failure(category: "restore", error: error)
                        _ = postPaste()
                        return
                    }
                }
                guard postPaste() else { return }
                do {
                    _ = try historyStore.markRecentlyUsed(snapshotID)
                } catch {
                    AppLogger.failure(category: "history-lru", error: error)
                }
            }
        )
        let eventTap = EventTapManager(controller: cycleController)
        self.inputSubsystem = InputSubsystemCoordinator(
            startListening: { eventTap.start() },
            stopListening: { eventTap.stop() },
            activatePalette: {
                MainActor.assumeIsolated {
                    PaletteInputSourceActivator.activateDuringStartup()
                }
            },
            deactivatePalette: {
                _ = PaletteInputSourceActivator.deactivate()
            }
        )
        self.permissionRecoveryMonitor = PermissionRecoveryMonitor(
            readStatus: { [weak permissions] in
                permissions?.status() ?? EventPermissionStatus(
                    listenEvents: false,
                    postEvents: false,
                    accessibility: false
                )
            },
            onRecovered: { [weak self] status in
                self?.synchronizeInputSubsystem(accessibility: status.accessibility)
            }
        )
        eventTap.onUnexpectedStop = { [weak self] in
            guard let self else { return }
            self.inputSubsystem.listenerStoppedUnexpectedly()
            self.permissionRecoveryMonitor.start()
        }
        recoverPaletteSelection = { [weak self] in
            DispatchQueue.main.async { [weak self] in
                self?.ensurePaletteSelectedIfRunning()
            }
        }
    }

    public func start() throws {
        precondition(Thread.isMainThread)
        guard !started else {
            return
        }
        try processLock.acquire()

        let runtimeServer = AgentServer(socketURL: paths.socket) { [weak self] request in
            self?.handle(request) ?? .failure("agent is stopping")
        }
        try replaceServerAndStart(runtimeServer)
        monitor.start()
        monitor.setEnabled(isEnabled)
        synchronizeInputSubsystem()
        installWorkspaceLifecycleObservers()
        started = true
        AppLogger.lifecycle("started")
    }

    public func stop() {
        precondition(Thread.isMainThread)
        guard started else {
            return
        }
        removeWorkspaceLifecycleObservers()
        inputSubsystem.stop()
        permissionRecoveryMonitor.stop()
        monitor.stop()
        activeServer?.stop()
        processLock.release()
        started = false
        AppLogger.lifecycle("stopped")
    }

    private var isEnabled: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return enabled
    }

    private func replaceServerAndStart(_ server: AgentServer) throws {
        activeServer = server
        try server.start()
    }

    private func handle(_ request: AgentRequest) -> AgentResponse {
        switch request.command {
        case "status":
            return .success("enabled=\(isEnabled)\nhistoryCount=\(historyStore.count)\nstorageBytes=\(historyStore.storageBytes)")
        case "pause":
            return setEnabled(false)
        case "resume":
            return setEnabled(true)
        case "clear":
            do {
                try historyStore.clear()
                livePasteboardBinding.clear()
                return .success("cleared")
            } catch {
                return .failure("clear failed")
            }
        case "count":
            return .success(String(historyStore.count))
        case "storage":
            return .success(String(historyStore.storageBytes))
        case "doctor":
            let status = permissions.status()
            let paletteStatus = PaletteInputSourceActivator.status()
            return .success(
                "listenEvents=\(status.listenEvents)\n" +
                    "postEvents=\(status.postEvents)\n" +
                    "accessibility=\(status.accessibility)\n" +
                    "paletteInstalled=\(paletteStatus.installed)\n" +
                    "paletteEnabled=\(paletteStatus.enabled)\n" +
                    "paletteSelected=\(paletteStatus.selected)"
            )
        case "caret-diagnostic":
            return encodedResponse(caretLocator.diagnosticReport())
        case "config-get":
            return configurationResponse()
        case "config-set":
            return setConfiguration(arguments: request.arguments)
        case "control-state":
            return encodedResponse(controlState())
        case "control-update":
            return applyControlUpdate(arguments: request.arguments)
        default:
            return .failure("unknown command")
        }
    }

    private func setEnabled(_ value: Bool) -> AgentResponse {
        stateLock.lock()
        enabled = value
        configuration.startEnabled = value
        let updated = configuration
        stateLock.unlock()
        do {
            try configurationStore.save(updated)
            DispatchQueue.main.async { [weak self] in
                self?.monitor.setEnabled(value)
                self?.synchronizeInputSubsystem()
            }
            return .success(value ? "resumed" : "paused")
        } catch {
            return .failure("configuration save failed")
        }
    }

    private func configurationResponse() -> AgentResponse {
        stateLock.lock()
        let value = configuration
        stateLock.unlock()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(value), let output = String(data: data, encoding: .utf8) else {
            return .failure("configuration encoding failed")
        }
        return .success(output)
    }

    private func controlState() -> ControlState {
        stateLock.lock()
        let currentConfiguration = configuration
        let currentEnabled = enabled
        stateLock.unlock()
        let permissionStatus = permissions.status()
        synchronizeInputSubsystemOnMain(permissionStatus)
        return ControlState(
            enabled: currentEnabled,
            historyCount: historyStore.count,
            storageBytes: historyStore.storageBytes,
            configuration: currentConfiguration,
            permissions: permissionStatus
        )
    }

    private func synchronizeInputSubsystemOnMain(_ permissionStatus: EventPermissionStatus) {
        let synchronize = { [weak self] in
            self?.synchronizeInputSubsystem(accessibility: permissionStatus.accessibility)
        }
        if Thread.isMainThread {
            synchronize()
        } else {
            DispatchQueue.main.sync(execute: synchronize)
        }
    }

    private func applyControlUpdate(arguments: [String]) -> AgentResponse {
        guard arguments.count == 1,
              let data = arguments[0].data(using: .utf8),
              let update = try? JSONDecoder().decode(ControlUpdate.self, from: data) else {
            return .failure("invalid control update")
        }

        stateLock.lock()
        var updatedConfiguration = configuration
        let previousConfiguration = configuration
        var updatedEnabled = enabled
        stateLock.unlock()

        if let value = update.enabled {
            updatedEnabled = value
            updatedConfiguration.startEnabled = value
        }
        if let value = update.showContentPreviews {
            updatedConfiguration.showContentPreviews = value
        }
        if let value = update.maximumHistoryCount {
            updatedConfiguration.maximumHistoryCount = value
        }
        if let value = update.maximumDiskBytes {
            updatedConfiguration.maximumDiskBytes = value
        }

        do {
            try updatedConfiguration.validate()
            try configurationStore.save(updatedConfiguration)
            if previousConfiguration.maximumHistoryCount != updatedConfiguration.maximumHistoryCount
                || previousConfiguration.maximumDiskBytes != updatedConfiguration.maximumDiskBytes {
                try historyStore.updateConfiguration(updatedConfiguration)
            }
            capturer.updateMaximumSingleSnapshotBytes(
                updatedConfiguration.effectiveMaximumSnapshotBytes
            )
            stateLock.lock()
            configuration = updatedConfiguration
            enabled = updatedEnabled
            stateLock.unlock()
            previewPreference.value = updatedConfiguration.showContentPreviews
            DispatchQueue.main.async { [weak self] in
                self?.monitor.setEnabled(updatedEnabled)
                self?.synchronizeInputSubsystem()
            }
            return encodedResponse(controlState())
        } catch {
            return .failure("control update failed")
        }
    }

    private func encodedResponse<T: Encodable>(_ value: T) -> AgentResponse {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(value), let output = String(data: data, encoding: .utf8) else {
            return .failure("response encoding failed")
        }
        return .success(output)
    }

    private func setConfiguration(arguments: [String]) -> AgentResponse {
        guard arguments.count == 2 else {
            return .failure("config set requires key and value")
        }
        stateLock.lock()
        var updated = configuration
        stateLock.unlock()
        guard applyConfigurationValue(key: arguments[0], value: arguments[1], configuration: &updated) else {
            return .failure("invalid configuration key or value")
        }
        do {
            try updated.validate()
            try configurationStore.save(updated)
            try historyStore.updateConfiguration(updated)
            capturer.updateMaximumSingleSnapshotBytes(updated.effectiveMaximumSnapshotBytes)
            stateLock.lock()
            configuration = updated
            enabled = updated.startEnabled
            stateLock.unlock()
            previewPreference.value = updated.showContentPreviews
            DispatchQueue.main.async { [weak self] in
                self?.monitor.setEnabled(updated.startEnabled)
                self?.synchronizeInputSubsystem()
            }
            return .success("saved; restart applies capture-policy and polling changes")
        } catch {
            return .failure("invalid configuration")
        }
    }

    private func applyConfigurationValue(
        key: String,
        value: String,
        configuration: inout Configuration
    ) -> Bool {
        switch key {
        case "maximumHistoryCount":
            guard let parsed = Int(value) else { return false }
            configuration.maximumHistoryCount = parsed
        case "maximumDiskBytes":
            guard let parsed = UInt64(value) else { return false }
            configuration.maximumDiskBytes = parsed
        case "maximumSingleSnapshotBytes":
            guard let parsed = UInt64(value) else { return false }
            configuration.maximumSingleSnapshotBytes = parsed
        case "pollIntervalMilliseconds":
            guard let parsed = Int(value) else { return false }
            configuration.pollIntervalMilliseconds = parsed
        case "captureConcealed":
            guard let parsed = Bool(value) else { return false }
            configuration.captureConcealed = parsed
        case "captureTransient":
            guard let parsed = Bool(value) else { return false }
            configuration.captureTransient = parsed
        case "captureAutoGenerated":
            guard let parsed = Bool(value) else { return false }
            configuration.captureAutoGenerated = parsed
        case "startEnabled":
            guard let parsed = Bool(value) else { return false }
            configuration.startEnabled = parsed
        case "showContentPreviews":
            guard let parsed = Bool(value) else { return false }
            configuration.showContentPreviews = parsed
        default:
            return false
        }
        return true
    }

    private func synchronizeInputSubsystem(accessibility: Bool? = nil) {
        precondition(Thread.isMainThread)
        let accessibility = accessibility ?? permissions.status().accessibility
        inputSubsystem.synchronize(
            enabled: isEnabled,
            accessibility: accessibility
        )
        if isEnabled && !accessibility {
            permissionRecoveryMonitor.start()
        } else {
            permissionRecoveryMonitor.stop()
        }
    }

    private func installWorkspaceLifecycleObservers() {
        precondition(Thread.isMainThread)
        removeWorkspaceLifecycleObservers()
        let center = NSWorkspace.shared.notificationCenter
        let names: [NSNotification.Name] = [
            NSWorkspace.didWakeNotification,
            NSWorkspace.sessionDidBecomeActiveNotification,
        ]
        workspaceObservers = names.map { name in
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.ensurePaletteSelectedIfRunning()
            }
        }
    }

    private func removeWorkspaceLifecycleObservers() {
        precondition(Thread.isMainThread)
        let center = NSWorkspace.shared.notificationCenter
        for observer in workspaceObservers {
            center.removeObserver(observer)
        }
        workspaceObservers.removeAll()
    }

    private static func livePasteboardNeedsIconCleanup(
        pasteboard: NSPasteboard,
        snapshot: PasteboardSnapshot
    ) -> Bool {
        let allFileSnapshots = snapshot.items.flatMap(\.fileSnapshots)
        guard !allFileSnapshots.isEmpty,
              allFileSnapshots.allSatisfy({ $0.status == .copied }) else {
            return false
        }
        let liveItems = pasteboard.pasteboardItems ?? []
        return liveItems.contains { item in
            let types = item.types.map(\.rawValue)
            let fileURLs = types
                .filter(PasteboardFileRepresentationFilter.isFileURLType)
                .compactMap { item.data(forType: NSPasteboard.PasteboardType($0)) }
                .compactMap(PasteboardFileRepresentationFilter.materializedFileURL(from:))
            let hasFileURL = !fileURLs.isEmpty
            let allNonImage = hasFileURL && fileURLs.allSatisfy {
                PasteboardFileRepresentationFilter.isNonImageFile(url: $0)
            }
            return types.contains { typeIdentifier in
                PasteboardFileRepresentationFilter.shouldOmitIconRepresentation(
                    typeIdentifier: typeIdentifier,
                    itemHasFileURL: hasFileURL,
                    allFileURLsAreNonImage: allNonImage
                )
            }
        }
    }

    private func ensurePaletteSelectedIfRunning() {
        precondition(Thread.isMainThread)
        guard isEnabled,
              permissions.status().canCycle,
              !PaletteInputSourceActivator.status().selected else {
            return
        }
        _ = PaletteInputSourceActivator.activate()
    }

    deinit {
        let center = NSWorkspace.shared.notificationCenter
        for observer in workspaceObservers {
            center.removeObserver(observer)
        }
    }
}

private final class LivePasteboardBinding {
    private let lock = NSLock()
    private var current: (snapshotID: UUID, changeCount: Int)?

    func record(snapshotID: UUID, changeCount: Int) {
        lock.lock()
        current = (snapshotID, changeCount)
        lock.unlock()
    }

    func matches(snapshotID: UUID, changeCount: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let current else { return false }
        return current.snapshotID == snapshotID && current.changeCount == changeCount
    }

    func clear() {
        lock.lock()
        current = nil
        lock.unlock()
    }
}

private final class PreviewContentPreference {
    private let lock = NSLock()
    private var storedValue: Bool

    init(value: Bool) {
        storedValue = value
    }

    var value: Bool {
        get {
            lock.lock()
            defer { lock.unlock() }
            return storedValue
        }
        set {
            lock.lock()
            storedValue = newValue
            lock.unlock()
        }
    }
}
