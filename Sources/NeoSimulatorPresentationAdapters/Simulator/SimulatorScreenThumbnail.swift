import ABIBridge
import AppKit
import CoreImage
import CoreVideo
import IOSurface
import NeoSimulatorDeviceIO
import NeoSimulatorKit
import NeoSimulatorNative
import VideoToolbox

/// A screen buffer shared with Core Animation; retaining it does not freeze its pixels.
package struct DeviceThumbnailFrame: Equatable {
    package let surface: IOSurface
    package let rotation: CGFloat
    package let chrome: DeviceThumbnailChrome?
    private let seed: UInt32
    package var size: CGSize { CGSize(width: surface.width, height: surface.height) }

    package init(surface: IOSurface, rotation: CGFloat = 0, chrome: DeviceThumbnailChrome? = nil) {
        self.surface = surface
        self.rotation = rotation
        self.chrome = chrome
        seed = IOSurfaceGetSeed(surface)
    }

    package static func == (lhs: Self, rhs: Self) -> Bool {
        IOSurfaceGetID(lhs.surface) == IOSurfaceGetID(rhs.surface) && lhs.seed == rhs.seed
            && lhs.rotation == rhs.rotation && lhs.chrome === rhs.chrome
    }

    /// Freezes a small copy when a thumbnail stops receiving frames. Never copies a full-resolution screenshot.
    package func snapshot() async throws -> CGImage {
        let surface = surface, rotation = rotation, chrome = chrome
        return try await performBlockingIO {
            let size = chrome?.size ?? CGSize(width: surface.width, height: surface.height)
            let scale = 96 / max(size.width, size.height)
            let factor = chrome == nil ? min(1, scale) : scale
            let rect = CGRect(origin: .zero, size: size)
            let bounds = CGRect(x: 0, y: 0, width: min(96, ceil(size.width * factor)),
                                height: min(96, ceil(size.height * factor)))
                .applying(CGAffineTransform(rotationAngle: rotation))
            guard let context = CGContext(data: nil, width: Int(bounds.width.rounded()), height: Int(bounds.height.rounded()),
                bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue) else {
                throw SimulatorError.unavailable("Could not preserve the device thumbnail.")
            }
            context.translateBy(x: -bounds.minX, y: -bounds.minY)
            context.rotate(by: rotation)
            context.scaleBy(x: factor, y: factor)
            if let chrome {
                context.draw(chrome.image, in: rect)
                if let mask = chrome.mask { context.clip(to: chrome.displayRect, mask: mask) }
                else { context.addPath(CGPath(roundedRect: chrome.displayRect, cornerWidth: chrome.cornerRadius,
                                              cornerHeight: chrome.cornerRadius, transform: nil)); context.clip() }
            }
            guard let screen = Self.screenImage(surface) else {
                throw SimulatorError.unavailable("Could not preserve the device thumbnail.")
            }
            context.interpolationQuality = .medium
            context.draw(screen, in: chrome?.displayRect ?? rect)
            guard let result = context.makeImage() else {
                throw SimulatorError.unavailable("Could not preserve the device thumbnail.")
            }
            return result
        }
    }

    private static func screenImage(_ surface: IOSurface) -> CGImage? {
        // Other formats, including integer RGBA16, can require a full-size conversion when Quartz draws them.
        let format = IOSurfaceGetPixelFormat(surface)
        switch format {
        case kCVPixelFormatType_32BGRA, kCVPixelFormatType_32ARGB, kCVPixelFormatType_64RGBAHalf:
            let attributes = CVPixelBufferCreationAttributes(pixelFormatType: .init(rawValue: format),
                size: .init(width: surface.width, height: surface.height))
            if let buffer = try? CVMutablePixelBuffer(unsafeBacking: surface, matching: attributes) {
                var image: CGImage?
                let status = buffer.withUnsafeBuffer { VTCreateCGImageFromCVPixelBuffer($0, options: nil, imageOut: &image) }
                if status == noErr, let image { return image }
            }
        default: break
        }
        let image = CIImage(ioSurface: surface)
        let scale = min(1, 96 / max(image.extent.width, image.extent.height))
        let reduced = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        return ThumbnailImageContext.shared.createCGImage(reduced, from: reduced.extent)
    }
}

private enum ThumbnailImageContext {
    static let shared = CIContext(options: [.cacheIntermediates: false])
}

@MainActor
package protocol DeviceThumbnailSource: AnyObject {
    func stop()
}

