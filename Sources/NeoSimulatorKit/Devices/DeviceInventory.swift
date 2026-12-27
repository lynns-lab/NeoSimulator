import NeoSimulatorDeviceIO
import Darwin
import Foundation

extension CoreDeviceInventoryRecord {
    package var kind: DeviceInventoryKind {
        switch reality {
        case "simulated": .simulator
        case "physical": .physical
        case "virtual": .virtualMachine
        default: .other(reality)
        }
    }

    package var name: String { reportedName ?? modelName ?? modelIdentifier ?? identifier }

    /// CoreDevice also exposes this capability before an unpaired device reports its hardware classification.
    package var needsHostPairing: Bool {
        pairingState != "paired" && capabilities.contains("com.apple.coredevice.feature.inititatepairing")
    }

    /// A disconnected but discoverable device can expose the explicit connect operation.
    package var isAvailable: Bool { connectionState == "connected" || connectionState == "disconnected" }
}

package enum InventoryDevice: Equatable, Sendable, Identifiable {
    case simulator(SimulatorHostDevice)
    case remote(CoreDeviceInventoryRecord)

    package var id: DeviceInventoryID {
        switch self {
        case .simulator(let device): device.inventoryID
        case .remote(let device): .coreDevice(device.identifier)
        }
    }

    package var kind: DeviceInventoryKind {
        switch self {
        case .simulator: .simulator
        case .remote(let device): device.kind
        }
    }

    package var name: String {
        switch self {
        case .simulator(let device): device.name
        case .remote(let device): device.name
        }
    }

    package var modelIdentifier: String? {
        switch self {
        case .simulator(let device): device.modelIdentifier
        case .remote(let device): device.modelIdentifier
        }
    }

    package var operatingSystem: String? {
        switch self {
        case .simulator(let device): device.runtimeName
        case .remote(let device):
            [device.platform, device.osVersion].compactMap { $0 }.joined(separator: " ").nilIfEmpty
        }
    }

    package var isAvailable: Bool {
        switch self {
        case .simulator(let device): device.isAvailable
        case .remote(let device): device.isAvailable
        }
    }

    package var capabilities: Set<String> {
        switch self {
        case .simulator(let device): device.capabilities
        case .remote(let device): device.capabilities
        }
    }

    /// Latest known creation, use, or connection time for the device.
    package var lastActivityDate: Date? {
        switch self {
        case .simulator(let device):
            [device.createdAt, device.lastUsedAt, device.coreDevice?.lastConnectedAt].compactMap { $0 }.max()
        case .remote(let device): device.lastConnectedAt
        }
    }

    /// CoreDevice connection time; custom device sets do not borrow default-set metadata.
    package var lastConnectionDate: Date? {
        switch self {
        case .simulator(let device): device.coreDevice?.lastConnectedAt
        case .remote(let device): device.lastConnectedAt
        }
    }
}

package struct DeviceInventoryIssue: Sendable {
    package enum Source: Hashable, Sendable {
        /// A nil Xcode means installation discovery failed before any catalog could be read.
        case simulators(xcodeURL: URL?, deviceSetPath: String?)
        case coreDevice
        case rendererOwnership
        case simulatorBootDates(xcodeURL: URL, deviceSetPath: String?)
    }

    package let source: Source
    package let error: any Error

    package init(source: Source, error: any Error) {
        self.source = source
        self.error = error
    }
}

package enum DeviceInventorySource: Hashable, Sendable {
    case simulators, coreDevice

    package func includes(_ device: InventoryDevice) -> Bool {
        (device.kind == .simulator) == (self == .simulators)
    }

    func includes(_ issue: DeviceInventoryIssue) -> Bool {
        (issue.source == .coreDevice) == (self == .coreDevice)
    }
}

