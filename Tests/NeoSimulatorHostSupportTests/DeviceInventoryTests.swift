@testable import NeoSimulatorDeviceIO
@testable import NeoSimulatorKit
@testable import NeoSimulatorHostSupport
import Darwin
import Foundation
import Testing


@Suite
struct DeviceInventoryTests {
    @Test func nativeInventoryKeepsUnavailableDevicesAndPairIdentityInTheirOwnSet() throws {
        func record(_ id: String, family: String, available: Bool) -> SimulatorInventorySnapshot.Device {
            .init(identifier: id, name: id, runtimeIdentifier: "runtime", runtimeName: "OS",
                  productFamily: family, state: 1, modelIdentifier: "model", deviceTypeIdentifier: "type",
                  isAvailable: available, lastUsedAt: Date(timeIntervalSinceReferenceDate: 10), lastBootDate: nil, dataPath: nil)
        }
        let snapshot = SimulatorInventorySnapshot(devices: [
            record("phone", family: "iPhone", available: true),
            record("watch", family: "Apple Watch", available: false),
            record("unsupported", family: "Other", available: true),
        ], pairs: [.init(identifier: "pair", watch: "watch", phone: "phone", isActive: true)], bootDateFailures: [])
        let xcode = URL(fileURLWithPath: "/Applications/Xcode.app")
        let available = SimulatorDeviceCatalog.devices(in: snapshot, deviceSet: .init("/testing"), catalogXcodeURL: xcode)
        #expect(available.map(\.identifier) == ["phone"])
        let phone = try #require(available.first)
        #expect(phone.activePairedDeviceID == .simulator(udid: "watch", deviceSetPath: "/testing"))
        #expect(phone.pairIdentifiers == ["pair"] && phone.catalogXcodeURL == xcode)
        #expect(phone.modelIdentifier == "model" && phone.lastUsedAt == Date(timeIntervalSinceReferenceDate: 10))
        let all = SimulatorDeviceCatalog.devices(in: snapshot, includeUnavailable: true, catalogXcodeURL: xcode)
        let watch = try #require(all.first { $0.identifier == "watch" })
        #expect(!watch.isAvailable && watch.catalogXcodeURL == nil)
        #expect(watch.activePairedDeviceID == .simulator(udid: "phone", deviceSetPath: nil))
        #expect(all.first { $0.identifier == "unsupported" }?.productFamily == "")
    }

    @Test func everySpellingOfASimulatorIsTheSameIdentity() throws {
        let canonical = DeviceInventoryID.simulator(udid: "ABC-DEF", deviceSetPath: "/tmp/Fixture")
        let device = InventoryDevice.simulator(SimulatorHostDevice(identifier: "abc-def", name: "Fixture", descriptiveName: "Fixture",
            runtimeIdentifier: "runtime", runtimeName: "iOS", productFamily: "iPhone", state: .booted, deviceSet: .init("/tmp/Fixture/")))
        let address = DeviceAddress(identifier: "abc-def", deviceSetPath: "/tmp/Fixture")
        let spellings: [DeviceInventoryID] = [
            .simulator(udid: "abc-def", deviceSetPath: "/tmp/Other/../Fixture/"),
            .simulator(SimulatorDeviceIdentifier("abc-def", deviceSetPath: "/tmp/Fixture")),
            .simulator(udid: address.identifier, deviceSetPath: address.deviceSetPath),
            try JSONDecoder().decode(DeviceInventoryID.self, from: JSONEncoder().encode(canonical)),
            device.id,
        ]
        #expect(spellings.allSatisfy { $0 == canonical })
        #expect(canonical != .simulator(udid: "ABC-DEF", deviceSetPath: nil))
        // CoreDevice names its own destinations, and they keep the spelling it gave them.
        #expect(DeviceInventoryID.coreDevice("abc-def") != .coreDevice("ABC-DEF"))
    }

    @Test func missingDirectoriesKeepTheirPhysicalParent() throws {
        let missing = UUID().uuidString
        let target = "/private/\(missing)/Devices"
        try DeviceSetLocation("/private/private").checkCurrent()
        for prefix in ["/private/\(missing)/..", "/tmp/\(missing)/../..", "/var/\(missing)/../.."] {
            let set = DeviceSetLocation(prefix + "/\(missing)/Devices")
            #expect(set.path == target)
            try set.checkCurrent()
        }
    }

