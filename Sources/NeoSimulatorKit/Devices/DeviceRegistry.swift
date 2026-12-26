import Foundation
import NeoSimulatorDeviceIO
import Observation

/// Retains one ``DeviceModel`` per listed device for the application's lifetime.
///
/// Registries are process-local. Other processes' changes arrive through observed signals
/// or revalidation, such as on foreground activation.
///
/// A device leaves ``devices`` only when every source that listed it answers without it, so a source that cannot be read
/// does not remove what it listed.
@MainActor @Observable
public final class DeviceRegistry {
    /// The listed devices, in inventory order. This is empty until the first ``refresh()`` publishes.
    public private(set) var devices: [DeviceModel] = [] {
        didSet {
            for (index, device) in devices.enumerated() { entries[device.id]?.index = index }
        }
    }
    /// The inventory sources that the last read could not read. What only they list stays in `devices`.
    package private(set) var inventoryIssues: [DeviceInventoryIssue] = []

    @ObservationIgnored package let source: any DeviceStateSource
    /// The categories whose services each device's ``DeviceModel/backgroundServices`` reads and changes. Devices read
    /// their services again when this changes, because what they read covers the earlier categories.
    @ObservationIgnored package var backgroundServiceCatalog = BackgroundServiceCatalog.builtIn {
        didSet {
            guard backgroundServiceCatalog != oldValue else { return }
            for entry in entries.values { entry.model.backgroundServices.catalogDidChange() }
        }
    }
    private struct Entry {
        let model: DeviceModel
        /// A device known only through an open session has no position in the inventory.
        var index: Int?
    }
    @ObservationIgnored private var entries: [DeviceInventoryID: Entry] = [:]
    @ObservationIgnored private var readsStopped = false
    private struct InventoryRead {
        let task: Task<Void, any Error>
        var snapshot: DeviceInventorySnapshot?
    }
    @ObservationIgnored private var reads: [DeviceInventorySource: (running: InventoryRead, queued: InventoryRead?)] = [:]
    @ObservationIgnored private var simulatorMetadata: [String: CoreDeviceInventoryRecord]?
    /// The devices that a screen connected to after the running simulator read began.
    @ObservationIgnored private var connectedDuringRead: Set<DeviceInventoryID> = []

    /// Reads real devices through CoreSimulator, CoreDevice, and their command-line tools. Nothing is read until ``refresh()``.
    public convenience init() { self.init(source: LiveDeviceStateSource()) }

    package init(source: any DeviceStateSource) { self.source = source }

    /// Returns the model of a listed device, or of a device that an open session is showing.
    ///
    /// - Parameter id: The device's identity.
    /// - Returns: The device's model, or `nil` if the registry has none.
    public func device(for id: DeviceInventoryID) -> DeviceModel? { entries[id]?.model }

    /// A screen can have a model before the inventory lists it.
    package func listedDevice(for id: DeviceInventoryID) -> DeviceModel? {
        // Observe membership even on a miss so the first listing updates the caller.
        let listed = devices
        return entries[id]?.index.map { listed[$0] }
    }

    /// The requested devices that the inventory lists, in inventory order.
    package func listedDevices(matching identifiers: Set<DeviceInventoryID>) -> [DeviceModel] {
        let listed = devices
        return identifiers.compactMap { entries[$0]?.index }.sorted().map { listed[$0] }
    }

    /// Reads the inventory, and returns once a read that began after this call has been published. Callers during a read
    /// share the one read that follows it.
    ///
    /// A source that cannot be read does not fail this call, and the devices it last listed stay in ``devices``.
    /// Cancelling the caller does not stop the read: this method waits for it, publishes its result, and then throws.
    ///
    /// - Throws: `CancellationError` if the caller is cancelled.
    public func refresh() async throws {
        async let coreDevices: Void = refresh(.coreDevice)
        try await refresh(.simulators)
        try await coreDevices
    }

    package func refresh(_ kind: DeviceInventorySource, snapshot: DeviceInventorySnapshot? = nil) async throws {
        let task: Task<Void, any Error>
        if let queued = reads[kind]?.queued {
            // A read requested after an operation must fetch current inventory. A queued observation may predate it.
            if snapshot == nil { reads[kind]?.queued?.snapshot = nil }
            task = queued.task
        } else { task = beginInventoryRead(kind, snapshot: snapshot) }
        try await task.value
        try Task.checkCancellation()
    }

    package func isReadingInventory(_ source: DeviceInventorySource) -> Bool { reads[source] != nil }

    package func cancelCoreDeviceInventoryRead() {
        reads[.coreDevice]?.running.task.cancel()
        reads[.coreDevice]?.queued?.task.cancel()
    }

    private func beginInventoryRead(_ kind: DeviceInventorySource, snapshot observed: DeviceInventorySnapshot?) -> Task<Void, any Error> {
        let previous = reads[kind]?.running.task
        let task = Task { [weak self, source] in
            _ = await previous?.result
            defer { self?.inventoryReadEnded(kind) }
            try Task.checkCancellation()
            if kind == .simulators { self?.connectedDuringRead = [] }
            let requested = if let self { self.reads[kind]?.running.snapshot } else { observed }
            let snapshot = if let requested { requested } else { try await source.inventory(kind) }
            try Task.checkCancellation()
            self?.apply(snapshot, from: kind)
        }
        let read = InventoryRead(task: task, snapshot: observed)
        if previous != nil { reads[kind]?.queued = read }
        else { reads[kind] = (read, nil) }
        return task
    }

    private func inventoryReadEnded(_ kind: DeviceInventorySource) {
        reads[kind] = reads[kind]?.queued.map { ($0, nil) }
    }

