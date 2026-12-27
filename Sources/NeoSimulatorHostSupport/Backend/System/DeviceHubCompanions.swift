import AppKit
import Darwin
import Foundation
import NeoSimulatorDeviceIO
import NeoSimulatorKit
import Synchronization

/// Keeps Xcode on its externally managed simulator route without launching another display host.
@MainActor
package final class DeviceHubCompanions {
    private struct Companion {
        let process: Process
        let termination: Task<Void, Never>
        var application: NSRunningApplication?
    }

    package typealias ObserveExit = @MainActor (pid_t, @escaping @MainActor () -> Void) -> () -> Void
    private let observeExit: ObserveExit
    private let runningDeviceHubs: @MainActor () -> [pid_t]
    private var deviceHubObservations: [String: (pid: pid_t, cancel: () -> Void)] = [:]
    package var onDeviceHubExit: ((URL) -> Void)?

    nonisolated private let owner = Mutex<RendererOwnerIdentity?>(nil)
    private var companions: [URL: Companion] = [:]
    private var launches: [URL: Task<Void, any Error>] = [:]
    private var workspaceObservers: [any NSObjectProtocol] = []
    private let rendererURL: URL
    private var requestObserver: (any NSObjectProtocol)?
    package var onOpenDeviceHub: ((URL, URL?) -> Void)?
    package var onError: ((any Error) -> Void)?

    package init(
        rendererApplicationURL: URL, observeExit: ObserveExit? = nil,
        runningDeviceHubs: (@MainActor () -> [pid_t])? = nil
    ) {
        rendererURL = rendererApplicationURL
        self.observeExit = observeExit ?? Self.observeProcessExit
        self.runningDeviceHubs =
            runningDeviceHubs ?? {
                NSRunningApplication.runningApplications(withBundleIdentifier: ToolConstants.deviceHubBundleIdentifier)
                    .filter { !$0.isTerminated && Self.companionOwner(processIdentifier: $0.processIdentifier) == nil }
                    .map(\.processIdentifier)
            }
    }

    /// The installation inspector supplies the resolved application URL.
    package func observeDeviceHub(processIdentifier: pid_t, xcodeURL xcode: URL) {
        let path = xcode.path
        deviceHubObservations.removeValue(forKey: path)?.cancel()
        let cancel = observeExit(processIdentifier) { [weak self] in
            guard let self, self.deviceHubObservations[path]?.pid == processIdentifier else { return }
            self.deviceHubObservations.removeValue(forKey: path)?.cancel()
            guard self.deviceHubObservations.isEmpty else { return }
            if let remaining = self.runningDeviceHubs().first(where: { $0 != processIdentifier }) {
                self.observeDeviceHub(processIdentifier: remaining, xcodeURL: xcode)
            } else {
                self.onDeviceHubExit?(xcode)
            }
        }
        deviceHubObservations[path] = (processIdentifier, cancel)
    }

    private static func observeProcessExit(of processIdentifier: pid_t, exited: @escaping @MainActor () -> Void) -> ()
        -> Void
    {
        let source = DispatchSource.makeProcessSource(identifier: processIdentifier, eventMask: .exit, queue: .main)
        source.setEventHandler { Task { @MainActor in exited() } }
        source.activate()
        return { source.cancel() }
    }

    nonisolated package func allows(processIdentifier: pid_t, bundleURL: URL?) -> Bool {
        guard bundleURL != nil, let owner = owner.withLock({ $0 }) else { return false }
        return Self.allows(processIdentifier: processIdentifier, owner: owner)
    }

    nonisolated package static func allows(processIdentifier: pid_t, owner: RendererOwnerIdentity) -> Bool {
        companionOwner(processIdentifier: processIdentifier) == owner
    }

    nonisolated private static func companionOwner(processIdentifier: pid_t) -> RendererOwnerIdentity? {
        guard let data = ProcessArguments.readRaw(processIdentifier: processIdentifier),
            let arguments = ProcessArguments(data: data)?.arguments,
            arguments.contains("--device-hub-proxy"),
            let pidIndex = arguments.firstIndex(of: "--owner-pid"), arguments.indices.contains(pidIndex + 1),
            let dateIndex = arguments.firstIndex(of: "--owner-launch-date"), arguments.indices.contains(dateIndex + 1),
            let pid = pid_t(arguments[pidIndex + 1]), pid > 0,
            let seconds = TimeInterval(arguments[dateIndex + 1]), seconds.isFinite
        else { return nil }
        return RendererOwnerIdentity(processIdentifier: pid, launchDate: Date(timeIntervalSinceReferenceDate: seconds))
    }

    package static func token(for owner: RendererOwnerIdentity) -> String {
        "\(owner.processIdentifier):\(owner.launchDate.timeIntervalSinceReferenceDate)"
    }

    package static let requestNotification = Notification.Name("dev.lynnswap.NeoSimulator.DeviceHubProxyRequest")

    package func start(xcodeURL: URL) async throws {
        let identity = try RendererOwnerIdentity.current()
        owner.withLock { $0 = identity }
        let wasEnabled = requestObserver != nil
        if !wasEnabled {
            requestObserver = DistributedNotificationCenter.default().addObserver(
                forName: Self.requestNotification, object: Self.token(for: identity), queue: .main
            ) { [weak self] notification in
                guard let pid = notification.userInfo?["pid"] as? String,
                    let pid = pid_t(pid), let action = notification.userInfo?["action"] as? String
                else { return }
                let request = (notification.userInfo?["url"] as? String).flatMap(URL.init(string:))
                MainActor.assumeIsolated {
                    guard let self, self.requestObserver != nil,
                        let xcodeURL = self.companions.first(where: { $0.value.process.processIdentifier == pid })?.key
                    else { return }
                    if action == "open-device-hub" { self.onOpenDeviceHub?(xcodeURL, request) }
                }
            }
        }
        let observer = requestObserver
        do { try await prepare(xcodeURL: xcodeURL) } catch let startupError {
            if !wasEnabled, requestObserver === observer {
                do { try await stop() } catch let cleanupError {
                    throw HostOperationError.temporary(
                        "device-hub-startup-cleanup",
                        "Could not prepare the display bridge (\(startupError.localizedDescription)) or release its processes (\(cleanupError.localizedDescription))."
                    )
                }
            }
            throw startupError
        }
        guard requestObserver === observer else { throw CancellationError() }
        if workspaceObservers.isEmpty {
            for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didActivateApplicationNotification] {
                workspaceObservers.append(
                    NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: .main) {
                        [weak self] notification in
                        guard
                            let application = notification.userInfo?[NSWorkspace.applicationUserInfoKey]
                                as? NSRunningApplication,
                            application.bundleIdentifier == ToolConstants.xcodeBundleIdentifier,
                            let url = application.bundleURL
                        else { return }
                        Task { @MainActor in await self?.prepareIfInstalled(xcodeURL: url) }
                    })
            }
        }
        for xcode in NSRunningApplication.runningApplications(withBundleIdentifier: ToolConstants.xcodeBundleIdentifier) {
            if let url = xcode.bundleURL, url.path != xcodeURL.path { await prepareIfInstalled(xcodeURL: url) }
            guard requestObserver === observer else { throw CancellationError() }
        }
    }

    package func stop() async throws {
        for observation in deviceHubObservations.values { observation.cancel() }
        deviceHubObservations = [:]
        try await releaseBridges()
    }

    /// Ends bridge ownership while continuing to observe Device Hub's normal UI.
    package func releaseBridges() async throws {
        for observer in workspaceObservers { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
        workspaceObservers = []
        if let requestObserver { DistributedNotificationCenter.default().removeObserver(requestObserver) }
        requestObserver = nil
        // Launch failures are delivered to their callers. Ending ownership only needs their cleanup to finish.
        for task in launches.values { _ = await task.result }
        var failure: (any Error)?
        for (xcodeURL, companion) in companions {
            do {
                try await terminate(companion, xcodeURL: xcodeURL)
                companions.removeValue(forKey: xcodeURL)
            } catch { if failure == nil { failure = error } }
        }
        if let failure { throw failure }
    }

    private func prepareIfInstalled(xcodeURL: URL) async {
        do { try await prepare(xcodeURL: xcodeURL, ifInstalled: true) }
        catch is CancellationError {}
        catch { onError?(error) }
    }

    private func prepare(xcodeURL: URL, ifInstalled: Bool = false) async throws {
        guard let observer = requestObserver else { throw CancellationError() }
        let location = try await performBlockingIO { () -> URL? in
            let xcode = WorkspaceClient.resolvedApplicationURL(xcodeURL)
            if ifInstalled {
                let hub = xcode.appendingPathComponent(ToolConstants.deviceHubPath, isDirectory: true)
                guard FileManager.default.fileExists(atPath: hub.path) else { return nil }
            }
            return xcode
        }
        // A handoff may have withdrawn this request while the directory was being resolved.
        guard requestObserver === observer else { throw CancellationError() }
        guard let xcode = location else { return }
        if let task = launches[xcode] { return try await task.value }
        if let companion = companions[xcode], companion.process.isRunning, companion.application != nil { return }

        let task = Task { [self] in
            defer { launches.removeValue(forKey: xcode) }
            if let previous = companions[xcode] {
                try await terminate(previous, xcodeURL: xcode)
                companions.removeValue(forKey: xcode)
            }
            try await launchBridge(for: xcode)
        }
        launches[xcode] = task
        try await task.value
    }

    private func launchBridge(for xcode: URL) async throws {
        let applicationURL = xcode.appendingPathComponent(ToolConstants.deviceHubPath, isDirectory: true)
        let executableURL = rendererURL.appendingPathComponent("Contents/MacOS/NeoSimulatorRenderer", isDirectory: false)
        do {
            let process = try await WorkspaceClient.withStartupResult { resultURL in
                let owner = try RendererOwnerIdentity.current()
                let (exits, exit) = AsyncStream<Process>.makeStream()
                let process = try await performBlockingIO {
                    try CodeSignatureValidator.live.validateAppleApplication(applicationURL, ToolConstants.deviceHubBundleIdentifier)
                    let process = Process()
                    process.executableURL = executableURL
                    process.arguments = WorkspaceClient.rendererLaunchArguments(
                        owner: owner, startupResultURL: resultURL, xcodeURL: xcode, deviceIdentifier: nil) + ["--device-hub-proxy"]
                    process.standardInput = FileHandle.nullDevice
                    process.standardOutput = FileHandle.nullDevice
                    process.standardError = FileHandle.standardError
                    process.terminationHandler = { process in
                        exit.yield(process)
                        exit.finish()
                    }
                    try process.run()
                    return process
                }
                // The child may have exited before run() returned. Use the same notification
                // for replacement and teardown instead of polling another thread's run loop.
                let termination = Task { [weak self] in
                    for await child in exits { await self?.bridgeExited(child, for: xcode) }
                }
                companions[xcode] = Companion(process: process, termination: termination)
                try await WorkspaceClient.waitForNeoHostStartup(
                    resultURL: resultURL, processIdentifier: process.processIdentifier, timeoutSeconds: 10,
                    isTerminated: { !process.isRunning })
                return process
            }
            guard let application = NSRunningApplication(processIdentifier: process.processIdentifier),
                application.bundleIdentifier == ToolConstants.deviceHubBundleIdentifier,
                let bundle = application.bundleURL, let executable = application.executableURL,
                try await performBlockingIO({
                    WorkspaceClient.resolvedApplicationURL(bundle) == applicationURL
                        && executable.standardizedFileURL == executableURL.standardizedFileURL
                }), process.isRunning, !application.isTerminated
            else {
                throw HostOperationError.configuration(
                    "device-hub-proxy-identity",
                    "The simulator display bridge did not register with LaunchServices.")
            }
            companions[xcode]?.application = application
        } catch {
            guard let companion = companions[xcode] else { throw error }
            try await WorkspaceClient.finishFailedNeoHostLaunch(error, processIdentifier: companion.process.processIdentifier) {
                try await self.terminate(companion, xcodeURL: xcode)
                self.companions.removeValue(forKey: xcode)
            }
        }
    }

    private func bridgeExited(_ process: Process, for xcode: URL) async {
        guard let companion = companions[xcode], companion.process === process else { return }
        companions.removeValue(forKey: xcode)
        guard requestObserver != nil, companion.application != nil, launches[xcode] == nil else { return }
        do { try await prepare(xcodeURL: xcode) }
        catch is CancellationError {}
        catch { onError?(error) }
    }

    private func terminate(_ companion: Companion, xcodeURL: URL) async throws {
        let process = companion.process
        if let application = companion.application {
            try await WorkspaceClient.terminateDeviceHubCompanion(
                application, at: xcodeURL.appendingPathComponent(ToolConstants.deviceHubPath, isDirectory: true))
        } else if process.isRunning, kill(process.processIdentifier, SIGKILL) != 0, errno != ESRCH {
            throw HostOperationError.io(
                "device-hub-proxy-stop",
                "Could not stop the simulator display bridge: \(String(cString: strerror(errno)))")
        }
        await companion.termination.value
    }

    isolated deinit {
        for observation in deviceHubObservations.values { observation.cancel() }
        for observer in workspaceObservers { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
        if let requestObserver { DistributedNotificationCenter.default().removeObserver(requestObserver) }
    }
}
