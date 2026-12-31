import AppKit
import CoreGraphics
import Foundation

// Generates MacTree's macOS app icon: a dark slate squircle framing a cushion-shaded squarified treemap.

struct Tile {
    let x: Double, y: Double, w: Double, h: Double   // normalized [0, 1] inside treemap frame, top-down
    let r: Double, g: Double, b: Double              // sRGB [0, 1]
    let depth: Int
}

// Balanced recursive squarified treemap layout (top-down normalized coordinates).
let tiles: [Tile] = [
    // Left column (54% width)
    Tile(x: 0.00, y: 0.00, w: 0.54, h: 0.61, r: 0.93, g: 0.55, b: 0.16, depth: 1), // Warm amber (dominant folder)
    Tile(x: 0.00, y: 0.61, w: 0.34, h: 0.39, r: 0.18, g: 0.72, b: 0.42, depth: 1), // Emerald
    Tile(x: 0.34, y: 0.61, w: 0.20, h: 0.23, r: 0.12, g: 0.68, b: 0.64, depth: 2), // Teal
    Tile(x: 0.34, y: 0.84, w: 0.20, h: 0.16, r: 0.24, g: 0.78, b: 0.52, depth: 2), // Mint
    // Right column (46% width)
    Tile(x: 0.54, y: 0.00, w: 0.46, h: 0.44, r: 0.18, g: 0.54, b: 0.96, depth: 1), // Cobalt blue
    Tile(x: 0.54, y: 0.44, w: 0.27, h: 0.33, r: 0.88, g: 0.27, b: 0.44, depth: 1), // Rose-coral
    Tile(x: 0.81, y: 0.44, w: 0.19, h: 0.33, r: 0.58, g: 0.34, b: 0.94, depth: 2), // Violet
    Tile(x: 0.54, y: 0.77, w: 0.21, h: 0.23, r: 0.95, g: 0.73, b: 0.22, depth: 2), // Gold
    Tile(x: 0.75, y: 0.77, w: 0.14, h: 0.23, r: 0.28, g: 0.74, b: 0.96, depth: 2), // Sky
    Tile(x: 0.89, y: 0.77, w: 0.11, h: 0.13, r: 0.76, g: 0.36, b: 0.84, depth: 3), // Orchid
    Tile(x: 0.89, y: 0.90, w: 0.11, h: 0.10, r: 0.96, g: 0.44, b: 0.30, depth: 3), // Vermilion
]