/// Receives existing screen buffers without opening another live display or input service.
@MainActor
package final class SimulatorScreenThumbnail: DeviceThumbnailSource {
    private struct Screen {
        let object: AnyObject
        let registration: NativeSwiftValue
        let chrome: DeviceThumbnailChromeRenderer.Draw?
    }

    enum PanelSelection: Equatable {
        case simulatorKit, waitingForDisplayInfo, active(UInt32)

        static func builtInDisplay(in states: [CoreDeviceDisplayGeometry.DisplayState]) -> Self {
            let panels = states.filter(\.isBuiltIn)
            guard let index = CoreDeviceDisplayGeometry.DisplayState.shownIndex(among: panels) else { return .simulatorKit }
            return .active(panels[index].identifier)
        }

        // While the active panel is unknown or still registering, keep the previous thumbnail.
        func candidates(_ identifiers: some Collection<UInt32>, reporting: UInt32?) -> [UInt32]? {
            switch self {
            case .waitingForDisplayInfo: return nil
            case .active(let identifier): return identifiers.contains(identifier) ? [identifier] : nil
            case .simulatorKit:
                guard !identifiers.isEmpty else { return nil }
                return identifiers.sorted {
                    if $1 == reporting { return false }
                    if $0 == reporting { return true }
                    return $0 < $1
                }
            }
        }
    }

    private let runtime: SimulatorPresentationRuntime
    private var lease: SimulatorDeviceLease?
    private let bindings: Bindings
    private let chromeRenderer: DeviceThumbnailChromeRenderer
    private var adapter: AnyObject?
    private var panelChanges: Task<Void, Never>?
    private var selection = PanelSelection.simulatorKit
    private var reportingScreen: UInt32?
    private let screenCornerRadius: CGFloat
    private var adapterRegistration: AnyObject?
    private var screens: [UInt32: Screen] = [:]
    private let changes = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    private let frames = AsyncStream<UInt32>.makeStream(bufferingPolicy: .bufferingNewest(1))
    private var screenUpdates: Task<Void, Never>?
    private var frameUpdates: Task<Void, Never>?
    private var onFrame: ((DeviceThumbnailFrame?) -> Void)?
    private var onFailure: ((any Error) -> Void)?

    /// Where SimulatorKit reports to the handlers, which only pass the reports on. A screen waits for this queue while
    /// it reports a frame or a disconnection, and on the main thread a `SimDisplayView` waits for that screen's queue.
    private static let reports = DispatchQueue(label: "dev.lynnswap.NeoSimulator.thumbnail-reports")

    package static func connect(device: SimulatorHostDevice, chromeRenderer: DeviceThumbnailChromeRenderer,
                                onFrame: @escaping (DeviceThumbnailFrame?) -> Void,
                                onFailure: @escaping (any Error) -> Void) async throws -> any DeviceThumbnailSource {
        let xcodeURL: URL
        if let owner = device.ownerXcodeURL ?? device.catalogXcodeURL { xcodeURL = owner }
        else { xcodeURL = try await CoreDeviceRuntime.uiXcodeURL() }
        let runtime = try await SimulatorPresentationRuntime.load(xcodeURL: xcodeURL)
        let set = try await SimulatorDeviceSet.load(xcodeURL: xcodeURL, location: device.address.location)
        guard let lease = try await set.leaseClient(withIdentifier: device.identifier) else {
            throw SimulatorError.unavailable("The simulator is no longer available.")
        }
        let client = lease.device
        try await runtime.display.screenAdapter.prepare(for: client.handle.object)
        let adapter = try await waitForAdapter(read: {
            try runtime.display.screenAdapter.adapter(of: client.handle.object)
        })
        let bindings = try await Bindings()
        try Task.checkCancellation()
        let thumbnail = SimulatorScreenThumbnail(runtime: runtime, lease: lease, adapter: adapter, bindings: bindings,
                                                 chromeRenderer: chromeRenderer, onFrame: onFrame, onFailure: onFailure)
        try await thumbnail.start()
        return thumbnail
    }

    /// CoreSimulator can publish Booted before its I/O adapter, just as for a full screen connection.
    package static func waitForAdapter(read: () throws -> AnyObject?,
                                      wait: () async throws -> Void = { try await Task.sleep(for: .milliseconds(250)) }) async throws -> AnyObject {
        for _ in 0..<40 {
            try Task.checkCancellation()
            if let adapter = try read() { return adapter }
            try await wait()
        }
        throw SimulatorError.unavailable("The simulator's screen adapter is not ready.")
    }

    private init(runtime: SimulatorPresentationRuntime, lease: SimulatorDeviceLease, adapter: AnyObject, bindings: Bindings,
                 chromeRenderer: DeviceThumbnailChromeRenderer,
                 onFrame: @escaping (DeviceThumbnailFrame?) -> Void, onFailure: @escaping (any Error) -> Void) {
        self.runtime = runtime
        self.lease = lease
        screenCornerRadius = lease.device.screenCornerRadius
        self.adapter = adapter
        self.bindings = bindings
        self.chromeRenderer = chromeRenderer
        self.onFrame = onFrame
        self.onFailure = onFailure
    }

    private func start() async throws {
        guard let adapter, let lease else { throw CancellationError() }
        let (events, notify) = changes
        let handler = try SimulatorDisplayInterface.AdapterEventHandler { _ in notify.yield() }
        adapterRegistration = try await runtime.display.registerEvents(
            of: adapter, queue: Self.reports, on: lease.device.screenChannel, handler: handler)
        try await refreshScreens()
        try publishFrame()
        // A burst of frames must neither displace a connection event nor delay a panel switch.
        screenUpdates = Task(priority: .utility) { [weak self] in
            for await _ in events {
                guard !Task.isCancelled else { return }
                do {
                    try await self?.refreshScreens()
                    try self?.publishFrame()
                } catch is CancellationError { return }
                catch { self?.onFailure?(error); self?.stop(); return }
            }
        }
        let stream = frames.stream
        frameUpdates = Task(priority: .utility) { [weak self] in
            for await identifier in stream {
                guard !Task.isCancelled else { return }
                do {
                    self?.reportingScreen = identifier
                    try self?.publishFrame()
                    try await Task.sleep(for: .milliseconds(200))
                } catch is CancellationError { return }
                catch { self?.onFailure?(error); self?.stop(); return }
            }
        }
    }

    isolated deinit { stop() }

    package func stop() {
        screenUpdates?.cancel()
        screenUpdates = nil
        frameUpdates?.cancel()
        frameUpdates = nil
        changes.continuation.finish()
        frames.continuation.finish()
        screens.removeAll()
        adapterRegistration = nil
        adapter = nil
        panelChanges?.cancel()
        panelChanges = nil
        lease = nil
        onFrame = nil
        onFailure = nil
    }

    static func isDeviceScreen(type: UInt64, isDefault: @autoclosure () throws -> Bool) rethrows -> Bool {
        try type == 0 || (type == SimulatorDisplayInterface.externalScreenType && isDefault())
    }

    private func refreshScreens() async throws {
        guard let adapter, let device = lease?.device else { return }
        let channel = device.screenChannel
        let values = try unsafe runtime.display.adapterScreens.unsafeInvoke(on: adapter)
        let hadScreens = !screens.isEmpty
        screens = screens.filter { values[$0.key] != nil }
        if let reportingScreen, values[reportingScreen] == nil { self.reportingScreen = nil }
        for (identifier, value) in values where screens[identifier] == nil {
            let screen = try value.withCopy { $0 as AnyObject }
            let properties = try unsafe runtime.display.screenProperties.unsafeInvoke(on: screen)
            let type = try runtime.display.screenMessages.send("screenType", to: properties, as: UInt64.self)
            guard try Self.isDeviceScreen(type: type, isDefault: runtime.display.isDefaultScreen(screen)) else { continue }
            let continuation = frames.continuation
            let handler = try SimulatorDisplayInterface.ScreenEventHandler { _, _ in continuation.yield(identifier) }
            let registration = try await runtime.display.registerEvents(
                of: screen, types: bindings.events, queue: Self.reports, on: channel, handler: handler)
            // Stopping meanwhile ends what this registered.
            guard self.adapter != nil else { return }
            let messages = runtime.display.screenMessages
            let chromeID = try messages.send("chromeIdentifier", to: properties, as: String?.self) ?? device.chromeIdentifier
            let chrome: DeviceThumbnailChromeRenderer.Draw?
            if let chromeID {
                let mask = try messages.send("maskPDF", to: properties, as: NSURL?.self) as URL?
                let deviceMask = chromeID == device.chromeIdentifier ? device.record.framebufferMaskURL : nil
                chrome = try await chromeRenderer.prepare(identifier: chromeID,
                    maskURL: mask ?? deviceMask, context: device.serviceContext)
            } else { chrome = nil }
            guard self.adapter != nil else { return }
            screens[identifier] = Screen(object: screen, registration: registration, chrome: chrome)
        }
        // An initially empty adapter is still registering. Losing the last screen ends the live frame.
        if hadScreens && screens.isEmpty {
            onFrame?(nil)
            return
        }
        // The cover can register before the inner screen. Keep following through those partial lists.
        // CoreDevice's UDIDs refer only to the default device set.
        if panelChanges == nil, device.deviceSetPath == nil,
           device.deviceTypeIdentifier == NativeInputPlan.duoDeviceType || screens.count > 1 {
            startFollowingPanels(of: device.identifier)
        }
    }

    private func startFollowingPanels(of identifier: String) {
        let source = CoreDeviceSimulatorRecordSource(simulatorUDID: identifier)
        selection = .waitingForDisplayInfo
        panelChanges = Task { [weak self] in
            var bindings: CoreDeviceDisplayGeometry.PanelBindings?
            await Self.followPanels(source: source, snapshot: { remote in
                let panels: CoreDeviceDisplayGeometry.PanelBindings
                if let bindings {
                    panels = bindings
                } else {
                    panels = try await remote.runtime.prepare { runtime in
                        try await CoreDeviceDisplayGeometry.PanelBindings(runtime: runtime)
                    }
                    bindings = panels
                }
                // Simulator records publish displayInfo as the guest boots and when it folds.
                guard let info = try panels.currentInfo(of: remote) else { return nil }
                let displays = try unsafe panels.displays.unsafeInvoke(on: info)
                return .builtInDisplay(in: try panels.states(of: displays))
            }, select: { self?.select($0) })
        }
    }

    private func select(_ panel: PanelSelection) {
        guard !Task.isCancelled, panel != selection else { return }
        selection = panel
        changes.continuation.yield()
    }

    // Both of a Duo's built-in screens can stay powered and send events while one displays black.
    static func followPanels<Source: CoreDeviceRecordSource>(
        source: Source, snapshot: @escaping @MainActor (Source.Record) async throws -> PanelSelection?,
        select: @escaping @MainActor (PanelSelection) -> Void,
        waitToRetry: @MainActor (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) async {
        let discovery = CoreDeviceRecordDiscovery(source: source)
        var retrySeconds = 1
        while !Task.isCancelled {
            do {
                try await discovery.followConnected(reportingUnavailableAfter: .seconds(1), snapshot: snapshot) {
                    select($0 ?? .simulatorKit)
                }
            } catch {
                guard !Task.isCancelled else { return }
                // Keep SimulatorKit running while CoreDevice restores its notification streams.
                select(.simulatorKit)
                hostLog("Could not observe the simulator's active display: \(error.localizedDescription)")
                do { try await waitToRetry(.seconds(retrySeconds)) } catch { return }
                retrySeconds = min(30, retrySeconds * 2)
            }
        }
    }

    private func publishFrame() throws {
        // A delayed CoreDevice response can switch to SimulatorKit between frame reports.
        guard let candidates = selection.candidates(screens.keys, reporting: reportingScreen) else { return }
        for identifier in candidates {
            guard let screen = screens[identifier] else { continue }
            let properties = try unsafe runtime.display.screenProperties.unsafeInvoke(on: screen.object)
            let messages = runtime.display.screenMessages
            guard try messages.send("powerState", to: properties, as: Int32.self) == 1,
                  let surface = try unsafe bindings.masked.unsafeInvoke(on: screen.object)
                    ?? bindings.unmasked.unsafeInvoke(on: screen.object) else { continue }
            let orientation = try messages.send("uiOrientation", to: properties, as: UInt32.self)
            let angle = SimScreenUIOrientation.displayAngle(orientation) * .pi / 180
            let scale = try unsafe runtime.display.screenScale.unsafeInvoke(on: screen.object)
            let size = CGSize(width: CGFloat(surface.width) / scale, height: CGFloat(surface.height) / scale)
            let chrome = try screen.chrome?(size, screenCornerRadius)
            onFrame?(DeviceThumbnailFrame(surface: surface, rotation: angle, chrome: chrome))
            return
        }
        onFrame?(nil)
    }

    private struct Bindings {
        let events: NativeSwiftValue
        let masked: NativeSwiftMethod<() -> IOSurface?>
        let unmasked: NativeSwiftMethod<() -> IOSurface?>

        init() async throws {
            let runtime = ABIRuntime.shared
            let screen = try await runtime.resolve(.swift(.type("SimulatorKit.SimDeviceScreen")))
            masked = try await screen.resolve(.swift(.getter("maskedSurface", as: (() -> IOSurface?).self)))
            unmasked = try await screen.resolve(.swift(.getter("unmaskedSurface", as: (() -> IOSurface?).self)))
            let types = try await runtime.resolve(.swift(.type("SimulatorKit.SimDeviceScreen.ScreenEventTypes")))
            events = try await unsafe types.resolve(.swift(.staticGetter("all", as: (() -> NativeSwiftValue).self,
                valueABIs: [types: try .opaque(named: types.name)]))).unsafeInvoke()
        }
    }
}
