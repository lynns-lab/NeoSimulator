import AppKit
import NeoSimulatorDeviceIO
import NeoSimulatorKit
import NeoSimulatorUI

/// Composes the renderer's application lifecycle around the reusable simulator engine.
@MainActor
package final class HostApplication: NSObject, NSApplicationDelegate, DeviceBrowserSource {
    private let runtime: SimulatorIORuntime
    private let engine: SimulatorScreenHost
    private let isManaged: Bool
    private let isHeadless: Bool
    private let owner: RendererOwnerIdentity?
    private let sessionIdentifier = UUID().uuidString
    private var requestObserver: NSObjectProtocol?
    private var locationObserver: NSObjectProtocol?
    private var handoverSignal: DispatchSourceSignal?
    private static weak var handoverTarget: HostApplication?
    private var handoverRequested = false
    private var quitAccepted = false
    private var ownerExitRequested = false
    private var quitChoice: DeviceLifetimeChoice?
    private let pendingQuit = RendererRequest.PendingQuit()
    private var terminationTask: Task<Void, Never>?
    private var browser: DeviceBrowserWindowController?
    private var newSimulator: NewSimulatorWindowController?
    private var newSimulatorPreparation: Task<Void, Never>?
    private let creationPreferences = SimulatorPreferences()
    private var menu: MenuController?
    private var openRequests: [String: (device: SimulatorDeviceIdentifier, preservesOwnership: Bool, task: Task<Void, Never>)] = [:]
    package var isStopped: Bool { engine.isStopped }

    package init(runtime: SimulatorIORuntime, conflicts: HostConflictMonitor, isManaged: Bool = false,
         owner: RendererOwnerIdentity? = nil, headless: Bool = false) throws {
        self.runtime = runtime
        self.isManaged = isManaged
        self.isHeadless = headless
        self.owner = owner
        engine = try SimulatorScreenHost(runtime: runtime, conflicts: conflicts, presenter: DeviceWindowPresenter(),
                                         isManaged: isManaged, headless: headless)
        super.init()
        engine.onOwnershipChange = { [weak self] changed in
            guard let self, self.isManaged, !self.engine.isStopped else { return }
            try self.writeRegistration(testingVisibilityChanged: changed)
        }
        engine.onNoScreens = { [weak self] in self?.showDeviceBrowser() }
        engine.onChange = { [weak self] in self?.browser?.refresh() }
        engine.onError = { [weak self] in self?.report($0) }
        engine.onConflict = { [weak self] name, failure in
            guard let self else { return }
            self.retireRegistration()
            hostLog("\(name) appeared; simulator presentations have disconnected")
            if let failure {
                if self.ownerExitRequested || self.handoverRequested || self.isHeadless { hostLog(failure.localizedDescription) }
                else { NSAlert(presenting: failure).runModal() }
            }
            Self.requestTermination()
        }
    }

    package func start(initialDeviceIdentifier: String? = nil, initialDeviceSetPath: String? = nil) async throws {
        let initialDevice = initialDeviceIdentifier.map { SimulatorDeviceIdentifier($0, deviceSetPath: initialDeviceSetPath) }
        if isManaged {
            if let initialDevice { engine.adopt(initialDevice) }
            try writeRegistration()
            requestObserver = DistributedNotificationCenter.default().addObserver(
                forName: RendererRequest.notificationName,
                object: sessionIdentifier, queue: .main
            ) { [weak self] notification in
                let action = notification.userInfo?["action"] as? String
                let udid = notification.userInfo?["udid"] as? String
                let path = notification.userInfo?["deviceSetPath"] as? String
                let identifier = udid.map { SimulatorDeviceIdentifier($0, deviceSetPath: path) }
                let requestIdentifier = notification.userInfo?["requestIdentifier"] as? String
                let keepRunning = (notification.userInfo?["keepRunning"] as? Bool)
                    ?? (notification.userInfo?["keepRunning"] as? String).flatMap(Bool.init)
                MainActor.assumeIsolated {
                    self?.receiveManagerRequest(action: action, identifier: identifier,
                        requestIdentifier: requestIdentifier, keepRunning: keepRunning)
                }
            }
        }
        if !isHeadless {
            menu = MenuController(application: self,
                gpuPolicy: UserDefaults(suiteName: GPUPolicy.suiteName).map(GPUPolicy.init),
                pasteboardSync: engine.pasteboardSynchronization)
            menu?.install()
        }
        locationObserver = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("dev.lynnswap.NeoSimulator.DeviceLocationChanged"),
            object: nil, queue: .main
        ) { [weak self] notification in
            let udid = notification.object as? String
            let path = notification.userInfo?["deviceSetPath"] as? String
            let identifier = udid.map { SimulatorDeviceIdentifier($0, deviceSetPath: path) }
            MainActor.assumeIsolated {
                guard let self, let identifier else { return }
                do { try self.engine.refreshLocationSelection(for: identifier) }
                catch { self.report(error) }
            }
        }
        Self.handoverTarget = self
        handoverSignal = Self.observeHandoverSignal {
            Self.handoverTarget?.handoverRequested = true
            Self.handoverTarget?.engine.yieldToAnotherHost()
            Self.requestTermination()
        }
        // Launching connects to and starts no device, also when another app opens the renderer: only the device that
        // the launch names, or a later request, opens a screen.
        try await engine.start(attachingBootedDevices: false)
        if let initialDevice {
            openRequestedSimulator(initialDevice)
        } else if !isManaged, !engine.hasPresentations {
            showDeviceBrowser()
        }
    }

    package func availableSimulatorDevices() -> [SimulatorDeviceSnapshot] { engine.availableSimulatorDevices() }
    package func reloadSimulatorDevices() async throws { _ = try await engine.readAvailableDevices() }
    package func hasVisibleWindow(forDevice identifier: SimulatorDeviceIdentifier) -> Bool {
        engine.hasVisibleWindow(forDevice: identifier)
    }
    package func openSimulator(withIdentifier identifier: SimulatorDeviceIdentifier) async throws {
        if isManaged { openManager(command: "open-device", queryItems: identifier.queryItems) }
        else { try await engine.openSimulator(withIdentifier: identifier) }
    }
    package func toggleShowDeviceBezels() { engine.toggleShowDeviceBezels() }
    package var showsTestingDevices: Bool { engine.showsTestingDevices }
    package func toggleShowTestingDevices() { engine.toggleShowTestingDevices() }

    private func activateWindows() {
        guard !isHeadless else { return }
        if engine.windowControllers.isEmpty { showDeviceBrowser() }
        else { for controller in engine.windowControllers { controller.showAndActivate() } }
    }

    private func openRequestedSimulator(_ identifier: SimulatorDeviceIdentifier, requestIdentifier: String? = nil, bootIfNeeded: Bool = true) {
        guard !closing else {
            if let requestIdentifier {
                acknowledgeOpen(identifier, requestIdentifier: requestIdentifier, failure: "The simulator display is closing.")
            }
            return
        }
        let preservesOwnership = engine.ownedDeviceIdentifiers.contains(identifier) || engine.controller(for: identifier) != nil
        let task = Task {
            var failure: String?
            defer {
                if let requestIdentifier {
                    openRequests.removeValue(forKey: requestIdentifier)
                    acknowledgeOpen(identifier, requestIdentifier: requestIdentifier, failure: failure)
                }
            }
            do {
                try await withScreenOpenCleanup(preservingExisting: preservesOwnership, operation: {
                    try await self.engine.openSimulatorLocally(withIdentifier: identifier, bootIfNeeded: bootIfNeeded)
                }, cleanup: { try await self.engine.releaseDevice(identifier) })
            } catch {
                if !(error is CancellationError) { failure = error.localizedDescription }
                if requestIdentifier == nil, !(error is CancellationError) {
                    report(error)
                    showDeviceBrowser()
                }
            }
        }
        if let requestIdentifier { openRequests[requestIdentifier] = (identifier, preservesOwnership, task) }
    }

    private func acknowledgeOpen(_ identifier: SimulatorDeviceIdentifier, requestIdentifier: String, failure: String?) {
        var result = ["udid": identifier.identifier]
        if let path = identifier.deviceSetPath { result["deviceSetPath"] = path }
        result["error"] = failure
        DistributedNotificationCenter.default().postNotificationName(
            Notification.Name("dev.lynnswap.NeoSimulator.RendererOpened"), object: requestIdentifier,
            userInfo: result, deliverImmediately: true)
    }

    package func application(_ application: NSApplication, open urls: [URL]) {
        handle(RendererRequest.requests(for: urls))
    }

    package func handle(_ requests: RendererRequest.Batch) {
        var managerURLs: [URL] = []
        for (index, result) in requests.enumerated() {
            // An alert in the previous iteration can have serviced another URL callback.
            guard !closing else { return }
            if pendingQuit.enqueueIfWaiting(result) { continue }
            do {
                var request = try result.get()
                // Startup replay can deliver an unconditional quit before the first prompt even opens.
                if request == .quit(asks: true),
                   requests[(index + 1)...].contains(where: { (try? $0.get()) == .quit(asks: false) }) {
                    request = .quit(asks: false)
                }
                if isManaged, var url = request.managerURL(headless: isHeadless, hasWindows: !engine.windowControllers.isEmpty) {
                    if case .quit = request {
                        let id = pendingQuit.hold(Array(requests.dropFirst(index + 1)), appendingTo: &url) { [weak self] remaining in
                            self?.handle(remaining)
                        }
                        managerURLs.append(url)
                        Self.requestTermination { [managerURLs] in
                            self.openManager(urls: managerURLs, quitRequest: id)
                        }
                        return
                    }
                    managerURLs.append(url)
                    continue
                }
                switch request {
                case .openDevice(let identifier): openRequestedSimulator(identifier)
                case .quit(let asks):
                    if asks, !confirmQuit() { continue }
                    quitAccepted = true
                    Self.requestTermination()
                    return
                case .activate: activateWindows()
                case .showBrowser: showDeviceBrowser()
                }
            } catch {
                if isHeadless { hostLog(error.localizedDescription) }
                else { NSAlert(presenting: error).runModal() }
            }
        }
        if !managerURLs.isEmpty { openManager(urls: managerURLs) }
    }

    private func receiveManagerRequest(action: String?, identifier: SimulatorDeviceIdentifier?, requestIdentifier: String?, keepRunning: Bool?) {
        switch action {
        case "open-device":
            if let identifier { openRequestedSimulator(identifier, requestIdentifier: requestIdentifier) }
        case "attach-device":
            if let identifier {
                openRequestedSimulator(identifier, requestIdentifier: requestIdentifier, bootIfNeeded: false)
            }
        case "cancel-open":
            guard let identifier, let requestIdentifier,
                  let request = openRequests[requestIdentifier], request.device == identifier else { return }
            request.task.cancel()
            if !request.preservesOwnership { engine.cancelOpeningResources(identifier) }
        case "release-device":
            guard let identifier, let requestIdentifier else { return }
            Task {
                var result = ["udid": identifier.identifier]
                if let path = identifier.deviceSetPath { result["deviceSetPath"] = path }
                do { try await engine.releaseDevice(identifier) }
                catch { result["error"] = error.localizedDescription }
                DistributedNotificationCenter.default().postNotificationName(
                    Notification.Name("dev.lynnswap.NeoSimulator.RendererReleased"), object: requestIdentifier,
                    userInfo: result, deliverImmediately: true)
            }
        case "close-device":
            guard let identifier, let requestIdentifier else { return }
            Task {
                var result = ["udid": identifier.identifier]
                if let path = identifier.deviceSetPath { result["deviceSetPath"] = path }
                do {
                    let keepsRunning = keepRunning ?? HostPreferences.defaults.bool(forKey: HostPreferences.detachOnWindowClose)
                    if !keepsRunning {
                        let tools = try DeviceTools(identifier: identifier.identifier, xcodeURL: runtime.xcodeURL,
                                                    deviceSetPath: identifier.deviceSetPath)
                        try await tools.shutdown()
                    }
                    try await engine.releaseDevice(identifier)
                } catch { result["error"] = error.localizedDescription }
                DistributedNotificationCenter.default().postNotificationName(
                    Notification.Name("dev.lynnswap.NeoSimulator.RendererClosed"), object: requestIdentifier,
                    userInfo: result, deliverImmediately: true)
            }
        case "restart-device", "erase-device":
            guard let identifier, let requestIdentifier else { return }
            Task {
                var result: [String: Any] = ["udid": identifier.identifier, "handled": false]
                if let path = identifier.deviceSetPath { result["deviceSetPath"] = path }
                if let controller = engine.controller(for: identifier) {
                    result["handled"] = true
                    do {
                        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                            engine.restartDevice(controller, erasing: action == "erase-device") { failure in
                                if let failure { continuation.resume(throwing: failure) }
                                else { continuation.resume() }
                            }
                        }
                    } catch {
                        result["error"] = error.localizedDescription
                        result["didStartSimulator"] = error is DeviceRestartedWithFailure
                    }
                } else if isHeadless, engine.ownedDeviceIdentifiers.contains(identifier) {
                    result["handled"] = true
                    do { try await engine.restartHeadlessDevice(identifier, erasing: action == "erase-device") }
                    catch {
                        result["error"] = error.localizedDescription
                        result["didStartSimulator"] = error is DeviceRestartedWithFailure
                    }
                }
                DistributedNotificationCenter.default().postNotificationName(
                    Notification.Name("dev.lynnswap.NeoSimulator.RendererManaged"), object: requestIdentifier,
                    userInfo: result, deliverImmediately: true)
            }
        case "activate": activateWindows()
        case "show-browser": showDeviceBrowser()
        case "quit":
            quitAccepted = true
            if let keepRunning { quitChoice = keepRunning ? .keepRunning : .shutDown }
            Self.requestTermination()
        default: break
        }
    }

    private var registrationURL: URL {
        RendererRegistration.directoryURL
            .appendingPathComponent("\(ProcessInfo.processInfo.processIdentifier).json")
    }

    private func writeRegistration(testingVisibilityChanged: Bool = false) throws {
        let url = registrationURL
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let registration = RendererRegistration(processIdentifier: ProcessInfo.processInfo.processIdentifier,
            applicationPath: Bundle.main.bundleURL.standardizedFileURL.path,
            xcodePath: runtime.xcodeURL.standardizedFileURL.path,
            sessionIdentifier: sessionIdentifier,
            deviceIdentifiers: engine.registrationDeviceIdentifiers.map {
                .simulator(udid: $0.identifier, deviceSetPath: $0.deviceSetPath)
            },
            ownerProcessIdentifier: owner?.processIdentifier, ownerLaunchDate: owner?.launchDate)
        try JSONEncoder().encode(registration).write(to: url, options: .atomic)
        DistributedNotificationCenter.default().postNotificationName(
            Notification.Name("dev.lynnswap.NeoSimulator.RendererDevicesDidChange"),
            object: sessionIdentifier,
            userInfo: testingVisibilityChanged ? ["testingVisibilityChanged": true] : nil,
            deliverImmediately: true)
    }

    package func showManagerSettings() { openManager(command: "settings") }

    private func openManager(command: String, queryItems: [URLQueryItem] = []) {
        guard let url = RendererRequest.managerURL(command: command, queryItems: queryItems) else { return }
        openManager(urls: [url])
    }

    private func openManager(urls: [URL], quitRequest: UUID? = nil) {
        let managerURL = Bundle.main.bundleURL.deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        Task { [self] in
            if isManaged {
                guard forwardsToManager else { return }
                if let owner, !owner.isRunning(applicationURL: managerURL) { return }
            }
            do {
                let configuration = NSWorkspace.OpenConfiguration()
                configuration.activates = true
                configuration.allowsRunningApplicationSubstitution = false
                try await NSWorkspace.shared.open(urls, withApplicationAt: managerURL, configuration: configuration)
                if let quitRequest {
                    pendingQuit.waitForReply(to: quitRequest, limit: HostPreferences.terminationLimit)
                }
            } catch {
                if let quitRequest { pendingQuit.finish(quitRequest, accepted: false) }
                if isManaged { report(error) }
                else { NSAlert(presenting: error).runModal() }
            }
        }
    }

    package static func observeHandoverSignal(_ onHandover: @escaping @MainActor @Sendable () -> Void) -> DispatchSourceSignal {
        signal(SIGTERM, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global())
        // DispatchSourceHandler is not Sendable, so make this worker callback's isolation explicit.
        source.setEventHandler { @Sendable in
            // An alert shown from a main-queue block keeps the main queue busy,
            // but its modal loop still runs main run-loop blocks.
            CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue) {
                MainActor.assumeIsolated { onHandover() }
            }
            CFRunLoopWakeUp(CFRunLoopGetMain())
        }
        source.resume()
        return source
    }

    package nonisolated static func requestTerminationAfterOwnerExit() {
        CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue) {
            MainActor.assumeIsolated {
                guard let target = handoverTarget else { exit(EX_OK) }
                // No manager remains to answer dialogs. The saved normal quit policy still applies.
                target.ownerExitRequested = true
                requestTermination()
            }
        }
        CFRunLoopWakeUp(CFRunLoopGetMain())
    }

    /// Terminate from a run-loop callback after dismissing modal alerts.
    /// AppKit termination inside a main-queue block or modal loop deadlocks pending main-actor work.
    package static func requestTermination(_ terminate: @escaping @MainActor () -> Void = { NSApp.terminate(nil) }) {
        RunLoop.main.perform(inModes: [.default, .modalPanel]) {
            MainActor.assumeIsolated {
                guard NSApp.modalWindow != nil else {
                    terminate()
                    return
                }
                NSApp.abortModal()
                // A prompt can sit above another alert. Each modal loop notices its own abort on the next event.
                if let event = NSEvent.otherEvent(with: .applicationDefined, location: .zero, modifierFlags: [],
                                                  timestamp: 0, windowNumber: 0, context: nil, subtype: 0,
                                                  data1: 0, data2: 0) {
                    NSApp.postEvent(event, atStart: false)
                }
                requestTermination(terminate)
            }
        }
    }

    package func quitAsking() {
        handle([.success(.quit(asks: true))])
    }

    private func confirmQuit() -> Bool {
        let alert = DeviceLifetimeChoice.alert(
            quitting: true, keepsRunningByDefault: HostPreferences.defaults.bool(forKey: HostPreferences.detachOnAppQuit))
        let response = alert.runModal()
        guard !closing, let choice = DeviceLifetimeChoice.choice(
            for: response, of: alert, rememberingAs: HostPreferences.detachOnAppQuit) else { return false }
        quitChoice = choice
        return true
    }

    /// Brings the existing creation form forward or opens one.
    package func showNewSimulator() {
        guard !isStopped, newSimulatorPreparation == nil else { return }
        guard newSimulator == nil else { return presentNewSimulator() }
        newSimulatorPreparation = Task { [self] in
            defer { newSimulatorPreparation = nil }
            let catalog: SimulatorCatalog
            do { catalog = try await engine.creationCatalog() } catch {
                if !(error is CancellationError) { report(error) }
                return
            }
            guard !isStopped else { return }
            let xcodeURL = runtime.xcodeURL
            let model = NewSimulatorModel(catalog: catalog, create: { name, deviceType, runtime in
                try await DeviceTools.createDevice(named: name, deviceType: deviceType, runtime: runtime,
                                                   xcodeURL: xcodeURL)
            }, pair: { watch, phone in
                try await DeviceTools.pairDevices(watch: watch, phone: phone, xcodeURL: xcodeURL)
            }, preferences: creationPreferences)
            newSimulator = NewSimulatorWindowController(model: model, reportFailure: { [weak self] error in
                self?.report(error)
            }, onClose: { [weak self] in self?.newSimulator = nil })
            presentNewSimulator()
        }
    }

    private func presentNewSimulator() {
        newSimulator?.showWindow(nil)
        newSimulator?.window?.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    package func showDeviceBrowser() {
        guard !isStopped else { return }
        if isHeadless { return }
        if isManaged {
            openManager(command: "devices")
            return
        }
        if browser == nil { browser = DeviceBrowserWindowController(source: self) }
        browser?.show()
    }

    private func report(_ error: Error) {
        hostLog(error.localizedDescription)
        guard !isHeadless else { return }
        if isManaged {
            NSAlert(presenting: error).runModal()
            return
        }
        showDeviceBrowser()
        browser?.report(error)
    }

    package func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        handle([.success(.activate)])
        return true
    }
    package func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    private var closing: Bool {
        quitAccepted || handoverRequested || ownerExitRequested || engine.isStopped || terminationTask != nil
    }

    private var forwardsToManager: Bool { isManaged && !closing }

    package func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if forwardsToManager {
            handle([.success(.quit(asks: false))])
            return .terminateCancel
        }
        guard terminationTask == nil else { return .terminateLater }
        CaptureThumbnail.savesImmediately = true
        let keepsRunning = handoverRequested || quitChoice == .keepRunning
            || (quitChoice == nil && HostPreferences.defaults.bool(forKey: HostPreferences.detachOnAppQuit))
        let stopping = engine.beginStopping(keepingDevicesRunning: keepsRunning)
        let requests = openRequests.values.map(\.task)
        requests.forEach { $0.cancel() }
        terminationTask = Task {
            var notes: [String] = []
            do { try await stopping.value }
            catch {
                if ownerExitRequested || handoverRequested { hostLog(error.localizedDescription) }
                else { notes.append(error.localizedDescription) }
                engine.acknowledgeCaptureFailures()
            }
            let deadline = ContinuousClock.now + HostPreferences.terminationLimit
            for failure in await CaptureThumbnail.finishAll(before: deadline) {
                TerminationAccount.shared.note(failure.localizedDescription)
            }
            for request in requests where await !request.ends(before: deadline) {
                TerminationAccount.shared.note("A screen had not finished opening when NeoSimulator quit.")
            }
            let unresolved = await DeviceIOHub.shared.unresolvedOperations().map(\.description)
            QuitReport.present(notes + TerminationAccount.shared.take() + unresolved)
            shutdown()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    package func applicationWillTerminate(_ notification: Notification) {
        CaptureThumbnail.savesImmediately = true
        // Quitting has finished every capture it knew of; there is no more time to save one that arrived since.
        for file in CaptureThumbnail.unfinishedCaptures() { hostLog("A capture was not saved before NeoSimulator quit. It remains at \(file.path).") }
        shutdown()
    }

    package func shutdown() {
        engine.shutdown()
        retireRegistration()
        if let locationObserver {
            DistributedNotificationCenter.default().removeObserver(locationObserver)
            self.locationObserver = nil
        }
        handoverSignal?.cancel()
        handoverSignal = nil
        browser?.close()
        newSimulator?.close()
        browser = nil
    }

    private func retireRegistration() {
        if let requestObserver {
            DistributedNotificationCenter.default().removeObserver(requestObserver)
            self.requestObserver = nil
        }
        if isManaged {
            do { try FileManager.default.removeItem(at: registrationURL) }
            catch where (error as NSError).code == NSFileNoSuchFileError {}
            catch { hostLog("Could not remove simulator ownership: \(error.localizedDescription)") }
        }
    }
}
