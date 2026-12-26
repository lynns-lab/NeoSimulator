import Foundation
import NeoSimulatorHostSupport
import NeoSimulatorKit
import Observation

extension SimulatorManagerModel {
    /// Work the manager has accepted and the actions it holds on each device.
    @MainActor @Observable
    package final class Operations {
        struct PendingOperation {
            let id = UUID()
            let activity: String
            /// The device whose changes this follows and holds; nil means every device's.
            let deviceID: DeviceInventoryID?
            let openDevice: SimulatorScreenOpenRequest?
            /// Whether the open only attaches the screen, without booting, if the device is running when the queue admits it.
            /// Other opens and settings that do not depend on the connection can run alongside it.
            var attachesRunningDevice = false
            /// The accepted changes that this must follow.
            var followsWrites: [Task<Void, any Error>] = []
            /// Receives whether the admitted open only attaches.
            let run: @MainActor (_ attaches: Bool) async throws -> Void

            @MainActor func attaches(in registry: DeviceRegistry) -> Bool {
                guard attachesRunningDevice, let request = openDevice,
                      case .simulator(let device)? = registry.listedDevice(for: request.deviceID)?.inventory else { return false }
                return device.isAvailable && device.state == .booted
            }
        }

        struct ActiveDeviceOperation {
            let id: UUID
            /// The screen open that this operation is, which can be cancelled.
            let request: SimulatorScreenOpenRequest?
            var task: Task<Void, any Error>?
            let activity: String
            let attaches: Bool

            /// A connected screen cannot be cancelled while the operation finishes refreshing its inventory.
            var isOpening: Bool { request != nil && task != nil }
        }

        /// A change accepted for one device, which runs in that device's order.
        struct AcceptedWrite {
            let write: DeviceWrite
            let activity: String
            let deviceID: DeviceInventoryID
        }

        struct ManagementRequest {
            let action: DeviceManagementAction?
            let identifiers: Set<DeviceInventoryID>
            let task: Task<Void, Never>
            var isHostPairing: Bool { action == .pair && identifiers.allSatisfy { !$0.isSimulator } }
        }

        var pending: [PendingOperation] = []
        var activeByDevice: [DeviceInventoryID: ActiveDeviceOperation] = [:]
        var globalOperation: PendingOperation?
        var writes: [AcceptedWrite] = []
        var managementRequests: [UUID: ManagementRequest] = [:]

        /// Management and accepted writes can proceed independently of the host queue.
        package var isBusy: Bool { globalOperation != nil || !activeByDevice.isEmpty || !pending.isEmpty }

        package var globalActivity: String? { globalOperation?.activity }
        package var activity: String {
            globalActivity ?? activeByDevice.values.first?.activity ?? pending.first?.activity ?? writes.first?.activity ?? ""
        }

        package func isOpening(_ identifier: DeviceInventoryID) -> Bool {
            activeByDevice[identifier]?.isOpening == true || pending.contains { $0.openDevice?.deviceID == identifier }
        }

        package func isManaging(_ identifier: DeviceInventoryID) -> Bool {
            managementRequests.values.contains { $0.identifiers.contains(identifier) }
        }

        var managingDeviceIDs: Set<DeviceInventoryID> {
            managementRequests.values.reduce(into: []) { $0.formUnion($1.identifiers) }
        }

        func isQueued(_ identifier: DeviceInventoryID) -> Bool {
            activeByDevice[identifier] != nil || pending.contains { $0.deviceID == identifier }
        }

        var queuedDeviceIDs: Set<DeviceInventoryID> {
            Set(activeByDevice.keys).union(pending.compactMap(\.deviceID))
        }

        package var progressingDeviceIDs: Set<DeviceInventoryID> { queuedDeviceIDs.union(managingDeviceIDs) }

        var holdsAllEdits: Bool { globalOperation != nil || pending.contains { $0.deviceID == nil } }

        /// Global work and work on this device hold later edits. Some edits can run during a screen attachment.
        func predecessors(of identifier: DeviceInventoryID, waitsForAttach: Bool, in registry: DeviceRegistry) -> [UUID] {
            var identifiers: [UUID] = []
            if let globalOperation { identifiers.append(globalOperation.id) }
            if let operation = activeByDevice[identifier], waitsForAttach || !operation.attaches {
                identifiers.append(operation.id)
            }
            for operation in pending {
                if let device = operation.deviceID {
                    guard device == identifier, waitsForAttach || !operation.attaches(in: registry) else { continue }
                }
                identifiers.append(operation.id)
            }
            return identifiers
        }

        func allowsManagement(_ action: DeviceManagementAction, deviceIDs: Set<DeviceInventoryID>) -> Bool {
            let overlapping = managementRequests.values.filter { !$0.identifiers.isDisjoint(with: deviceIDs) }
            // Work on another device does not stop this one, unlike work that concerns every device.
            if overlapping.isEmpty {
                guard globalOperation == nil, !deviceIDs.contains(where: { activeByDevice[$0] != nil }) else { return false }
                return !pending.contains { operation in
                    guard let identifier = operation.deviceID else { return true }
                    return deviceIDs.contains(identifier)
                }
            }
            guard action == .forceShutdown, overlapping.count == 1, let shutdown = overlapping.first,
                  shutdown.action == DeviceManagementAction.shutdown, deviceIDs.isSubset(of: shutdown.identifiers) else { return false }
            return shutdown.identifiers.allSatisfy(\.isSimulator)
        }

        /// The earliest pending operation that nothing running or accepted before it holds.
        var nextAdmissibleIndex: Int? {
            for (index, operation) in pending.enumerated() {
                guard let device = operation.deviceID else { return activeByDevice.isEmpty ? index : nil }
                if activeByDevice[device] == nil { return index }
            }
            return nil
        }
    }
}