    private func apply(_ snapshot: DeviceInventorySnapshot, from kind: DeviceInventorySource) {
        // Preserve the other source's current models, including changes from connected screens.
        let unchanged = devices.filter { !kind.includes($0.inventory) }
        let other = DeviceInventorySnapshot(devices: unchanged.map(\.inventory),
            issues: inventoryIssues.filter { !kind.includes($0) },
            sources: Dictionary(uniqueKeysWithValues: unchanged.map { ($0.id, $0.sources) }),
            simulatorMetadata: simulatorMetadata)
        switch kind {
        case .simulators:
            apply(snapshot.addingCoreDevices(other))
        case .coreDevice:
            if let metadata = snapshot.simulatorMetadata { simulatorMetadata = metadata }
            apply(other.addingCoreDevices(snapshot))
        }
    }

    /// Marks every device's state out of date. Only what something holds through ``DeviceModel/keepCurrent(_:)`` reads now.
    public func revalidate() {
        for entry in entries.values { entry.model.revalidate() }
    }

    /// Updates inventory while retaining existing models.
    /// Remove a device only when every source that listed it successfully reports its absence.
    /// Retired work cannot publish to a replacement model. A screen's newer boot state takes
    /// precedence over a read started before that connection.
    package func apply(_ snapshot: DeviceInventorySnapshot) {
        var listed: [DeviceModel] = []
        var seen: Set<DeviceInventoryID> = []
        for device in snapshot.devices where seen.insert(device.id).inserted {
            let model = entries[device.id]?.model
            let current = Self.retainingUnreadValues(of: model?.inventory, in: device, snapshot: snapshot,
                                                     keepingState: connectedDuringRead.contains(device.id))
            let unreadSources = model?.sources.filter { snapshot.retains([$0]) } ?? []
            let sources = snapshot.sources(of: device).union(unreadSources)
            if let model {
                model.update(current, sources: sources)
                listed.append(model)
            } else {
                let model = makeModel(current)
                model.update(current, sources: sources)
                listed.append(model)
            }
        }
        for model in devices where !seen.contains(model.id) {
            if snapshot.retains(model.sources) { listed.append(model) }
            else {
                model.retire()
                entries[model.id] = nil
            }
        }
        if !listed.elementsEqual(devices, by: { $0 === $1 }) { devices = listed }
        inventoryIssues = snapshot.issues
    }

    /// CoreDevice and renderer ownership add to a simulator's record, so failing to read them says nothing of it.
    private static func retainingUnreadValues(of previous: InventoryDevice?, in device: InventoryDevice, snapshot: DeviceInventorySnapshot,
                                              keepingState: Bool) -> InventoryDevice {
        guard case .simulator(let new) = device, case .simulator(let old)? = previous else { return device }
        var owner = new.ownerXcodeURL
        var coreDevice = new.coreDevice
        if !snapshot.didRead(.rendererOwnership) { owner = old.ownerXcodeURL }
        if !snapshot.didRead(.coreDevice), new.coreDevice == nil, let record = old.coreDevice {
            coreDevice = record
        }
        return .simulator(new.inventoryCopy(ownerXcodeURL: owner, state: keepingState ? old.state : nil,
                                            lastBootDate: keepingState ? old.lastBootDate : new.lastBootDate ?? old.lastBootDate)
            .withCoreDevice(coreDevice))
    }

    private func makeModel(_ device: InventoryDevice, channel: SimulatorDeviceChannel? = nil) -> DeviceModel {
        let model = DeviceModel(inventory: device, source: source, registry: self, readsStopped: readsStopped)
        if let channel { model.follow(channel) }
        else if case .simulator(let identifier, let path) = device.id.destination {
            model.follow(DeviceIOHub.shared.channel(for: .device(DeviceAddress(identifier: identifier, deviceSetPath: path))))
        }
        entries[device.id] = Entry(model: model)
        return model
    }

    /// The model of a device that a session is about to show, which a process with no inventory has only from here. `device`
    /// is the record that the session connected from, which can be newer than the last inventory read.
    package func presentedModel(of device: SimulatorDeviceSnapshot, ownerXcodeURL: URL?, channel: SimulatorDeviceChannel) -> DeviceModel {
        let id = DeviceInventoryID.simulator(device.id)
        let model = entries[id]?.model
            ?? makeModel(.simulator(SimulatorHostDevice(presenting: device, ownerXcodeURL: ownerXcodeURL)), channel: channel)
        model.follow(channel)
        model.observeConnection(to: device)
        if reads[.simulators] != nil { connectedDuringRead.insert(id) }
        return model
    }

    package func presentationEnded(of model: DeviceModel) {
        guard !model.isPresented, let entry = entries[model.id], entry.index == nil, entry.model === model else { return }
        entries[model.id] = nil
    }

    /// Stops the state reads running now and refuses new ones until ``resumeReading()``, without stopping any change.
    package func stopReading() {
        readsStopped = true
        for entry in entries.values { entry.model.stopReading() }
    }

    package func resumeReading() {
        readsStopped = false
        for entry in entries.values { entry.model.resumeReading() }
    }

    package func finishReading() async {
        if let coreDeviceRead = reads[.coreDevice] { _ = await (coreDeviceRead.queued ?? coreDeviceRead.running).task.result }
        for entry in Array(entries.values) { await entry.model.finishReading() }
    }

    /// The accepted changes of one device, or of every device, that have not finished.
    package func writeTasks(for id: DeviceInventoryID?) -> [Task<Void, any Error>] {
        guard let id else { return entries.values.flatMap(\.model.writeTasks) }
        return entries[id]?.model.writeTasks ?? []
    }
}
