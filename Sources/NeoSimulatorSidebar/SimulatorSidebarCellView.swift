import AppKit
import NeoSimulatorDeviceScreens
import NeoSimulatorHostSupport
import NeoSimulatorKit
import NeoSimulatorPresentationAdapters
import SwiftUI

@MainActor
final class SimulatorSidebarCellView: NSTableCellView {
    // ImageRenderer draws outside the window and needs its environment explicitly.
    private struct Snapshot: View {
        let drawing: SidebarDeviceRow.Drawing
        let scheme: ColorScheme
        let direction: LayoutDirection
        let scale: CGFloat

        var body: some View {
            drawing
                .environment(\.colorScheme, scheme)
                .environment(\.displayScale, scale)
                .environment(\.layoutDirection, direction)
        }
    }

    private var staticRow: SidebarDeviceRow?
    private var renderer: ImageRenderer<Snapshot>?
    private var hostingView: NSHostingView<SidebarDeviceRow>?
    private let thumbnail = DeviceThumbnailView()
    private var fadingThumbnail: NSAnimationContext?

    var content: SidebarDeviceRow? { hostingView?.rootView ?? staticRow }

    func configure(with row: DeviceSidebarModel.Row, device: InventoryDevice, artwork: DeviceArtworkModel) {
        if content?.row !== row, thumbnail.hasContent || fadingThumbnail != nil {
            setThumbnail(nil, image: nil, animated: false)
        }
        let content = SidebarDeviceRow(row: row, artwork: artwork, name: device.name,
            subtitle: device.kind == .simulator ? "Simulator" : (device.modelName ?? ""),
            version: device.versionTitle, isEmphasized: backgroundStyle == .emphasized, showsThumbnail: thumbnail.hasContent,
            secondaryColor: secondaryColor)
        present(content, live: requiresHosting(content))
        needsLayout = true
        let availability = DeviceBrowserPresentation.isAvailable(device) ? "Available" : "Unavailable"
        setAccessibilityLabel([device.name, content.subtitle, device.operatingSystem ?? device.kindTitle, availability]
            .filter { !$0.isEmpty }.joined(separator: ", "))
    }

    override func layout() {
        super.layout()
        guard let content else { return }
        // AppKit observes the row here. ProgressView and animated symbol changes need a live SwiftUI host.
        let live = requiresHosting(content)
        if live != (hostingView != nil) { present(content, live: live) }
        hostingView?.frame = bounds
    }

    private func requiresHosting(_ content: SidebarDeviceRow) -> Bool {
        content.row.showsProgress || thumbnail.hasContent || fadingThumbnail != nil
    }

    private func present(_ content: SidebarDeviceRow, live: Bool) {
        if live {
            if let hostingView {
                hostingView.rootView = content
                return
            }
            staticRow = nil
            renderer = nil
            let host = NSHostingView(rootView: content)
            host.sizingOptions = []
            host.frame = bounds
            addSubview(host, positioned: .below, relativeTo: thumbnail)
            hostingView = host
        } else {
            hostingView?.removeFromSuperview()
            hostingView = nil
            staticRow = content
        }
        needsDisplay = true
    }

    override func setFrameSize(_ newSize: NSSize) {
        let changed = newSize != frame.size
        super.setFrameSize(newSize)
        if changed { needsDisplay = true }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        needsDisplay = true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        hostingView?.rootView.secondaryColor = secondaryColor
        staticRow?.secondaryColor = secondaryColor
        needsDisplay = true
    }

    // Keep the sidebar's label color when switching between a static and an animated row.
    private var secondaryColor: Color {
        var color: Color = .secondary
        effectiveAppearance.performAsCurrentDrawingAppearance {
            color = Color(cgColor: NSColor.secondaryLabelColor.cgColor)
        }
        return color
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        // AppKit tracks the reads in draw. The renderer only needs the resulting values.
        guard let drawing = staticRow?.drawing, !drawing.showsProgress,
              let context = NSGraphicsContext.current?.cgContext else { return }
        let snapshot = Snapshot(drawing: drawing,
            scheme: effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? .dark : .light,
            direction: userInterfaceLayoutDirection == .rightToLeft ? .rightToLeft : .leftToRight,
            scale: window?.backingScaleFactor ?? 1)
        let renderer: ImageRenderer<Snapshot>
        if let current = self.renderer {
            current.content = snapshot
            renderer = current
        } else {
            renderer = ImageRenderer(content: snapshot)
            self.renderer = renderer
        }
        renderer.proposedSize = ProposedViewSize(bounds.size)
        // Drawing into AppKit's context avoids allocating a GPU image renderer just to display the sidebar.
        renderer.render(rasterizationScale: snapshot.scale) { size, render in
            context.saveGState()
            context.translateBy(x: bounds.minX, y: bounds.midY)
            if isFlipped { context.scaleBy(x: 1, y: -1) }
            context.translateBy(x: 0, y: -size.height / 2)
            render(context)
            context.restoreGState()
        }
    }

    func setThumbnail(_ frame: DeviceThumbnailFrame?, image: CGImage?, animated: Bool = true) {
        let wasShown = thumbnail.hasContent
        thumbnail.setFrame(frame, image: image, animated: animated)
        let shown = thumbnail.hasContent
        if !animated {
            thumbnail.layer?.removeAllAnimations()
            thumbnail.alphaValue = shown ? 1 : 0
            guard wasShown != shown || fadingThumbnail != nil else { return }
            fadingThumbnail = nil
            if shown, let content, hostingView == nil { present(content, live: true) }
            hostingView?.rootView.showsThumbnail = shown
            needsLayout = true
            return
        }
        guard shown != wasShown, let content else { return }
        if hostingView == nil { present(content, live: true) }
        let duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0.0 : 0.2
        withAnimation(.easeInOut(duration: duration)) { hostingView?.rootView.showsThumbnail = shown }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = duration
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            fadingThumbnail = shown ? nil : context
            if !shown {
                context.completionHandler = { [weak self, weak context] in
                    Task { @MainActor in
                        guard let self, let context, self.fadingThumbnail === context else { return }
                        self.fadingThumbnail = nil
                        self.needsLayout = true
                    }
                }
            }
            thumbnail.animator().alphaValue = shown ? 1 : 0
        }
    }

    override var backgroundStyle: NSView.BackgroundStyle {
        didSet {
            guard oldValue != backgroundStyle else { return }
            hostingView?.rootView.isEmphasized = backgroundStyle == .emphasized
            staticRow?.isEmphasized = backgroundStyle == .emphasized
            needsDisplay = true
        }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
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
