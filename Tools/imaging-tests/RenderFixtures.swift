import CoreImage
import Foundation

@main
struct RenderFixtures {
    static func main() throws {
        let output = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let lut = URL(fileURLWithPath: CommandLine.arguments[2])
        guard PhotoKernels.shoulder != nil, PhotoKernels.opticalLight != nil,
              PhotoKernels.grain != nil, PhotoKernels.zebra != nil, PhotoKernels.peaking != nil else {
            throw CameraError.encode
        }
        let imaging = Imaging()
        let base = RenderSettings()
        var early = base
        early.look = Look(name: "Early iPhone", cube: try Cube.read(lut), protectLUTHighlights: true)
        let inputs = try FileManager.default.contentsOfDirectory(at: output, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "dng" }
        var measurements: [String: [Float]] = [:]
        for input in inputs {
            let name = input.deletingPathExtension().lastPathComponent
            let data = try Data(contentsOf: input)
            FileHandle.standardError.write(Data("Decoding \(name) (\(data.count) bytes)\n".utf8))
            let raw = try imaging.raw(data, whiteBalance: .automatic)
            FileHandle.standardError.write(Data("Decoded extent \(raw.extent)\n".utf8))
            let crop = imaging.crop(raw, settings: base)
            let original = imaging.render(crop, look: base.look)
            let styled = imaging.render(crop, look: early.look)
            for (suffix, frame) in [("original", original), ("early-iphone", styled)] {
                let image = try imaging.encode(frame, metadata: [:], settings: base)
                try image.write(to: output.appendingPathComponent(name + "-" + suffix + ".jpg"))
            }
            var levels: [Float] = []
            for i in 0..<6 {
                var rgba = [Float](repeating: 0, count: 4)
                rgba.withUnsafeMutableBytes { bytes in
                    let x = floor(original.extent.width * (CGFloat(i) + 0.5) / 6)
                    let y = floor(original.extent.midY)
                    imaging.context.render(original, toBitmap: bytes.baseAddress!, rowBytes: 16,
                                           bounds: CGRect(x: x, y: y, width: 1, height: 1),
                                           format: .RGBAf, colorSpace: Imaging.linear)
                }
                guard rgba[0].isFinite, (0...1).contains(rgba[0]) else {
                    FileHandle.standardError.write(Data("Invalid sample \(rgba[0]) at patch \(i)\n".utf8))
                    throw CameraError.decode
                }
                levels.append(rgba[0])
            }
            if name == "steps" {
                guard zip(levels, levels.dropFirst()).allSatisfy({ $0.0 < $0.1 }) else {
                    FileHandle.standardError.write(Data("Gray levels are out of order: \(levels)\n".utf8))
                    throw CameraError.decode
                }
            }
            measurements[name] = levels
            print("\(name): \(Int(original.extent.width)) × \(Int(original.extent.height)), R = \(levels)")
        }
        let json = JSONEncoder()
        json.outputFormatting = [.sortedKeys, .prettyPrinted]
        try json.encode(measurements).write(to: output.appendingPathComponent("measurements.json"))
    }
}