func renderTreemapImage(width: Int, height: Int, gap: Double) -> CGImage {
    var pixels = [UInt8](repeating: 0, count: width * height * 4)
    // Fill floor with deep obsidian gutter color
    for i in 0..<(width * height) {
        pixels[i * 4 + 0] = 10
        pixels[i * 4 + 1] = 13
        pixels[i * 4 + 2] = 19
        pixels[i * 4 + 3] = 255
    }

    // Light vector from upper-left matching classic cushion treemap shading
    let lx = 0.34, ly = 0.44, lz = 0.83
    let lLen = sqrt(lx * lx + ly * ly + lz * lz)
    let nlx = lx / lLen, nly = ly / lLen, nlz = lz / lLen

    let wf = Double(width), hf = Double(height)
    let cornerR = max(1.0, Double(width) * 0.016)

    for tile in tiles {
        let x0 = tile.x * wf + gap
        let y0 = tile.y * hf + gap
        let x1 = (tile.x + tile.w) * wf - gap
        let y1 = (tile.y + tile.h) * hf - gap
        let tw = x1 - x0
        let th = y1 - y0
        guard tw > 1.0 && th > 1.0 else { continue }

        let ix0 = max(0, Int(floor(x0)))
        let iy0 = max(0, Int(floor(y0)))
        let ix1 = min(width - 1, Int(ceil(x1)))
        let iy1 = min(height - 1, Int(ceil(y1)))

        let ridgeH = tile.depth == 1 ? 0.56 : (tile.depth == 2 ? 0.48 : 0.42)
        let cr = min(cornerR, min(tw, th) * 0.28)

        for py in iy0...iy1 {
            let fy = Double(py) + 0.5
            let dyTop = fy - y0
            let dyBot = y1 - fy
            if dyTop < 0 || dyBot < 0 { continue }

            // Normalized [-1, 1] inside tile
            let ny = ((fy - y0) / th) * 2.0 - 1.0
            // Subtle global dome over whole treemap so nested groups feel cohesive
            let gy = (fy / hf) * 2.0 - 1.0

            for px in ix0...ix1 {
                let fx = Double(px) + 0.5
                let dxLeft = fx - x0
                let dxRight = x1 - fx
                if dxLeft < 0 || dxRight < 0 { continue }

                // Rounded-corner anti-aliased coverage
                var alpha = 1.0
                if cr > 0.5 {
                    let cx: Double
                    let cy: Double
                    var checkCorner = false
                    if dxLeft < cr && dyTop < cr { cx = x0 + cr; cy = y0 + cr; checkCorner = true }
                    else if dxRight < cr && dyTop < cr { cx = x1 - cr; cy = y0 + cr; checkCorner = true }
                    else if dxLeft < cr && dyBot < cr { cx = x0 + cr; cy = y1 - cr; checkCorner = true }
                    else if dxRight < cr && dyBot < cr { cx = x1 - cr; cy = y1 - cr; checkCorner = true }
                    else { cx = 0; cy = 0 }
                    if checkCorner {
                        let dist = hypot(fx - cx, fy - cy)
                        alpha = min(1.0, max(0.0, cr - dist + 0.5))
                        if alpha <= 0 { continue }
                    }
                }

                let nx = ((fx - x0) / tw) * 2.0 - 1.0
                let gx = (fx / wf) * 2.0 - 1.0

                // Parabolic cushion surface derivatives (local tile cushion + subtle global cushion)
                let sx = -2.0 * ridgeH * nx - 0.18 * gx
                let sy = -2.0 * ridgeH * ny - 0.18 * gy
                let invLen = 1.0 / sqrt(sx * sx + sy * sy + 1.0)
                let nX = sx * invLen
                let nY = sy * invLen
                let nZ = invLen

                let diffuse = max(0.0, nX * nlx + nY * nly + nZ * nlz)
                // Subtle Blinn-Phong specular highlight near upper-left ridge
                let hx = nlx, hy = nly, hz = nlz + 1.0
                let hLen = sqrt(hx * hx + hy * hy + hz * hz)
                let ndoth = max(0.0, (nX * hx + nY * hy + nZ * hz) / hLen)
                let spec = pow(ndoth, 20.0) * 0.16

                let shade = 0.24 + 0.88 * diffuse
                let rr = min(1.0, max(0.0, tile.r * shade + spec))
                let gg = min(1.0, max(0.0, tile.g * shade + spec))
                let bb = min(1.0, max(0.0, tile.b * shade + spec))

                let idx = (py * width + px) * 4
                let invA = 1.0 - alpha
                pixels[idx + 0] = UInt8(round(rr * 255.0 * alpha + Double(pixels[idx + 0]) * invA))
                pixels[idx + 1] = UInt8(round(gg * 255.0 * alpha + Double(pixels[idx + 1]) * invA))
                pixels[idx + 2] = UInt8(round(bb * 255.0 * alpha + Double(pixels[idx + 2]) * invA))
                pixels[idx + 3] = 255
            }
        }
    }

    let cs = CGColorSpace(name: CGColorSpace.sRGB)!
    let ctx = CGContext(
        data: &pixels,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: width * 4,
        space: cs,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    return ctx.makeImage()!
}

func drawIcon(size px: Int) -> Data {
    let s = CGFloat(px)
    let cs = CGColorSpace(name: CGColorSpace.sRGB)!
    let ctx = CGContext(
        data: nil, width: px, height: px, bitsPerComponent: 8, bytesPerRow: px * 4,
        space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    ctx.interpolationQuality = .high
    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)

    // macOS HIG icon grid: ~824/1024 squircle centered inside canvas with soft grounding shadow
    let inset = s * 0.088
    let bgRect = CGRect(x: inset, y: inset, width: s - inset * 2, height: s - inset * 2)
    let corner = bgRect.width * 0.2237
    let bgPath = CGPath(roundedRect: bgRect, cornerWidth: corner, cornerHeight: corner, transform: nil)

    // Outer ambient shadow
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -s * 0.018), blur: s * 0.036, color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.42))
    ctx.setFillColor(CGColor(srgbRed: 0.09, green: 0.11, blue: 0.15, alpha: 1))
    ctx.addPath(bgPath)
    ctx.fillPath()
    ctx.restoreGState()

    // Base dark slate gradient clipped to squircle
    ctx.saveGState()
    ctx.addPath(bgPath)
    ctx.clip()

    let bgColors = [
        CGColor(srgbRed: 0.175, green: 0.205, blue: 0.265, alpha: 1),
        CGColor(srgbRed: 0.082, green: 0.098, blue: 0.135, alpha: 1),
    ] as CFArray
    let bgGrad = CGGradient(colorsSpace: cs, colors: bgColors, locations: [0.0, 1.0])!
    ctx.drawLinearGradient(bgGrad, start: CGPoint(x: 0, y: bgRect.maxY), end: CGPoint(x: 0, y: bgRect.minY), options: [])

    // Subtle top sheen
    let sheenColors = [
        CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.10),
        CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.0),
    ] as CFArray
    let sheenGrad = CGGradient(colorsSpace: cs, colors: sheenColors, locations: [0.0, 1.0])!
    ctx.drawLinearGradient(
        sheenGrad,
        start: CGPoint(x: 0, y: bgRect.maxY),
        end: CGPoint(x: 0, y: bgRect.maxY - bgRect.height * 0.38),
        options: []
    )

    // Recessed inner treemap frame
    let pad = bgRect.width * 0.115
    let mapRect = bgRect.insetBy(dx: pad, dy: pad)
    let mapCorner = mapRect.width * 0.115
    let mapPath = CGPath(roundedRect: mapRect, cornerWidth: mapCorner, cornerHeight: mapCorner, transform: nil)

    // Subtle recessed bezel highlight below the treemap well
    ctx.saveGState()
    let bezelRect = mapRect.insetBy(dx: -max(1.0, s * 0.008), dy: -max(1.0, s * 0.008))
    let bezelPath = CGPath(roundedRect: bezelRect, cornerWidth: mapCorner + max(1.0, s * 0.008), cornerHeight: mapCorner + max(1.0, s * 0.008), transform: nil)
    ctx.setFillColor(CGColor(srgbRed: 0.03, green: 0.04, blue: 0.06, alpha: 0.85))
    ctx.addPath(bezelPath)
    ctx.fillPath()
    ctx.restoreGState()

    // Render cushion-shaded treemap at crisp 2x supersampling (capped sensibly)
    let renderPx = max(64, min(1024, Int(round(mapRect.width * 2.0))))
    let gapPx = max(1.2, Double(renderPx) * 0.011)
    let mapImage = renderTreemapImage(width: renderPx, height: renderPx, gap: gapPx)

    ctx.saveGState()
    ctx.addPath(mapPath)
    ctx.clip()
    ctx.draw(mapImage, in: mapRect)
    ctx.restoreGState()

    // Crisp inner hairline on the treemap frame
    ctx.saveGState()
    ctx.addPath(mapPath)
    ctx.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.12))
    ctx.setLineWidth(max(0.75, s * 0.003))
    ctx.strokePath()
    ctx.restoreGState()

    // Crisp inner rim on outer squircle
    ctx.saveGState()
    let rimRect = bgRect.insetBy(dx: max(0.5, s * 0.003), dy: max(0.5, s * 0.003))
    let rimCorner = max(0, corner - max(0.5, s * 0.003))
    let rimPath = CGPath(roundedRect: rimRect, cornerWidth: rimCorner, cornerHeight: rimCorner, transform: nil)
    ctx.addPath(rimPath)
    ctx.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.16))
    ctx.setLineWidth(max(0.75, s * 0.004))
    ctx.strokePath()
    ctx.restoreGState()

    ctx.restoreGState()

    let cgImg = ctx.makeImage()!
    let rep = NSBitmapImageRep(cgImage: cgImg)
    return rep.representation(using: .png, properties: [:])!
}

let outDir = CommandLine.arguments[1]
let sizes: [(String, Int)] = [
    ("16x16", 16), ("16x16@2x", 32),
    ("32x32", 32), ("32x32@2x", 64),
    ("128x128", 128), ("128x128@2x", 256),
    ("256x256", 256), ("256x256@2x", 512),
    ("512x512", 512), ("512x512@2x", 1024),
]
for (name, px) in sizes {
    try! drawIcon(size: px).write(to: URL(fileURLWithPath: "\(outDir)/icon_\(name).png"))
}
print("icons written")
