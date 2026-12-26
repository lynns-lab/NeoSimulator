import NeoSimulatorKit
import AppKit
import Darwin
import notify

package enum RendererRequest: Equatable {
    package static let notificationName = Notification.Name("dev.lynnswap.NeoSimulator.RendererRequest")

    case openDevice(SimulatorDeviceIdentifier)
    case quit(asks: Bool)
    case activate
    case showBrowser

    package typealias Batch = [Result<RendererRequest, any Error>]

    package static func requests(for urls: [URL]) -> Batch {
        urls.map { url in Result { try Self(url: url) } }
    }

    /// Distributed notifications can be dropped. Keep the last decision readable for the life of
    /// this request so the renderer can distinguish a lost reply from an open prompt.
    private enum QuitState: UInt64 {
        case asking = 1, accepted, cancelled

        static let reply = Notification.Name("dev.lynnswap.NeoSimulator.QuitDecision")
        static func name(_ id: UUID) -> String { "dev.lynnswap.NeoSimulator.Quit." + id.uuidString }
    }

    @MainActor final class PendingQuit {
        @MainActor private final class Reply {
            let id = UUID()
            private var token: Int32 = -1
            private let observer: NSObjectProtocol
            var timeout: Task<Void, Never>?

            init(owner: PendingQuit) {
                let status = notify_register_check(QuitState.name(id), &token)
                if status != NOTIFY_STATUS_OK {
                    token = -1
                    hostLog("Cannot recover a missed quit decision (notify status \(status)).")
                }
                observer = DistributedNotificationCenter.default().addObserver(
                    forName: QuitState.reply, object: id.uuidString, queue: .main
                ) { [weak owner, id] notification in
                    guard let accepted = notification.userInfo?["accepted"] as? Bool else { return }
                    MainActor.assumeIsolated { owner?.finish(id, accepted: accepted) }
                }
            }

            isolated deinit {
                timeout?.cancel()
                DistributedNotificationCenter.default().removeObserver(observer)
                if token >= 0 { notify_cancel(token) }
            }

            var state: QuitState? {
                var value: UInt64 = 0
                guard token >= 0, notify_get_state(token, &value) == NOTIFY_STATUS_OK else { return nil }
                return QuitState(rawValue: value)
            }
        }

        private var replies: [UUID: Reply] = [:]
        private var pending: Batch = []
        private var resume: (@MainActor (Batch) -> Void)?

        func enqueueIfWaiting(_ request: Batch.Element) -> Bool {
            guard !replies.isEmpty else { return false }
            // An unconditional quit can dismiss the manager's prompt. Track both until one is accepted.
            if case .success(.quit(asks: false)) = request { return false }
            pending.append(request)
            return true
        }

        func hold(_ requests: Batch, appendingTo url: inout URL, resume: @escaping @MainActor (Batch) -> Void) -> UUID {
            let reply = Reply(owner: self)
            replies[reply.id] = reply
            pending += requests
            self.resume = resume
            url.append(queryItems: [URLQueryItem(name: "request", value: reply.id.uuidString)])
            return reply.id
        }

        func waitForReply(to id: UUID, limit: Duration) {
            replies[id]?.timeout = Task { [weak self] in
                var delay = limit
                while true {
                    do { try await Task.sleep(for: delay) } catch { return }
                    guard let reply = self?.replies[id] else { return }
                    switch reply.state {
                    case .asking:
                        delay = max(limit, .seconds(1))
                        continue
                    case .accepted: self?.finish(id, accepted: true)
                    case .cancelled: self?.finish(id, accepted: false)
                    case nil:
                        hostLog("The manager did not answer the quit request in time.")
                        self?.finish(id, accepted: false)
                    }
                    return
                }
            }
        }

        func finish(_ id: UUID, accepted: Bool) {
            guard replies.removeValue(forKey: id) != nil else { return }
            if accepted { replies.removeAll() }
            guard replies.isEmpty else { return }
            let requests = pending
            pending = []
            let completion = resume
            resume = nil
            if !accepted, !requests.isEmpty { completion?(requests) }
        }
    }

    @MainActor package static func answerQuitPrompt(_ query: [URLQueryItem], decide: () -> Bool) {
        guard let key = query.first(where: { $0.name == "request" })?.value, let id = UUID(uuidString: key) else {
            _ = decide()
            return
        }
        let name = QuitState.name(id)
        var token: Int32 = -1
        let registration = notify_register_check(name, &token)
        func record(_ state: QuitState) {
            guard registration == NOTIFY_STATUS_OK else { return }
            let status = notify_set_state(token, state.rawValue)
            if status != NOTIFY_STATUS_OK { hostLog("Could not record the quit decision (notify status \(status)).") }
        }
        if registration != NOTIFY_STATUS_OK { hostLog("Could not track the quit prompt (notify status \(registration)).") }
        record(.asking)
        let accepted = decide()
        record(accepted ? .accepted : .cancelled)
        if registration == NOTIFY_STATUS_OK { notify_cancel(token) }
        DistributedNotificationCenter.default().postNotificationName(
            QuitState.reply, object: id.uuidString, userInfo: ["accepted": accepted], deliverImmediately: true)
    }

    /// A managed renderer activates its own windows but the manager opens devices and asks whether to quit.
    func managerURL(headless: Bool, hasWindows: Bool) -> URL? {
        switch self {
        case .openDevice(let identifier):
            Self.managerURL(command: "open-device", queryItems: identifier.queryItems)
        case .quit(let asks):
            Self.managerURL(command: "quit", queryItems: asks ? [URLQueryItem(name: "ask", value: "true")] : [])
        case .activate where hasWindows: nil
        case .activate, .showBrowser: headless ? nil : Self.managerURL(command: "devices")
        }
    }

    static func managerURL(command: String, queryItems: [URLQueryItem] = []) -> URL? {
        var components = URLComponents()
        components.scheme = "neosimulator"
        components.host = command
        components.queryItems = queryItems.isEmpty ? nil : queryItems
        return components.url
    }

    package init(url: URL) throws {
        guard url.scheme == "neosimulator-renderer", let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            throw SimulatorError.invalidArguments("Unsupported renderer URL: \(url.absoluteString)")
        }
        switch components.host {
        case "activate": self = .activate
        case "show-browser": self = .showBrowser
        case "open-device":
            guard let value = components.queryItems?.first(where: { $0.name == "udid" })?.value,
                  let identifier = UUID(uuidString: value) else {
                throw SimulatorError.invalidArguments("The renderer URL requires a device UDID.")
            }
            self = .openDevice(SimulatorDeviceIdentifier(identifier.uuidString, deviceSetPath: components.queryItems?.first(where: { $0.name == "deviceSetPath" })?.value))
        case "quit":
            self = .quit(asks: components.queryItems?.first(where: { $0.name == "ask" })?.value == "true")
        default:
            throw SimulatorError.invalidArguments("Unsupported renderer URL: \(url.absoluteString)")
        }
    }
}
