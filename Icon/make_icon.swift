// Gera o ícone do SmoothScroll (PNG 1024x1024).
// Uso: swift Icon/make_icon.swift saida.png
import AppKit

let size: CGFloat = 1024
let out = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "icon_1024.png"

let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size), pixelsHigh: Int(size),
                           bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                           colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
let ctx = NSGraphicsContext.current!.cgContext

// Fundo: "squircle" no grid de ícones do macOS (824pt com margem de 100).
let inset: CGFloat = 100
let rect = CGRect(x: inset, y: inset, width: size - 2 * inset, height: size - 2 * inset)
let bg = NSBezierPath(roundedRect: rect, xRadius: 185, yRadius: 185)

ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -12), blur: 30,
              color: NSColor.black.withAlphaComponent(0.35).cgColor)
NSColor.black.setFill(); bg.fill()
ctx.restoreGState()

bg.addClip()
NSGradient(colors: [NSColor(srgbRed: 0.36, green: 0.30, blue: 0.95, alpha: 1),
                    NSColor(srgbRed: 0.10, green: 0.62, blue: 0.98, alpha: 1)])!
    .draw(in: rect, angle: -65)

// Linhas de movimento (rolagem suave), à direita do mouse.
let white = NSColor.white
for (i, h) in [CGFloat(300), 220, 140].enumerated() {
    let x = 640 + CGFloat(i) * 62
    let line = NSBezierPath()
    line.move(to: CGPoint(x: x, y: size / 2 - h / 2))
    line.line(to: CGPoint(x: x, y: size / 2 + h / 2))
    line.lineWidth = 34
    line.lineCapStyle = .round
    white.withAlphaComponent(0.85 - CGFloat(i) * 0.25).setStroke()
    line.stroke()
}

// Mouse (SF Symbol).
let cfg = NSImage.SymbolConfiguration(pointSize: 440, weight: .regular)
    .applying(NSImage.SymbolConfiguration(paletteColors: [white]))
if let sym = NSImage(systemSymbolName: "computermouse.fill", accessibilityDescription: nil)?
    .withSymbolConfiguration(cfg) {
    let s = sym.size
    let r = CGRect(x: 380 - s.width / 2, y: size / 2 - s.height / 2, width: s.width, height: s.height)
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -8), blur: 24,
                  color: NSColor.black.withAlphaComponent(0.25).cgColor)
    sym.draw(in: r)
    ctx.restoreGState()
}

NSGraphicsContext.restoreGraphicsState()
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out))
print("OK: \(out)")
