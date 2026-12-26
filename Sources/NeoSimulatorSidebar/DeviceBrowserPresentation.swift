import NeoSimulatorDeviceIO
import NeoSimulatorKit
import NeoSimulatorHostSupport
import Foundation

/// Sort-specific sidebar sections, independent of outline row and selection objects.
struct DeviceBrowserPresentation {
    enum SortOrder: Int, CaseIterable {
        case availability, recent, name, fidelity, platform, operatingSystem

        var title: String {
            switch self {
            case .availability: "Availability"
            case .recent: "Recent"
            case .name: "Name"
            case .fidelity: "Fidelity"
            case .platform: "Platform"
            case .operatingSystem: "Operating System"
            }
        }
    }

    struct Options {
        var sortOrder: SortOrder = .recent
        var showGroups = true

        init() {}

        init(defaults: UserDefaults) {
            if let value = defaults.object(forKey: "SidebarSortOrder") as? Int,
               let order = SortOrder(rawValue: value) { sortOrder = order }
            showGroups = defaults.object(forKey: "SidebarShowsGroups") as? Bool ?? true
        }

        func save(to defaults: UserDefaults) {
            defaults.set(sortOrder.rawValue, forKey: "SidebarSortOrder")
            defaults.set(showGroups, forKey: "SidebarShowsGroups")
        }
    }

    struct Section {
        let id: String
        let title: String
        let devices: [InventoryDevice]
    }

    let sections: [Section]
    var devices: [InventoryDevice] { sections.flatMap(\.devices) }

    /// Sidebar classification is independent of device-operation eligibility.
    static func isAvailable(_ device: InventoryDevice) -> Bool {
        guard let coreDevice = coreDevice(device) else { return device.isAvailable }
        if isBeingProvisioned(device)
            || coreDevice.capabilities.contains("com.apple.dt.coredevice.device.boot")
            || coreDevice.capabilities.contains("com.apple.dt.coredevice.virtualmachineplugin.resumeFromPause") {
            return true
        }
        switch coreDevice.connectionState {
        case "unavailable": return false
        case "disconnected", "connecting", "connected": return true
        default: return device.isAvailable
        }
    }

    /// A selected subset needs the sidebar order even when a filter hides some of it.
    static func orderedDevices(_ devices: [InventoryDevice], by order: SortOrder, activeStates: DeviceActiveStates,
                               calendar: Calendar = .current, locale: Locale = .current, now: Date = .now) -> [InventoryDevice] {
        if order == .recent {
            let keys = sortKeys(devices, order: order, activeStates: activeStates, calendar: calendar, now: now)
            return recentOrder(keys).map { devices[$0] }
        }
        return Self(devices: devices, sortOrder: order, activeStates: activeStates, calendar: calendar,
                    locale: locale, now: now).devices
    }

    private static func recentOrder(_ rows: [SortKey]) -> [Int] {
        rows.indices.sorted { rows[$0].precedes(rows[$1], order: .recent) }
    }

