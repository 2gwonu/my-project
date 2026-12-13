import SwiftUI
import UIKit

actor FilmPreviewRenderer {
    private final class CachedCube {
        let cube: Cube
        init(_ cube: Cube) { self.cube = cube }
    }

    private lazy var imaging = Imaging()
    private let cubes: NSCache<NSURL, CachedCube> = {
        let cache = NSCache<NSURL, CachedCube>()
        cache.totalCostLimit = 32 * 1024 * 1024
        return cache
    }()

    func snapshot(from surface: PreviewSurface) -> CGImage? {
        guard let image = surface.comparisonFrame() else { return nil }
        let extent = image.extent
        let side = min(extent.width, extent.height)
        guard side > 0 else { return nil }
        let rect = CGRect(x: extent.midX - side / 2, y: extent.midY - side / 2, width: side, height: side)
        let scaled = image.cropped(to: rect)
            .transformed(by: .init(translationX: -rect.minX, y: -rect.minY))
            .transformed(by: .init(scaleX: 192 / side, y: 192 / side))
        return imaging.context.createCGImage(scaled, from: CGRect(x: 0, y: 0, width: 192, height: 192),
                                             format: .RGBA8, colorSpace: Imaging.display)
    }

    func thumbnail(_ snapshot: CGImage, lut url: URL, bundled: Bool, settings: LookSettings) -> CGImage? {
        guard !Task.isCancelled else { return nil }
        let cube: Cube
        if let cached = cubes.object(forKey: url as NSURL) {
            cube = cached.cube
        } else {
            guard let parsed = try? Cube.read(url, bundled: bundled) else { return nil }
            cube = parsed
            cubes.setObject(CachedCube(parsed), forKey: url as NSURL, cost: parsed.values.count)
        }
        guard !Task.isCancelled else { return nil }
        let source = CIImage(cgImage: snapshot)
        let output = imaging.render(source, look: Look(cube: cube, settings: settings),
                                    tone: .displayReferred, skipGrain: true)
        return imaging.context.createCGImage(output, from: source.extent, format: .RGBA8, colorSpace: Imaging.display)
    }
}

struct FilmPreviewStrip: View {
    let surface: PreviewSurface
    let renderer: FilmPreviewRenderer
    let entries: [LUTEntry]
    let selected: String
    let accent: Color
    let url: (LUTEntry) -> URL?
    let adjustments: (String) -> LookSettings
    let select: (LUTEntry?) -> Void
    let manage: () -> Void
    @State private var snapshot: CGImage?
    @State private var group: FilmGroup?

    private var filtered: [LUTEntry] {
        guard let group else { return entries }
        return entries.filter { $0.group == group }
    }

    private func tab(_ category: FilmGroup?) -> some View {
        Button { group = category } label: {
            Text(category?.rawValue ?? "全部")
                .font(.caption.weight(.semibold))
                .foregroundStyle(group == category ? accent : Color.secondary)
                .padding(.horizontal, 9).frame(height: 32)
                .background(group == category ? accent.opacity(0.13) : .clear, in: Capsule())
        }
        .accessibilityAddTraits(group == category ? .isSelected : [])
    }

    var body: some View {
        VStack(spacing: 4) {
            ScrollView(.horizontal) {
                HStack(spacing: 2) {
                    tab(nil)
                    ForEach(FilmGroup.allCases, id: \.self) { category in
                        if entries.contains(where: { $0.group == category }) { tab(category) }
                    }
                }.padding(.horizontal, 12)
            }
            .scrollIndicators(.hidden)
            ScrollView(.horizontal) {
                LazyHStack(spacing: 8) {
                    tile("原片", selected: selected == "original", action: { select(nil) }) {
                        if let snapshot { image(snapshot) } else { placeholder }
                    }
                    ForEach(filtered) { entry in
                        tile(entry.name, selected: selected == entry.id, action: { select(entry) }) {
                            FilmTileImage(snapshot: snapshot, url: url(entry), bundled: entry.isBundled, settings: adjustments(entry.id),
                                          renderer: renderer)
                        }
                    }
                    tile("管理滤镜", selected: false, action: manage) {
                        Image(systemName: "slider.horizontal.3").font(.system(size: 19))
                    }
                }
                .padding(.horizontal, 14)
            }
            .scrollIndicators(.hidden)
            .id(group)
        }
        .onChange(of: entries.map(\.id)) { _, _ in
            if filtered.isEmpty { group = nil }
        }
        .task {
            // A single unstyled finder frame is shared by all the tiles.
            for _ in 0..<8 {
                if let frame = await renderer.snapshot(from: surface) { snapshot = frame; return }
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            }
        }
    }

    private func tile<Content: View>(_ title: String, selected: Bool, action: @escaping () -> Void,
                                    @ViewBuilder content: () -> Content) -> some View {
        Button(action: action) {
            VStack(spacing: 4) {
                ZStack { content() }
                    .frame(width: 80, height: 58)
                    .background(.white.opacity(0.08))
                    .clipShape(RoundedRectangle(cornerRadius: 7))
                    .overlay {
                        RoundedRectangle(cornerRadius: 7).strokeBorder(selected ? accent : .clear, lineWidth: 2)
                    }
                Text(title).font(.caption2.weight(selected ? .semibold : .medium))
                    .lineLimit(1).minimumScaleFactor(0.8)
                    .foregroundStyle(selected ? accent : .white)
            }
            .frame(width: 80)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var placeholder: some View { Image(systemName: "photo").foregroundStyle(.secondary) }

    private func image(_ frame: CGImage) -> some View {
        Image(decorative: frame, scale: 1).resizable().scaledToFill()
    }
}

private struct FilmTileImage: View {
    let snapshot: CGImage?
    let url: URL?
    let bundled: Bool
    let settings: LookSettings
    let renderer: FilmPreviewRenderer
    @State private var image: CGImage?

    var body: some View {
        Group {
            if let image {
                Image(decorative: image, scale: 1).resizable().scaledToFill()
            } else {
                Image(systemName: "photo").foregroundStyle(.secondary)
            }
        }
        .task(id: snapshot != nil) {
            guard let snapshot, let url else { return }
            let rendered = await renderer.thumbnail(snapshot, lut: url, bundled: bundled, settings: settings)
            guard !Task.isCancelled else { return }
            image = rendered
        }
    }
}