/// Devices from successful sources remain present when another source fails. A device absent from a snapshot has gone
/// only if no source that listed it failed, which ``retains(_:)`` decides for the registry.
package struct DeviceInventorySnapshot: Sendable {
    package let devices: [InventoryDevice]
    package let issues: [DeviceInventoryIssue]
    /// The catalogs that listed each device. A simulator can be listed by several Xcodes.
    package let sources: [DeviceInventoryID: Set<DeviceInventoryIssue.Source>]
    /// CoreDevice's default-set simulator metadata, when CoreDevice was successfully read.
    package let simulatorMetadata: [String: CoreDeviceInventoryRecord]?

    package init(devices: [InventoryDevice], issues: [DeviceInventoryIssue],
                 sources: [DeviceInventoryID: Set<DeviceInventoryIssue.Source>] = [:],
                 simulatorMetadata: [String: CoreDeviceInventoryRecord]? = nil) {
        self.devices = devices
        self.issues = issues
        self.sources = sources
        self.simulatorMetadata = simulatorMetadata
    }

    package func sources(of device: InventoryDevice) -> Set<DeviceInventoryIssue.Source> {
        sources[device.id] ?? [device.defaultInventorySource]
    }

    /// Whether a device that these sources listed, and this snapshot does not, may still exist. A nil Xcode means that
    /// discovery failed before any simulator catalog could be read.
    package func retains(_ sources: Set<DeviceInventoryIssue.Source>) -> Bool {
        issues.contains { issue in
            switch issue.source {
            case .simulators(nil, _):
                sources.contains { if case .simulators = $0 { true } else { false } }
            case .simulators, .coreDevice:
                sources.contains(issue.source)
            case .rendererOwnership, .simulatorBootDates:
                false
            }
        }
    }

    package func didRead(_ source: DeviceInventoryIssue.Source) -> Bool { !issues.contains { $0.source == source } }

    package func addingCoreDevices(_ coreDevices: Self) -> Self {
        let simulators = devices.map { item -> InventoryDevice in
            guard case .simulator(let device) = item, device.deviceSetPath == nil,
                  let metadata = coreDevices.simulatorMetadata else { return item }
            return .simulator(device.withCoreDevice(metadata[device.identifier]))
        }
        return Self(devices: simulators + coreDevices.devices, issues: issues + coreDevices.issues,
                    sources: sources.merging(coreDevices.sources, uniquingKeysWith: { $0.union($1) }))
    }
}

extension InventoryDevice {
    fileprivate var defaultInventorySource: DeviceInventoryIssue.Source {
        switch self {
        case .simulator(let device): .simulators(xcodeURL: device.catalogXcodeURL, deviceSetPath: device.deviceSetPath)
        case .remote: .coreDevice
        }
    }
}

package enum LiveDeviceInventory {
    /// Reads one inventory source. Only cancellation throws: a stopped read observed nothing to publish.
    @concurrent
    package static func read(_ source: DeviceInventorySource, using reads: CommandReads) async throws -> DeviceInventorySnapshot {
        switch source {
        case .simulators: try await readSimulators(using: reads)
        case .coreDevice: try await readCoreDeviceInventory()
        }
    }

    @MainActor
    package static func readCoreDeviceInventory(
        _ read: @MainActor () async throws -> [CoreDeviceInventoryRecord] = { try await CoreDeviceInventory.read() }
    ) async throws -> DeviceInventorySnapshot {
        do {
            let records = try await read()
            try Task.checkCancellation()
            return coreDeviceInventory(records)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            NSLog("NeoSimulator physical device inventory: %@", error.localizedDescription)
            return DeviceInventorySnapshot(devices: [], issues: [.init(source: .coreDevice, error: error)])
        }
    }

    static func coreDeviceInventory(_ records: [CoreDeviceInventoryRecord]) -> DeviceInventorySnapshot {
        let metadata = Dictionary(records.filter { $0.kind == .simulator }.map { ($0.udid ?? $0.identifier, $0) },
                                  uniquingKeysWith: { first, _ in first })
        let devices = records.filter { $0.kind != .simulator }.map(InventoryDevice.remote)
        return DeviceInventorySnapshot(devices: devices, issues: [], simulatorMetadata: metadata)
    }

    /// A simulator uses the preferred Xcode; installed Xcodes are searched only when there is none.
    @concurrent
    package static func xcodeURL(for simulator: SimulatorHostDevice, preferring preferred: URL?, using reads: CommandReads) async throws -> URL {
        if let preferred {
            try simulator.address.location.checkCurrent()
            return preferred
        }
        let installations = try await XcodeInstallationInspector(reads: reads).discoverXcodes()
        var failures: [any Error] = []
        for installation in installations {
            do {
                let device = try await reads.read {
                    try await SimulatorDeviceCatalog.device(at: simulator.address, xcodeURL: installation.applicationURL,
                                                            includeUnavailable: true)
                }
                if device?.isAvailable == true { return installation.applicationURL }
            } catch is CancellationError { throw CancellationError() }
            catch { failures.append(error) }
        }
        if let failure = failures.first { throw failure }
        throw DeviceInspectorError.unsupported("No installed Xcode can use this simulator's runtime.")
    }

    @concurrent
    private static func readSimulators(using reads: CommandReads) async throws -> DeviceInventorySnapshot {
        let installations: [XcodeInstallation]
        do { installations = try await XcodeInstallationInspector(reads: reads).discoverXcodes() }
        catch is CancellationError { throw CancellationError() }
        catch { return DeviceInventorySnapshot(devices: [], issues: [.init(source: .simulators(xcodeURL: nil, deviceSetPath: nil), error: error)]) }
        let testingSet = try await SimulatorDeviceSets.existingTestingSet()
        return try await SimulatorInventoryReader(
            installations: installations.map(\.applicationURL), testingDeviceSet: testingSet,
            readInventory: { xcode, location in
                try await reads.read {
                    let set = try await SimulatorDeviceSet.load(xcodeURL: xcode, location: location)
                    return try await set.inventory(includingBootDates: true)
                }
            }
        ).read()
    }
}

