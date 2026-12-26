import Foundation
import NeoSimulatorDeviceScreens
import NeoSimulatorHostSupport
import NeoSimulatorKit
import NeoSimulatorManager
import Observation

/// Which devices the sidebar lists and which of them the user selects. The devices belong to the manager.
@MainActor @Observable
package final class DeviceSidebarModel {
    enum KindFilter: Int, CaseIterable {
        case all, simulators, physical, virtualMachines

        var title: String {
            switch self {
            case .all: "All Devices"
            case .simulators: "Simulators"
            case .physical: "Physical Devices"
            case .virtualMachines: "Virtual Machines"
            }
        }

        func includes(_ device: InventoryDevice) -> Bool {
            switch self {
            case .all: return true
            case .simulators: return device.kind == .simulator
            case .physical:
                if device.kind == .physical { return true }
                // Unpaired devices can omit their classification until this Mac has paired with them.
                guard case .remote(let remote) = device, remote.kind == .other("unknown") else { return false }
                return remote.needsHostPairing
            case .virtualMachines: return device.kind == .virtualMachine
            }
        }
    }

    enum AvailabilityFilter: Int, CaseIterable {
        case all, available, unavailable

        var title: String {
            switch self {
            case .all: "All Availability"
            case .available: "Available"
            case .unavailable: "Unavailable"
            }
        }

        func includes(_ device: InventoryDevice) -> Bool {
            switch self {
            case .all: true
            case .available: DeviceBrowserPresentation.isAvailable(device)
            case .unavailable: !DeviceBrowserPresentation.isAvailable(device)
            }
        }
    }

    /// What the sidebar shows when it lists no device.
    enum Status: Equatable {
        case loading, empty, noMatches(String), failure(String)
    }

    /// The outline retains this identity as devices move between groups.
    @MainActor @Observable
    final class Row: NSObject {
        let id: DeviceInventoryID
        var isActive = false
        var showsProgress = false

        init(id: DeviceInventoryID) { self.id = id }
    }

    @MainActor @Observable
    final class Listing {
        let manager: SimulatorManagerModel
        private let defaults: UserDefaults
        var kindFilter = KindFilter.all
        var availabilityFilter = AvailabilityFilter.all
        var familyFilter: String?
        var query = ""
        var options: DeviceBrowserPresentation.Options {
            didSet { options.save(to: defaults) }
        }

        init(manager: SimulatorManagerModel, defaults: UserDefaults) {
            self.manager = manager
            self.defaults = defaults
            options = DeviceBrowserPresentation.Options(defaults: defaults)
        }

        var isFiltering: Bool { kindFilter != .all || availabilityFilter != .all || familyFilter != nil }

        /// The same inventory and DeviceKit values drive the order and the cells.
        var snapshot: (inventory: [InventoryDevice], activeStates: DeviceActiveStates, presentation: DeviceBrowserPresentation) {
            access(keyPath: \.snapshot)
            let inventory = manager.inventory
            let activeStates = manager.activeStates
            let presentation = DeviceBrowserPresentation(devices: filter(inventory), sortOrder: options.sortOrder,
                                                         activeStates: activeStates)
            return (inventory, activeStates, presentation)
        }

        /// Relative section names and localized ordering also depend on system settings outside Observation.
        func calendarOrLocaleDidChange() {
            withMutation(keyPath: \.snapshot) {}
        }

        private func filter(_ devices: [InventoryDevice]) -> [InventoryDevice] {
            let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
            guard isFiltering || !query.isEmpty else { return devices }
            return devices.filter {
                kindFilter.includes($0) && availabilityFilter.includes($0)
                    && (familyFilter == nil || $0.filterCategory == familyFilter)
                    && (query.isEmpty || $0.name.localizedStandardContains(query)
                        || ($0.operatingSystem?.localizedStandardContains(query) ?? false)
                        || ($0.modelName?.localizedStandardContains(query) ?? false))
            }
        }

        /// The families the filter offers, which are those of every device.
        var families: [String] { Set(manager.inventory.map(\.filterCategory)).sorted() }
    }

    /// Selection survives filters, collapsed groups and temporary absences from the inventory.
    @MainActor @Observable
    package final class Selection {
        private static let selectionKey = "SidebarSelectedDevices"
        private let listing: Listing
        private let defaults: UserDefaults
        private var manager: SimulatorManagerModel { listing.manager }

        /// The selection as the user left it, which can name devices that are gone.
        package private(set) var savedIDs: Set<DeviceInventoryID> {
            didSet {
                guard savedIDs != oldValue,
                      let data = try? PropertyListEncoder().encode(savedIDs) else { return }
                defaults.set(data, forKey: Self.selectionKey)
            }
        }

        init(listing: Listing, defaults: UserDefaults) {
            self.listing = listing
            self.defaults = defaults
            savedIDs = defaults.data(forKey: Self.selectionKey)
                .flatMap { try? PropertyListDecoder().decode(Set<DeviceInventoryID>.self, from: $0) } ?? []
        }

        package func replace(with identifiers: Set<DeviceInventoryID>) {
            savedIDs = identifiers
        }

        private var listedModels: [DeviceModel] {
            let selected = savedIDs
            guard !selected.isEmpty else { return [] }
            return manager.registry.listedDevices(matching: selected)
        }

        /// The selected devices that the inventory still has.
        package var identifiers: Set<DeviceInventoryID> {
            Set(listedModels.map(\.id))
        }

        /// The selected devices in the sidebar's order.
        package var devices: [InventoryDevice] {
            let selected = listedModels.map(\.inventory)
            guard selected.count > 1 else { return selected }
            return DeviceBrowserPresentation.orderedDevices(selected, by: listing.options.sortOrder,
                                                            activeStates: manager.activeStates)
        }

        /// The device that the window describes, when one alone is selected.
        package var device: InventoryDevice? {
            let models = listedModels
            return models.count == 1 ? models.first?.inventory : nil
        }
    }

    let listing: Listing
    package let selection: Selection
    private static let collapsedGroupsKey = "SidebarCollapsedSectionIDs"
    private let defaults: UserDefaults
    private(set) var collapsedGroups: Set<String> {
        didSet { if collapsedGroups != oldValue { defaults.set(collapsedGroups.sorted(), forKey: Self.collapsedGroupsKey) } }
    }

    package init(manager: SimulatorManagerModel, defaults: UserDefaults) {
        self.defaults = defaults
        listing = Listing(manager: manager, defaults: defaults)
        selection = Selection(listing: listing, defaults: defaults)
        collapsedGroups = Set(defaults.stringArray(forKey: Self.collapsedGroupsKey) ?? [])
    }

    var status: Status {
        let manager = listing.manager
        guard manager.registry.devices.isEmpty else { return .noMatches(listing.query) }
        if manager.isRefreshingInventory || manager.operations.isBusy { return .loading }
        if let issue = manager.backgroundIssue { return .failure(issue) }
        return .empty
    }

    func setCollapsed(_ collapsed: Bool, group: String) {
        if collapsed { collapsedGroups.insert(group) } else { collapsedGroups.remove(group) }
    }

    func retryInventory() {
        Task { [manager = listing.manager] in await manager.retryInventory() }
    }
}
