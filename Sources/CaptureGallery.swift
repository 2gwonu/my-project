import SwiftUI
import UIKit

struct CaptureGallery: View {
    let captures: [SavedCapture]
    let legacyPhotos: [LegacyPhoto]
    @Binding var developmentEV: Float
    let importDNG: () -> Void
    let develop: (SavedCapture) -> Void
    let developLegacy: (LegacyPhoto) -> Void

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 2), count: 3)

    private struct Day: Identifiable {
        let day: Date
        let photos: [SavedCapture]
        var id: Date { day }
    }

    private var days: [Day] {
        let groups = Dictionary(grouping: captures) { Calendar.current.startOfDay(for: $0.date) }
        return groups.map { Day(day: $0.key, photos: $0.value) }.sorted { $0.day > $1.day }
    }

    var body: some View {
        Group {
            if captures.isEmpty {
                ContentUnavailableView("暂无拍摄记录", systemImage: "photo.on.rectangle")
            } else {
                ScrollView {
                    LazyVGrid(columns: columns, alignment: .leading, spacing: 2, pinnedViews: [.sectionHeaders]) {
                        ForEach(days) { group in
                            Section {
                                ForEach(group.photos) { capture in
                                    NavigationLink {
                                        CaptureDetail(capture: capture, developmentEV: $developmentEV) { develop(capture) }
                                    } label: {
                                        thumbnail(capture)
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityLabel(capture.date.formatted(date: .abbreviated, time: .shortened))
                                }
                            } header: {
                                Text(group.day.formatted(date: .abbreviated, time: .omitted))
                                    .font(.footnote.weight(.semibold))
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.horizontal, 10).padding(.vertical, 9)
                                    .background(Color(uiColor: .systemBackground))
                            }
                        }
                    }
                    .padding(.horizontal, 6)
                }
            }
        }
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button(action: importDNG) {
                    Image(systemName: "square.and.arrow.down")
                }
                .accessibilityLabel("导入 DNG")
            }
            if !legacyPhotos.isEmpty {
                ToolbarItem(placement: .topBarLeading) {
                    NavigationLink {
                        List(legacyPhotos) { photo in
                            NavigationLink {
                                LegacyPhotoView(photo: photo) { developLegacy(photo) }
                            } label: {
                                Text(photo.title.isEmpty ? "旧版照片" : photo.title)
                            }
                        }
                        .navigationTitle("旧版记录")
                    } label: {
                        Image(systemName: "clock.arrow.circlepath")
                    }
                    .accessibilityLabel("旧版记录")
                }
            }
        }
    }

    private func thumbnail(_ capture: SavedCapture) -> some View {
        Color(uiColor: .secondarySystemBackground)
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                CaptureBitmap(capture: capture, size: 384, mode: .fill)
            }
            .clipped()
            .overlay(alignment: .bottomLeading) {
                if capture.raw != nil {
                    Text("RAW")
                        .font(.system(size: 9, weight: .semibold, design: .monospaced))
                        .padding(.horizontal, 4).padding(.vertical, 3)
                        .background(.black.opacity(0.78), in: RoundedRectangle(cornerRadius: 3))
                        .foregroundStyle(.white)
                        .padding(5)
                }
            }
    }
}

private struct CaptureDetail: View {
    let capture: SavedCapture
    @Binding var developmentEV: Float
    let develop: () -> Void
    @State private var showingDetails = false
    @State private var showingDevelop = false

    var body: some View {
        Color.black
            .overlay {
                CaptureBitmap(capture: capture, size: 2400, mode: .fit)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle(capture.date.formatted(date: .abbreviated, time: .shortened))
            .navigationBarTitleDisplayMode(.inline)
            .safeAreaInset(edge: .bottom) {
                HStack {
                    ShareLink(item: capture.image) {
                        Label("分享照片", systemImage: "square.and.arrow.up")
                    }
                    Spacer()
                    Button { showingDetails = true } label: {
                        Label("拍摄信息", systemImage: "info.circle")
                    }
                    if capture.raw != nil {
                        Spacer()
                        Button { showingDevelop = true } label: {
                            Label("冲洗 RAW", systemImage: "slider.horizontal.3")
                        }
                    }
                }
                .font(.caption)
                .labelStyle(.iconOnly)
                .imageScale(.large)
                .padding(.horizontal, 24)
                .frame(height: 52)
                .background(.bar)
            }
            .sheet(isPresented: $showingDetails) {
                NavigationStack {
                    List {
                        Text(capture.note.isEmpty ? "无拍摄参数" : capture.note)
                            .textSelection(.enabled)
                        if let raw = capture.raw {
                            ShareLink(item: raw) { Label("分享 DNG", systemImage: "square.and.arrow.up") }
                        }
                    }
                    .navigationTitle("拍摄信息")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar { Button("完成") { showingDetails = false } }
                }
                .presentationDetents([.medium])
            }
            .sheet(isPresented: $showingDevelop) {
                NavigationStack {
                    Form {
                        LabeledContent("冲洗曝光", value: String(format: "%+.1f EV", developmentEV))
                        Slider(value: $developmentEV, in: -3...3, step: 0.1)
                            .accessibilityLabel("冲洗曝光")
                        Button("以当前风格重新冲洗") {
                            showingDevelop = false
                            develop()
                        }
                    }
                    .navigationTitle("冲洗 RAW")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar { Button("取消") { showingDevelop = false } }
                }
                .presentationDetents([.medium])
            }
    }
}

private struct CaptureBitmap: View {
    let capture: SavedCapture
    let size: Int
    let mode: ContentMode
    @State private var bitmap: UIImage?
    @State private var loaded = false

    var body: some View {
        GeometryReader { geometry in
            Group {
                if let bitmap {
                    Image(uiImage: bitmap).resizable().aspectRatio(contentMode: mode)
                } else if loaded {
                    Image(systemName: "photo").foregroundStyle(.secondary)
                } else {
                    ProgressView()
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
            .clipped()
        }
        .accessibilityHidden(true)
        .task(id: capture.id) {
            let task = Task.detached(priority: .utility) { [capture, size] in
                guard !Task.isCancelled else { return nil as UIImage? }
                return capture.thumbnail(maxSize: size)
            }
            let image = await withTaskCancellationHandler {
                await task.value
            } onCancel: {
                task.cancel()
            }
            guard !Task.isCancelled else { return }
            bitmap = image
            loaded = true
        }
    }
}