    @Test @MainActor func aCatalogEntryKeepsTheDeviceSetItCameFrom() async throws {
        let directory = try TemporaryTestDirectory()
        let (first, second, link) = try Self.deviceSets(in: directory)
        let device = try #require(SimulatorDeviceCatalog.devices(in: Self.catalog(), deviceSet: .init(link.path)).first)
        let id = DeviceInventoryID.simulator(udid: device.identifier, deviceSetPath: first.path)
        let session = SimulatorDeviceIdentifier(device.identifier.uppercased(), deviceSetPath: first.path)
        let connection = XcodeSimulatorConnection(event: .init(processIdentifier: 1, startSeconds: 0, startMicroseconds: 0),
            deviceIdentifier: device.identifier, xcodeURL: URL(fileURLWithPath: "/Xcode.app"), deviceSetPath: link.path)
        let preference = SimulatorDeviceIdentifier(device.identifier, deviceSetPath: first.path).preferenceIdentifier
        let selection = try PropertyListEncoder().encode(Set([id]))
        let saved = try JSONEncoder().encode(session)
        let record = SimulatorDeviceRecord(listed: session.identifier, deviceSetPath: session.deviceSetPath)
        #expect(device.inventoryID == id)

        try FileManager.default.removeItem(at: first)
        try FileManager.default.createSymbolicLink(at: first, withDestinationURL: second)
        let next = try #require(SimulatorDeviceCatalog.devices(in: Self.catalog(), deviceSet: .init(link.path)).first)
        #expect(next.inventoryID == .simulator(udid: device.identifier, deviceSetPath: second.path))
        #expect(device.inventoryID == id)
        #expect(connection.deviceID == id)
        #expect(try PropertyListDecoder().decode(Set<DeviceInventoryID>.self, from: selection) == [id])
        #expect(try JSONDecoder().decode(SimulatorDeviceIdentifier.self, from: saved) == session)
        #expect(record.identity == session)
        #expect(DeviceInventoryID.simulator(session) == id)
        #expect(device.inventoryID.simulatorIdentifier == session)
        #expect(InventoryDevice.simulator(device).settingsPreferenceIdentifier == preference)

        let registry = DeviceRegistry()
        registry.stopReading()
        registry.apply(DeviceInventorySnapshot(devices: [.simulator(next)], issues: []))
        let replacement = try #require(registry.device(for: next.inventoryID))
        let snapshot = SimulatorDeviceSnapshot(id: session, name: device.name, descriptiveName: device.descriptiveName,
            runtimeIdentifier: device.runtimeIdentifier, runtimeName: device.runtimeName, family: .iPhone,
            modelName: "Phone", state: .booted, lastBootDate: nil)
        let presented = registry.presentedModel(of: snapshot, ownerXcodeURL: nil,
            channel: SimulatorDeviceChannel(scope: .device(device.address)))
        #expect(registry.device(for: id) === presented)
        #expect(registry.device(for: next.inventoryID) === replacement)
        await #expect(throws: DeviceIOError.self) {
            _ = try await LiveDeviceInventory.xcodeURL(for: device, preferring: connection.xcodeURL, using: CommandReads())
        }
    }

    @Test func anUnclassifiedPairableDeviceRemainsInTheInventory() async throws {
        let unpaired = CoreDeviceInventoryRecord(identifier: "unpaired", reality: "unknown", reportedName: "Unpaired Phone",
            connectionState: "disconnected", pairingState: "unpaired",
            capabilities: ["com.apple.coredevice.feature.inititatepairing"])
        let snapshot = try await LiveDeviceInventory.readCoreDeviceInventory { [unpaired] }
        #expect(snapshot.devices == [.remote(unpaired)])
        #expect(snapshot.devices.first?.kind == .other("unknown") && unpaired.needsHostPairing)
    }

    @Test func joinsSimctlAuthorityWithoutConflatingCommandIDsOrDeviceSets() async throws {
        let normal = Self.simulator("simulator-udid")
        let clone = Self.simulator("simulator-udid", path: "/testing")
        // A remote command ID can be the same string as a simulator UDID.
        let collision = Self.simulator("remote-command-id")
        let simulators = DeviceInventorySnapshot(devices: [normal, clone, collision].map(InventoryDevice.simulator), issues: [])
        let snapshot = try await simulators.addingCoreDevices(LiveDeviceInventory.readCoreDeviceInventory { Self.coreDeviceRecords })
        #expect(snapshot.issues.isEmpty)
        #expect(snapshot.devices.count == 5)
        #expect(Set(snapshot.devices.map(\.id)).count == 5)
        let joined = try #require(snapshot.devices.first { $0.id == .simulator(udid: normal.identifier, deviceSetPath: nil) })
        #expect(joined.capabilities == ["com.apple.coredevice.feature.customizeuistyle"])
        #expect(joined.lastConnectionDate == Date(timeIntervalSinceReferenceDate: 100))
        let joinedClone = try #require(snapshot.devices.first { $0.id == clone.inventoryID })
        #expect(joinedClone.capabilities == [] && joinedClone.lastConnectionDate == nil)
        #expect(snapshot.devices.contains { $0.id == .coreDevice("remote-command-id") })
        #expect(!snapshot.devices.contains { $0.id == .simulator(udid: "coredevice-only-simulator", deviceSetPath: nil) })
        if case .simulator(let retained) = joined {
            #expect(retained.ownerXcodeURL == normal.ownerXcodeURL)
            #expect(retained.catalogXcodeURL == normal.catalogXcodeURL)
            #expect(retained.name == normal.name && retained.modelIdentifier == normal.modelIdentifier)
            #expect(retained.deviceTypeIdentifier == "phone-type")
        } else { Issue.record("simctl record was replaced by a remote record") }
        let transport = DeviceInspectorTransport(run: { command in
            #expect(command.arguments == ["list", "--json"])
            return CommandOutput(terminationStatus: 0, stdout: Data(#"""
            {"devices":{"runtime":[{"udid":"simulator-udid","name":"Simulator Name","state":"Booted"}]}}
            """#.utf8), stderr: Data())
        })
        if case .simulator(let retained) = joined {
            let info = await DeviceInspector(device: .simulator(retained.inventoryCopy(ownerXcodeURL: nil)),
                simulatorXcodeURL: normal.ownerXcodeURL, transport: transport).info()
            #expect(info.issues.isEmpty)
            let knownFields: [String: DeviceInfoValue] = [
                "coreDeviceIdentifier": .string("simulator-command-id"),
                "hardware": .object(["cpuType": .object(["type": .integer(16777228), "subtype": .integer(0)]),
                    "platform": .string("iOS"), "productType": .string("iPhone99,2"), "reality": .string("simulated")]),
                "bootState": .string("shutdown"), "preparednessState": .integer(0),
                "connection": .object(["state": .string("disconnected"), "pairingState": .string("paired"),
                    "transportType": .string("sameMachine"), "lastConnectionDate": .date(Date(timeIntervalSinceReferenceDate: 100))]),
            ]
            #expect(info.fields.filter { knownFields[$0.key] != nil } == knownFields)
            #expect(info.fields["state"] == .string("Booted"))
            let failedInfo = await DeviceInspector(device: joined, simulatorXcodeURL: normal.ownerXcodeURL,
                transport: .init(run: { _ in throw DeviceIOError.io("info-fixture", "Catalog unavailable") })).info()
            #expect(failedInfo.fields == knownFields)
            #expect(failedInfo.issues.count == 1)
            #expect((failedInfo.issues.first?.error as? DeviceIOError)?.identifier == "info-fixture")
        }
        let cloneInfo = await DeviceInspector(device: joinedClone, simulatorXcodeURL: clone.ownerXcodeURL,
                                              transport: transport).info()
        #expect(cloneInfo.issues.isEmpty)
        #expect(["connection", "coreDeviceIdentifier", "hardware", "bootState", "preparednessState"].allSatisfy { cloneInfo.fields[$0] == nil })
    }

    @Test(arguments: [true, false])
    func sourceFailuresRetainSuccessfulDevicesAndOriginalError(_ failCoreDevice: Bool) async throws {
        let sourceError = DeviceIOError.io("inventory-fixture", "fixture query failed")
        let simulators = failCoreDevice
            ? DeviceInventorySnapshot(devices: [.simulator(Self.simulator("simulator-udid"))], issues: [])
            : DeviceInventorySnapshot(devices: [], issues: [.init(source: .simulators(xcodeURL: nil, deviceSetPath: nil), error: sourceError)])
        let coreDevices = try await LiveDeviceInventory.readCoreDeviceInventory {
            if failCoreDevice { throw sourceError }
            return Self.coreDeviceRecords
        }
        let snapshot = simulators.addingCoreDevices(coreDevices)
        let issue = try #require(snapshot.issues.first)
        #expect(snapshot.issues.count == 1)
        #expect((issue.error as? DeviceIOError)?.identifier == "inventory-fixture")
        if failCoreDevice {
            #expect(issue.source == .coreDevice)
            #expect(snapshot.devices.map(\.id) == [.simulator(udid: "simulator-udid", deviceSetPath: nil)])
        } else {
            #expect(issue.source == .simulators(xcodeURL: nil, deviceSetPath: nil))
            #expect(Set(snapshot.devices.map(\.id)) == [.coreDevice("remote-command-id"), .coreDevice("vm-command-id")])
        }
    }

    @Test func simulatorInventoryKeepsUnavailableAndOrphanedRuntimesWithoutChangingLaunchCandidates() throws {
        let launchCandidates = SimulatorDeviceCatalog.devices(in: Self.catalog())
        let inventory = SimulatorDeviceCatalog.devices(in: Self.catalog(), deviceSet: .init("/testing"), includeUnavailable: true)
        #expect(launchCandidates.map(\.identifier) == ["ready"])
        #expect(Set(inventory.map(\.identifier)) == ["ready", "unavailable", "orphan"])
        #expect(inventory.allSatisfy { $0.deviceSetPath == "/testing" })
        #expect(inventory.first { $0.identifier == "unavailable" }?.isAvailable == false)
        #expect(inventory.first { $0.identifier == "ready" }?.pairIdentifiers == ["pair-id"])
        #expect(inventory.first { $0.identifier == "ready" }?.deviceTypeIdentifier == "phone-type")
        #expect(inventory.first { $0.identifier == "unavailable" }?.pairIdentifiers == ["pair-id"])
        let orphan = try #require(inventory.first { $0.identifier == "orphan" })
        #expect(!orphan.isAvailable && orphan.runtimeIdentifier == "removed-runtime")
        #expect(orphan.lastUsedAt == Date(timeIntervalSince1970: 0.25))
    }

    @Test(arguments: [false, true])
    func unusedSimulatorKeepsItsCreationDateThroughInventoryJoins(symbolicLink: Bool) async throws {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let deviceDirectory = symbolicLink ? directory.appending(path: "Device Link") : directory
        if symbolicLink {
            try FileManager.default.createSymbolicLink(at: deviceDirectory, withDestinationURL: directory.appending(path: "missing"))
        }
        let createdAt = try #require(deviceDirectory.resourceValues(forKeys: [.creationDateKey]).creationDate)
        let catalog = Self.catalog(dataPath: deviceDirectory.appending(path: "data").path)
        let decoded = SimulatorDeviceCatalog.devices(in: catalog)
        let device = try #require(decoded.first)
        #expect(device.lastUsedAt == nil && device.createdAt == createdAt)
        let simulators = DeviceInventorySnapshot(devices: [.simulator(device)], issues: [])
        let snapshot = try await simulators.addingCoreDevices(
            LiveDeviceInventory.readCoreDeviceInventory { [] })
        #expect(snapshot.devices.first?.lastActivityDate == createdAt)
    }

    @Test func activePairingUsesTheOppositeDeviceInTheSameSetWithoutDiscardingOtherPairs() throws {
        let catalog = Self.catalog(pairs: [
            .init(identifier: "active", watch: "unavailable", phone: "ready", isActive: true),
            .init(identifier: "inactive", watch: "orphan", phone: "ready", isActive: false),
        ])
        let devices = SimulatorDeviceCatalog.devices(in: catalog, deviceSet: .init("/testing"), includeUnavailable: true)
        let phone = try #require(devices.first { $0.identifier == "ready" })
        let watch = try #require(devices.first { $0.identifier == "unavailable" })
        #expect(phone.activePairedDeviceID == .simulator(udid: watch.identifier, deviceSetPath: "/testing"))
        #expect(watch.activePairedDeviceID == phone.inventoryID)
        #expect(devices.first { $0.identifier == "orphan" }?.activePairedDeviceID == nil)
        #expect(phone.pairIdentifiers == ["active", "inactive"])
        let copied = phone.inventoryCopy(ownerXcodeURL: URL(fileURLWithPath: "/Applications/Owner.app"), capabilities: ["feature"])
        #expect(copied.activePairedDeviceID == phone.activePairedDeviceID)
        #expect(copied.capabilities == ["feature"])
        #expect(SimulatorDeviceCatalog.devices(in: Self.catalog(), includeUnavailable: true)
            .allSatisfy { $0.activePairedDeviceID == nil })
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func cancellingInventoryStopsItsHeldRead(cancellingSibling: Bool) async throws {
        let directory = try TemporaryTestDirectory()
        let held = try HeldChildren(in: directory.url)
        defer { held.release() }
        let reads = CommandReads()
        let command = try held.command(then: "", policy: .cancellable)
        let sibling = AsyncStream<Void>.makeStream()
        let reading = Task {
            try await SimulatorInventoryReader(installations: [URL(fileURLWithPath: "/Applications/Xcode.app")],
                testingDeviceSet: cancellingSibling ? .init("/testing") : nil) { _, location in
                if location.path != nil {
                    for await _ in sibling.stream { break }
                    throw CancellationError()
                }
                _ = try await reads.run(command)
                return Self.catalog()
            }.read()
        }
        let identifier = try #require(try await held.waitUntilStarted(1).first)
        if cancellingSibling { sibling.continuation.finish() } else { reads.stop() }
        await #expect(throws: CancellationError.self) { try await reading.value }
        #expect(kill(identifier, 0) == -1 && errno == ESRCH)
    }

    /// Runs the real controller and Xcode discovery with a substitute for the embedded host, whose catalog read holds the operation queue.
    @Test(.timeLimit(.minutes(1))) func stoppingAHeldCreationCatalogReadFreesTheOperationQueue() async throws {
        let directory = try TemporaryTestDirectory()
        let held = try HeldChildren(in: directory.url)
        defer { held.release() }
        let bundle = directory.url.appendingPathComponent("Host.app", isDirectory: true)
        let executables = bundle.appendingPathComponent("Contents/MacOS", isDirectory: true)
        try FileManager.default.createDirectory(at: executables, withIntermediateDirectories: true)
        try PropertyListSerialization.data(fromPropertyList: [
            "CFBundleIdentifier": ToolConstants.neoHostBundleIdentifier, "CFBundleExecutable": "host", "CFBundlePackageType": "APPL",
        ], format: .xml, options: 0).write(to: bundle.appendingPathComponent("Contents/Info.plist"))
        try held.writeExecutable(to: executables.appendingPathComponent("host"))
        let controller = SimulatorHostController(rendererApplicationURL: bundle)
        let catalog = Task { try await controller.creationCatalog() }
        let identifier = try #require(try await held.waitUntilStarted(1).first)
        controller.stopReads()
        await #expect(throws: CancellationError.self) { try await catalog.value }
        #expect(kill(identifier, 0) == -1 && errno == ESRCH)
        #expect(try await controller.operation(.hostTransition) { true })
    }

    @Test func cancellingTheSelectedXcodeReadEndsDiscoveryInsteadOfSkippingThatXcode() async throws {
        let inspector = XcodeInstallationInspector(environment: [:], readSelection: { throw CancellationError() })
        await #expect(throws: CancellationError.self) { _ = try await inspector.selectedXcodeIfUsable() }
        await #expect(throws: CancellationError.self) { _ = try await inspector.discoverXcodes() }
        let missing = XcodeInstallationInspector(environment: [:], readSelection: {
            throw DeviceIOError.unavailable("selected-xcode", "No selection")
        })
        #expect(try await missing.selectedXcodeIfUsable() == nil)
    }

    @Test func discoveryKeepsXcodesFoundBeforeAnUnreadableLocation() async throws {
        let fixture = try InstallationFixture()
        let inspector = XcodeInstallationInspector(environment: [:], readSelection: { throw CocoaError(.fileNoSuchFile) })
        let regularFile = fixture.targetXcodeURL.appendingPathComponent("Contents/Info.plist")

        let installations = try await inspector.discoverXcodes(searchLocations: [fixture.applicationsURL, regularFile])

        #expect(installations.map(\.applicationURL) == [fixture.targetXcodeURL])
    }

    @Test(arguments: [false, true])
    func discoveryFollowsReplacedApplicationLinksWithoutDuplicatingTheSelectedXcode(linkedRoot: Bool) async throws {
        let selected = try InstallationFixture(targetVersion: "27.2")
        let alternate = try InstallationFixture(targetVersion: "27.3")
        let inspector = XcodeInstallationInspector(environment: ["DEVELOPER_DIR": selected.developerDirectoryURL.path])
        let root = linkedRoot ? selected.directory.url.appending(path: "Current") : selected.applicationsURL
        if linkedRoot { try FileManager.default.createSymbolicLink(at: root, withDestinationURL: selected.applicationsURL) }
        let link = selected.applicationsURL.appending(path: "Tools.app")
        func discover(linkingTo target: URL) async throws -> [URL] {
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
            let installations = try await inspector.discoverXcodes(searchLocations: [root])
            try FileManager.default.removeItem(at: link)
            return installations.map(\.applicationURL)
        }

        #expect(try await discover(linkingTo: selected.neoHostURL) == [selected.targetXcodeURL])
        #expect(try await discover(linkingTo: alternate.targetXcodeURL) == [alternate.targetXcodeURL, selected.targetXcodeURL])
        #expect(try await discover(linkingTo: selected.targetXcodeURL) == [selected.targetXcodeURL])
    }

    @Test func inventoryOrdersNewDevicesByRuntimeThenByName() async throws {
        func record(_ name: String, _ runtime: String) -> SimulatorInventorySnapshot.Device {
            .init(identifier: name, name: name, runtimeIdentifier: runtime, runtimeName: runtime,
                productFamily: "iPhone", state: 1, modelIdentifier: nil, deviceTypeIdentifier: nil,
                isAvailable: true, lastUsedAt: nil, lastBootDate: nil, dataPath: nil)
        }
        let catalog = SimulatorInventorySnapshot(devices: [
            record("Phone 1", "iOS 9.3"), record("Phone 10", "iOS 27.3"), record("Phone 2", "iOS 27.3")
        ], pairs: [], bootDateFailures: [])
        let inventory = try await SimulatorInventoryReader(installations: [URL(filePath: "/Xcode.app")]) { _, _ in catalog }.read()
        #expect(inventory.devices.map(\.name) == ["Phone 2", "Phone 10", "Phone 1"])
    }

    @Test(.timeLimit(.minutes(1))) func testingCatalogFailurePreservesNormalDevicesAndReportsItsExactSource() async throws {
        let newer = URL(fileURLWithPath: "/Applications/Xcode-New.app")
        let older = URL(fileURLWithPath: "/Applications/Xcode-Old.app")
        let others = AsyncStream<Void>.makeStream()
        defer { others.continuation.finish() }
        let snapshot = try await SimulatorInventoryReader(installations: [newer, older], testingDeviceSet: .init("/testing")) { xcode, location in
            // The preferred catalog cannot answer until both the other Xcode and the testing set have been read.
            if xcode == newer, location.path == nil {
                for await _ in others.stream.prefix(3) {}
                try Task.checkCancellation()
            } else { others.continuation.yield(()) }
            if xcode == newer, location.path != nil { throw DeviceIOError.io("testing-inventory", "fixture testing set unavailable") }
            return Self.catalog(watchAvailable: xcode == older && location.path == nil)
        }.read()
        #expect(snapshot.devices.count == 6)
        #expect(Set(snapshot.devices.map(\.id)).count == 6)
        let issue = try #require(snapshot.issues.first)
        #expect(snapshot.issues.count == 1)
        #expect(issue.source == .simulators(xcodeURL: newer, deviceSetPath: "/testing"))
        #expect((issue.error as? DeviceIOError)?.identifier == "testing-inventory")
        #expect(snapshot.devices.first { $0.id == .simulator(udid: "unavailable", deviceSetPath: "/testing") }?.isAvailable == false)
        #expect(snapshot.devices.first { $0.id == .simulator(udid: "unavailable", deviceSetPath: nil) }?.isAvailable == true)
        func catalogXcodeURL(_ identifier: String, _ path: String?) -> URL? {
            guard case .simulator(let device) = snapshot.devices.first(where: { $0.id == .simulator(udid: identifier, deviceSetPath: path) })
            else { return nil }
            return device.catalogXcodeURL
        }
        // The kept entry records the Xcode whose catalog first listed it as available.
        let normal = try #require(snapshot.devices.first { $0.id == .simulator(udid: "ready", deviceSetPath: nil) })
        #expect(snapshot.sources(of: normal) == [
            .simulators(xcodeURL: newer, deviceSetPath: nil), .simulators(xcodeURL: older, deviceSetPath: nil)
        ])
        #expect(catalogXcodeURL("ready", nil) == newer)
        #expect(catalogXcodeURL("unavailable", nil) == older)
        #expect(catalogXcodeURL("ready", "/testing") == older)
        #expect(catalogXcodeURL("unavailable", "/testing") == nil)
    }

    @Test(arguments: [false, true])
    func simulatorBootIdentitySurvivesInventoryJoinsAndReadFailures(fails: Bool) async throws {
        let xcode = URL(fileURLWithPath: "/Applications/Xcode.app")
        let boot = Date(timeIntervalSinceReferenceDate: 400)
        let snapshot = try await SimulatorInventoryReader(installations: [xcode]) { _, _ in
            Self.catalog(boot: fails ? nil : boot, bootDateFailures: fails ? [DeviceIOError.io("boot-identity", "unavailable")] : [])
        }.read()
        let joined = try await snapshot.addingCoreDevices(
            LiveDeviceInventory.readCoreDeviceInventory { [] })
        let device = try #require(joined.devices.first { $0.id == .simulator(udid: "ready", deviceSetPath: nil) })
        guard case .simulator(let simulator) = device else { Issue.record("Expected a simulator"); return }
        #expect(simulator.lastBootDate == (fails ? nil : boot))
        #expect(simulator.inventoryCopy(ownerXcodeURL: xcode).lastBootDate == simulator.lastBootDate)
        if case .simulator(let stopped) = joined.devices.first(where: { $0.id == .simulator(udid: "unavailable", deviceSetPath: nil) }) {
            #expect(stopped.lastBootDate == nil)
        }
        #expect(joined.devices.count == 3)
        #expect(joined.issues.map(\.source) == (fails ? [.simulatorBootDates(xcodeURL: xcode, deviceSetPath: nil)] : []))
        #expect(!joined.retains([.simulators(xcodeURL: xcode, deviceSetPath: nil)]))
    }

    @Test func bootDatesComeFromTheSetThatSuppliedTheCatalog() async throws {
        let directory = try TemporaryTestDirectory()
        let (first, second, link) = try Self.deviceSets(in: directory)
        let boot = Date(timeIntervalSinceReferenceDate: 400)
        let xcode = URL(fileURLWithPath: "/Xcode.app")
        let snapshot = try await SimulatorInventoryReader(installations: [xcode], testingDeviceSet: .init(link.path)) { _, location in
            guard location.path != nil else { return Self.catalog() }
            try FileManager.default.removeItem(at: link)
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: second)
            return Self.catalog(boot: location == DeviceSetLocation(first.path) ? boot : boot.addingTimeInterval(10))
        }.read()
        let id = DeviceInventoryID.simulator(udid: "ready", deviceSetPath: first.path)
        let item = try #require(snapshot.devices.first { $0.id == id })
        guard case .simulator(let device) = item else { Issue.record("Expected a simulator"); return }
        #expect(device.lastBootDate == boot)
    }

    @Test func aLaterCatalogSuppliesTheBootDateWithoutReplacingTheChosenDevice() async throws {
        let first = URL(fileURLWithPath: "/Applications/First.app")
        let second = URL(fileURLWithPath: "/Applications/Second.app")
        let boot = Date(timeIntervalSinceReferenceDate: 400)
        let otherBoot = boot.addingTimeInterval(20)
        let snapshot = try await SimulatorInventoryReader(installations: [first, second]) { xcode, _ in
            if xcode == first {
                return Self.catalog(watchAvailable: true, watchBoot: otherBoot,
                    bootDateFailures: [DeviceIOError.io("boot-identity", "unavailable")])
            }
            return Self.catalog(boot: boot)
        }.read()
        let item = try #require(snapshot.devices.first { $0.id == .simulator(udid: "ready", deviceSetPath: nil) })
        guard case .simulator(let device) = item else { Issue.record("Expected a simulator"); return }
        #expect(device.catalogXcodeURL == first && device.lastBootDate == boot)
        let other = try #require(snapshot.devices.first { $0.id == .simulator(udid: "unavailable", deviceSetPath: nil) })
        guard case .simulator(let watch) = other else { Issue.record("Expected a watch"); return }
        #expect(watch.lastBootDate == otherBoot)
        #expect(snapshot.issues.map(\.source) == [.simulatorBootDates(xcodeURL: first, deviceSetPath: nil)])
    }

    private static func simulator(_ identifier: String, path: String? = nil) -> SimulatorHostDevice {
        SimulatorHostDevice(identifier: identifier, name: "Simulator Name", descriptiveName: "Simulator Name — iOS 27.0",
            runtimeIdentifier: "runtime", runtimeName: "iOS 27.0", productFamily: "iPhone", state: .booted,
            ownerXcodeURL: URL(fileURLWithPath: "/Applications/Xcode.app"),
            catalogXcodeURL: URL(fileURLWithPath: "/Applications/Catalog Xcode.app"), deviceSet: .init(path), modelIdentifier: "iPhone99,2",
            deviceTypeIdentifier: "phone-type")
    }

    private static let coreDeviceRecords = [
        CoreDeviceInventoryRecord(identifier: "remote-command-id", udid: "hardware-udid", reality: "physical",
            reportedName: "Test Phone", modelIdentifier: "iPhone99,1", modelName: "Test Hardware",
            cpuType: .init(type: 16777228, subtype: -2147483646), platform: "iOS", osVersion: "27.0",
            osBuild: "27A100", connectionState: "connected", pairingState: "paired", transportType: "wired",
            bootState: "booted", capabilities: ["com.apple.coredevice.feature.installapp"],
            lastConnectedAt: Date(timeIntervalSinceReferenceDate: 100)),
        CoreDeviceInventoryRecord(identifier: "vm-command-id", udid: "vm-hardware-udid", reality: "virtual",
            reportedName: "Test VM", modelIdentifier: "iPhone99,11", osBuild: "24B114",
            osBuildUpdate: CoreDeviceBuildUpdate(trainProgram: nil, revisionComponents: [24, 2, 114, 0, 0],
                revisionExtraString: nil, factoryIdentifier: nil),
            connectionState: "unavailable", capabilities: ["com.apple.coredevice.feature.unpairdevice"]),
        CoreDeviceInventoryRecord(identifier: "simulator-command-id", udid: "simulator-udid", reality: "simulated",
            reportedName: "CoreDevice Simulator Name", modelIdentifier: "iPhone99,2",
            cpuType: .init(type: 16777228, subtype: 0), platform: "iOS", osBuild: "24B114",
            osBuildUpdate: CoreDeviceBuildUpdate(trainProgram: nil, revisionComponents: [24, 2, 101, 6, 19],
                revisionExtraString: nil, factoryIdentifier: 9),
            connectionState: "disconnected", pairingState: "paired", transportType: "sameMachine",
            bootState: "shutdown", preparednessState: 0,
            capabilities: ["com.apple.coredevice.feature.customizeuistyle"],
            lastConnectedAt: Date(timeIntervalSinceReferenceDate: 100)),
        CoreDeviceInventoryRecord(identifier: "coredevice-only-simulator", udid: "coredevice-only-simulator",
            reality: "simulated", osBuild: "24B114")
    ]

    private static func deviceSets(in directory: TemporaryTestDirectory) throws -> (URL, URL, URL) {
        let first = directory.url.appendingPathComponent("First")
        let second = directory.url.appendingPathComponent("Second")
        let link = directory.url.appendingPathComponent("Current")
        for set in [first, second] { try FileManager.default.createDirectory(at: set, withIntermediateDirectories: false) }
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: first)
        return (first, second, link)
    }

    private static func catalog(
        watchAvailable: Bool = false, dataPath: String? = nil, boot: Date? = nil, watchBoot: Date? = nil,
        bootDateFailures: [any Error] = [],
        pairs: [SimulatorInventorySnapshot.Pair] = [.init(identifier: "pair-id", watch: "unavailable", phone: "ready", isActive: false)]
    ) -> SimulatorInventorySnapshot {
        SimulatorInventorySnapshot(devices: [
            .init(identifier: "ready", name: "Ready", runtimeIdentifier: "runtime", runtimeName: "iOS 27.0",
                  productFamily: "iPhone", state: 3, modelIdentifier: "iPhone99,2", deviceTypeIdentifier: "phone-type",
                  isAvailable: true, lastUsedAt: nil, lastBootDate: boot, dataPath: dataPath),
            .init(identifier: "unavailable", name: "Unavailable", runtimeIdentifier: "watch", runtimeName: "watchOS 27.0",
                  productFamily: "Apple Watch", state: watchBoot == nil ? 1 : 3, modelIdentifier: nil, deviceTypeIdentifier: "watch-type",
                  isAvailable: watchAvailable, lastUsedAt: nil, lastBootDate: watchBoot, dataPath: nil),
            .init(identifier: "orphan", name: "Orphan", runtimeIdentifier: "removed-runtime", runtimeName: "removed-runtime",
                  productFamily: "", state: 1, modelIdentifier: nil, deviceTypeIdentifier: "removed-type",
                  isAvailable: false, lastUsedAt: Date(timeIntervalSince1970: 0.25), lastBootDate: nil, dataPath: nil),
        ], pairs: pairs, bootDateFailures: bootDateFailures)
    }
}