package struct SimulatorInventoryReader: Sendable {
    package var installations: [URL]
    package var testingDeviceSet: DeviceSetLocation? = nil
    package var readInventory: @Sendable (URL, DeviceSetLocation) async throws -> SimulatorInventorySnapshot

    private typealias Source = (xcode: URL, location: DeviceSetLocation)

    @concurrent
    package func read() async throws -> DeviceInventorySnapshot {
        var sets = [DeviceSetLocation()]
        if let testingDeviceSet { sets.append(testingDeviceSet) }
        let requests: [Source] = installations.flatMap { xcode in sets.map { (xcode, $0) } }
        let catalogs = try await SimulatorDeviceCatalog.readAll(requests) { source in
            try await readInventory(source.xcode, source.location)
        }
        // Building a row reads its directory's creation date. Most installations list the same devices.
        let inventory = try await performBlockingIO { Self.merge(catalogs) }
        try Task.checkCancellation()
        return inventory
    }

    private static func merge(
        _ catalogs: [(source: Source, result: Result<SimulatorInventorySnapshot, any Error>)]
    ) -> DeviceInventorySnapshot {
        var devices: [InventoryDevice] = []
        var positions: [DeviceInventoryID: Int] = [:]
        var issues: [DeviceInventoryIssue] = []
        var sources: [DeviceInventoryID: Set<DeviceInventoryIssue.Source>] = [:]
        for (catalog, result) in catalogs {
            let location = catalog.location
            let source = DeviceInventoryIssue.Source.simulators(xcodeURL: catalog.xcode, deviceSetPath: location.path)
            let snapshot: SimulatorInventorySnapshot
            do { snapshot = try result.get() }
            catch {
                issues.append(.init(source: source, error: error))
                continue
            }
            for failure in snapshot.bootDateFailures {
                issues.append(.init(source: .simulatorBootDates(xcodeURL: catalog.xcode, deviceSetPath: location.path), error: failure))
            }
            var additions: [SimulatorHostDevice] = []
            for record in snapshot.devices {
                let id = DeviceInventoryID.simulator(DeviceAddress(identifier: record.identifier, in: location))
                sources[id, default: []].insert(source)
                let position = positions[id]
                if let position, devices[position].isAvailable || !record.isAvailable {
                    if case .simulator(let previous) = devices[position], previous.state == .booted,
                       previous.lastBootDate == nil, let date = record.lastBootDate {
                        devices[position] = .simulator(previous.inventoryCopy(ownerXcodeURL: previous.ownerXcodeURL, lastBootDate: date))
                    }
                    continue
                }
                let device = SimulatorDeviceCatalog.device(record, in: snapshot, deviceSet: location, catalogXcodeURL: catalog.xcode)
                if let position { devices[position] = .simulator(device) }
                else { additions.append(device) }
            }
            additions.sort(by: SimulatorDeviceCatalog.orderedBefore)
            for device in additions {
                positions[device.inventoryID] = devices.count
                devices.append(.simulator(device))
            }
        }
        return DeviceInventorySnapshot(devices: devices, issues: issues, sources: sources)
    }
}

