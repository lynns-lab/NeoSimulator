import Foundation
import NeoSimulatorDeviceIO

/// Owns simulator connections and their resources independently of an application's menus or routing.
@MainActor
package final class SimulatorScreenHost {
    package let runtime: SimulatorIORuntime
    private var conflicts: any HostConflictChecking
    /// What draws this host's devices. Without one, it reads and manages them but attaches no display.
    package private(set) var presenter: (any DevicePresenter)?
    private let deviceSet: SimulatorDeviceSet
    private let recordings: RecordingStore
    /// How long stopping waits for capture file work, which defaults to TerminationTimeout.
    package var captureFinishLimit: Duration?
    private let isManaged: Bool
    package let isHeadless: Bool
    private let isInProcess: Bool
    private let suppliedPasteboardSync: PasteboardSync?
    private let offersLifetimeChoice: Bool
    package var onClose: ((SimulatorDeviceIdentifier, DeviceLifetimeChoice?, Task<Void, any Error>) -> Void)?
    package var onError: ((Error) -> Void)?
    package var onChange: (() -> Void)?
    var onRestart: ((any DevicePresentation, Bool) -> Void)?
    var onShutDown: ((any DevicePresentation) -> Void)?
    package var onOwnershipChange: ((Bool) throws -> Void)?
    package var onNoScreens: (() -> Void)?
    package var onConflict: ((String, (any Error)?) -> Void)?
    package var onConflictBegan: ((String) -> Void)?
    package var isStopped: Bool { stopped }
    package var openedDeviceIdentifiers: Set<SimulatorDeviceIdentifier> { Set(sessions.keys) }
    package private(set) var ownedDeviceIdentifiers: Set<SimulatorDeviceIdentifier> = []
    package var registrationDeviceIdentifiers: [SimulatorDeviceIdentifier] {
        ownedDeviceIdentifiers.union(closingShutdowns.keys).union(releasingDevices).sorted()
    }
    package var presentations: [any DevicePresentation] { sessions.values.map(\.controller) }
    package var hasPresentations: Bool { !sessions.isEmpty || !connections.isEmpty }
    private var releasingDevices: Set<SimulatorDeviceIdentifier> = []
    private var registrationErrorReported = false
    package private(set) var isTerminating = false
    private var recordingTerminationErrors: [Error] = []
    private var observationRemovals: [UUID: Task<Void, Never>] = [:]
    private var healthFollowers: [DeviceSetLocation: Task<Void, Never>] = [:]
    private var isStarted = false
    private var testingSet: SimulatorDeviceSet?
    private var testingVisibilityRevision = 0
    // Closing a screen can be followed by a separate SDK shutdown. Keep the original set accessible
    // for the context's lifetime, even after it no longer needs notifications for that set.
    private struct HostedSet {
        let set: SimulatorDeviceSet
        var observation: (token: UInt64, changes: AsyncStream<Void>.Continuation, task: Task<Void, Never>)?
    }
    private var hostedSets: [DeviceSetLocation: HostedSet] = [:]
    private var testingSetWatcher: (path: String, source: DispatchSourceFileSystemObject)?
    private var registering: (location: DeviceSetLocation, task: Task<Void, any Error>)?
    private lazy var testingSelection = CoalescedRead<Void>("resolve the testing device set") { [weak self] in
        guard let self, !stopped, !isTerminating else { return }
        await resolveTestingSet()
    }
    private var unresponsiveSet: SimulatorDeviceSet?
    /// A managed restart belongs to the window that was prepared for it. Hiding or closing the window
    /// ends that wait, even if the guest is still restarting when the next window opens.
    @MainActor private final class HostedPresentation {
        let controller: any DevicePresentation
        var isRestarting = false
        var needsReconnect = false
        var connectedController: (any DevicePresentation)? { needsReconnect ? nil : controller }

        init(_ controller: any DevicePresentation) { self.controller = controller }
    }
    private var sessions: [SimulatorDeviceIdentifier: HostedPresentation] = [:]
    private var connections: [SimulatorDeviceIdentifier: Task<Void, Never>] = [:]
    private var stateWaits: [SimulatorDeviceIdentifier: [UUID: (task: Task<SimulatorDeviceRecord?, any Error>, cancelsOnRelease: Bool)]] = [:]
    private var bootOperations: [SimulatorDeviceIdentifier: DeviceTools] = [:]
    private var restarting: [SimulatorDeviceIdentifier: Task<Void, Never>] = [:]
    private var suppressed: Set<SimulatorDeviceIdentifier> = []
    private var closingShutdowns: [SimulatorDeviceIdentifier: Task<Void, Never>] = [:]
    private var disconnectedSessions: [DeviceSession] = []
    private var externalDisplayQueues: [SimulatorDeviceIdentifier: (name: String, changes: ExternalDisplayChanges)] = [:]
    private var yieldedToAnotherHost = false
    private var terminationShutdowns: [Task<String?, Never>] = []
    private var connectionFailures: [SimulatorDeviceIdentifier: Error] = [:]
    private var openingDevices: Set<SimulatorDeviceIdentifier> = []
    private var stopped = false
    private var stoppingTask: Task<Void, Error>?
    /// Where this host's sessions find their devices' state.
    package let deviceRegistry: DeviceRegistry
    private lazy var pasteboardSync: PasteboardSync = suppliedPasteboardSync ?? PasteboardSync { [weak self] in
        self?.sessions.values.map(\.controller.session) ?? []
    }
    package var pasteboardSynchronization: PasteboardSync { pasteboardSync }
    private var touchIndicatorObservation: DefaultsObservation?
    private var testingDevicesObservation: DefaultsObservation?

    package init(runtime: SimulatorIORuntime, conflicts: any HostConflictChecking = NoHostConflicts(),
         presenter: (any DevicePresenter)? = nil, isManaged: Bool = false,
         headless: Bool = false, inProcess: Bool = false, pasteboardSync: PasteboardSync? = nil,
         offersLifetimeChoice: Bool = true, deviceRegistry: DeviceRegistry = DeviceRegistry(),
         recordings: RecordingStore = RecordingStore()) throws {
        try conflicts.check()
        self.deviceRegistry = deviceRegistry
        self.recordings = recordings
        self.runtime = runtime
        self.conflicts = conflicts
        self.presenter = presenter
        self.isManaged = isManaged
        isHeadless = headless
        isInProcess = inProcess
        suppliedPasteboardSync = pasteboardSync
        self.offersLifetimeChoice = offersLifetimeChoice
        deviceSet = runtime.openDeviceSet()
        HostPreferences.registerDefaults()
        recordings.onError = { [weak self] error in
            guard let self else { hostLog(error.localizedDescription); return }
            self.noteCaptureFailure(error)
        }
        conflicts.onConflict = { [weak self] in self?.handleHostConflict() }
    }

    /// Gives this host what draws its devices and checks for other displays. A conflict leaves it without either.
    package func install(presenter: any DevicePresenter, conflicts: any HostConflictChecking) throws {
        try conflicts.check()
        self.presenter = presenter
        self.conflicts.onConflict = nil
        self.conflicts = conflicts
        conflicts.onConflict = { [weak self] in self?.handleHostConflict() }
    }

    package func presentation(for identifier: SimulatorDeviceIdentifier) -> (any DevicePresentation)? { sessions[identifier]?.controller }
    package func hasUnfinishedCleanup(for identifier: SimulatorDeviceIdentifier) -> Bool {
        disconnectedSessions.contains { $0.device.id == identifier }
            || (sessions[identifier] == nil && externalDisplayQueues[identifier] != nil)
    }
    package func adopt(_ identifier: SimulatorDeviceIdentifier) { ownedDeviceIdentifiers.insert(identifier) }
    package func creationCatalog() async throws -> SimulatorCatalog { try await deviceSet.readCatalog() }
    package func refreshLocationSelection(for identifier: SimulatorDeviceIdentifier) throws {
        try sessions[identifier]?.controller.session.refreshLocationSelection()
    }

    package func start(attachingBootedDevices: Bool = true) async throws {
        do {
            try conflicts.check()
            touchIndicatorObservation = DefaultsObservation(
                HostPreferences.defaults, keys: TouchIndicator.allCases.map(\.preferenceKey)) {
                NotificationCenter.default.post(name: TouchIndicator.didChangeNotification, object: HostPreferences.defaults)
            }
            testingDevicesObservation = DefaultsObservation(HostPreferences.defaults, keys: [HostPreferences.showTestingDevices]) { [weak self] in
                self?.applyTestingDeviceVisibility()
            }
            rescanWhenAnsweringAgain(deviceSet)
            try await observe(deviceSet)
            guard !stopped else { return }
            try await refreshTestingSelection()
            try await refreshDevices()
            guard !stopped else { return }
            if !attachingBootedDevices {
                suppressed.formUnion(listedDevices.filter { $0.simulatorState == .booted }.map(\.identity))
            }
            // Until here a rescan could attach a device that this start leaves alone.
            isStarted = true
            // Until here asking for a rescan did nothing, also for a set that answered again meanwhile.
            if unresponsiveSet != nil {
                requestTestingSelection()
                rescan(deviceSet)
            }
            if !isManaged && !isInProcess {
                try await scanDevices(in: deviceSet)
                if let testingSet, showsTestingDevices { await performRescan(in: testingSet) }
            }
        } catch {
            shutdown()
            throw error
        }
    }

    package func releaseDevice(_ identifier: SimulatorDeviceIdentifier) async throws {
        let holdsDevice = ownedDeviceIdentifiers.contains(identifier) || sessions[identifier] != nil
            || connections[identifier] != nil || closingShutdowns[identifier] != nil
            || disconnectedSessions.contains(where: { $0.device.id == identifier })
        guard holdsDevice || externalDisplayQueues[identifier] != nil else { return }
        guard !releasingDevices.contains(identifier) else {
            throw SimulatorError.operation("This simulator is already being handed over.")
        }
        releasingDevices.insert(identifier)
        defer {
            releasingDevices.remove(identifier)
            retireUnusedTestingSets()
        }
        // A later handoff can still owe the display's power-off after the old context stopped
        // observing its device set. The queue itself tells us when that work is done.
        guard holdsDevice else { return try await finishExternalDisplayChanges(for: identifier) }
        suppressed.insert(identifier)
        let connection = connections[identifier]
        let restart = restarting[identifier]
        let closing = closingShutdowns[identifier]
        connection?.cancel()
        restart?.cancel()
        closing?.cancel()
        bootOperations[identifier]?.cancel()
        cancelStateWaits(for: identifier, openingsOnly: true)
        await connection?.value
        await restart?.value
        await closing?.value
        if let controller = sessions[identifier]?.controller {
            do {
                if let recording = try await controller.session.activeRecording() {
                    try await recording.finish()
                    try await recording.waitUntilFinished()
                }
            } catch { suppressed.remove(identifier); throw error }
            controller.invalidate()
            sessions.removeValue(forKey: identifier)
            disconnectedSessions.append(controller.session)
        }
        // Like an unfinished external display, input that was not removed keeps the device for another release.
        let inputFailures = await finishDisconnectedInput(of: identifier)
        guard inputFailures.isEmpty else { throw SimulatorError.operation(inputFailures.joined(separator: "\n")) }
        try await finishExternalDisplayChanges(for: identifier)
        ownedDeviceIdentifiers.remove(identifier)
        releasingDevices.remove(identifier)
        do { if isManaged { try onOwnershipChange?(false) } }
        catch {
            ownedDeviceIdentifiers.insert(identifier)
            throw SimulatorError.operation("The simulator disconnected, but its ownership could not be updated: \(error.localizedDescription)")
        }
    }

    private func updateOwnership(testingVisibilityChanged: Bool = false) {
        guard !stopped else { return }
        retireUnusedTestingSets()
        do { try onOwnershipChange?(testingVisibilityChanged) }
        catch {
            if !registrationErrorReported {
                registrationErrorReported = true
                hostLog(error.localizedDescription)
            }
        }
    }

    /// Choose the visible sets after the last suspension. A slower refresh can finish after a newer selection.
    private var listedDevices: [SimulatorDeviceRecord] {
        var devices = deviceSet.devices
        if showsTestingDevices, let testingSet { devices += testingSet.devices }
        return devices.filter(Self.isSupported)
    }

    /// What the shown device sets last reported. This waits for nothing, also while a set's call is held.
    package func availableSimulatorDevices() -> [SimulatorDeviceSnapshot] {
        listedDevices.map(SimulatorDeviceSnapshot.init)
    }

    /// What the shown device sets report now.
    package func readAvailableDevices() async throws -> [SimulatorDeviceSnapshot] {
        try await refreshDevices(reloadingTestingSet: true)
        return availableSimulatorDevices()
    }

    package func hasVisibleWindow(forDevice identifier: SimulatorDeviceIdentifier) -> Bool {
        sessions[identifier]?.controller.isVisible == true
    }

    private static func isSupported(_ device: SimulatorDeviceRecord) -> Bool {
        device.family != .unknown
    }

    private func refreshDevices(reloadingTestingSet: Bool = false) async throws {
        async let defaultDevices = deviceSet.refresh()
        if reloadingTestingSet, showsTestingDevices { try await refreshTestingSelection() }
        var refreshed = showsTestingDevices ? testingSet : nil
        if let refreshed { try await refreshTestingDevices(in: refreshed) }
        _ = try await defaultDevices
        // A replacement may still be registering or waiting for its first list of devices.
        while showsTestingDevices {
            try await finishTestingRegistration()
            guard let testingSet, refreshed !== testingSet else { break }
            try await refreshTestingDevices(in: testingSet)
            refreshed = testingSet
        }
    }

    /// A testing set that cannot be read keeps what it last reported. The default set remains usable.
    private func refreshTestingDevices(in set: SimulatorDeviceSet) async throws {
        do { try await set.refresh() }
        catch is CancellationError { throw CancellationError() }
        catch { hostLog("Could not read the parallel testing device set: \(error.localizedDescription)") }
    }

    private func knownSet(for id: SimulatorDeviceIdentifier) -> SimulatorDeviceSet? {
        id.deviceSetPath == nil ? deviceSet : hostedSets[id.deviceSet]?.set
    }

    /// A guest operation can outlive its presentation and the catalog that selected it.
    struct SelectedDevice {
        let id: SimulatorDeviceIdentifier
        fileprivate let set: SimulatorDeviceSet
    }

    private func shownDevice(_ id: SimulatorDeviceIdentifier) -> SelectedDevice? {
        guard id.deviceSetPath != nil else { return SelectedDevice(id: id, set: deviceSet) }
        guard showsTestingDevices, let set = knownSet(for: id),
              set === testingSet || ownedDeviceIdentifiers.contains(id) || sessions[id] != nil else { return nil }
        return SelectedDevice(id: id, set: set)
    }

    /// A manager can select a guest from a newer catalog without first asking this host to reload its list.
    private func selectDevice(_ id: SimulatorDeviceIdentifier) async throws -> SelectedDevice? {
        if let selected = shownDevice(id) { return selected }
        guard showsTestingDevices else { return nil }
        try await refreshTestingSelection()
        return shownDevice(id)
    }

    /// Reads a device from its own set, so that opening it depends on no other set. A testing device hidden meanwhile is
    /// not there to open.
    package func readDevice(_ identifier: SimulatorDeviceIdentifier) async throws -> SimulatorDeviceRecord? {
        guard let selected = try await selectDevice(identifier) else { return nil }
        let device = try await readDevice(selected)
        return shownDevice(identifier) != nil ? device : nil
    }

    private func readDevice(_ selected: SelectedDevice) async throws -> SimulatorDeviceRecord? {
        guard selected.id.deviceSetPath == nil || showsTestingDevices else { return nil }
        let record = try await selected.set.refresh().first { $0.identity == selected.id && Self.isSupported($0) }
        return selected.id.deviceSetPath == nil || showsTestingDevices ? record : nil
    }

    func guestState(for id: SimulatorDeviceIdentifier, shuttingDown: Bool = false) async throws
        -> (SelectedDevice, SimulatorDeviceState) {
        let selected = if shuttingDown, let set = knownSet(for: id) {
            SelectedDevice(id: id, set: set)
        } else {
            try await selectDevice(id)
        }
        guard let selected, let device = try await readDevice(selected) else {
            throw SimulatorError.operation("The selected simulator is no longer available.")
        }
        return (selected, device.simulatorState)
    }

    package func waitForDevice(_ identifier: SimulatorDeviceIdentifier, until predicate: @escaping (SimulatorDeviceRecord) -> Bool,
                               deadline: ContinuousClock.Instant, cancelsOnRelease: Bool = false) async throws -> SimulatorDeviceRecord? {
        guard let selected = try await selectDevice(identifier) else { return nil }
        return try await waitForDevice(selected, until: predicate, deadline: deadline, cancelsOnRelease: cancelsOnRelease)
    }

    func waitForDevice(_ selected: SelectedDevice, until predicate: @escaping (SimulatorDeviceRecord) -> Bool,
                       deadline: ContinuousClock.Instant, cancelsOnRelease: Bool = false) async throws -> SimulatorDeviceRecord? {
        let identifier = selected.id
        let set = selected.set
        var isShown: Bool { identifier.deviceSetPath == nil || showsTestingDevices }
        guard isShown else { return nil }
        let id = UUID()
        let task = Task { try await set.waitForDevice(identifier.identifier, until: predicate, deadline: deadline) }
        stateWaits[identifier, default: [:]][id] = (task, cancelsOnRelease)
        defer {
            stateWaits[identifier]?[id] = nil
            if stateWaits[identifier]?.isEmpty == true { stateWaits[identifier] = nil }
        }
        do {
            let device = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
            return isShown ? device : nil
        } catch {
            if !isShown { return nil }
            throw error
        }
    }

    private func waitForOpeningState(_ identifier: SimulatorDeviceIdentifier, deadline: ContinuousClock.Instant) async throws -> SimulatorDeviceRecord? {
        try await waitForDevice(identifier, until: { $0.simulatorState != .booting }, deadline: deadline, cancelsOnRelease: true)
    }

    private func cancelStateWaits(for identifier: SimulatorDeviceIdentifier? = nil, openingsOnly: Bool = false) {
        for (device, waits) in stateWaits where identifier == nil || identifier == device {
            for wait in waits.values where !openingsOnly || wait.cancelsOnRelease { wait.task.cancel() }
        }
    }

    /// Updates the preference and every open window, including restarting devices.
    package func toggleShowDeviceBezels() {
        let shows = !HostPreferences.defaults.showsDeviceBezels
        HostPreferences.defaults.set(shows, forKey: HostPreferences.showChrome)
        for item in sessions.values { item.controller.setDeviceBezelVisible(shows) }
    }

    // MARK: Parallel testing devices

    package var showsTestingDevices: Bool { HostPreferences.defaults.bool(forKey: HostPreferences.showTestingDevices) }
    package var isObservingTestingSet: Bool { testingSet != nil }

    /// Debug ▸ Show Parallel Testing Devices. Hiding closes the testing
    /// devices' windows without shutting the devices down.
    package func toggleShowTestingDevices() {
        HostPreferences.defaults.set(!showsTestingDevices, forKey: HostPreferences.showTestingDevices)
    }

    private func applyTestingDeviceVisibility() {
        guard !stopped, !isTerminating else { return }
        testingVisibilityRevision &+= 1
        if showsTestingDevices {
            // Reattach every booted testing device, including previously closed windows.
            suppressed = suppressed.filter { $0.deviceSetPath == nil }
            requestTestingSelection()
        } else {
            for identifier in stateWaits.keys where identifier.deviceSetPath != nil { cancelStateWaits(for: identifier) }
            let hadDeviceWindows = !sessions.isEmpty
            ownedDeviceIdentifiers = ownedDeviceIdentifiers.filter { $0.deviceSetPath == nil }
            // A restart keeps running without its window.
            for identifier in sessions.keys where identifier.deviceSetPath != nil {
                sessions.removeValue(forKey: identifier)?.controller.invalidate()
            }
            cancelRegistration()
            testingSetWatcher?.source.cancel()
            testingSetWatcher = nil
            selectTestingSet(nil)
            if hadDeviceWindows && sessions.isEmpty { onNoScreens?() }
        }
        updateOwnership(testingVisibilityChanged: true)
        if !isHeadless { onChange?() }
    }

    /// A closed guest can still be powering off its display. The standalone host also needs to see the
    /// end of a boot before a guest whose window was closed can open automatically again.
    private var trackedDevices: Set<SimulatorDeviceIdentifier> {
        var tracked = ownedDeviceIdentifiers.union(sessions.keys).union(pendingDeviceIdentifiers).union(closingShutdowns.keys)
        if !isManaged && !isInProcess { tracked.formUnion(suppressed) }
        for (id, queue) in externalDisplayQueues where queue.changes.isBusy { tracked.insert(id) }
        return tracked
    }

    private func retireUnusedTestingSets() {
        guard !isTerminating else { return }
        let previous = hostedSets.values.filter { $0.observation != nil && $0.set !== deviceSet && $0.set !== testingSet }
        guard !previous.isEmpty else { return }
        let retained = Set(trackedDevices.map(\.deviceSet))
        for entry in previous where !retained.contains(entry.set.address.location) {
            stopObservingSet(at: entry.set.address.location)
        }
    }

    private func cancelUnshownConnections() {
        for (id, task) in connections where shownDevice(id) == nil { task.cancel() }
        connectionFailures = connectionFailures.filter { shownDevice($0.key) != nil }
    }

    private func stopObservingSet(at location: DeviceSetLocation) {
        guard let entry = hostedSets[location], let observation = entry.observation else { return }
        hostedSets[location]?.observation = nil
        observation.changes.finish()
        observation.task.cancel()
        removeObservation(observation.token, from: entry.set)
        healthFollowers.removeValue(forKey: location)?.cancel()
    }

    private func removeObservation(_ token: UInt64, from set: SimulatorDeviceSet) {
        let removal = set.stopObserving(token)
        let id = UUID()
        observationRemovals[id] = Task { [weak self] in
            for await _ in removal {}
            self?.observationRemovals[id] = nil
        }
    }

    /// Each set has its own scan and one pending update. A held worker never blocks another set's notifications.
    private func observe(_ set: SimulatorDeviceSet) async throws {
        let (updates, changes) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let token = try await set.observe { changes.yield() }
        guard !stopped, !isTerminating, !Task.isCancelled else {
            removeObservation(token, from: set)
            return
        }
        let task = Task { [weak self] in
            for await _ in updates {
                guard let self, !stopped, !isTerminating else { return }
                if isStarted { await performRescan(in: set) }
            }
        }
        hostedSets[set.address.location] = HostedSet(set: set, observation: (token, changes, task))
    }

    private func requestTestingSelection() {
        Task { [weak self] in
            guard let self, !stopped, !isTerminating, showsTestingDevices else { return }
            do {
                try await refreshTestingSelection()
                if let testingSet { rescan(testingSet) }
            } catch is CancellationError {}
            catch { report(error) }
        }
    }

    /// Coalesce the directory lookup, not a native subscription that can wait on a different worker.
    private func refreshTestingSelection() async throws {
        try await testingSelection.refresh()
        try await finishTestingRegistration()
    }

    private func finishTestingRegistration() async throws {
        while let registering {
            try await CoreDeviceRuntime.preparedValue(of: registering.task)
            guard !stopped, !isTerminating else { throw CancellationError() }
            // A replacement cancelled this registration. Join the selection that replaced it.
            if registering.task.isCancelled { try await testingSelection.refresh() }
        }
    }

    private func selectTestingSet(_ set: SimulatorDeviceSet?) {
        let previous = testingSet
        testingSet = set
        cancelUnshownConnections()
        guard previous !== set else { return }
        retireUnusedTestingSets()
        if let previous { rescan(previous) }
        rescan(set ?? deviceSet)
    }

    private func cancelRegistration() {
        guard let registering else { return }
        registering.task.cancel()
        self.registering = nil
        healthFollowers.removeValue(forKey: registering.location)?.cancel()
    }

    private func resolveTestingSet() async {
        let revision = testingVisibilityRevision
        do {
            // Resolve this at startup even if testing devices are hidden. Showing them later must not
            // have to wait for a busy default set to report its path.
            let standard = try await deviceSet.resolvedPath()
            guard showsTestingDevices, revision == testingVisibilityRevision else { return }
            let customPath = HostPreferences.defaults.string(forKey: HostPreferences.testingDeviceSetPath)
            let (directory, exists) = try await performBlockingIO { () -> (String?, Bool) in
                guard let path = SimulatorDeviceSets.testingPath(showTesting: true, customPath: customPath,
                                                                defaultSetPath: standard) else { return (nil, false) }
                return (path, FileManager.default.fileExists(atPath: path))
            }
            // Hiding and showing the devices again supersedes any lookup started while they were visible.
            guard !stopped, !isTerminating, revision == testingVisibilityRevision else { return }
            if exists, let registering, directory == registering.location.path { return }
            cancelRegistration()
            if let retry = unresponsiveSet {
                unresponsiveSet = nil
                if retry !== deviceSet { healthFollowers.removeValue(forKey: retry.address.location)?.cancel() }
            }
            if let watcher = testingSetWatcher {
                if !exists, directory == watcher.path { return }
                watcher.source.cancel()
                testingSetWatcher = nil
            }
            guard let path = directory else {
                selectTestingSet(nil)
                hostLog("TestingDeviceSetPath names the default device set; parallel testing devices are not shown")
                return
            }
            guard exists else {
                selectTestingSet(nil)
                try await watchForTestingSet(at: URL(fileURLWithPath: path, isDirectory: true))
                return
            }
            let location = DeviceSetLocation(resolvedPath: path)
            if let entry = hostedSets[location], entry.observation != nil {
                if testingSet !== entry.set { selectTestingSet(entry.set) }
                return
            }
            selectTestingSet(nil)
            registering = (location, Task { await registerTestingSet(at: location) })
        } catch is CancellationError {
        } catch {
            await registrationFailed(error, for: deviceSet)
        }
    }

    private func registerTestingSet(at location: DeviceSetLocation) async {
        defer { if !Task.isCancelled { registering = nil } }
        var registeringSet: SimulatorDeviceSet?
        do {
            try Task.checkCancellation()
            let set = try await SimulatorDeviceSet.load(xcodeURL: runtime.xcodeURL, location: location)
            guard !Task.isCancelled, !stopped, !isTerminating else { return }
            registeringSet = set
            rescanWhenAnsweringAgain(set)
            try await observe(set)
            guard !Task.isCancelled, !stopped, !isTerminating else { return }
            selectTestingSet(set)
        } catch is CancellationError {
        } catch {
            if !Task.isCancelled { await registrationFailed(error, for: registeringSet) }
        }
    }

    private func registrationFailed(_ error: any Error, for set: SimulatorDeviceSet?) async {
        hostLog("Could not open the parallel testing device set: \(error.localizedDescription)")
        guard let set else { return }
        guard error is DeviceOperationFailure else {
            if set !== deviceSet { healthFollowers.removeValue(forKey: set.address.location)?.cancel() }
            return
        }
        unresponsiveSet = set
        // The call can return before its failure gets here, after the channel has already announced recovery.
        if isStarted, await set.channel.currentHealth == .ready, unresponsiveSet === set {
            requestTestingSelection()
        }
    }

    /// A set that answers again may have changed while its call was held, without a rescan being able to see that. A
    /// request that outlived its deadline has ended by then, so nothing else follows its call: this has to be in place first.
    private func rescanWhenAnsweringAgain(_ set: SimulatorDeviceSet) {
        guard healthFollowers[set.address.location] == nil else { return }
        healthFollowers[set.address.location] = Task { [weak self] in
            var wasHeld = false
            for await health in set.healthChanges() {
                if case .unresponsive = health { wasHeld = true }
                else if wasHeld {
                    wasHeld = false
                    if self?.unresponsiveSet === set { self?.requestTestingSelection() }
                    self?.rescan(set)
                }
            }
        }
    }

    /// Watches the set's nearest existing ancestor, moving down as Xcode
    /// creates the directories, until the set exists.
    private func watchForTestingSet(at url: URL) async throws {
        @Sendable func nearestAncestor() -> URL {
            var ancestor = url.deletingLastPathComponent()
            while !FileManager.default.fileExists(atPath: ancestor.path), ancestor.path != "/" {
                ancestor.deleteLastPathComponent()
            }
            return ancestor
        }
        let revision = testingVisibilityRevision
        let (ancestor, descriptor) = try await performBlockingIO {
            let ancestor = nearestAncestor()
            let descriptor = open(ancestor.path, O_EVTONLY)
            guard descriptor >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
            return (ancestor, descriptor)
        }
        guard !stopped, !isTerminating, showsTestingDevices, testingVisibilityRevision == revision else {
            close(descriptor)
            return
        }
        let watcher = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor, eventMask: .write,
                                                                queue: .main)
        watcher.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.testingSetDirectoryChanged() }
        }
        watcher.setCancelHandler { close(descriptor) }
        testingSetWatcher = (url.path, watcher)
        watcher.resume()
        // A directory created before the watcher started sends no event.
        let moved = try await performBlockingIO {
            FileManager.default.fileExists(atPath: url.path) || nearestAncestor() != ancestor
        }
        if moved { testingSetDirectoryChanged() }
    }

    private func testingSetDirectoryChanged() {
        guard let watcher = testingSetWatcher else { return }
        watcher.source.cancel()
        testingSetWatcher = nil
        requestTestingSelection()
    }

    package func didSelectDevice(_ identifier: SimulatorDeviceIdentifier) {
        sessions[identifier]?.controller.session.updatePasteboardSync()
    }

    package func openSimulator(withIdentifier identifier: SimulatorDeviceIdentifier) async throws {
        try await openSimulatorLocally(withIdentifier: identifier)
    }

    package func openPresentation(for identifier: SimulatorDeviceIdentifier, bootIfNeeded: Bool = false) async throws -> any DevicePresentation {
        let preservesPresentation = sessions[identifier] != nil || openingDevices.contains(identifier)
        return try await withScreenOpenCleanup(preservingExisting: preservesPresentation, operation: {
            try await self.openSimulatorLocally(withIdentifier: identifier, bootIfNeeded: bootIfNeeded, presents: false)
            guard let controller = self.sessions[identifier]?.controller else { throw CancellationError() }
            return controller
        }, cleanup: { try await self.releaseDevice(identifier) })
    }

    package func cancelRestart(for identifier: SimulatorDeviceIdentifier) async {
        guard let restart = restarting[identifier] else { return }
        restart.cancel()
        bootOperations[identifier]?.cancel()
        await restart.value
    }

    package func cancelOpeningResources(_ identifier: SimulatorDeviceIdentifier) {
        connections[identifier]?.cancel()
        bootOperations[identifier]?.cancel()
        cancelStateWaits(for: identifier, openingsOnly: true)
    }

    func releasePresentation(for identifier: SimulatorDeviceIdentifier) async throws {
        try await releaseDevice(identifier)
        onChange?()
    }

    package func preparePresentationForRestart(for identifier: SimulatorDeviceIdentifier) async throws {
        await connections[identifier]?.value
        try Task.checkCancellation()
        guard !stopped, !isTerminating else { throw CancellationError() }
        guard let screen = sessions[identifier] else { return }
        let controller = screen.controller
        guard !screen.isRestarting, screen.needsReconnect || controller.session.reserve() else {
            throw SimulatorError.operation("This simulator already has an operation in progress.")
        }
        screen.isRestarting = true
        do {
            if let recording = try await controller.session.activeRecording() {
                try await recording.finish()
                try await recording.waitUntilFinished()
            }
            guard sessions[identifier] === screen else { return }
            screen.needsReconnect = true
            await controller.prepareForRestart()
        } catch {
            screen.isRestarting = false
            controller.session.release()
            throw error
        }
    }

    package func finishPresentationRestart(for identifier: SimulatorDeviceIdentifier) async throws {
        guard let screen = sessions[identifier], screen.isRestarting else { return }
        let deadline = ContinuousClock.now + .seconds(120)
        do {
            let state = try await waitForOpeningState(identifier, deadline: deadline)?.simulatorState
            guard !stopped, !isTerminating, sessions[identifier] === screen else { throw CancellationError() }
            guard state == .booted else {
                throw SimulatorError.operation("The simulator is not running, so its display could not reconnect.")
            }
        } catch {
            screen.isRestarting = false
            await rescanAfterOperation(on: identifier)
            throw error
        }
        screen.isRestarting = false
        try await openSimulatorLocally(withIdentifier: identifier, bootIfNeeded: false, presents: false)
    }

    package func openSimulatorLocally(withIdentifier identifier: SimulatorDeviceIdentifier, bootIfNeeded: Bool = true,
                                     presents: Bool = true) async throws {
        guard !releasingDevices.contains(identifier) else { throw CancellationError() }
        guard isHeadless || presenter != nil else {
            throw SimulatorError.unavailable("A device's screen opens through NeoSimulatorUI's SimulatorScreens.")
        }
        let preservesConnection = sessions[identifier] != nil || openingDevices.contains(identifier)
        openingDevices.insert(identifier)
        defer {
            openingDevices.remove(identifier)
            retireUnusedTestingSets()
        }
        // A restart boots the device itself, and a closed window shuts it
        // down; opening waits for either instead of acting on the device meanwhile.
        while let pending = restarting[identifier] ?? closingShutdowns[identifier] { await pending.value }
        // A quitting host opens nothing; callers do not report the cancellation.
        guard !stopped, !isTerminating else { throw CancellationError() }
        try conflicts.check()
        guard let device = try await readDevice(identifier) else {
            throw SimulatorError.operation("The selected simulator is no longer available")
        }
        guard !stopped, !isTerminating else { throw CancellationError() }
        guard bootIfNeeded || device.simulatorState == .booted else {
            throw SimulatorError.operation("The simulator is no longer running, so its display was not attached.")
        }
        ownedDeviceIdentifiers.insert(identifier)
        if isManaged { try onOwnershipChange?(false) }
        suppressed.remove(identifier)
        connectionFailures.removeValue(forKey: identifier)
        // Attach an already booting device when it finishes; avoid a second boot.
        if bootIfNeeded, device.simulatorState != .booting, device.simulatorState != .booted, bootOperations[identifier] == nil {
            let tools = try DeviceTools(identifier: identifier.identifier, xcodeURL: runtime.xcodeURL,
                                        deviceSetPath: device.deviceSetPath)
            bootOperations[identifier] = tools
            defer { bootOperations.removeValue(forKey: identifier) }
            try await tools.boot()
        }
        let deadline = ContinuousClock.now + .seconds(120)
        if isHeadless {
            guard !stopped, !isTerminating, ownedDeviceIdentifiers.contains(identifier),
                  !suppressed.contains(identifier), !releasingDevices.contains(identifier) else { throw CancellationError() }
            let device = try await waitForOpeningState(identifier, deadline: deadline)
            guard !stopped, !isTerminating, ownedDeviceIdentifiers.contains(identifier),
                  !suppressed.contains(identifier), !releasingDevices.contains(identifier) else { throw CancellationError() }
            guard device?.simulatorState == .booted else {
                throw SimulatorError.operation("The simulator did not finish starting.")
            }
            return
        }
        while sessions[identifier]?.connectedController == nil {
            try Task.checkCancellation()
            guard !stopped, !isTerminating, !releasingDevices.contains(identifier),
                  !(isManaged || isInProcess) || ownedDeviceIdentifiers.contains(identifier) else { throw CancellationError() }
            if !bootIfNeeded {
                guard try await readDevice(identifier)?.simulatorState == .booted else {
                    throw SimulatorError.operation("The simulator is no longer running, so its display was not attached.")
                }
            }
            guard let set = knownSet(for: identifier) else {
                throw SimulatorError.operation("The selected simulator is no longer available")
            }
            try await scanDevices(in: set)
            if let pending = connections[identifier] {
                if preservesConnection { await pending.value }
                else {
                    await withTaskCancellationHandler { await pending.value } onCancel: { pending.cancel() }
                }
            }
            if let failure = connectionFailures[identifier] { throw failure }
            if sessions[identifier]?.connectedController != nil { break }
            guard ContinuousClock.now < deadline else { throw SimulatorError.unavailable("The simulator did not finish opening.") }
            try await Task.sleep(for: .milliseconds(100))
        }
        guard let controller = sessions[identifier]?.connectedController else { throw CancellationError() }
        // Refresh synchronization when a connected device is selected again.
        controller.session.updatePasteboardSync()
        if presents, !isInProcess { controller.showAndActivate() }
    }

    private func rescan(_ set: SimulatorDeviceSet) {
        guard isStarted, !stopped, !isTerminating else { return }
        hostedSets[set.address.location]?.observation?.changes.yield()
    }

    func rescan(for id: SimulatorDeviceIdentifier) {
        if let set = knownSet(for: id) { rescan(set) }
    }

    func rescanAfterOperation(on id: SimulatorDeviceIdentifier) async {
        guard let set = knownSet(for: id) else { return }
        // Cancelling a restart may have left the guest shut down. Finish reading that state even then.
        await Task { await performRescan(in: set) }.value
    }

    private func performRescan(in set: SimulatorDeviceSet) async {
        do { try await scanDevices(in: set) }
        catch is CancellationError {}
        catch SimulatorError.conflict { handleHostConflict() }
        catch where set !== deviceSet {
            // A background read of a testing set must not interrupt work on another device.
            hostLog("Could not read the parallel testing device set: \(error.localizedDescription)")
        } catch let failure as DeviceOperationFailure {
            // The call that holds the set was already reported when it outlived its limit.
            if case .notSent = failure { hostLog(failure.localizedDescription) } else { report(failure) }
        } catch { report(error) }
    }

    private func scanDevices(in set: SimulatorDeviceSet) async throws {
        guard !stopped, !isTerminating else { return }
        try conflicts.check()
        // A restart can finish while a read is pending. Its own scan decides whether to reconnect.
        let restartsBeforeReading = Set(restarting.keys).union(sessions.compactMap { $1.isRestarting ? $0 : nil })
        let pendingBeforeReading = pendingDeviceIdentifiers
        if set === deviceSet || showsTestingDevices { try await set.refresh() }
        try Task.checkCancellation()
        guard !stopped, !isTerminating else { return }
        defer { updateOwnership() }
        try conflicts.check()
        let location = set.address.location
        let devices: [SimulatorDeviceRecord]
        if set === deviceSet || (set === testingSet && showsTestingDevices) {
            devices = set.devices.filter(Self.isSupported)
        } else if showsTestingDevices {
            let tracked = trackedDevices
            devices = set.devices.filter { tracked.contains($0.identity) }
        } else {
            devices = []
        }
        let booted = devices.filter { $0.simulatorState == .booted && (!(isManaged || isInProcess) || ownedDeviceIdentifiers.contains($0.identity)) }
        let identifiers = Set(booted.map(\.identity))
        let hadDeviceWindows = !sessions.isEmpty
        for identifier in sessions.keys where identifier.deviceSet == location
            && !identifiers.contains(identifier) && restarting[identifier] == nil
            && sessions[identifier]?.isRestarting != true && !restartsBeforeReading.contains(identifier) {
            sessions.removeValue(forKey: identifier)?.controller.invalidate()
        }
        for identifier in connections.keys where identifier.deviceSet == location && !identifiers.contains(identifier) {
            connections[identifier]?.cancel()
        }
        // An accepted open still owns a booting guest even if display connection fails.
        // Only the catalog's stopped/missing devices without an in-flight operation release ownership.
        let running = Set(devices.filter { $0.simulatorState != .shutDown }.map(\.identity))
        let pending = pendingDeviceIdentifiers.union(pendingBeforeReading)
        ownedDeviceIdentifiers = ownedDeviceIdentifiers.filter {
            $0.deviceSet != location || running.contains($0) || pending.contains($0)
                || restartsBeforeReading.contains($0) || sessions[$0]?.isRestarting == true
        }
        // A restart's boot is not a new boot, so a window closed during the
        // restart stays closed.
        suppressed = suppressed.filter {
            $0.deviceSet != location || identifiers.contains($0) || restarting[$0] != nil || restartsBeforeReading.contains($0)
        }
        connectionFailures = connectionFailures.filter { $0.key.deviceSet != location || identifiers.contains($0.key) }
        if isHeadless { return }
        for device in booted where shouldConnect(device.identity) { connect(device) }
        if hadDeviceWindows && sessions.isEmpty && !isInProcess { onNoScreens?() }
        onChange?()
    }

    /// A local restart can outlive its window. A managed restart holds only the presentation it prepared.
    func shouldConnect(_ id: SimulatorDeviceIdentifier) -> Bool {
        shownDevice(id) != nil && restarting[id] == nil && sessions[id]?.isRestarting != true
            && sessions[id]?.connectedController == nil
            && connections[id] == nil && !releasingDevices.contains(id)
            && !suppressed.contains(id) && connectionFailures[id] == nil
    }

    private var pendingDeviceIdentifiers: Set<SimulatorDeviceIdentifier> {
        openingDevices.union(bootOperations.keys).union(restarting.keys)
            .union(connections.keys).union(releasingDevices)
    }

    private func connect(_ record: SimulatorDeviceRecord) {
        let identifier = record.identity
        connections[identifier] = Task { [weak self] in
            guard let self else { return }
            defer {
                // Keep cancellation tracked until this task unwinds, so a new
                // boot cannot replace its entry before cleanup.
                connections.removeValue(forKey: identifier)
                rescan(for: identifier)
            }
            do {
                // Everything below reaches the guest through the device's own connection, which also serves later connections.
                guard let set = knownSet(for: identifier),
                      let device = try await set.client(withIdentifier: identifier.identifier) else {
                    throw SimulatorError.operation("The selected simulator is no longer available")
                }
                try await attach(device, as: identifier)
            } catch is CancellationError {
            } catch SimulatorError.conflict(_) {
                handleHostConflict()
            } catch {
                guard !Task.isCancelled, shownDevice(identifier) != nil else { return }
                connectionFailures[identifier] = error
                if !openingDevices.contains(identifier) { report(error) }
            }
        }
    }

    private func checkConnection(to id: SimulatorDeviceIdentifier) throws {
        try Task.checkCancellation()
        guard !stopped, !isTerminating, !suppressed.contains(id), shownDevice(id) != nil else { throw CancellationError() }
        try conflicts.check()
    }

    /// Connects `device`'s display, makes its session and presents it, opening before its optional services are ready.
    private func attach(_ device: SimulatorDevice, as identifier: SimulatorDeviceIdentifier) async throws {
        guard let presenter else { return }
        let connected = try await presenter.connectDisplay(DeviceConnectionRequest(device: device, runtime: runtime) { [weak self] in
            guard let self else { throw CancellationError() }
            try checkConnection(to: identifier)
        })
        try checkConnection(to: identifier)
        let snapshot = SimulatorDeviceSnapshot(device.record)
        let session = DeviceSession(
            device: snapshot, capabilities: connected.capabilities,
            display: connected.display,
            tools: try DeviceTools(identifier: identifier.identifier, xcodeURL: runtime.xcodeURL,
                                   deviceSetPath: device.deviceSetPath, lookUp: device.lookUp),
            model: deviceRegistry.presentedModel(of: snapshot, ownerXcodeURL: runtime.xcodeURL, channel: device.channel),
            recordings: recordings, openLog: { [presenter] in try await presenter.openLog($0) },
            hostKeyboardLanguage: { [presenter] in presenter.hostKeyboardLanguage() },
            pasteboardSync: pasteboardSync, optionalServices: connected.optionalServices,
            externalDisplayChanges: externalDisplayChanges(of: snapshot),
            appResizeTransport: { try await CoreDeviceAppResizeTransport.make(simulatorUDID: identifier.identifier) })
        try Task.checkCancellation()
        if let screen = sessions[identifier], screen.needsReconnect {
            try conflicts.check()
            screen.needsReconnect = false
            screen.controller.reconnect(session, present: !isInProcess)
            finishConnecting(session)
            connected.startOptionalServices()
            return
        }
        let presentation = try presenter.makePresentation(of: session, offersLifetimeChoice: offersLifetimeChoice,
                                                          events: presentationEvents())
        try present(presentation, for: identifier)
        finishConnecting(session)
        connected.startOptionalServices()
    }

    func present(_ presentation: any DevicePresentation, for identifier: SimulatorDeviceIdentifier) throws {
        try conflicts.check()
        sessions[identifier] = HostedPresentation(presentation)
        if !isInProcess { presentation.showNew() }
    }

    func presentationEvents() -> DevicePresentationEvents {
        var onShutDown: (@MainActor (any DevicePresentation) -> Void)?
        if isInProcess {
            onShutDown = { [weak self] presentation in self?.onShutDown?(presentation) }
        }
        return DevicePresentationEvents(
            reportDetachedCapture: { [weak self] error in
                guard let self else { hostLog(error.localizedDescription); return }
                self.noteCaptureFailure(error)
            }, onClose: { [weak self] presentation, choice in
                self?.presentationClosed(presentation, choice: choice)
            }, onRestart: { [weak self] presentation, erasing in
                guard let self else { return }
                if self.isInProcess { self.onRestart?(presentation, erasing) }
                else { self.restartDevice(presentation, erasing: erasing) }
            }, onShutDown: onShutDown)
    }

    /// Starts what a connected session does without holding its screen.
    private func finishConnecting(_ session: DeviceSession) {
        applyDebugSettings(of: session)
        session.refreshGuestState()
        applyKeyboardSettings(of: session)
        restoreLocation(of: session)
        connectAudioRoutes(of: session)
        session.startPasteboardSync()
        connectExternalDisplay(of: session)
    }

    /// Applies debug settings on each connection, which no screen waits for; logs failures.
    private func applyDebugSettings(of session: DeviceSession) {
        Task.immediate {
            do { try await session.applyDebugSettings() } catch {
                hostLog("Could not apply debug settings to \(session.device.name): \(error.localizedDescription)")
            }
        }
    }

    /// Applies keyboard settings asynchronously on each connection; logs failures.
    private func applyKeyboardSettings(of session: DeviceSession) {
        Task.immediate {
            await session.applyKeyboardSettings { error in
                hostLog("Could not apply keyboard settings to \(session.device.name): \(error.localizedDescription)")
            }
        }
    }

    /// Restores location asynchronously on each connection; logs failures.
    private func restoreLocation(of session: DeviceSession) {
        Task {
            do { try await session.restoreLocation() } catch {
                hostLog("Could not restore the simulated location of \(session.device.name): \(error.localizedDescription)")
            }
        }
    }

    /// Applies recent audio routes and observes the port; logs failures.
    private func connectAudioRoutes(of session: DeviceSession) {
        let name = session.device.name
        session.connectAudioRoutes { error in
            hostLog("Could not route the audio of \(name): \(error.localizedDescription)")
        }
    }

    /// The changes sent to `device`'s external display, which every session of
    /// the device shares.
    func externalDisplayChanges(of device: SimulatorDeviceSnapshot) -> ExternalDisplayChanges {
        let changes = externalDisplayQueues[device.id]?.changes ?? ExternalDisplayChanges()
        if device.id.deviceSetPath != nil {
            // Powering off a closed window's display may be the last reason to observe its set.
            changes.onIdle = { [weak self] in self?.retireUnusedTestingSets() }
        }
        externalDisplayQueues[device.id] = (device.name, changes)
        return changes
    }

    /// Connects the external display and restores its saved choice; logs failures.
    private func connectExternalDisplay(of session: DeviceSession) {
        session.connectExternalDisplay { error in hostLog(error.localizedDescription) }
    }

    // MARK: Closing and quitting

    /// Closes the device unless this close or DetachOnWindowClose requests keeping it booted.
    private func presentationClosed(_ presentation: any DevicePresentation, choice: DeviceLifetimeChoice?) {
        let session = presentation.session
        let identifier = session.device.id
        sessions.removeValue(forKey: identifier)
        ownedDeviceIdentifiers.remove(identifier)
        // A device left running keeps its window closed until it shuts down.
        suppressed.insert(identifier)
        disconnectedSessions.append(session)
        // A failed removal is logged, and the session stays for releasing the device or quitting to retry it.
        let removal = Task { try await finishInput(of: session) }
        let keepsRunning = choice.map { $0 == .keepRunning }
            ?? HostPreferences.defaults.bool(forKey: HostPreferences.detachOnWindowClose)
        if !isInProcess, !keepsRunning { shutDownClosedDevice(session, after: removal) }
        updateOwnership()
        if isInProcess {
            let finishing = Task {
                do { try await session.finishRecording() } catch { report(error) }
                try await removal.value
            }
            onClose?(identifier, choice, finishing)
            onChange?()
        }
        else if sessions.isEmpty { onNoScreens?() }
    }

    /// Shuts down a device whose window closed once its native input's removal ends and its recording is saved,
    /// abandoning a restart in progress.
    private func shutDownClosedDevice(_ session: DeviceSession, after removal: Task<Void, any Error>) {
        let identifier = session.device.id
        // The restart stays tracked until it unwinds, so opening waits for it.
        let restart = restarting[identifier]
        restart?.cancel()
        bootOperations[identifier]?.cancel()
        guard closingShutdowns[identifier] == nil else { return }
        let tools: DeviceTools
        do {
            tools = try DeviceTools(identifier: identifier.identifier, xcodeURL: runtime.xcodeURL,
                                    deviceSetPath: session.tools.deviceSetPath)
        } catch {
            hostLog("Could not shut down \(identifier): \(error.localizedDescription)")
            return
        }
        closingShutdowns[identifier] = Task { [weak self] in
            _ = await removal.result
            await restart?.value
            do { try await session.finishRecording() } catch { hostLog(error.localizedDescription) }
            guard let self, !self.yieldedToAnotherHost,
                  !Task.isCancelled,
                  await self.isRunning(identifier) else {
                self?.closingShutdowns.removeValue(forKey: identifier)
                self?.updateOwnership()
                return
            }
            // Reading the set can suspend until after another host takes ownership.
            guard !self.yieldedToAnotherHost, !Task.isCancelled else {
                self.closingShutdowns.removeValue(forKey: identifier)
                self.updateOwnership()
                return
            }
            do { try await tools.shutdown() } catch is CancellationError {
            } catch {
                hostLog("Could not shut down \(identifier): \(error.localizedDescription)")
            }
            self.closingShutdowns.removeValue(forKey: identifier)
            self.updateOwnership()
        }
    }

    /// Another host owns the devices now, so they keep running: no pending or
    /// later shutdown runs.
    package func yieldToAnotherHost() {
        yieldedToAnotherHost = true
        for shutdown in closingShutdowns.values { shutdown.cancel() }
        for shutdown in terminationShutdowns { shutdown.cancel() }
    }

    /// Whether shutdown is needed, now or, from a set that cannot answer, as the set last reported.
    private func isRunning(_ id: SimulatorDeviceIdentifier) async -> Bool {
        do { try await knownSet(for: id)?.refresh() }
        catch { hostLog("Could not read the device set: \(error.localizedDescription)") }
        return wasLastRunning(id)
    }

    private func lastReportedState(of id: SimulatorDeviceIdentifier) -> SimulatorDeviceState? {
        knownSet(for: id)?.devices.first { $0.identifier == id.identifier }?.simulatorState
    }

    func screenEnd(for id: SimulatorDeviceIdentifier) -> SimulatorScreenEnd {
        switch lastReportedState(of: id) {
        case .shutDown: .deviceStopped
        case .shuttingDown: .deviceStopping
        default: .closed
        }
    }

    /// Stopped and already stopping devices need no action.
    private func wasLastRunning(_ id: SimulatorDeviceIdentifier) -> Bool {
        guard let state = lastReportedState(of: id) else { return false }
        return state != .shutDown && state != .shuttingDown
    }

    private func finishExternalDisplayChanges(for identifier: SimulatorDeviceIdentifier) async throws {
        guard let changes = externalDisplayQueues[identifier]?.changes else { return }
        guard await changes.idle(before: .now + HostPreferences.terminationLimit) else {
            throw SimulatorError.operation("The simulator's external displays did not finish disconnecting.")
        }
        externalDisplayQueues.removeValue(forKey: identifier)
    }

    /// Waits up to TerminationTimeout for every external-display queue, including closed windows.
    /// Returns unfinished devices and logs power-off failures.
    private func finishExternalDisplayChanges() async -> [String] {
        let timeout = HostPreferences.defaults.double(forKey: HostPreferences.terminationTimeout)
        let deadline = ContinuousClock.now + .seconds(timeout)
        var failures: [String] = []
        for (name, changes) in externalDisplayQueues.values {
            guard await !changes.idle(before: deadline) else { continue }
            failures.append("The external display of \(name) did not turn off within \(Int(timeout)) seconds of quitting.")
        }
        return failures
    }

    /// Waits until a disconnected session has removed its native input, then lets it go. A session whose removal
    /// failed stays for the next release or quit.
    private func finishInput(of session: DeviceSession) async throws {
        try await session.stop()
        disconnectedSessions.removeAll { $0 === session }
    }

    /// Waits for the native input of the disconnected sessions, all or those of one device, retrying failed
    /// removals. Returns each session's failure.
    private func finishDisconnectedInput(of identifier: SimulatorDeviceIdentifier? = nil) async -> [String] {
        var failures: [String] = []
        let deadline = ContinuousClock.now + HostPreferences.terminationLimit
        for session in disconnectedSessions where identifier == nil || session.device.id == identifier {
            let finishing = Task { try await finishInput(of: session) }
            // A quit does not wait on a device that stopped answering, which a retry could not get past either.
            if isTerminating, await !finishing.ends(before: deadline) {
                failures.append("\(session.device.name): its native input was not removed before the context stopped.")
                continue
            }
            do { try await finishing.value }
            catch { failures.append("\(session.device.name): \(error.localizedDescription)") }
        }
        return failures
    }

    /// Shuts down windowed devices and waits for closed-window shutdowns within TerminationTimeout.
    private func shutDownForTermination(_ devices: [SimulatorDeviceIdentifier]) async -> [String] {
        // Ownership is checked when the shutdowns start, after any wait.
        guard !yieldedToAnotherHost else { return [] }
        var failures: [String] = []
        var shutdowns = Array(closingShutdowns.values).map { shutdown in
            Task { () -> String? in await shutdown.value; return nil }
        }
        // A quit waits only briefly for a set that stopped answering: what it last reported decides then.
        let readDeadline = ContinuousClock.now + DeviceOperationLimit.terminationStopGrace
        let sets = Set(devices.map(\.deviceSet)).compactMap { hostedSets[$0]?.set }
        let reads = sets.map { set in
            Task {
                do { try await set.refresh(waitingAtMost: ContinuousClock.now.duration(to: readDeadline)) }
                catch { hostLog("Could not read the device set: \(error.localizedDescription)") }
            }
        }
        for read in reads { await read.value }
        guard !yieldedToAnotherHost else { return failures }
        for device in devices where wasLastRunning(device) {
            do {
                let tools = try DeviceTools(identifier: device.identifier, xcodeURL: runtime.xcodeURL,
                                            deviceSetPath: device.deviceSetPath)
                shutdowns.append(Task {
                    do { try await tools.shutdown() } catch is CancellationError {
                    } catch { return error.localizedDescription }
                    return nil
                })
            } catch {
                failures.append(error.localizedDescription)
            }
        }
        let timeout = HostPreferences.defaults.double(forKey: HostPreferences.terminationTimeout)
        let started = shutdowns
        terminationShutdowns = started
        let deadline = Task { () -> Bool in
            do { try await Task.sleep(for: .seconds(timeout)) } catch { return false }
            for shutdown in started { shutdown.cancel() }
            for shutdown in self.closingShutdowns.values { shutdown.cancel() }
            return true
        }
        for shutdown in shutdowns { if let failure = await shutdown.value { failures.append(failure) } }
        deadline.cancel()
        if await deadline.value {
            failures.insert("Devices did not shut down within \(Int(timeout)) seconds of quitting.", at: 0)
        }
        return failures
    }

    // MARK: Restart

    package func restartHeadlessDevice(_ identifier: SimulatorDeviceIdentifier, erasing: Bool) async throws {
        guard restarting[identifier] == nil else {
            throw SimulatorError.operation("This simulator is already restarting.")
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            restarting[identifier] = Task {
                defer { restarting.removeValue(forKey: identifier); rescan(for: identifier) }
                do {
                    let tools = try DeviceTools(identifier: identifier.identifier, xcodeURL: runtime.xcodeURL,
                                                deviceSetPath: identifier.deviceSetPath)
                    bootOperations[identifier] = tools
                    defer { bootOperations.removeValue(forKey: identifier) }
                    try await tools.restart(erasing: erasing)
                    continuation.resume()
                } catch { continuation.resume(throwing: error) }
            }
        }
    }

    /// Disconnects, shuts down, optionally erases, boots, and reconnects the existing window.
    package func restartDevice(_ controller: any DevicePresentation, erasing: Bool,
                               completion: ((Error?) -> Void)? = nil) {
        let identifier = controller.session.device.id
        guard !stopped, let screen = sessions[identifier], screen.controller === controller, restarting[identifier] == nil,
              bootOperations[identifier] == nil else {
            completion?(SimulatorError.operation("This simulator already has a device operation in progress."))
            return
        }
        let tools: DeviceTools
        do {
            tools = try DeviceTools(identifier: identifier.identifier, xcodeURL: runtime.xcodeURL,
                                    deviceSetPath: controller.session.tools.deviceSetPath)
        } catch {
            if let completion { completion(error) } else { controller.present(error) }
            return
        }
        // Holding the operation slot disables other device commands while
        // an active recording finishes.
        guard controller.session.reserve() else {
            completion?(SimulatorError.operation("This simulator already has a device operation in progress."))
            return
        }
        screen.needsReconnect = true
        bootOperations[identifier] = tools
        restarting[identifier] = Task { [weak self] in
            await controller.prepareForRestart()
            var failure: Error?
            do {
                try Task.checkCancellation()
                try await tools.restart(erasing: erasing)
            } catch { failure = error }
            guard let self else { completion?(CancellationError()); return }
            self.bootOperations.removeValue(forKey: identifier)
            self.restarting.removeValue(forKey: identifier)
            // A window whose device is still down closes; a booted device reconnects.
            await self.rescanAfterOperation(on: identifier)
            if let completion { completion(failure); return }
            guard let failure, !(failure is CancellationError), !self.stopped else { return }
            // Cancelling a restart is part of closing its device, which reads the state next.
            if failure is DeviceRestartInterruption { hostLog(failure.localizedDescription); return }
            if self.sessions[identifier] === screen { controller.present(failure) } else { self.report(failure) }
        }
    }

    private func report(_ error: Error) {
        if let onError { onError(error) } else { hostLog(error.localizedDescription) }
    }

    /// A recording's or detached capture's failure. A stop in progress returns it. One that outlasted the stop that waited
    /// for it is reported now, since no other stop may come, and kept for the next, so that a retry cannot claim a clean finish.
    package func noteCaptureFailure(_ error: any Error) {
        guard isTerminating || stopped else { report(error); return }
        recordingTerminationErrors.append(error)
        if stopped, stoppingTask == nil { report(error) }
    }

    private func takeRecordingTerminationErrors() -> [any Error] {
        defer { recordingTerminationErrors.removeAll() }
        return recordingTerminationErrors
    }

    /// What a stop says of recordings and captures, once each: a capture's failure that outlasted a stop is also kept by the capture.
    private func distinctMessages(_ failures: [any Error]) -> [String] {
        var seen = Set<String>()
        return failures.map(\.localizedDescription).filter { seen.insert($0).inserted }
    }

    /// For a caller that has told the user what a stop threw: the next stop does not repeat those unsaved captures.
    package func acknowledgeCaptureFailures() { presenter?.acknowledgeCaptureFailures() }

    package func handleHostConflict() {
        guard !stopped, let name = conflicts.conflictingHostName else { return }
        yieldToAnotherHost()
        guard !isTerminating else { return }
        isTerminating = true
        cancelStateWaits()
        onConflictBegan?(name)
        Task {
            var failure: (any Error)?
            do { try await stop(keepingDevicesRunning: true) }
            catch { failure = error }
            if let onConflict {
                onConflict(name, failure)
            } else {
                let detail = failure.map { "\n\($0.localizedDescription)" } ?? ""
                report(SimulatorError.conflict("\(name) is now displaying the simulators.\(detail)"))
            }
        }
    }

    /// Finishes presentation resources without terminating the owning application. Stopping again retries the
    /// native input that an earlier stop could not remove.
    /// The headless backend remains responsible for guest lifetime in integrated mode.
    package func stop(keepingDevicesRunning: Bool? = nil) async throws {
        try await beginStopping(keepingDevicesRunning: keepingDevicesRunning).value
    }

    /// Freezes the shutdown targets before the shell cancels open requests and their ownership cleanup.
    package func beginStopping(keepingDevicesRunning: Bool? = nil) -> Task<Void, any Error> {
        if let stoppingTask { return stoppingTask }
        isTerminating = true
        cancelStateWaits()
        // Thumbnails end before this returns; what they hold is saved while the rest of stopping goes on.
        presenter?.beginFinishingCaptures()
        let retryingCleanup = stopped
        let keepsRunning = isInProcess || (keepingDevicesRunning
            ?? HostPreferences.defaults.bool(forKey: HostPreferences.detachOnAppQuit))
        let devices = keepsRunning ? [] : ownedDeviceIdentifiers.union(sessions.keys).sorted()
        let task = Task {
            defer { stoppingTask = nil }
            if retryingCleanup {
                let inputFailures = await finishDisconnectedInput()
                let recordingFailures = await recordings.finishAll()
                let captureFailures = await finishCaptures()
                let failures = inputFailures + (await finishExternalDisplayChanges()) + (await finishObservationRemovals())
                    + distinctMessages(recordingFailures + captureFailures + takeRecordingTerminationErrors())
                if !failures.isEmpty { throw SimulatorError.operation(failures.joined(separator: "\n")) }
            } else {
                try await finishStopping(devices: devices)
            }
        }
        stoppingTask = task
        return task
    }

    /// Ends the stop of captures that `beginStopping` began, along with any handed over since.
    private func finishCaptures() async -> [any Error] {
        await presenter?.finishCaptures(before: .now + (captureFinishLimit ?? HostPreferences.terminationLimit)) ?? []
    }

    private func finishStopping(devices: [SimulatorDeviceIdentifier]) async throws {
        var failures: [String] = []
        let pending = Array(connections.values) + Array(restarting.values)
        pending.forEach { $0.cancel() }
        bootOperations.values.forEach { $0.cancel() }
        let deadline = ContinuousClock.now + HostPreferences.terminationLimit
        for task in pending where await !task.ends(before: deadline) {
            failures.append("A device's connection or restart had not finished before the context stopped.")
        }
        for screen in sessions.values { screen.controller.invalidate() }
        disconnectedSessions += sessions.values.map(\.controller.session)
        let recordingFailures = await recordings.finishAll()
        sessions.removeAll()
        let inputFailures = await finishDisconnectedInput()
        let displayFailures = await finishExternalDisplayChanges()
        failures += inputFailures + displayFailures + (await shutDownForTermination(devices))
        let captureFailures = recordingFailures + (await finishCaptures())
        shutdown()
        failures += await finishObservationRemovals()
        onChange?()
        // Taken last: what fails from here on has outlasted this stop.
        let allCaptureFailures = distinctMessages(captureFailures + takeRecordingTerminationErrors())
        if !failures.isEmpty || !allCaptureFailures.isEmpty {
            throw SimulatorError.operation((failures + allCaptureFailures).joined(separator: "\n"))
        }
    }

    private func finishObservationRemovals() async -> [String] {
        let deadline = ContinuousClock.now + DeviceOperationLimit.terminationStopGrace
        while let removal = observationRemovals.values.first {
            guard await removal.ends(before: deadline) else {
                return ["A device-set observation had not been removed before the context stopped."]
            }
        }
        return []
    }

    package func shutdown() {
        guard !stopped else { return }
        stopped = true
        cancelStateWaits()
        conflicts.onConflict = nil
        touchIndicatorObservation = nil
        testingDevicesObservation = nil
        testingSelection.cancel()
        cancelRegistration()
        for location in hostedSets.keys { stopObservingSet(at: location) }
        hostedSets.removeAll()
        testingSet = nil
        unresponsiveSet = nil
        for follower in healthFollowers.values { follower.cancel() }
        healthFollowers.removeAll()
        testingSetWatcher?.source.cancel()
        testingSetWatcher = nil
        for task in connections.values { task.cancel() }
        connections.removeAll()
        for tools in bootOperations.values { tools.cancel() }
        bootOperations.removeAll()
        for task in restarting.values { task.cancel() }
        restarting.removeAll()
        for screen in sessions.values { screen.controller.invalidate() }
        disconnectedSessions += sessions.values.map(\.controller.session)
        sessions.removeAll()
    }
}


