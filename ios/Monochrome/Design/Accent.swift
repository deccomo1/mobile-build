import SwiftUI
import UIKit

enum AccentExtractor {
    @MainActor private static var cache: [String: Color] = [:]

    @MainActor static func cached(_ url: String?) -> Color? {
        guard Appearance.shared.artColors else { return nil }
        return url.flatMap { cache[$0] }
    }

    @MainActor static func accent(for url: String?) async -> Color {
        guard let url, Appearance.shared.artColors else { return Mono.defaultAccent }
        if let hit = cache[url] { return hit }
        guard let img = await ImagePipeline.shared.image(url, pixels: 64) else { return Mono.defaultAccent }
        let color = await Task.detached(priority: .utility) { extract(img) }.value
        guard let color else { return Mono.defaultAccent }
        guard Appearance.shared.artColors else { return Mono.defaultAccent }
        cache[url] = color
        return color
    }

    nonisolated static func extract(_ image: UIImage) -> Color? {
        guard let cg = image.cgImage else { return nil }
        let side = 24
        var px = [UInt8](repeating: 0, count: side * side * 4)
        let drawn = px.withUnsafeMutableBytes { raw -> Bool in
            guard let ctx = CGContext(
                data: raw.baseAddress,
                width: side,
                height: side,
                bitsPerComponent: 8,
                bytesPerRow: side * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
            ) else { return false }
            ctx.interpolationQuality = .medium
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: side, height: side))
            return true
        }
        guard drawn else { return nil }

        struct Bin {
            var weight = 0.0
            var r = 0.0
            var g = 0.0
            var b = 0.0
        }
        var bins = [Bin](repeating: Bin(), count: 12)
        var avgR = 0.0, avgG = 0.0, avgB = 0.0, avgCount = 0.0
        for i in stride(from: 0, to: px.count, by: 4) {
            guard Double(px[i + 3]) / 255 > 0.4 else { continue }
            let r = Double(px[i]) / 255
            let g = Double(px[i + 1]) / 255
            let b = Double(px[i + 2]) / 255
            avgR += r
            avgG += g
            avgB += b
            avgCount += 1

            let maxC = max(max(r, g), b), minC = min(min(r, g), b)
            let l = (maxC + minC) / 2
            guard l > 0.1, l < 0.92 else { continue }
            let d = maxC - minC
            guard d > 0.03 else { continue }
            let s = l > 0.5 ? d / (2 - maxC - minC) : d / (maxC + minC)
            guard s > 0.08 else { continue }
            let h: Double
            if maxC == r {
                h = ((g - b) / d + (g < b ? 6 : 0)) / 6
            } else if maxC == g {
                h = ((b - r) / d + 2) / 6
            } else {
                h = ((r - g) / d + 4) / 6
            }
            // Weight saturated mid-tone pixels, so one vivid part of the cover wins over large dark/neutral areas.
            let weight = s * s * s * (1 - abs(l - 0.55))
            let k = min(11, max(0, Int(h * 12)))
            bins[k].weight += weight
            bins[k].r += r * weight
            bins[k].g += g * weight
            bins[k].b += b * weight
        }

        let best = bins.max { $0.weight < $1.weight }
        if let best, best.weight > 0.05 {
            return tune(r: best.r / best.weight, g: best.g / best.weight, b: best.b / best.weight)
        }
        guard avgCount > 0 else { return nil }
        return tune(r: avgR / avgCount, g: avgG / avgCount, b: avgB / avgCount)
    }

    nonisolated static func tune(r: Double, g: Double, b: Double) -> Color {
        let maxC = max(max(r, g), b), minC = min(min(r, g), b)
        let baseL = (maxC + minC) / 2
        let d = maxC - minC
        var s = d == 0 ? 0.0 : (baseL > 0.5 ? d / (2 - maxC - minC) : d / (maxC + minC))
        var h = 0.0
        if d > 0 {
            if maxC == r {
                h = ((g - b) / d + (g < b ? 6 : 0)) / 6
            } else if maxC == g {
                h = ((b - r) / d + 2) / 6
            } else {
                h = ((r - g) / d + 4) / 6
            }
        }
        if s >= 0.06 {
            s = min(0.78, max(s * 1.15, 0.3))
        } else {
            s = 0
        }
        let l = s == 0 ? 0.72 : min(max(baseL, 0.52), 0.72)
        return Color(UIColor(hue: CGFloat(h), saturation: CGFloat(s), lightness: CGFloat(l), alpha: 1))
    }
}
