import SwiftUI
import UniformTypeIdentifiers

/// 导入 / 重命名 / 删除 .cube LUT
struct LUTManagerView: View {
    @ObservedObject var model: CameraViewModel
    @State private var showImporter = false
    @State private var renaming: FilmStyle?
    @State private var newName = ""

    private var allowedTypes: [UTType] {
        var types: [UTType] = []
        if let cube = UTType(filenameExtension: "cube") { types.append(cube) }
        types.append(.data)
        return types
    }

    var body: some View {
        List {
            Section {
                Button {
                    showImporter = true
                } label: {
                    Label("从「文件」导入 .cube LUT", systemImage: "square.and.arrow.down")
                }
            } footer: {
                Text("支持常见的 17 / 33 / 64 尺寸 3D LUT。请选择为 Rec.709 / sRGB 输入设计的 LUT；给 Log 素材（如 S-Log、Apple Log）用的 LUT 套在这里会颜色错误。导入的 LUT 与内置风格走同一条高精度处理链，同样可以调强度、叠加颗粒、光晕和暗角。")
            }

            Section("已导入") {
                if model.importedStyles.isEmpty {
                    Text("还没有导入的 LUT").foregroundStyle(.secondary)
                }
                ForEach(model.importedStyles) { style in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(style.name)
                            if let note = style.note {
                                Text(note).font(.caption2).foregroundStyle(.orange)
                            }
                            if style.isMonochrome {
                                Text("黑白 LUT").font(.caption2).foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        Button {
                            newName = style.name
                            renaming = style
                        } label: {
                            Image(systemName: "pencil")
                        }
                        .buttonStyle(.borderless)
                    }
                    .swipeActions {
                        Button("删除", role: .destructive) {
                            model.deleteStyle(id: style.id)
                        }
                    }
                }
            }
        }
        .navigationTitle("LUT 管理")
        .navigationBarTitleDisplayMode(.inline)
        .fileImporter(isPresented: $showImporter, allowedContentTypes: allowedTypes,
                      allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls):
                for url in urls { model.importLUT(from: url) }
            case .failure(let error):
                model.showToast("无法打开文件：\(error.localizedDescription)")
            }
        }
        .alert("重命名", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("名称", text: $newName)
            Button("取消", role: .cancel) { renaming = nil }
            Button("确定") {
                if let style = renaming { model.renameStyle(id: style.id, to: newName) }
                renaming = nil
            }
        }
    }
}
