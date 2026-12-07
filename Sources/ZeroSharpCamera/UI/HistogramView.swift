import SwiftUI

/// 实时亮度直方图（按处理后的取景画面计算）
struct HistogramView: View {
    let bins: [Float]

    var body: some View {
        Canvas { ctx, size in
            guard bins.count > 1 else { return }
            var path = Path()
            path.move(to: CGPoint(x: 0, y: size.height))
            for (i, v) in bins.enumerated() {
                let x = size.width * CGFloat(i) / CGFloat(bins.count - 1)
                let y = size.height * (1 - CGFloat(min(max(v, 0), 1)))
                path.addLine(to: CGPoint(x: x, y: y))
            }
            path.addLine(to: CGPoint(x: size.width, y: size.height))
            path.closeSubpath()
            ctx.fill(path, with: .color(.white.opacity(0.55)))
            // 高光 / 暗部截断提示
            if let last = bins.last, last > 0.6 {
                ctx.fill(Path(CGRect(x: size.width - 3, y: 0, width: 3, height: size.height)),
                         with: .color(.red.opacity(0.8)))
            }
        }
        .frame(width: 128, height: 52)
        .padding(6)
        .background(.black.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
        .allowsHitTesting(false)
    }
}