    init(devices: [InventoryDevice], sortOrder: SortOrder, activeStates: DeviceActiveStates = DeviceActiveStates(),
         calendar: Calendar = .current, locale: Locale = .current, now: Date = .now) {
        let rows = Self.sortKeys(devices, order: sortOrder, activeStates: activeStates, calendar: calendar, now: now)
        lazy var formatter: DateFormatter = {
            let formatter = DateFormatter()
            formatter.calendar = calendar
            formatter.locale = locale
            formatter.timeZone = calendar.timeZone
            formatter.dateStyle = .medium
            formatter.timeStyle = .none
            formatter.doesRelativeDateFormatting = true
            return formatter
        }()

        // Recent is already newest first. Only crossing a calendar day needs another localized title.
        var day: (start: Date, title: String)?
        func key(_ index: Int) -> String {
            let row = rows[index]
            switch sortOrder {
            case .availability: return row.available ? "available" : "unavailable"
            case .recent:
                guard let date = row.date else { return "Other" }
                if let day, date >= day.start { return day.title }
                let title = formatter.string(from: date)
                day = (calendar.startOfDay(for: date), title)
                return title
            case .name: return Self.nameGroup(row.name)
            case .fidelity: return row.reality
            case .platform: return row.platform?.raw ?? "unknown"
            case .operatingSystem: return (row.platform?.display ?? "Other") + " " + (row.version ?? "Other")
            }
        }

        let indices = sortOrder == .recent ? Self.recentOrder(rows) : Array(rows.indices)
        let grouped = Dictionary(grouping: indices, by: key)
        var keys = Array(grouped.keys)
        switch sortOrder {
        case .availability: keys.sort { $0 == "available" && $1 != "available" }
        case .fidelity: keys.sort { Self.realityTitle($0) < Self.realityTitle($1) }
        case .operatingSystem:
            keys.sort {
                guard let lhs = grouped[$0]?.first, let rhs = grouped[$1]?.first else { return false }
                let a = rows[lhs].platform?.raw ?? "", b = rows[rhs].platform?.raw ?? ""
                if a != b { return a < b }
                return Self.compareVersions(rows[lhs].version, rows[rhs].version) == .orderedDescending
            }
        case .name:
            keys.sort {
                if ($0 == "Other") != ($1 == "Other") { return $0 == "Other" }
                if ($0 == "#") != ($1 == "#") { return $0 != "#" }
                return $0 < $1
            }
        case .platform: keys.sort()
        case .recent:
            keys.sort {
                let lhs = grouped[$0]?.first.flatMap { rows[$0].date } ?? .distantPast
                let rhs = grouped[$1]?.first.flatMap { rows[$0].date } ?? .distantPast
                return lhs > rhs
            }
        }
        sections = keys.map { key in
            var members = grouped[key] ?? []
            if sortOrder != .recent { members.sort { rows[$0].precedes(rows[$1], order: sortOrder) } }
            let title: String = switch sortOrder {
            case .availability: key == "available" ? "Available" : "Unavailable"
            case .fidelity: Self.realityTitle(key)
            case .platform: members.first.flatMap { rows[$0].platform?.display } ?? "Other"
            case .recent, .name, .operatingSystem: key
            }
            return Section(id: key, title: title, devices: members.map { devices[$0] })
        }
    }

    static func nameGroup(_ name: String?) -> String {
        guard let name else { return "Other" }
        guard let first = name.trimmingCharacters(in: .whitespaces).first, first.isLetter else { return "#" }
        return first.uppercased()
    }

    private static func reportedName(_ device: InventoryDevice) -> String? {
        switch device {
        case .simulator(let simulator): simulator.name
        case .remote(let remote): remote.reportedName
        }
    }

    private static func coreDevice(_ device: InventoryDevice) -> CoreDeviceInventoryRecord? {
        switch device {
        case .simulator(let simulator): simulator.coreDevice
        case .remote(let remote): remote
        }
    }

    private static func isBeingProvisioned(_ device: InventoryDevice) -> Bool {
        coreDevice(device)?.visibilityClass == "devicesBeingProvisioned"
    }

    private static func reality(_ device: InventoryDevice) -> String {
        switch device.kind {
        case .physical: "physical"
        case .simulator: "simulated"
        case .virtualMachine: "virtual"
        case .other(let value): value
        }
    }

    private static func realityTitle(_ reality: String) -> String {
        switch reality {
        case "physical": "Physical Devices"
        case "simulated": "Simulators"
        case "virtual": "Virtual Machines"
        default: "Other"
        }
    }

    private static func platform(_ device: InventoryDevice) -> (raw: String, display: String)? {
        let value: String?
        switch device {
        case .simulator(let simulator):
            value = simulator.coreDevice?.platform ?? simulator.runtimeName.split(separator: " ").first.map(String.init)
        case .remote(let remote): value = remote.platform
        }
        // DevicePlatform.jsonValue uses visionOS; its rawValue remains xrOS.
        return value.map {
            switch $0 {
            case "visionOS", "xrOS": (raw: "xrOS", display: "visionOS")
            default: (raw: $0, display: $0)
            }
        }
    }

    private static func version(_ device: InventoryDevice) -> String? {
        switch device {
        case .simulator(let simulator):
            simulator.coreDevice?.osVersion
                ?? simulator.runtimeName.split(separator: " ").first { $0.first?.isNumber == true }.map(String.init)
        case .remote(let remote): remote.osVersion
        }
    }

