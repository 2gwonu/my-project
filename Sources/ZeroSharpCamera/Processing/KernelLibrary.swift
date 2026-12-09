import CoreImage
import Foundation

struct ZSKernels {
    let unrender: CIColorKernel
    let grade: CIKernel
    let halationMask: CIColorKernel
    let halationAdd: CIColorKernel
    let tone: CIColorKernel
    let logEncode: CIColorKernel
    let clipFade: CIColorKernel
    let gamut: CIColorKernel
    /// 暗光彩色噪点：线性 P3 → Oklab、只换颜色（见 ImagePipeline 第 1.5 步）
    let toOklab: CIColorKernel
    let chromaMerge: CIColorKernel
    let grain: CIKernel
    let dither: CIKernel
    /// 取景框斑马纹（可选：加载失败只是没有斑马纹，不影响画质处理）
    let zebra: CIKernel?
    /// 峰值对焦（可选：加载失败只是没有峰值对焦）
    let peaking: CIKernel?
}

/// 加载 ZeroKernels.metal 编译出的 default.metallib。只加载一次，全程复用（不会每帧重新创建）。
/// 如果加载失败，App 会在界面顶部显示红色提示，明确告诉你画质处理已降级，不会悄悄降级。
enum KernelLibrary {
    static let loaded: (kernels: ZSKernels?, error: String?) = load()

    static var kernels: ZSKernels? { loaded.kernels }
    static var errorMessage: String? { loaded.error }

    private static func load() -> (kernels: ZSKernels?, error: String?) {
        guard let url = Bundle.main.url(forResource: "default", withExtension: "metallib"),
              let data = try? Data(contentsOf: url) else {
            return (nil, "找不到 Metal 着色器库（default.metallib）。画质处理已降级为简化模式，请把编译日志发给开发者。")
        }
        do {
            let k = ZSKernels(
                unrender: try CIColorKernel(functionName: "zsUnrender", fromMetalLibraryData: data),
                grade: try CIKernel(functionName: "zsSceneGrade", fromMetalLibraryData: data),
                halationMask: try CIColorKernel(functionName: "zsHalationMask", fromMetalLibraryData: data),
                halationAdd: try CIColorKernel(functionName: "zsHalationAdd", fromMetalLibraryData: data),
                tone: try CIColorKernel(functionName: "zsTone", fromMetalLibraryData: data),
                logEncode: try CIColorKernel(functionName: "zsLogEncode", fromMetalLibraryData: data),
                clipFade: try CIColorKernel(functionName: "zsClipFade", fromMetalLibraryData: data),
                gamut: try CIColorKernel(functionName: "zsGamutCompress", fromMetalLibraryData: data),
                toOklab: try CIColorKernel(functionName: "zsToOklab", fromMetalLibraryData: data),
                chromaMerge: try CIColorKernel(functionName: "zsChromaMerge", fromMetalLibraryData: data),
                grain: try CIKernel(functionName: "zsGrain", fromMetalLibraryData: data),
                dither: try CIKernel(functionName: "zsDither", fromMetalLibraryData: data),
                zebra: try? CIKernel(functionName: "zsZebra", fromMetalLibraryData: data),
                peaking: try? CIKernel(functionName: "zsPeaking", fromMetalLibraryData: data)
            )
            return (k, nil)
        } catch {
            return (nil, "Metal 着色器加载失败：\(error.localizedDescription)。画质处理已降级为简化模式。")
        }
    }
}
