import AppKit
import NeoSimulatorDeviceScreens
import NeoSimulatorHostSupport
import NeoSimulatorKit
import NeoSimulatorPresentationAdapters
import SwiftUI

@MainActor
final class SimulatorSidebarCellView: NSTableCellView {
    private var hostingView: NSHostingView<SidebarDeviceRow>?
    // Live IOSurface frames update independently of the SwiftUI row.
    private let thumbnail = DeviceThumbnailView()

    func configure(with row: DeviceSidebarModel.Row, device: InventoryDevice, artwork: DeviceArtworkModel) {
        if let hostingView, hostingView.rootView.row !== row, thumbnail.hasContent {
            setThumbnail(nil, image: nil, animated: false)
        }
        let content = SidebarDeviceRow(row: row, artwork: artwork, name: device.name,
            subtitle: device.kind == .simulator ? "Simulator" : (device.modelName ?? ""),
            version: device.versionTitle, isEmphasized: backgroundStyle == .emphasized, showsThumbnail: thumbnail.hasContent)
        if let hostingView {
            hostingView.rootView = content
        } else {
            let host = NSHostingView(rootView: content)
            // The outline owns the row height and column width.
            host.sizingOptions = []
            host.translatesAutoresizingMaskIntoConstraints = false
            addSubview(host, positioned: .below, relativeTo: thumbnail)
            NSLayoutConstraint.activate([
                host.topAnchor.constraint(equalTo: topAnchor),
                host.leadingAnchor.constraint(equalTo: leadingAnchor),
                host.trailingAnchor.constraint(equalTo: trailingAnchor),
                host.bottomAnchor.constraint(equalTo: bottomAnchor),
            ])
            hostingView = host
        }
        setAccessibilityLabel("\(device.name), \(device.operatingSystem ?? device.kindTitle), \(DeviceBrowserPresentation.isAvailable(device) ? "Available" : "Unavailable")")
    }

    func setThumbnail(_ frame: DeviceThumbnailFrame?, image: CGImage?, animated: Bool = true) {
        let wasShown = thumbnail.hasContent
        thumbnail.setFrame(frame, image: image, animated: animated)
        let shown = thumbnail.hasContent
        if !animated {
            thumbnail.layer?.removeAllAnimations()
            thumbnail.alphaValue = shown ? 1 : 0
            if wasShown != shown { hostingView?.rootView.showsThumbnail = shown }
            return
        }
        guard shown != wasShown else { return }
        let duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0.0 : 0.2
        withAnimation(.easeInOut(duration: duration)) { hostingView?.rootView.showsThumbnail = shown }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = duration
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            thumbnail.animator().alphaValue = shown ? 1 : 0
        }
    }

    override var backgroundStyle: NSView.BackgroundStyle {
        didSet {
            guard let hostingView, oldValue != backgroundStyle else { return }
            hostingView.rootView.isEmphasized = backgroundStyle == .emphasized
        }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        thumbnail.translatesAutoresizingMaskIntoConstraints = false
        thumbnail.alphaValue = 0
        addSubview(thumbnail)
        NSLayoutConstraint.activate([
            thumbnail.leadingAnchor.constraint(equalTo: leadingAnchor),
            thumbnail.centerYAnchor.constraint(equalTo: centerYAnchor),
            thumbnail.widthAnchor.constraint(equalToConstant: 32),
            thumbnail.heightAnchor.constraint(equalToConstant: 32),
        ])
    }

    required init?(coder: NSCoder) { nil }
}