/// Why a booted device's integrated screen did not appear in time: what reading its screens last failed with, and which
/// native requests had still not returned then. Another device's unanswered request can be the reason, since a device's own
/// connection does not separate it from what holds CoreSimulatorService itself or SimulatorKit.
package struct IntegratedScreenUnavailable: LocalizedError {
    package let deviceName: String
    package let lastFailure: (any Error)?
    package let unanswered: [UnresolvedDeviceOperation]

    package init(deviceName: String, lastFailure: (any Error)?, hub: DeviceIOHub = .shared) async {
        self.deviceName = deviceName
        self.lastFailure = lastFailure
        unanswered = await hub.unresolvedOperations().filter { $0.state == .running }
    }

    package var errorDescription: String? {
        (["No integrated screen became available for \(deviceName)."] + [lastFailure?.localizedDescription].compactMap(\.self)
            + unanswered.map(\.description)).joined(separator: "\n")
    }
}

/// An open may return after cancellation with a newly attached screen. Its cleanup must finish uncancelled.
@MainActor
package func withScreenOpenCleanup<Value>(preservingExisting: Bool,
                                 operation: () async throws -> Value,
                                 cleanup: @escaping @MainActor () async throws -> Void) async throws -> Value {
    do {
        let value = try await operation()
        try Task.checkCancellation()
        return value
    } catch {
        if Task.isCancelled, !preservingExisting {
            let openingError = error
            do { try await Task { try await cleanup() }.value }
            catch {
                throw SimulatorError.operation("\(openingError.localizedDescription)\nOpening cleanup failed: \(error.localizedDescription)")
            }
        }
        throw error
    }
}
