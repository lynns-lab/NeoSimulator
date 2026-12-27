import NeoSimulatorDeviceIO
import NeoSimulatorKit
import Foundation

extension SimulatorHostController {
    /// Reads one inventory source without joining the operation order.
    /// Inventory I/O executes outside this actor; existing renderer registrations remain the ownership source.
    /// Only cancellation throws: a stopped read observed nothing, so it has no devices or issues to publish.
    package func inventory(_ source: DeviceInventorySource) async throws -> DeviceInventorySnapshot {
        guard source == .simulators else { return try await LiveDeviceInventory.read(source, using: reads) }
        async let snapshot = LiveDeviceInventory.read(source, using: reads)
        let owners: [RendererRegistration]
        var issues: [DeviceInventoryIssue] = []
        do { owners = try await registeredRenderers() }
        catch {
            owners = []
            issues.append(DeviceInventoryIssue(source: .rendererOwnership, error: error))
        }
        let result = try await snapshot
        let devices = RendererOwnership(owners).assigningXcodes(to: result.devices)
        return DeviceInventorySnapshot(devices: devices, issues: result.issues + issues, sources: result.sources)
    }
}

/// A device with a running renderer answers through that renderer's Xcode, as its inspector does.
extension SimulatorHostController: DeviceStateSource {
    private var liveState: LiveDeviceStateSource {
        LiveDeviceStateSource(reads: reads, xcodeURL: { device in try await self.inspector(for: device).simulatorXcodeURL })
    }

    /// Resolves a destination without acquiring the renderer-operation FIFO.
    /// A simulator uses its running renderer's Xcode, then the inventory's owner or catalog Xcode;
    /// installed Xcodes are searched only when the inventory records neither.
    package func inspector(for device: InventoryDevice) async throws -> DeviceInspector {
        let preferred: URL?
        if case .simulator(let simulator) = device {
            let owner = try await registeredRenderers().first { $0.deviceIdentifiers.contains(simulator.inventoryID) }
            preferred = owner?.xcodeURL ?? simulator.ownerXcodeURL ?? simulator.catalogXcodeURL
        } else { preferred = nil }
        return try await makeDeviceInspector(device: device, preferredXcodeURL: preferred, reads: reads)
    }

    package func readSettings(_ groups: Set<DeviceSettingsGroup>, of device: InventoryDevice,
                              publish: @escaping @Sendable (DeviceSettingsGroupRead) async -> Void) async {
        await liveState.readSettings(groups, of: device, publish: publish)
    }

    package func write(_ change: DeviceSettingChange, to device: InventoryDevice) async throws {
        try await liveState.write(change, to: device)
    }

    package func backgroundServices(for device: InventoryDevice, catalog: BackgroundServiceCatalog) async throws
        -> SimulatorBackgroundServices
    {
        try await liveState.backgroundServices(for: device, catalog: catalog)
    }

    package func setBackgroundServices(_ targets: [SimulatorBackgroundServiceTarget], enabled: Bool,
        catalog: BackgroundServiceCatalog, for device: InventoryDevice
    ) async throws
        -> SimulatorBackgroundServicesUpdate
    {
        try await liveState.setBackgroundServices(targets, enabled: enabled, catalog: catalog, for: device)
    }
}

/// Ownership for one fresh catalog. The same UDID can be open from different sets.
struct RendererOwnership {
    private let xcodes: [DeviceInventoryID: URL]

    init(_ registrations: [RendererRegistration]) {
        let count = registrations.reduce(0) { $0 + $1.deviceIdentifiers.count }
        var xcodes = Dictionary<DeviceInventoryID, URL>(minimumCapacity: count)
        // During a handoff two renderers can briefly list the same device. Keep the first match.
        for registration in registrations.reversed() where !registration.deviceIdentifiers.isEmpty {
            let xcode = registration.xcodeURL
            for id in registration.deviceIdentifiers { xcodes[id] = xcode }
        }
        self.xcodes = xcodes
    }

    func assigningXcodes(to devices: [InventoryDevice]) -> [InventoryDevice] {
        assigningXcodes(to: devices, id: { $0.id }) { item, url in
            guard case .simulator(let device) = item else { return item }
            return .simulator(device.inventoryCopy(ownerXcodeURL: url))
        }
    }

    func assigningXcodes(to devices: [SimulatorHostDevice]) -> [SimulatorHostDevice] {
        assigningXcodes(to: devices, id: { $0.inventoryID }) { $0.inventoryCopy(ownerXcodeURL: $1) }
    }

    private func assigningXcodes<Row>(
        to devices: [Row], id: (Row) -> DeviceInventoryID, assign: (Row, URL) -> Row
    ) -> [Row] {
        guard !xcodes.isEmpty else { return devices }
        // The catalog has one row per device. With a single open screen, avoid hashing every row.
        if xcodes.count == 1, let (deviceID, url) = xcodes.first {
            guard let index = devices.firstIndex(where: { id($0) == deviceID }) else { return devices }
            var result = devices
            result[index] = assign(devices[index], url)
            return result
        }
        return devices.map { item in
            guard let url = xcodes[id(item)] else { return item }
            return assign(item, url)
        }
    }
}

@concurrent private func makeDeviceInspector(device: InventoryDevice, preferredXcodeURL: URL?, reads: CommandReads) async throws -> DeviceInspector {
    guard case .simulator(let simulator) = device else { return DeviceInspector(device: device, simulatorXcodeURL: nil) }
    return DeviceInspector(device: device, simulatorXcodeURL: try await LiveDeviceInventory.xcodeURL(for: simulator, preferring: preferredXcodeURL, using: reads))
}