extension SimulatorHostDevice {
    package func inventoryCopy(ownerXcodeURL: URL?, capabilities: Set<String>? = nil,
                               coreDevice: CoreDeviceInventoryRecord? = nil, state: SimulatorDeviceState? = nil, lastBootDate: Date? = nil) -> Self {
        var device = self
        device.ownerXcodeURL = ownerXcodeURL
        if let capabilities { device.simulatorCapabilities = capabilities }
        if let coreDevice { device.coreDevice = coreDevice }
        if let state { device.state = state }
        if let lastBootDate { device.lastBootDate = lastBootDate }
        return device
    }

    package func withCoreDevice(_ record: CoreDeviceInventoryRecord?) -> Self {
        var device = self
        device.coreDevice = record
        return device
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

package struct SimulatorHostDevice: Sendable, Equatable {
    /// Catalog and pairing records use the original spelling. The inventory and I/O channels share the resolved address.
    package let identifier: String
    package let address: DeviceAddress
    package var inventoryID: DeviceInventoryID { .simulator(address) }
    package var deviceSetPath: String? { address.deviceSetPath }
    package let name: String
    package let descriptiveName: String
    package let runtimeIdentifier: String
    package let runtimeName: String
    package let productFamily: String
    package private(set) var state: SimulatorDeviceState
    package private(set) var ownerXcodeURL: URL?
    /// The Xcode whose catalog listed this entry as available during an inventory read, if any.
    /// It records where the entry came from; `ownerXcodeURL` remains the renderer that owns the device.
    package let catalogXcodeURL: URL?
    package let modelIdentifier: String?
    /// CoreSimulator's device-type identifier, used with a runtime to validate companion creation.
    package let deviceTypeIdentifier: String?
    package let isAvailable: Bool
    package let lastUsedAt: Date?
    /// CoreSimulator's boot identity, independent of the last time the device was used.
    package private(set) var lastBootDate: Date?
    /// Creation date of the simulator's device directory, when available.
    package let createdAt: Date?
    private var simulatorCapabilities: Set<String>
    package var capabilities: Set<String> { coreDevice?.capabilities ?? simulatorCapabilities }
    package let pairIdentifiers: Set<String>
    /// The active companion in the same simulator device set, when the catalog identifies one.
    package let activePairedDeviceID: DeviceInventoryID?
    /// CoreDevice's matching default-set record, including host connection information.
    package private(set) var coreDevice: CoreDeviceInventoryRecord?

    package init(identifier: String, name: String, descriptiveName: String, runtimeIdentifier: String, runtimeName: String, productFamily: String, state: SimulatorDeviceState, ownerXcodeURL: URL? = nil, catalogXcodeURL: URL? = nil, deviceSet: DeviceSetLocation = .init(), modelIdentifier: String? = nil, deviceTypeIdentifier: String? = nil, isAvailable: Bool = true, lastUsedAt: Date? = nil, lastBootDate: Date? = nil, createdAt: Date? = nil, capabilities: Set<String> = [], pairIdentifiers: Set<String> = [], activePairedDeviceID: DeviceInventoryID? = nil, coreDevice: CoreDeviceInventoryRecord? = nil) {
        self.identifier = identifier
        address = DeviceAddress(identifier: identifier, in: deviceSet)
        self.name = name
        self.descriptiveName = descriptiveName
        self.runtimeIdentifier = runtimeIdentifier
        self.runtimeName = runtimeName
        self.productFamily = productFamily
        self.state = state
        self.ownerXcodeURL = ownerXcodeURL
        self.catalogXcodeURL = catalogXcodeURL
        self.modelIdentifier = modelIdentifier
        self.deviceTypeIdentifier = deviceTypeIdentifier
        self.isAvailable = isAvailable
        self.lastUsedAt = lastUsedAt
        self.lastBootDate = lastBootDate
        self.createdAt = createdAt
        self.simulatorCapabilities = capabilities
        self.pairIdentifiers = pairIdentifiers
        self.activePairedDeviceID = activePairedDeviceID
        self.coreDevice = coreDevice
    }
}

extension SimulatorHostDevice {
    package func isPaired(with candidate: SimulatorHostDevice) -> Bool {
        candidate.identifier != identifier && candidate.deviceSetPath == deviceSetPath
            && !candidate.pairIdentifiers.isDisjoint(with: pairIdentifiers)
    }

    package func pairedSimulators(in inventory: [InventoryDevice]) -> [SimulatorHostDevice] {
        inventory.compactMap { item in
            guard case .simulator(let candidate) = item, isPaired(with: candidate) else { return nil }
            return candidate
        }.sorted {
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.identifier < $1.identifier : order == .orderedAscending
        }
    }

    package func watchToUnpair(with partner: SimulatorHostDevice) -> SimulatorHostDevice? {
        if productFamily == "Apple Watch" { return self }
        if partner.productFamily == "Apple Watch" { return partner }
        return nil
    }
}

package struct SimulatorHostFailure: Error, LocalizedError, Sendable {
    package enum Kind: Sendable, Equatable { case preferencesChanged, unavailableXcode, launchFailed, partialSuccess, operationFailed }
    package let kind: Kind
    package let technicalDetails: String
    package let failureReason: String?
    private let underlyingRecoverySuggestion: String?

    package var errorDescription: String? {
        switch kind {
        case .preferencesChanged: "The simulator routing settings could not be applied."
        case .unavailableXcode: "Xcode cannot be used with NeoSimulator."
        case .launchFailed: "The simulator display could not be opened."
        case .partialSuccess: "Simulator settings changed, but the display could not be opened."
        case .operationFailed: "The simulator operation could not be completed."
        }
    }
    package var recoverySuggestion: String? {
        if let underlyingRecoverySuggestion { return underlyingRecoverySuggestion }
        return switch kind {
        case .preferencesChanged:
            "Try the operation again. If it keeps failing, close other apps that change Xcode’s simulator routing settings, then try again."
        case .unavailableXcode: "Open Xcode 27 or later and finish installing its developer tools, then try again."
        case .launchFailed: "Try View Screen again, or select the display app in Settings."
        case .partialSuccess: "Try View Screen again, or select the display app in Settings."
        case .operationFailed: "Try again and review the diagnostic details if the problem continues."
        }
    }
    package init(_ error: any Error) {
        failureReason = (error as? any LocalizedError)?.failureReason
        underlyingRecoverySuggestion = (error as? any LocalizedError)?.recoverySuggestion
        let identifier = (error as? any IdentifiedFailure)?.identifier ?? ""
        technicalDetails = identifier.isEmpty ? error.localizedDescription : "\(identifier): \(error.localizedDescription)"
        if ["preference-conflict", "ambiguous-intermediate", "inconsistent-preferences"].contains(identifier) || identifier.hasSuffix("-host-invalidated") {
            kind = .preferencesChanged
        } else if identifier.hasSuffix("-partial-success") {
            kind = .partialSuccess
        } else if identifier == "unsupported-xcode" || identifier == "xcode-bundle" {
            kind = .unavailableXcode
        } else if identifier.contains("launch") || identifier.contains("runtime") || identifier.contains("startup") {
            kind = .launchFailed
        } else {
            kind = .operationFailed
        }
    }
}

package enum SimulatorDeviceCatalog {
    /// Reads independent sources together. Preserve discovery order for Xcode preference and failure reporting.
    package static func readAll<Source: Sendable, Value: Sendable>(
        _ sources: [Source], read: @escaping @Sendable (Source) async throws -> Value
    ) async throws -> [(source: Source, result: Result<Value, any Error>)] {
        try await withThrowingTaskGroup(of: (Int, Result<Value, any Error>).self) { group in
            for (index, source) in sources.enumerated() {
                group.addTask {
                    try Task.checkCancellation()
                    do { return (index, .success(try await read(source))) }
                    catch is CancellationError { throw CancellationError() }
                    catch { return (index, .failure(error)) }
                }
            }
            var results: [(Int, Result<Value, any Error>)] = []
            for try await result in group { results.append(result) }
            try Task.checkCancellation()
            return results.sorted { $0.0 < $1.0 }.map { (sources[$0.0], $0.1) }
        }
    }

    package static func device(at address: DeviceAddress, xcodeURL: URL, includeUnavailable: Bool = false) async throws -> SimulatorHostDevice? {
        try await records(xcodeURL: xcodeURL, deviceSet: address.location, matching: address.identifier,
                          includeUnavailable: includeUnavailable).first { $0.address == address }
    }

    /// Returns records for lookup. Lists are ordered once after merging installations and device sets.
    package static func read(xcodeURL: URL, deviceSet: DeviceSetLocation = .init()) async throws -> [SimulatorHostDevice] {
        try await records(xcodeURL: xcodeURL, deviceSet: deviceSet, matching: nil, includeUnavailable: false)
    }

    @concurrent
    private static func records(xcodeURL: URL, deviceSet: DeviceSetLocation, matching identifier: String?,
                                includeUnavailable: Bool) async throws -> [SimulatorHostDevice] {
        let set = try await SimulatorDeviceSet.load(xcodeURL: xcodeURL, location: deviceSet)
        let snapshot = try await set.inventory(for: identifier)
        return try await performBlockingIO {
            devices(in: snapshot, deviceSet: set.address.location, includeUnavailable: includeUnavailable)
        }
    }

    package static func devices(in snapshot: SimulatorInventorySnapshot, deviceSet: DeviceSetLocation = .init(),
                                includeUnavailable: Bool = false, catalogXcodeURL: URL? = nil) -> [SimulatorHostDevice] {
        snapshot.devices.compactMap { record in
            guard includeUnavailable || (record.isAvailable && supportedFamilies.contains(record.productFamily)) else { return nil }
            return device(record, in: snapshot, deviceSet: deviceSet, catalogXcodeURL: catalogXcodeURL)
        }
    }

    private static let supportedFamilies: Set<String> = ["iPhone", "iPad", "Apple TV", "Apple Watch", "Apple Vision"]

    fileprivate static func device(
        _ device: SimulatorInventorySnapshot.Device, in snapshot: SimulatorInventorySnapshot, deviceSet: DeviceSetLocation,
        catalogXcodeURL: URL?
    ) -> SimulatorHostDevice {
        let supported = supportedFamilies.contains(device.productFamily)
        let pairs = snapshot.pairs.filter { $0.watch == device.identifier || $0.phone == device.identifier }
        return SimulatorHostDevice(identifier: device.identifier, name: device.name,
            descriptiveName: "\(device.name) — \(device.runtimeName)",
            runtimeIdentifier: device.runtimeIdentifier, runtimeName: device.runtimeName,
            productFamily: supported ? device.productFamily : "", state: SimulatorDeviceState(rawValue: device.state) ?? .unknown,
            catalogXcodeURL: device.isAvailable ? catalogXcodeURL : nil, deviceSet: deviceSet,
            modelIdentifier: supported ? device.modelIdentifier : nil, deviceTypeIdentifier: device.deviceTypeIdentifier,
            isAvailable: device.isAvailable, lastUsedAt: device.lastUsedAt, lastBootDate: device.lastBootDate,
            createdAt: device.dataPath.flatMap(creationDate), pairIdentifiers: Set(pairs.map(\.identifier)),
            activePairedDeviceID: pairs.first(where: \.isActive).map {
                .simulator(DeviceAddress(identifier: $0.watch == device.identifier ? $0.phone : $0.watch, in: deviceSet))
            })
    }

    private static func creationDate(forDataPath path: String) -> Date? {
        let directory = URL(filePath: path).deletingLastPathComponent()
        var info = stat()
        guard lstat(directory.path, &info) == 0 else { return nil }
        // Match URL's creation date for links and keep fractional seconds at the precision of Date's reference epoch.
        let birth = info.st_birthtimespec
        let seconds = Double(birth.tv_sec) - Date.timeIntervalBetween1970AndReferenceDate
        return Date(timeIntervalSinceReferenceDate: seconds + Double(birth.tv_nsec) * 1e-9)
    }

    /// A failed testing catalog leaves the normal devices available. Cancellation ends the read instead,
    /// because the testing devices did not go away.
    package nonisolated(nonsending) static func combinedDevices(
        readDefault: () async throws -> [SimulatorHostDevice],
        readTesting: @Sendable () async throws -> [SimulatorHostDevice], onFailure: (any Error) -> Void
    ) async throws -> [SimulatorHostDevice] {
        async let testing = readTesting()
        let devices = try await readDefault()
        do { return devices + (try await testing) }
        catch is CancellationError { throw CancellationError() }
        catch { onFailure(error); return devices }
    }

    fileprivate static func orderedBefore(_ lhs: SimulatorHostDevice, _ rhs: SimulatorHostDevice) -> Bool {
        let order = lhs.runtimeName == rhs.runtimeName ? .orderedSame : lhs.runtimeName.compare(rhs.runtimeName, options: .numeric)
        return order == .orderedSame
            ? lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            : order == .orderedDescending
    }
}

package enum SimulatorDeviceSets {
    package static func existingTestingSet() async throws -> DeviceSetLocation? {
        try await performBlockingIO {
            guard let path = testingPath(), FileManager.default.fileExists(atPath: path) else { return nil }
            return DeviceSetLocation(resolvedPath: path)
        }
    }

    package static func testingPath() -> String? {
        let renderer = UserDefaults(suiteName: ToolConstants.neoHostBundleIdentifier)
        let manager = ToolConstants.managerDefaults
        return testingPath(showTesting: renderer?.object(forKey: "ShowTestingDevices") as? Bool ?? manager?.object(forKey: "ShowTestingDevices") as? Bool ?? true,
                           customPath: renderer?.string(forKey: "TestingDeviceSetPath") ?? manager?.string(forKey: "TestingDeviceSetPath"))
    }

    package static func testingPath(showTesting: Bool, customPath: String?,
                                    homeURL: URL = FileManager.default.homeDirectoryForCurrentUser,
                                    defaultSetPath: String? = nil) -> String? {
        guard showTesting else { return nil }
        let path = customPath ?? homeURL.appendingPathComponent("Library/Developer/XCTestDevices").path
        let location = DeviceSetLocation(path)
        let standard = defaultSetPath ?? homeURL.appendingPathComponent("Library/Developer/CoreSimulator/Devices").path
        return location == DeviceSetLocation(standard) ? nil : location.path
    }
}

extension InventoryDevice {
    package var canInspectSettings: Bool {
        switch self {
        case .simulator(let device): device.isAvailable && device.state == .booted
        case .remote(let device): device.isAvailable
        }
    }

    package var serviceProductFamily: String {
        if case .simulator(let device) = self { return device.productFamily }
        return ""
    }

    /// launchd can be read only inside a booted simulator; physical devices and VMs keep their services.
    package var canInspectBackgroundServices: Bool {
        guard case .simulator(let device) = self else { return false }
        return device.isAvailable && device.state == .booted
    }

    package func supports(coreDeviceFeature feature: String) -> Bool {
        capabilities.contains("com.apple.coredevice.feature." + feature)
    }

    /// Whether an application installer can target the device in this snapshot.
    package var canInstallApplications: Bool {
        switch self {
        case .simulator: canInspectSettings
        case .remote: supports(coreDeviceFeature: "installapp")
        }
    }

    /// Advertised support in this inventory snapshot; a subsequent request can reconnect
    /// a device and discover capabilities that were absent from the snapshot.
    package var canDownloadReports: Bool {
        if case .remote = self { supports(coreDeviceFeature: "transferFiles") } else { false }
    }

    /// Whether the device can answer for `group`, one group of ``DeviceStateGroups/inspection``. What a device can never
    /// answer is unsupported; a device that has yet to start or connect might answer later.
    package func inspectionSupport(of group: DeviceStateGroups) -> DeviceInspectionSupport {
        let feature: String
        switch group {
        case .applications: feature = "streamapplist"
        case .configurationProfiles: feature = "configurationprofiles"
        case .provisioningProfiles: feature = "provisioningprofiles"
        case .reports: feature = "listFiles"
        default: return .available
        }
        if case .simulator(let simulator) = self {
            switch group {
            case .reports: return .unsupported
            case .applications: return canInspectSettings ? .available : .notNow
            default: if simulator.deviceSetPath != nil { return .unsupported }
            }
        }
        guard canInspectSettings else { return .notNow }
        if supports(coreDeviceFeature: feature) { return .available }
        // A device lists only some of what it can do until it connects.
        if case .remote(let device) = self, device.connectionState != "connected" { return .notNow }
        return .unsupported
    }
}
