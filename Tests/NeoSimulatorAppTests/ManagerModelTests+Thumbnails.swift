import AppKit
import CoreVideo
import Foundation
@testable import NeoSimulatorApp
@testable import NeoSimulatorDeviceIO
@testable import NeoSimulatorHostSupport
@testable import NeoSimulatorKit
@testable import NeoSimulatorPresentationAdapters
@testable import NeoSimulatorService
import Observation
import SwiftUI
import Synchronization
import Testing
import IOSurface
@testable import NeoSimulatorManager
@testable import NeoSimulatorCompactWindow
@testable import NeoSimulatorDeviceScreens
@testable import NeoSimulatorInspector
@testable import NeoSimulatorDeviceDisplay
@testable import NeoSimulatorSidebar

extension ManagerModelTests {
    @Test func aThumbnailWaitsForTheBootedSimulatorsScreenAdapter() async throws {
        let adapter = NSObject()
        var reads = 0
        var waits = 0
        let connected = try await SimulatorScreenThumbnail.waitForAdapter(read: {
            reads += 1
            return reads < 3 ? nil : adapter
        }, wait: { waits += 1 })
        #expect(connected === adapter)
        #expect(waits == 2)
        await #expect(throws: CancellationError.self) {
            _ = try await SimulatorScreenThumbnail.waitForAdapter(read: { nil }, wait: { throw CancellationError() })
        }
    }

    @Test func thumbnailsShowTVOutOnlyWhenItIsTheDevicesOwnScreen() {
        let tvOut = SimulatorDisplayInterface.externalScreenType
        #expect(SimulatorScreenThumbnail.isDeviceScreen(type: tvOut, isDefault: true))
        #expect(!SimulatorScreenThumbnail.isDeviceScreen(type: tvOut, isDefault: false))
        #expect(SimulatorScreenThumbnail.isDeviceScreen(type: 0, isDefault: false))
        #expect(!SimulatorScreenThumbnail.isDeviceScreen(type: 2, isDefault: true))
        #expect(!SimulatorScreenThumbnail.isDeviceScreen(type: 4, isDefault: true))
    }

    @Test func aThumbnailKeepsTheActivePanelWhenTheOtherPanelReportsAFrame() {
        typealias Panel = SimulatorScreenThumbnail.PanelSelection
        typealias Display = CoreDeviceDisplayGeometry.DisplayState
        let cover = Display(identifier: 1, isBuiltIn: true, isActive: false, isExternal: false, isPrimary: true)
        let inner = Display(identifier: 3, isBuiltIn: true, isActive: true, isExternal: false, isPrimary: false)
        let stream = Display(identifier: 5, isBuiltIn: false, isActive: true, isExternal: false, isPrimary: false)
        let panel = Panel.builtInDisplay(in: [stream, cover, inner])
        let ids: [UInt32] = [cover.identifier, inner.identifier]
        #expect(panel.candidates([cover.identifier], reporting: cover.identifier) == nil)
        #expect(panel.candidates(ids, reporting: nil) == [inner.identifier])
        #expect(panel.candidates(ids, reporting: cover.identifier) == [inner.identifier])
        #expect(Panel.waitingForDisplayInfo.candidates(ids, reporting: cover.identifier) == nil)
        #expect(Panel.simulatorKit.candidates([], reporting: nil) == nil)
        #expect(Panel.simulatorKit.candidates([cover.identifier], reporting: nil) == [cover.identifier])
        #expect(Panel.simulatorKit.candidates(ids, reporting: inner.identifier) == [inner.identifier, cover.identifier])
    }

    @Test func aVisibleThumbnailFollowsCoreDeviceAfterDiscoveryAndStreamFailures() async throws {
        typealias Panel = SimulatorScreenThumbnail.PanelSelection
        let source = SimulatorHostTests.RecordSourceFixture()
        let cover = SimulatorHostTests.RecordFixture()
        let inner = SimulatorHostTests.RecordFixture()
        inner.connected = true
        cover.connected = true
        source.current = cover
        let failure = DeviceIOError.temporary("fixture", "CoreDevice interrupted the connection.")
        source.readFailure = failure
        var retries: [Duration] = []
        var displays: [Panel] = []
        let observation = Task {
            await SimulatorScreenThumbnail.followPanels(source: source, snapshot: { record in
                record === cover ? .active(1) : .active(3)
            }, select: { displays.append($0) }, waitToRetry: { duration in
                retries.append(duration)
                source.readFailure = nil
                await Task.yield()
            })
        }
        defer { observation.cancel() }
        try await wait { displays.last == .active(1) && source.followers(of: cover) == 1 }
        #expect(displays.first == .simulatorKit)
        try await source.changeList(to: inner)
        try await wait { displays.last == .active(3) && source.followers(of: inner) == 1 }
        source.endStreams(throwing: failure)
        source.current = cover
        try await wait { displays.last == .active(1) && source.followers(of: cover) == 1 }
        #expect(retries.count == 2)
        observation.cancel()
        await observation.value
        try await wait { source.followers == 0 }
        #expect(retries.count == 2)
    }

    @Test func aThumbnailCanUseSimulatorKitAndStopWhileCoreDeviceIsStalled() async throws {
        typealias Panel = SimulatorScreenThumbnail.PanelSelection
        let source = SimulatorHostTests.RecordSourceFixture()
        let record = SimulatorHostTests.RecordFixture()
        let held = SimulatorHostTests.HeldCalls<Bool>()
        record.heldConnection = held
        record.connected = true
        source.current = record
        var displays: [Panel] = []
        let observation = Task {
            await SimulatorScreenThumbnail.followPanels(source: source, snapshot: { _ in .active(3) },
                                                         select: { displays.append($0) })
        }
        defer { observation.cancel(); held.finish(.failure(CancellationError())) }
        try await wait { held.isHolding && source.followers(of: record) == 1 }
        try await wait { displays.last == .simulatorKit }
        record.heldConnection = nil
        held.finish(.success(true))
        try await wait { displays.last == .active(3) }
        record.heldConnection = held
        source.change(of: record)
        try await wait { held.isHolding }
        observation.cancel()
        try await wait { source.followers == 0 }
        held.finish(.success(false))
        await observation.value
        #expect(displays.last == .active(3))
    }

    @Test func aReplacementPanelDoesNotWaitForThePreviousRecordToAnswer() async throws {
        typealias Panel = SimulatorScreenThumbnail.PanelSelection
        let source = SimulatorHostTests.RecordSourceFixture()
        let previous = SimulatorHostTests.RecordFixture()
        let current = SimulatorHostTests.RecordFixture()
        previous.connected = true
        current.connected = true
        source.current = previous
        let held = SimulatorHostTests.HeldCalls<Bool>()
        var displays: [Panel] = []
        let observation = Task {
            await SimulatorScreenThumbnail.followPanels(source: source, snapshot: { record in
                record === previous ? .active(1) : .active(3)
            }, select: { displays.append($0) })
        }
        defer { observation.cancel(); held.finish(.failure(CancellationError())) }
        try await wait { displays.last == .active(1) && source.followers(of: previous) == 1 }
        previous.heldConnection = held
        source.change(of: previous)
        try await wait { held.isHolding }
        try await source.changeList(to: current)
        try await wait { displays.last == .active(3) && source.followers(of: current) == 1 }
        held.finish(.success(true))
        await Task.yield()
        #expect(displays.last == .active(3))
    }

    @Test func aThumbnailFollowsDisplayInfoAsItAppearsAndDisappearsOnTheSameRecord() async throws {
        typealias Panel = SimulatorScreenThumbnail.PanelSelection
        let source = SimulatorHostTests.RecordSourceFixture()
        let record = SimulatorHostTests.RecordFixture()
        record.connected = true
        source.current = record
        let held = SimulatorHostTests.HeldCalls<Bool>()
        var current: Panel?
        var displays: [Panel] = []
        let observation = Task {
            await SimulatorScreenThumbnail.followPanels(source: source, snapshot: { _ in current },
                                                         select: { displays.append($0) })
        }
        defer { observation.cancel(); held.finish(.failure(CancellationError())) }
        try await wait { source.followers(of: record) == 1 && displays.last == .simulatorKit }
        current = .active(1)
        source.change(of: record)
        try await wait { displays.last == .active(1) }
        record.heldConnection = held
        source.change(of: record)
        try await wait { held.isHolding }
        for _ in 0..<15 {
            source.change(of: record)
            await Task.yield()
        }
        #expect(held.calls == 1)
        current = .active(3)
        held.finish(.success(true))
        // Further notifications must not starve a valid snapshot while the next check is suspended.
        try await wait { held.isHolding }
        #expect(displays.last == .active(3))
        record.heldConnection = nil
        current = nil
        held.finish(.success(true))
        try await wait { displays.last == .simulatorKit }
        current = .active(1)
        source.change(of: record)
        try await wait { displays.last == .active(1) }
    }

    @Test func thumbnailsReleaseLiveSurfacesAndKeepOnlyFrozenImagesOffscreen() async throws {
        let device = SimulatorHostDevice(identifier: "thumbnail", name: "Phone", descriptiveName: "Phone",
            runtimeIdentifier: "runtime", runtimeName: "iOS", productFamily: "iPhone", state: .booted)
        let identifier = device.inventoryID
        let inventory = [identifier: InventoryDevice.simulator(device)]
        let source = ThumbnailTestSource()
        var receive: ((DeviceThumbnailFrame?) -> Void)?
        var artwork: DeviceThumbnailChromeRenderer?
        let store = DeviceThumbnailStore { _, renderer, frame, _ in
            artwork = renderer
            receive = frame
            return source
        }
        store.update(visible: [identifier], inventory: inventory)
        try await wait { receive != nil }
        let firstBoot = try #require(artwork)
        let surface = try #require(IOSurface(properties: [.width: 128, .height: 256, .bytesPerElement: 4,
                                                          .pixelFormat: 0x42475241]))
        receive?(DeviceThumbnailFrame(surface: surface))
        #expect(store.frame(for: identifier)?.surface === surface)
        let previous = try #require(receive)
        store.update(visible: [], inventory: inventory)
        #expect(source.stops == 1)
        #expect(store.frame(for: identifier) == nil)
        // The row can come back while its snapshot is still being drawn.
        receive = nil
        store.update(visible: [identifier], inventory: inventory)
        try await wait { receive != nil && store.image(for: identifier) != nil }
        #expect(artwork === firstBoot)
        let image = try #require(store.image(for: identifier))
        #expect(image.width == 48 && image.height == 96)
        // A queued callback from the stopped subscription cannot replace the frozen image.
        previous(DeviceThumbnailFrame(surface: surface))
        #expect(store.frame(for: identifier) == nil)
        #expect(store.image(for: identifier) === image)
        receive?(DeviceThumbnailFrame(surface: surface))
        #expect(store.frame(for: identifier)?.surface === surface)
        #expect(store.image(for: identifier) == nil)
        store.update(visible: [], inventory: inventory)
        store.update(visible: [identifier], inventory: inventory)
        store.update(visible: [], inventory: inventory)
        try await wait { store.image(for: identifier) != nil }
        let restarted = device.inventoryCopy(ownerXcodeURL: nil, lastBootDate: .now)
        store.update(visible: [identifier], inventory: [identifier: .simulator(restarted)])
        try await wait { artwork !== firstBoot }
        #expect(store.image(for: identifier) == nil)
        store.update(visible: [], inventory: [:])
        #expect(store.image(for: identifier) == nil)
    }

    @Test func visibleThumbnailsRecoverFromConnectionAndStreamFailures() async throws {
        let device = SimulatorHostDevice(identifier: "thumbnail-retry", name: "Phone", descriptiveName: "Phone",
            runtimeIdentifier: "runtime", runtimeName: "iOS", productFamily: "iPhone", state: .booted)
        let identifier = device.inventoryID
        let inventory = [identifier: InventoryDevice.simulator(device)]
        var attempts = 0
        var sources: [Int: ThumbnailTestSource] = [:]
        var receive: [Int: (DeviceThumbnailFrame?) -> Void] = [:]
        var fail: [Int: (any Error) -> Void] = [:]
        let store = DeviceThumbnailStore(connect: { _, _, frame, failure in
            attempts += 1
            if attempts == 1 { throw SimulatorError.unavailable("Screen is still starting") }
            let source = ThumbnailTestSource()
            sources[attempts] = source
            receive[attempts] = frame
            fail[attempts] = failure
            return source
        }, waitToRetry: { _ in await Task.yield() })
        store.update(visible: [identifier], inventory: inventory)
        try await wait { sources[2] != nil }
        fail[2]?(SimulatorError.unavailable("Screen connection ended"))
        try await wait { sources[3] != nil }
        #expect(sources[2]?.stops == 1)
        let surface = try #require(IOSurface(properties: [.width: 16, .height: 16, .bytesPerElement: 4,
                                                          .pixelFormat: 0x42475241]))
        receive[3]?(DeviceThumbnailFrame(surface: surface))
        receive[2]?(nil)
        #expect(store.frame(for: identifier)?.surface === surface)
        store.update(visible: [], inventory: inventory)
        fail[3]?(SimulatorError.unavailable("Late callback"))
        await Task.yield()
        #expect(attempts == 3 && sources[3]?.stops == 1)
    }

    @Test(arguments: [(kCVPixelFormatType_32BGRA, 4), (kCVPixelFormatType_64RGBALE, 8)])
    func frozenThumbnailsKeepTheDeviceBezelAndRotation(pixelFormat: OSType, bytesPerElement: Int) async throws {
        let context = try #require(CGContext(data: nil, width: 12, height: 24, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(NSColor.red.cgColor)
        context.fill(CGRect(x: 0, y: 0, width: 12, height: 24))
        let bezel = try #require(context.makeImage())
        let chrome = DeviceThumbnailChrome(image: bezel, mask: nil, size: CGSize(width: 120, height: 240),
            displayRect: CGRect(x: 20, y: 40, width: 80, height: 160), cornerRadius: 0)
        let surface = try #require(IOSurface(properties: [.width: 80, .height: 160, .bytesPerElement: bytesPerElement,
                                                         .pixelFormat: pixelFormat]))
        func fillSurface(with value: UInt8) {
            IOSurfaceLock(surface, [], nil)
            IOSurfaceGetBaseAddress(surface).initializeMemory(as: UInt8.self, repeating: value,
                                                              count: IOSurfaceGetAllocSize(surface))
            IOSurfaceUnlock(surface, [], nil)
        }
        fillSurface(with: 255)
        let image = try await DeviceThumbnailFrame(surface: surface, rotation: .pi / 2, chrome: chrome).snapshot()
        fillSurface(with: 0)
        #expect(image.width == 96 && image.height == 48)
        let pixels = NSBitmapImageRep(cgImage: image)
        let edge = try #require(pixels.colorAt(x: 2, y: 2)?.usingColorSpace(.deviceRGB))
        let center = try #require(pixels.colorAt(x: 48, y: 24)?.usingColorSpace(.deviceRGB))
        #expect(edge.redComponent > 0.9 && edge.greenComponent < 0.1)
        #expect(center.redComponent > 0.9 && center.greenComponent > 0.9)
    }

    @Test func thumbnailsReuseVisibleSubscriptionsAndStopOffscreenDevices() async throws {
        let devices = ["A", "B"].map { name in
            SimulatorHostDevice(identifier: name, name: name, descriptiveName: name, runtimeIdentifier: "runtime",
                                runtimeName: "iOS", productFamily: "iPhone", state: .booted)
        }
        var sources: [String: ThumbnailTestSource] = [:]
        let thumbnails = DeviceThumbnailStore { device, _, _, _ in
            let source = ThumbnailTestSource()
            sources[device.identifier] = source
            return source
        }
        let ids = devices.map(\.inventoryID)
        var inventory = Dictionary(uniqueKeysWithValues: devices.map { ($0.inventoryID, InventoryDevice.simulator($0)) })
        thumbnails.update(visible: ids, inventory: inventory)
        try await wait(timeout: .seconds(5)) { sources.count == 2 }
        let first = try #require(sources["A"])
        let second = try #require(sources["B"])
        thumbnails.update(visible: ids.reversed(), inventory: inventory)
        await Task.yield()
        #expect(sources["A"] === first && sources["B"] === second)
        #expect(first.stops == 0 && second.stops == 0)
        thumbnails.update(visible: [ids[0]], inventory: inventory)
        #expect(first.stops == 0 && second.stops == 1)
        inventory[ids[0]] = .simulator(devices[0].inventoryCopy(ownerXcodeURL: nil, state: .shutDown))
        thumbnails.update(visible: [ids[0]], inventory: inventory)
        await Task.yield()
        #expect(first.stops == 1 && second.stops == 1)
        #expect(sources["A"] === first)
    }

    @Test func previewViewScreenOpensTheSelectedDevice() async throws {
        _ = NSApplication.shared
        let devices = [CoreDeviceInventoryRecord(identifier: "A", reality: "physical", reportedName: "A", connectionState: "connected",
            capabilities: ["com.apple.coredevice.feature.viewdevicescreen"])]
        let source = ManagerModelSource(devices: devices.map(InventoryDevice.remote))
        let model = SimulatorManagerModel(source: source)
        model.registry.stopReading()
        await model.refresh()
        var requested: [DeviceInventoryID] = []
        model.onDeviceOpenRequested = { requested.append($0) }
        let screens = DeviceScreens(model: model)
        let controller = ManagerWindowController(
            model: model, screens: screens,
                                                 menus: MenuController(application: nil))
        controller.window?.setFrameAutosaveName("")
        defer { controller.window?.close() }
        controller.selectDevice(.coreDevice("A"))
        let content = try #require(controller.window?.contentView)
        let viewScreen = try #require(inspectorViews(content).compactMap { $0 as? NSButton }
            .first { $0.title == "View Screen" })
        viewScreen.performClick(nil)
        #expect(requested == [.coreDevice("A")])
        try await wait(timeout: .seconds(5)) { !model.operations.isBusy }
        let outline = try #require(inspectorViews(content).compactMap { $0 as? NSOutlineView }.first)
        #expect(NSApp.sendAction(try #require(outline.doubleAction), to: outline.target, from: outline))
        #expect(requested == [.coreDevice("A"), .coreDevice("A")])
        #expect(controller.presentationIntent.placement == .compact)
        let compactWindow = try #require(screens.compactWindow(for: .coreDevice("A")))
        #expect(compactWindow.isVisible)
        try await wait(timeout: .seconds(5)) { !model.operations.isBusy }
        compactWindow.close()
    }

    @Test func aCompactPreviewCanRetryAfterALongScreenFailure() async throws {
        _ = NSApplication.shared
        let device = simulator()
        let model = SimulatorManagerModel(source: ManagerModelSource(devices: [device]))
        model.registry.stopReading()
        await model.refresh()
        let screens = DeviceScreens(model: model)
        let controller = ManagerWindowController(model: model, screens: screens, menus: MenuController(application: nil))
        controller.window?.setFrameAutosaveName("")
        defer { controller.window?.close() }
        screens.prepareCompactWindow(for: device)
        let window = try #require(screens.compactWindow(for: device.id))
        defer { window.close() }
        window.setContentSize(NSSize(width: 300, height: 400))
        let suggestion = String(repeating: "Wait for Xcode’s device connections to finish. ", count: 4)
        let error = DeviceIOError(category: .temporary, identifier: "fixture", message: "Could not open the screen.",
                                  recoverySuggestion: suggestion)
        screens.showCompactWindowFailure(error, for: device.id)
        let content = try #require(window.contentView)
        content.layoutSubtreeIfNeeded()
        let views = inspectorViews(content)
        let retry = try #require(views.compactMap { $0 as? NSButton }.first { $0.title == "View Screen" })
        let message = try #require(views.compactMap { $0 as? NSTextField }.first { $0.stringValue.contains(suggestion) })
        let center = retry.convert(NSPoint(x: retry.bounds.midX, y: retry.bounds.midY), to: content.superview)
        #expect(content.hitTest(center) === retry)
        #expect(message.visibleRect.contains(message.bounds))
    }

    @Test func artworkResolvesXcodeBeforeOpeningAScreen() async throws {
        let device = simulator(deviceSet: "/tmp/artwork-device-set")
        let source = ManagerModelSource(devices: [device])
        let model = SimulatorManagerModel(source: source)
        let urls = await model.artworkXcodeURLs(for: device)
        #expect(urls == [URL(fileURLWithPath: "/Applications/Test Xcode.app")])
        #expect(await source.artworkXcodeRequests == [device.id])
    }

    @Test func missingModelUsesFamilyPreview() async throws {
        let artwork = DeviceArtworkCache().artwork(modelIdentifier: nil, family: "Mac", xcodeURL: nil)
        let image = try #require(await artwork.hardwarePreview())
        let expected = try #require(NSImage(systemSymbolName: "desktopcomputer", accessibilityDescription: nil))
        #expect(try #require(image.tiffRepresentation) == #require(expected.tiffRepresentation))
    }
}