    private static func compareVersions(_ lhs: String?, _ rhs: String?) -> ComparisonResult {
        switch (lhs, rhs) {
        case (nil, nil): return .orderedSame
        case (nil, _): return .orderedAscending
        case (_, nil): return .orderedDescending
        case (.some(let lhs), .some(let rhs)):
            let a = lhs.split(separator: ".", omittingEmptySubsequences: false).map { UInt($0) }
            let b = rhs.split(separator: ".", omittingEmptySubsequences: false).map { UInt($0) }
            if a.allSatisfy({ $0 != nil }), b.allSatisfy({ $0 != nil }) {
                for index in 0..<max(a.count, b.count) {
                    let x = index < a.count ? a[index]! : 0
                    let y = index < b.count ? b[index]! : 0
                    if x != y { return x < y ? .orderedAscending : .orderedDescending }
                }
                return .orderedSame
            }
            return lhs.compare(rhs, options: .numeric)
        }
    }

    // Sort positions into the inventory, computing metadata once per device for this presentation.
    private static func sortKeys(_ devices: [InventoryDevice], order: SortOrder, activeStates: DeviceActiveStates,
                                 calendar: Calendar, now: Date) -> [SortKey] {
        lazy var today = calendar.startOfDay(for: now)
        return devices.map { device in
            let provisioning = isBeingProvisioned(device)
            let date: Date?
            if order == .recent {
                // DeviceKit files a device being provisioned under the current date.
                date = provisioning ? now : device.lastActivityDate
            } else {
                date = device.lastConnectionDate.map { calendar.startOfDay(for: $0) } ?? today
            }
            return SortKey(
                name: reportedName(device), available: isAvailable(device), active: activeStates.isActive(device) == true,
                provisioning: provisioning, date: date, reality: reality(device),
                platform: order == .recent ? nil : platform(device), version: order == .operatingSystem ? version(device) : nil,
                build: order == .operatingSystem ? coreDevice(device)?.osBuildUpdate : nil, stable: stableKey(device.id))
        }
    }

    private struct SortKey {
        let name: String?
        let available: Bool
        let active: Bool
        let provisioning: Bool
        let date: Date?
        let reality: String
        let platform: (raw: String, display: String)?
        let version: String?
        let build: CoreDeviceBuildUpdate?
        let stable: String

        func precedes(_ other: Self, order: SortOrder) -> Bool {
            func names() -> ComparisonResult {
                name == other.name ? .orderedSame : (name ?? "").localizedCaseInsensitiveCompare(other.name ?? "")
            }
            if order == .name {
                let comparison = names()
                if comparison != .orderedSame { return comparison == .orderedAscending }
            }
            let aDate = date ?? .distantPast, bDate = other.date ?? .distantPast
            if order == .recent, aDate != bDate { return aDate > bDate }
            if order == .operatingSystem {
                switch (build, other.build) {
                case (.some, nil): return true
                case (nil, .some): return false
                case (.some(let a), .some(let b)) where a != b: return a < b
                default: break
                }
            }
            if available != other.available { return available }
            // Only an explicit DeviceKit active state promotes a device.
            if active != other.active { return active }
            if order != .recent {
                if provisioning != other.provisioning { return provisioning }
                if aDate != bDate { return aDate > bDate }
                if reality != other.reality {
                    let kinds = realityTitle(reality).localizedCaseInsensitiveCompare(realityTitle(other.reality))
                    if kinds != .orderedSame { return kinds == .orderedAscending }
                }
                let a = platform?.raw ?? "", b = other.platform?.raw ?? ""
                if a != b { return a < b }
            }
            if order != .name {
                let comparison = names()
                if comparison != .orderedSame { return comparison == .orderedAscending }
            }
            return stable < other.stable
        }
    }

    private static func stableKey(_ identifier: DeviceInventoryID) -> String {
        switch identifier.destination {
        case .simulator(let udid, let path): "simulator:\(udid):\(path.map { "set:\($0)" } ?? "default")"
        case .coreDevice(let identifier): "coredevice:\(identifier)"
        }
    }
}
