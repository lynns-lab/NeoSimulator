import AppKit
import NeoSimulatorDeviceScreens
import NeoSimulatorPresentationAdapters
import SwiftUI

struct SidebarDeviceRow: View {
    let row: DeviceSidebarModel.Row
    let artwork: DeviceArtworkModel
    let name: String
    let subtitle: String
    let version: String
    var isEmphasized: Bool
    var showsThumbnail = false
    var secondaryColor: Color

    var drawing: Drawing {
        Drawing(name: name, subtitle: subtitle, version: version, secondaryColor: secondaryColor,
            isEmphasized: isEmphasized, isActive: row.isActive, showsThumbnail: showsThumbnail,
            symbol: artwork.symbol, showsProgress: row.showsProgress)
    }

    var body: some View {
        drawing.transaction(value: row.id) { $0.disablesAnimations = true }
    }

    struct Drawing: View {
        let name: String
        let subtitle: String
        let version: String
        let secondaryColor: Color
        let isEmphasized: Bool
        let isActive: Bool
        let showsThumbnail: Bool
        let symbol: DeviceSymbolArtwork?
        let showsProgress: Bool

        var body: some View {
            let secondary = isEmphasized ? AnyShapeStyle(.secondary) : AnyShapeStyle(secondaryColor)
            HStack(spacing: 9) {
                SidebarDeviceArtwork(symbol: symbol, isActive: isActive, isEmphasized: isEmphasized, showsSymbol: !showsThumbnail)
                SidebarDeviceLabels(name: name, subtitle: subtitle, secondary: secondary)
                HStack(spacing: 6) {
                    if showsProgress { ProgressView().controlSize(.small) }
                    Text(version)
                        .font(.system(size: 12))
                        .foregroundStyle(secondary)
                }
                .fixedSize()
            }
            .foregroundStyle(isEmphasized ? AnyShapeStyle(.primary) : AnyShapeStyle(Color(nsColor: .textColor)))
            .environment(\.backgroundProminence, isEmphasized ? .increased : .standard)
        }
    }
}

struct SidebarDeviceArtwork: View {
    let symbol: DeviceSymbolArtwork?
    let isActive: Bool
    let isEmphasized: Bool
    var showsSymbol = true
    @Environment(\.colorScheme) private var colorScheme

    private var background: AnyShapeStyle {
        if isEmphasized {
            return isActive ? AnyShapeStyle(.secondary) : AnyShapeStyle(.quaternary)
        }
        return AnyShapeStyle(Color(nsColor: isActive ? .controlColor : .tertiarySystemFill))
    }

    private var fill: AnyShapeStyle {
        if !isActive {
            return isEmphasized ? AnyShapeStyle(.quaternary) : AnyShapeStyle(Color(nsColor: .secondarySystemFill))
        }
        return AnyShapeStyle(Gradient(colors: [
            Color.blue.mix(with: .white, by: 0.13, in: .perceptual),
            Color.cyan.mix(with: .white, by: 0.13, in: .perceptual),
        ]))
    }

    private var outline: AnyShapeStyle {
        if isActive { return AnyShapeStyle(Color.black) }
        return isEmphasized ? AnyShapeStyle(.tertiary) : AnyShapeStyle(Color(nsColor: .tertiaryLabelColor))
    }

    var body: some View {
        ZStack {
            Circle().fill(background)
                .overlay {
                    Circle().strokeBorder(
                        Color(nsColor: isActive && !isEmphasized && colorScheme == .light ? .tertiarySystemFill : .clear),
                        lineWidth: 1)
                }
            if let symbol {
                Group {
                    if let resource = symbol.resource {
                        resource.palette(primary: outline, secondary: fill)
                            .frame(width: 32 * 0.66, height: 32 * 0.66)
                    } else {
                        Image(systemName: symbol.name)
                            .symbolRenderingMode(.palette)
                            .resizable()
                            .symbolVariant(.none)
                            .foregroundStyle(outline, fill)
                            .fontWeight(.thin)
                            .aspectRatio(contentMode: .fit)
                            .frame(width: 32 * 0.66, height: 32 * 0.66)
                    }
                }
                .opacity(showsSymbol ? 1 : 0)
            }
        }
        .frame(width: 32, height: 32)
        .accessibilityHidden(true)
    }
}

struct SidebarDeviceLabels: View {
    let name: String
    let subtitle: String
    let secondary: AnyShapeStyle

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(name)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.primary)
            if !subtitle.isEmpty {
                Text(subtitle)
                    .font(.system(size: 11))
                    .foregroundStyle(secondary)
            }
        }
        .lineLimit(1)
        .truncationMode(.tail)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
