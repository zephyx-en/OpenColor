// OpenColor: pick colors from your screen, or measure real objects with your MacBook's light sensor.
//
// Based on nocamera by Cody Collier (https://github.com/os6/nocamera, MIT license). The measuring method is his:
// hold something flat against the top of the screen, which lights it white, blinks black, then lights it again,
// while the light sensor next to the camera reads each step. The difference is the light bounced off the object.
//
// The sensor is read through private, undocumented IOKit calls, so a macOS update could break measuring, and the
// app can't go on the Mac App Store. The camera is never opened.
//
// Keys while measuring:
//   esc    return to the window   D  your colors             C  copy as hex, rgb or oklch
//   ?      how it works           M  sound on or off         W  calibrate with something white
//   space  measure now
//   In your colors: click or use the arrow keys to choose, return copies, delete removes.
import AppKit
import AVFAudio          // for the sound effects (AVAudioEngine); nothing here uses the camera
import IOKit
import IOKit.hid
import Metal
import QuartzCore
import ScreenCaptureKit

// MARK: the sensor
typealias P = UnsafeMutableRawPointer
let io = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_NOW)!
func sym<T>(_ n: String, _ t: T.Type) -> T { unsafeBitCast(dlsym(io, n)!, to: T.self) }
let create       = sym("IOHIDEventSystemClientCreate", (@convention(c) (P?) -> P?).self)
let copyServices = sym("IOHIDEventSystemClientCopyServices", (@convention(c) (P?) -> Unmanaged<CFArray>?).self)
let copyEvent    = sym("IOHIDServiceClientCopyEvent", (@convention(c) (P?, Int64, Int32, Int64) -> P?).self)
let getFloat     = sym("IOHIDEventGetFloatValue", (@convention(c) (P?, Int32) -> Double).self)
let setProp      = sym("IOHIDServiceClientSetProperty", (@convention(c) (P?, CFString, CFTypeRef) -> Bool).self)
let ALS: Int64 = 12                                       // kIOHIDEventTypeAmbientLightSensor
func field(_ i: Int32) -> Int32 { Int32(ALS << 16) | i }  // 7, 8, 9 = CIE X, Y, Z
// Terminal output: bold and dim only in a real terminal, and color swatches in 24-bit color where it's supported.
let tty = isatty(1) != 0
func ansi(_ code: String, _ s: String) -> String { tty ? "\u{1B}[\(code)m\(s)\u{1B}[0m" : s }
func bold(_ s: String) -> String { ansi("1", s) }
func dim(_ s: String) -> String { ansi("2", s) }
func out(_ s: String = "") { print(s); fflush(stdout) }
let SPIN = ["⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏"]
func fail(_ title: String, _ lines: [String], code: Int32) -> Never {
  out("  ✕ " + bold(title)); for l in lines { out("    " + dim(l)) }; out()
  alert(title, lines.joined(separator: " "))
  exit(code)
}
func alert(_ title: String, _ message: String) {
  NSApplication.shared.setActivationPolicy(.regular)
  NSApplication.shared.activate(ignoringOtherApps: true)
  let a = NSAlert(); a.messageText = title; a.informativeText = message; a.runModal()
}

// First, the lid. When it's closed (a MacBook docked to a monitor), the sensor is covered and the screen is off.
func builtInScreenOn() -> Bool {
  var n: UInt32 = 0
  guard CGGetActiveDisplayList(0, nil, &n) == .success, n > 0 else { return false }
  var ids = [CGDirectDisplayID](repeating: 0, count: Int(n))
  guard CGGetActiveDisplayList(n, &ids, &n) == .success else { return false }
  return ids.prefix(Int(n)).contains { CGDisplayIsBuiltin($0) != 0 }
}
if !builtInScreenOn() {
  fail("Open your MacBook's lid", ["OpenColor uses the light sensor next to the camera. Open the lid, then open OpenColor again."], code: 1)
}
// Find the light sensor, preferring one that's already reporting color. In a dark room a True Tone sensor can read
// zero until the screen lights up, so color is checked again once the page is lit (see sawColor).
func findSensor() -> P? {
  guard let client = create(nil), let arr = copyServices(client)?.takeRetainedValue() else { return nil }
  var found: [P] = []
  for i in 0..<CFArrayGetCount(arr) {
    guard let raw = CFArrayGetValueAtIndex(arr, i) else { continue }
    let s = P(mutating: raw)
    _ = setProp(s, "ReportInterval" as CFString, 20_000 as CFNumber)
    if copyEvent(s, ALS, 0, 0) != nil { found.append(s) }
  }
  for _ in 0..<15 {
    for s in found {
      if let e = copyEvent(s, ALS, 0, 0), getFloat(e, field(7)) + getFloat(e, field(8)) + getFloat(e, field(9)) > 0 { return s }
    }
    usleep(40_000)
  }
  return found.first
}
var sensor = findSensor()
if sensor == nil {
  fail("This Mac has no light sensor OpenColor can read", ["It needs a MacBook with True Tone:", "MacBook Pro from 2018 on, or MacBook Air from 2019 on."], code: 2)
}
var sawColor = false, noColorShown = false, shownPicks = 0
let debug = ProcessInfo.processInfo.environment["NOCAMERA_DEBUG"] != nil    // NOCAMERA_DEBUG=1 prints each scan's numbers
typealias V3 = (Double, Double, Double)
// a color as a small block in the terminal: 24-bit where the terminal supports it, else the nearest of 256 colors
let trueColor = ["truecolor", "24bit"].contains(ProcessInfo.processInfo.environment["COLORTERM"]?.lowercased() ?? "")
  || ProcessInfo.processInfo.environment["TERM_PROGRAM"] == "iTerm.app"
func swatch(_ c: V3) -> String {
  guard tty else { return "" }
  let (r, g, b) = (Int((c.0 * 255).rounded()), Int((c.1 * 255).rounded()), Int((c.2 * 255).rounded()))
  if trueColor { return "\u{1B}[48;2;\(r);\(g);\(b)m      \u{1B}[0m  " }
  let q = { (v: Int) in v < 48 ? 0 : v < 115 ? 1 : (v - 35) / 40 }
  return "\u{1B}[48;5;\(16 + 36 * q(r) + 6 * q(g) + q(b))m      \u{1B}[0m  "
}
func readXYZ() -> V3? {
  guard let e = copyEvent(sensor, ALS, 0, 0) else { return nil }
  return (getFloat(e, field(7)), getFloat(e, field(8)), getFloat(e, field(9)))
}
func mean(_ a: [V3]) -> V3 { let n = Double(max(a.count, 1)); return (a.reduce(0) { $0 + $1.0 } / n, a.reduce(0) { $0 + $1.1 } / n, a.reduce(0) { $0 + $1.2 } / n) }
func median(_ a: [Double]) -> Double { let s = a.sorted(); return s.isEmpty ? 0 : s[s.count / 2] }

// MARK: color
// The reference white. A scan lights the object with all the light the screen can give. A MacBook screen caps how
// bright a fully white screen can get, and asking for the most reaches that cap at most brightness settings, so the
// light is about the same whatever the setting. `ref` is a white object lit that way, measured on an M5 Max
// MacBook Pro. W measures your own white object instead and remembers it.
var ref: V3 = (641.7, 674.2, 712.8)
let factoryWhite: V3 = (641.7, 674.2, 712.8)
// Bright enough, and close enough in tint to the factory white, to really be something white.
func looksWhite(_ d: V3) -> Bool {
  let sum = d.0 + d.1 + d.2, base = factoryWhite.0 + factoryWhite.1 + factoryWhite.2
  guard sum > 0, d.1 > factoryWhite.1 * 0.3 else { return false }
  return abs(d.0 / sum - factoryWhite.0 / base) < 0.08 && abs(d.1 / sum - factoryWhite.1 / base) < 0.08
}
var calibrated = false, calibratePending = false
func savedPendingWhite() -> V3? {
  guard let a = UserDefaults.standard.array(forKey: "oc.pendingWhite") as? [Double], a.count == 3 else { return nil }
  return (a[0], a[1], a[2])
}
var lastRejected: V3? = savedPendingWhite() {
  didSet {
    if let w = lastRejected { UserDefaults.standard.set([w.0, w.1, w.2], forKey: "oc.pendingWhite") }
    else { UserDefaults.standard.removeObject(forKey: "oc.pendingWhite") }
  }
}
if let a = UserDefaults.standard.array(forKey: "nocamera.white") as? [Double], a.count == 3, a[1] > factoryWhite.1 * 0.1 {
  ref = (a[0], a[1], a[2]); calibrated = true
}
func lin(_ c: Double) -> Double { c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
func gam(_ v: Double) -> Double { let c = max(0, min(1, v)); return c <= 0.0031308 ? 12.92 * c : 1.055 * pow(c, 1 / 2.4) - 0.055 }
func rgb(_ d: V3) -> V3 {
  var X = d.0 / ref.0 * 0.9505, Y = d.1 / ref.1, Z = d.2 / ref.2 * 1.089
  let top = max(X / 0.9505, Y, Z / 1.089)
  if top > 1 { X /= top; Y /= top; Z /= top }             // a closer object reads brighter, so cap it at white
  return (gam(3.2406 * X - 1.5372 * Y - 0.4986 * Z), gam(-0.9689 * X + 1.8758 * Y + 0.0415 * Z), gam(0.0557 * X - 0.2040 * Y + 1.0570 * Z))
}
func labOf(_ c: V3) -> V3 {
  let (R, G, B) = (lin(c.0), lin(c.1), lin(c.2))
  let x = (0.4124 * R + 0.3576 * G + 0.1805 * B) / 0.9505, y = 0.2126 * R + 0.7152 * G + 0.0722 * B, z = (0.0193 * R + 0.1192 * G + 0.9505 * B) / 1.089
  func f(_ t: Double) -> Double { t > 0.008856 ? pow(t, 1.0 / 3) : 7.787 * t + 16.0 / 116 }
  return (116 * f(y) - 16, 500 * (f(x) - f(y)), 200 * (f(y) - f(z)))
}
func fromHex(_ h: Int) -> V3 { (Double((h >> 16) & 255) / 255, Double((h >> 8) & 255) / 255, Double(h & 255) / 255) }
func hexOf(_ c: V3) -> String { String(format: "#%02X%02X%02X", Int((c.0 * 255).rounded()), Int((c.1 * 255).rounded()), Int((c.2 * 255).rounded())) }
func oklch(_ c: V3) -> String {
  let (r, g, b) = (lin(c.0), lin(c.1), lin(c.2))
  let l = cbrt(0.4122214708 * r + 0.5363325363 * g + 0.0514459929 * b), m = cbrt(0.2119034982 * r + 0.6806995451 * g + 0.1073969566 * b), s = cbrt(0.0883024619 * r + 0.2817188376 * g + 0.6299787005 * b)
  let L = 0.2104542553 * l + 0.7936177850 * m - 0.0040720468 * s, A = 1.9779984951 * l - 2.4285922050 * m + 0.4505937099 * s, B = 0.0259040371 * l + 0.7827717662 * m - 0.8086757660 * s
  let h = (atan2(B, A) * 180 / .pi + 360).truncatingRemainder(dividingBy: 360)
  return String(format: "oklch(%.1f%% %.3f %.1f)", L * 100, hypot(A, B), h)
}
let FORMATS: [(V3) -> String] = [hexOf, { c in "rgb \(Int((c.0 * 255).rounded())) \(Int((c.1 * 255).rounded())) \(Int((c.2 * 255).rounded()))" }, oklch]
var fmt = 0
func oklab(_ c: V3) -> V3 {
  let (r, g, b) = (lin(c.0), lin(c.1), lin(c.2))
  let l = cbrt(0.4122214708 * r + 0.5363325363 * g + 0.0514459929 * b), m = cbrt(0.2119034982 * r + 0.6806995451 * g + 0.1073969566 * b), s = cbrt(0.0883024619 * r + 0.2817188376 * g + 0.6299787005 * b)
  return (0.2104542553 * l + 0.7936177850 * m - 0.0040720468 * s, 1.9779984951 * l - 2.4285922050 * m + 0.4505937099 * s, 0.0259040371 * l + 0.7827717662 * m - 0.8086757660 * s)
}
func fromOklab(_ L: Double, _ a: Double, _ b: Double) -> V3 {
  let l = pow(L + 0.3963377774 * a + 0.2158037573 * b, 3), m = pow(L - 0.1055613458 * a - 0.0638541728 * b, 3), s = pow(L - 0.0894841775 * a - 1.2914855480 * b, 3)
  return (gam(4.0767416621 * l - 3.3077115913 * m + 0.2309699292 * s), gam(-1.2684380046 * l + 2.6097574011 * m - 0.3413193965 * s), gam(-0.0041960863 * l - 0.7034186147 * m + 1.7076147010 * s))
}
// The text color for a chip: the chip's own hue, very dark or nearly white, whichever reads better on it. On every
// color the worse of the two still has at least 4:1 contrast.
func inkFor(_ c: V3, dark: Bool) -> V3 {
  let (L, a, b) = oklab(c), C = hypot(a, b), h = atan2(b, a)
  let (L2, C2) = dark ? (min(0.3, max(0.2, L - 0.5)), min(C * 0.75, 0.09)) : (0.975, min(C * 0.3, 0.03))
  return fromOklab(L2, C2 * cos(h), C2 * sin(h))
}
func contrast(_ a: V3, _ b: V3) -> Double { let x = luma(a), y = luma(b); return (max(x, y) + 0.05) / (min(x, y) + 0.05) }
func isLight(_ c: V3) -> Bool { contrast(c, inkFor(c, dark: true)) >= contrast(c, inkFor(c, dark: false)) }
func ink(_ c: V3) -> V3 { inkFor(c, dark: isLight(c)) }
func ns(_ c: V3, _ a: CGFloat = 1) -> NSColor { NSColor(srgbRed: c.0, green: c.1, blue: c.2, alpha: a) }
func luma(_ c: V3) -> Double { 0.2126 * lin(c.0) + 0.7152 * lin(c.1) + 0.0722 * lin(c.2) }
struct Pick { let c: V3; let n: Int; let when: Date }
func loadPicks() -> [Pick] {
  (UserDefaults.standard.array(forKey: "nocamera.picks") as? [[Double]] ?? []).compactMap { a in
    a.count == 5 ? Pick(c: (a[0], a[1], a[2]), n: Int(a[3]), when: Date(timeIntervalSince1970: a[4])) : nil
  }
}
var picksChanged: (() -> Void)?
var picks: [Pick] = [] {
  didSet {
    if picks.count > 500 { picks.removeFirst(picks.count - 500) }
    UserDefaults.standard.set(picks.map { [$0.c.0, $0.c.1, $0.c.2, Double($0.n), $0.when.timeIntervalSince1970] }, forKey: "nocamera.picks")
    picksChanged?()
  }
}
picks = loadPicks()

// MARK: preferences
let PREF_KEYS = ["oc.theme", "oc.format", "oc.sound", "oc.popup", "oc.updates"]
let PICK_FORMATS = ["HEX", "RGB", "HSL", "HSB", "CMYK", "OKLCH", "SwiftUI", "UIKit", "AppKit"]
func flag(_ key: String) -> Bool { UserDefaults.standard.object(forKey: key) as? Bool ?? true }   // every switch starts on
func themeChoice() -> String { UserDefaults.standard.string(forKey: "oc.theme") ?? "system" }
func pickFormat() -> String { UserDefaults.standard.string(forKey: "oc.format") ?? "HEX" }
func darkNow() -> Bool {
  switch themeChoice() {
  case "dark": return true
  case "light": return false
  default: return UserDefaults.standard.string(forKey: "AppleInterfaceStyle") == "Dark"
  }
}
var isDark = darkNow()
// the interface is written in light-mode grays; dark mode turns each one over. The measuring screen never does.
func tone(_ w: CGFloat) -> CGFloat { isDark ? 0.09 + (1 - w) * 0.86 : w }
func paper(_ w: CGFloat, _ a: CGFloat = 1) -> NSColor { NSColor(white: tone(w), alpha: a) }
func uiAppearance() -> NSAppearance? { NSAppearance(named: isDark ? .darkAqua : .aqua) }

// MARK: the light (drawn with Metal in extended dynamic range, so it can be brighter than white)
let MSL = """
#include <metal_stdlib>
using namespace metal;
struct U { float swellI, swellR, t, haloI, haloR, breath, scan, pourR, rimI, cx, rimW, peak; float4 bg; float4 pour; float4 mark; };
struct VO { float4 pos [[position]]; };
vertex VO v(uint i [[vertex_id]]) { float2 q[3] = { float2(-1, -1), float2(3, -1), float2(-1, 3) }; VO o; o.pos = float4(q[i], 0, 1); return o; }
fragment float4 f(VO in [[stage_in]], constant U& u [[buffer(0)]]) {
  if (u.scan > 0.5) { float b = u.breath * u.peak; return float4(b, b, b, 1); }
  float2 d = in.pos.xy - float2(u.cx, 0);
  float r = length(d);
  float3 col = u.bg.rgb;
  // The light: a wide, soft band coming down from the notch, brighter than white. It's the lamp that lets the sensor
  // notice what's held there. It's wider than it is tall, so it looks like light from the top edge rather than a
  // flash at the camera.
  float2 q = float2(d.x / (u.haloR * 2.6), d.y / u.haloR);
  float hr2 = dot(q, q);
  float g = u.haloI * (exp(-hr2) + 0.18 * exp(-sqrt(hr2) / 2.2));
  // The swell, as something comes close: the same band reaching further down the screen, past the edge of what's
  // held there. It stays off the glass right at the sensor, so its own light can't look like something being there.
  float2 q2 = float2(d.x / (u.swellR * 2.6), d.y / u.swellR);
  float s2 = dot(q2, q2);
  float reach = smoothstep(u.haloR * 0.9, u.haloR * 1.9, length(float2(d.x / 2.6, d.y)));
  g += u.swellI * (exp(-s2) + 0.18 * exp(-sqrt(s2) / 2.2)) * reach;
  if (u.pourR > 0) {
    float th = atan2(d.y, d.x);
    float rr = u.pourR * (1 + 0.025 * sin(5 * th + 1.7 * u.t) + 0.015 * sin(9 * th - 2.3 * u.t));
    col = mix(col, u.pour.rgb, clamp((rr - r) / 1.5 + 0.5, 0.0, 1.0));
    float e = (r - rr) / u.rimW;
    g += u.rimI * exp(-e * e);
  }
  float a = clamp(g * 3.0, 0.0, 1.0);
  col = col * (1 - a) + (1 + g) * a * float3(1.0, 0.985, 0.95);
  return float4(col, 1);
}
"""
final class LightView: NSView {
  let ml = CAMetalLayer()
  let device = MTLCreateSystemDefaultDevice()!
  var queue: MTLCommandQueue!, pipe: MTLRenderPipelineState!
  override init(frame: NSRect) {
    super.init(frame: frame)
    ml.device = device; ml.pixelFormat = .rgba16Float; ml.wantsExtendedDynamicRangeContent = true
    ml.colorspace = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)
    layer = ml; wantsLayer = true
    queue = device.makeCommandQueue()
    let lib = try! device.makeLibrary(source: MSL, options: nil)
    let d = MTLRenderPipelineDescriptor()
    d.vertexFunction = lib.makeFunction(name: "v"); d.fragmentFunction = lib.makeFunction(name: "f")
    d.colorAttachments[0].pixelFormat = .rgba16Float
    pipe = try! device.makeRenderPipelineState(descriptor: d)
  }
  required init?(coder: NSCoder) { fatalError() }
  override func makeBackingLayer() -> CALayer { ml }
  func render(_ u: [Float]) {
    let s = window?.backingScaleFactor ?? 2
    ml.contentsScale = s; ml.drawableSize = CGSize(width: bounds.width * s, height: bounds.height * s)
    guard let dr = ml.nextDrawable(), let cb = queue.makeCommandBuffer() else { return }
    let rp = MTLRenderPassDescriptor()
    rp.colorAttachments[0].texture = dr.texture; rp.colorAttachments[0].loadAction = .clear; rp.colorAttachments[0].storeAction = .store
    guard let enc = cb.makeRenderCommandEncoder(descriptor: rp) else { return }
    var uu = u
    enc.setRenderPipelineState(pipe); enc.setFragmentBytes(&uu, length: uu.count * 4, index: 0)
    enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3); enc.endEncoding()
    cb.present(dr); cb.commit()
  }
}

// MARK: words, and your colors (the deck)
func label(_ size: CGFloat, _ w: NSFont.Weight = .regular, mono: Bool = false) -> NSTextField {
  let l = NSTextField(labelWithString: "")
  l.font = mono ? NSFont.monospacedSystemFont(ofSize: size, weight: w) : NSFont.systemFont(ofSize: size, weight: w)
  l.textColor = NSColor(white: 0.07, alpha: 1); l.alphaValue = 0
  return l
}
var DECK_N = 7                       // cards shown in your colors: as many as fit, set once the screen size is known
final class DeckView: NSView {
  var sel = 0
  override func draw(_ r: NSRect) {
    NSColor(white: 0.985, alpha: 1).setFill(); bounds.fill()
    let shown = Array(picks.suffix(DECK_N)), cw: CGFloat = 212, ch: CGFloat = 214, gap: CGFloat = 24
    let total = CGFloat(shown.count) * cw + CGFloat(max(0, shown.count - 1)) * gap
    let x0 = bounds.midX - total / 2, y0 = bounds.midY - 116

    for (i, p) in shown.enumerated() {
      let selected = i == sel
      let card = NSRect(x: x0 + CGFloat(i) * (cw + gap), y: y0 + (selected ? 8 : 0), width: cw, height: 286)
      let path = NSBezierPath(roundedRect: card, xRadius: 17, yRadius: 17)
      let sh = NSShadow()
      sh.shadowBlurRadius = selected ? 28 : 16
      sh.shadowOffset = NSSize(width: 0, height: selected ? -9 : -5)
      sh.shadowColor = NSColor(white: 0, alpha: selected ? 0.15 : 0.08)
      NSGraphicsContext.saveGraphicsState()
      sh.set()
      NSColor.white.setFill(); path.fill()
      NSGraphicsContext.restoreGraphicsState()

      // Large color swatch, clipped to the rounded upper corners of the card.
      NSGraphicsContext.saveGraphicsState()
      path.addClip()
      NSColor(srgbRed: p.c.0, green: p.c.1, blue: p.c.2, alpha: 1).setFill()
      NSRect(x: card.minX, y: card.minY + 92, width: card.width, height: card.height - 92).fill()
      NSGraphicsContext.restoreGraphicsState()

      func drawText(_ string: String, x: CGFloat, y: CGFloat, font: NSFont, color: NSColor) {
        NSAttributedString(string: string, attributes: [.font: font, .foregroundColor: color]).draw(at: NSPoint(x: x, y: y))
      }
      drawText("SAVED COLOR", x: card.minX + 17, y: card.minY + 65,
               font: .systemFont(ofSize: 9, weight: .bold), color: NSColor(white: 0.48, alpha: 1))
      drawText(FORMATS[fmt](p.c), x: card.minX + 17, y: card.minY + 36,
               font: .monospacedSystemFont(ofSize: fmt == 0 ? 17 : 13, weight: .semibold),
               color: NSColor(white: 0.08, alpha: 1))
      drawText(String(format: "NO. %04d", p.n), x: card.minX + 17, y: card.minY + 16,
               font: .monospacedSystemFont(ofSize: 10, weight: .medium), color: NSColor(white: 0.57, alpha: 1))

      if selected {
        let outline = NSBezierPath(roundedRect: card.insetBy(dx: 0.75, dy: 0.75), xRadius: 17, yRadius: 17)
        NSColor(white: 0.08, alpha: 0.2).setStroke()
        outline.lineWidth = 1.5; outline.stroke()
      }
    }

    let title = picks.isEmpty ? "Your colors" : "Your colors"
    let heading = NSAttributedString(string: title, attributes: [
      .font: NSFont.systemFont(ofSize: 27, weight: .semibold),
      .foregroundColor: NSColor(white: 0.09, alpha: 1)
    ])
    heading.draw(at: NSPoint(x: bounds.midX - heading.size().width / 2, y: bounds.maxY - 112))

    let summary = picks.isEmpty ? "Your saved colors will appear here." :
      "Saved on this Mac · \(picks.count) color\(picks.count == 1 ? "" : "s")"
    let a = NSAttributedString(string: summary, attributes: [
      .font: NSFont.systemFont(ofSize: 13, weight: .medium),
      .foregroundColor: NSColor(white: 0.42, alpha: 1)
    ])
    a.draw(at: NSPoint(x: bounds.midX - a.size().width / 2, y: bounds.maxY - 139))

    let help = NSAttributedString(string: picks.isEmpty ?
      "Press esc to return and measure your first color." :
      "Click a card or use ← → to select   ·   return copies   ·   delete removes   ·   esc closes",
      attributes: [.font: NSFont.systemFont(ofSize: 12, weight: .medium),
                   .foregroundColor: NSColor(white: 0.48, alpha: 1)])
    help.draw(at: NSPoint(x: bounds.midX - help.size().width / 2, y: 58))
  }
  override func mouseDown(with e: NSEvent) {
    let pt = convert(e.locationInWindow, from: nil), n = min(picks.count, DECK_N)
    let cw: CGFloat = 212, gap: CGFloat = 24
    let total = CGFloat(n) * cw + CGFloat(max(0, n - 1)) * gap
    let x0 = bounds.midX - total / 2, y0 = bounds.midY - 116
    let i = Int(floor((pt.x - x0) / (cw + gap)))
    guard i >= 0, i < n, pt.x - x0 - CGFloat(i) * (cw + gap) <= cw,
          pt.y >= y0, pt.y <= y0 + 286 else { return }
    sel = i; needsDisplay = true
    if e.clickCount == 2 { deckCopy() }
  }
  override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }
}
// "How it works": a thin line from the notch to the sensor's live readings, then three tiles showing the path of the
// light: white light from the screen, the color that bounces back (your last one), and what the sensor read.
var lastBounce: V3? = nil
final class HowView: NSView {
  let live = NSTextField(labelWithString: ""), colorTile = NSView(), readTile = NSTextField(labelWithString: "")
  init(frame: NSRect, notchDepth: CGFloat) {
    super.init(frame: frame)
    wantsLayer = true; layer?.backgroundColor = NSColor.white.cgColor
    let W = frame.width, H = frame.height, ink = NSColor(white: 0.07, alpha: 1), soft = NSColor(white: 0.46, alpha: 1)
    func y(_ top: CGFloat, _ h: CGFloat) -> CGFloat { H - (H / 2 + top - 491) - h }    // laid out for a screen 982 points tall, kept centered
    func label(_ s: String, _ f: NSFont, _ c: NSColor, _ r: NSRect, _ align: NSTextAlignment = .left, kern: CGFloat = 0, lh: CGFloat = 1) -> NSTextField {
      let p = NSMutableParagraphStyle(); p.alignment = align; p.lineHeightMultiple = lh
      let t = NSTextField(labelWithString: ""); t.maximumNumberOfLines = 0; t.lineBreakMode = .byWordWrapping
      t.attributedStringValue = NSAttributedString(string: s, attributes: [.font: f, .foregroundColor: c, .kern: kern, .paragraphStyle: p])
      t.frame = r; addSubview(t); return t
    }
    // the label, hanging from the notch
    let top = H - max(notchDepth, 24)
    let line = NSView(frame: NSRect(x: W / 2 - 0.5, y: top - 64, width: 1, height: 56)); line.wantsLayer = true
    line.layer?.backgroundColor = NSColor(white: 0, alpha: 0.28).cgColor; addSubview(line)
    _ = label("Light sensor, beside the camera", .systemFont(ofSize: 13, weight: .medium), ink, NSRect(x: 0, y: top - 92, width: W, height: 18), .center)
    live.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular); live.textColor = soft; live.alignment = .center
    live.frame = NSRect(x: 0, y: top - 112, width: W, height: 16); addSubview(live)
    // the title and the three tiles
    _ = label("How it sees color", .systemFont(ofSize: 30, weight: .semibold), ink, NSRect(x: 0, y: y(262, 38), width: W, height: 38), .center, kern: -0.5)
    let T: CGFloat = 192, gap: CGFloat = 64, x0 = W / 2 - (3 * T + 2 * gap) / 2, ty = y(340, T)
    let caps = ["The screen shines white light on it.", "It bounces back its own color.", "The sensor beside the camera reads that light."]
    for i in 0..<3 {
      let x = x0 + CGFloat(i) * (T + gap)
      let tile = i == 1 ? colorTile : NSView()
      tile.frame = NSRect(x: x, y: ty, width: T, height: T); tile.wantsLayer = true
      let l = tile.layer!; l.cornerRadius = 18; l.masksToBounds = false
      switch i {
      case 0:  // white light: a warm glow around a white tile
        l.backgroundColor = NSColor.white.cgColor; l.borderWidth = 1; l.borderColor = NSColor(white: 0, alpha: 0.08).cgColor
        l.shadowColor = NSColor(srgbRed: 1, green: 0.93, blue: 0.78, alpha: 1).cgColor; l.shadowOpacity = 1; l.shadowRadius = 34; l.shadowOffset = .zero
      case 1:
        l.shadowOpacity = 0.28; l.shadowRadius = 22; l.shadowOffset = CGSize(width: 0, height: -14)
      default:
        l.backgroundColor = NSColor(white: 0.957, alpha: 1).cgColor
      }
      addSubview(tile)
      _ = label(String(format: "%02d", i + 1), .monospacedDigitSystemFont(ofSize: 12, weight: .medium), NSColor(white: 0.54, alpha: 1),
                NSRect(x: x, y: ty - 40, width: T, height: 16))
      _ = label(caps[i], .systemFont(ofSize: 15), ink, NSRect(x: x, y: ty - 92, width: T, height: 44), lh: 1.15)
      if i < 2 { _ = label("→", .systemFont(ofSize: 18, weight: .light), NSColor(white: 0.62, alpha: 1), NSRect(x: x + T, y: ty + T / 2 - 12, width: gap, height: 24), .center) }
    }
    readTile.font = .monospacedDigitSystemFont(ofSize: 17, weight: .medium); readTile.textColor = NSColor(white: 0.2, alpha: 1)
    readTile.maximumNumberOfLines = 3; readTile.frame = NSRect(x: x0 + 2 * (T + gap) + 26, y: ty + T / 2 - 44, width: T - 40, height: 88); addSubview(readTile)
    _ = label("The screen blinks black once to measure the room's own light, which is then subtracted. It's the sensor macOS uses for True Tone. The camera stays off.",
              .systemFont(ofSize: 14), soft, NSRect(x: W / 2 - 260, y: y(690, 44), width: 520, height: 44), .center, lh: 1.25)
    // the way back: a pill-shaped button right under the text
    let back = NSMutableAttributedString(string: "esc   ", attributes: [.font: NSFont.monospacedSystemFont(ofSize: 13, weight: .semibold), .foregroundColor: ink])
    back.append(NSAttributedString(string: "Back to measuring", attributes: [.font: NSFont.systemFont(ofSize: 15, weight: .medium), .foregroundColor: ink]))
    let b = KeyButton(title: "", target: nil, action: nil)
    b.isBordered = false; b.refusesFirstResponder = true; b.attributedTitle = back
    b.target = b; b.action = #selector(KeyButton.go); b.run = { toggleHow() }
    let bw = b.fittingSize.width + 44
    b.frame = NSRect(x: W / 2 - bw / 2, y: y(770, 40), width: bw, height: 40)
    b.wantsLayer = true; b.layer?.cornerRadius = 20; b.layer?.borderWidth = 1
    b.layer?.borderColor = NSColor(white: 0, alpha: 0.16).cgColor; b.layer?.backgroundColor = NSColor(white: 0.97, alpha: 1).cgColor
    addSubview(b)
  }
  required init?(coder: NSCoder) { fatalError() }
  // before it opens: your last color and what the sensor read for it (a red hat's numbers until you've measured one)
  func refresh() {
    let c = picks.last?.c ?? (0.867, 0.239, 0.302), r = lastBounce ?? (57.2, 33.0, 13.2)
    colorTile.layer?.backgroundColor = ns(c).cgColor; colorTile.layer?.shadowColor = ns(c).cgColor
    let p = NSMutableParagraphStyle(); p.lineHeightMultiple = 1.5
    readTile.attributedStringValue = NSAttributedString(string: String(format: "X   %.1f\nY   %.1f\nZ   %.1f", r.0, r.1, r.2),
      attributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: 17, weight: .medium), .foregroundColor: NSColor(white: 0.2, alpha: 1), .paragraphStyle: p])
  }
  // the live line: what the sensor reads right now, and the color temperature of the room's light
  func update(_ v: V3) {
    let sum = v.0 + v.1 + v.2
    var k = ""
    if sum > 0.5 {
      let x: Double = v.0 / sum, y: Double = v.1 / sum
      let n: Double = (x - 0.3320) / (0.1858 - y)
      let cct: Double = ((449.0 * n + 3525.0) * n + 6823.3) * n + 5520.33     // McCamy's formula
      k = String(format: "   ·   %.0f K", cct)
    }
    live.stringValue = String(format: "X %.1f   Y %.1f   Z %.1f", v.0, v.1, v.2) + k
  }
  override func mouseDown(with e: NSEvent) { toggleHow() }
}

// MARK: the window
final class KeyWindow: NSWindow { override var canBecomeKey: Bool { true } }
let app = NSApplication.shared
app.setActivationPolicy(.regular)
// the MacBook's own screen, where the sensor is (an external display can't light the object)
func isBuiltIn(_ s: NSScreen) -> Bool {
  (s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber).map { CGDisplayIsBuiltin($0.uint32Value) != 0 } ?? false
}
// A plain global, not a guard binding: functions declared later can't safely capture one of those.
let builtInScreen = NSScreen.screens.first(where: isBuiltIn)
if builtInScreen == nil {
  fail("OpenColor needs the MacBook's own screen", ["It reads the light sensor next to the camera.", "Open the lid and run it again."], code: 1)
}
let screen = builtInScreen!
let W = screen.frame.width, H = screen.frame.height
DECK_N = max(1, min(7, Int(W - 68) / 228))
// Everything it says while you hold something up sits in the lower half, since the top is covered by what you hold.
let promptY = round(H * 0.36)
let win = KeyWindow(contentRect: screen.frame, styleMask: [.borderless], backing: .buffered, defer: false)
win.backgroundColor = .white; win.appearance = NSAppearance(named: .aqua); win.collectionBehavior = [.fullScreenPrimary]; win.isReleasedWhenClosed = false
let root = NSView(frame: NSRect(x: 0, y: 0, width: W, height: H)); win.contentView = root
let light = LightView(frame: root.bounds); root.addSubview(light)
let prompt = label(24, .medium), copied = label(14, .medium), name = label(56, .semibold), meta = label(15, mono: true)
let sensorL = label(11, mono: true)
prompt.alignment = .center; copied.alignment = .center; sensorL.alignment = .right
prompt.frame = NSRect(x: 0, y: promptY, width: W, height: 58)
let pill = NSView(frame: NSRect(x: W / 2 - 52, y: promptY + 96, width: 104, height: 30))
pill.wantsLayer = true; pill.layer?.cornerRadius = 15; pill.alphaValue = 0
copied.frame = NSRect(x: 0, y: 6, width: 104, height: 18); copied.alphaValue = 1
pill.addSubview(copied)
name.frame = NSRect(x: 53, y: 104 + 28, width: W * 0.6, height: 68)
meta.frame = NSRect(x: 56, y: 104, width: W / 2, height: 22)
sensorL.frame = NSRect(x: W / 2, y: 66, width: W / 2 - 40, height: 16)   // above the row of keys, so they never overlap
for v in [prompt, pill, name, meta, sensorL] as [NSView] { root.addSubview(v) }
let sub = label(15), arrow = label(22, .light)
sub.alignment = .center; sub.frame = NSRect(x: W / 2 - 340, y: promptY - 88, width: 680, height: 84)
sub.maximumNumberOfLines = 3; sub.lineBreakMode = .byWordWrapping
arrow.alignment = .center; arrow.stringValue = "↑"; arrow.frame = NSRect(x: 0, y: promptY + 62, width: W, height: 28)
root.addSubview(sub); root.addSubview(arrow)
// the keys along the bottom; each one is also a button
final class KeyButton: NSButton {
  var run: () -> Void = {}
  @objc func go() { run() }
  override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }
}
let hintBar = NSStackView(); hintBar.orientation = .horizontal; hintBar.spacing = 22; hintBar.alphaValue = 0
var hintButtons: [(KeyButton, String, String)] = []
func addHint(_ key: String, _ what: String, _ run: @escaping () -> Void) {
  let b = KeyButton(title: "", target: nil, action: nil)
  b.isBordered = false; b.refusesFirstResponder = true; b.target = b; b.action = #selector(KeyButton.go)
  b.run = { if hintBar.alphaValue > 0.5 { run() } }     // hidden while measuring, so a click there does nothing
  hintBar.addArrangedSubview(b); hintButtons.append((b, key, what))
}
func paintHints(_ ink: NSColor) {
  for (b, key, what) in hintButtons {
    let a = NSMutableAttributedString(string: key + "  ", attributes: [.font: NSFont.monospacedSystemFont(ofSize: 12, weight: .semibold), .foregroundColor: ink])
    a.append(NSAttributedString(string: what, attributes: [.font: NSFont.systemFont(ofSize: 13), .foregroundColor: ink.withAlphaComponent(0.75)]))
    b.attributedTitle = a
  }
}
root.addSubview(hintBar)
func layoutHints() {
  let w = hintBar.fittingSize.width
  hintBar.frame = NSRect(x: W / 2 - w / 2, y: 30, width: w, height: 24)
}
// Progress while you hold it up: one long line just under the word, from the moment it finds something to the
// color. It stays on screen through the black blink, since the sensor only sees the light at the top. Its label is
// used only by the brightness meter.
let PW = round(min(560, W * 0.4))
let progWrap = NSView(frame: NSRect(x: W / 2 - PW / 2, y: promptY - 40, width: PW, height: 44)); progWrap.alphaValue = 0
let progLabel = label(14, .medium); progLabel.alphaValue = 1; progLabel.alignment = .center
progLabel.textColor = NSColor(white: 0.5, alpha: 1); progLabel.frame = NSRect(x: 0, y: 14, width: PW, height: 20)
progWrap.wantsLayer = true; progWrap.addSubview(progLabel)
let track = CALayer(), fill = CALayer()
track.frame = CGRect(x: 0, y: 0, width: PW, height: 4); track.cornerRadius = 2; track.backgroundColor = NSColor(white: 0.5, alpha: 0.28).cgColor
fill.frame = CGRect(x: 0, y: 0, width: 0, height: 4); fill.cornerRadius = 2; fill.backgroundColor = NSColor(white: 0.5, alpha: 1).cgColor
progWrap.layer?.addSublayer(track); progWrap.layer?.addSublayer(fill)
root.addSubview(progWrap)
// right under the word while measuring; under the two lines of explanation for the brightness meter
func placeProgress(underSub: Bool) { progWrap.setFrameOrigin(NSPoint(x: W / 2 - PW / 2, y: underSub ? promptY - 150 : promptY - 40)) }
func tintProgress(_ c: NSColor) {
  progLabel.textColor = c; fill.backgroundColor = c.cgColor; track.backgroundColor = c.withAlphaComponent(0.25).cgColor
}
func progress(_ f: Double, _ text: String) {
  CATransaction.begin(); CATransaction.setDisableActions(true)
  fill.frame = CGRect(x: 0, y: 0, width: PW * max(0, min(1, f)), height: 4)
  CATransaction.commit()
  if progLabel.stringValue != text { progLabel.stringValue = text }
}
let deck = DeckView(frame: root.bounds)
deck.isHidden = true
deck.alphaValue = 0
deck.wantsLayer = true
root.addSubview(deck)
var deckTransitioning = false
let how = HowView(frame: root.bounds, notchDepth: screen.safeAreaInsets.top); how.isHidden = true; root.addSubview(how)
func overlayOpen() -> Bool { !deck.isHidden || !how.isHidden }
// The measuring canvas stays at the MacBook's native screen dimensions. The launcher uses
// an independent image preview, never a resized/reparented version of this live view.
win.setFrame(screen.frame, display: true)
win.orderOut(nil)
app.activate(ignoringOtherApps: true)

final class LauncherAction: NSObject, NSWindowDelegate, NSApplicationDelegate {
  func windowShouldClose(_ sender: NSWindow) -> Bool {
    // The red close control hides the window; the app stays in the menu bar.
    closeLauncher()
    return false
  }
  // System Settings offers "Quit & Reopen" after the permission changes; make sure the reopen happens
  func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
    if let intro = onboarding, intro.step == .screen, intro.asked { reopenAfterExit() }
    return .terminateNow
  }
  func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
  func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
    if !inMeasuringMode { openWindow() }
    return false
  }
}
var launcherWindow: KeyWindow!
var launcherAction: LauncherAction!
var inMeasuringMode = false
func showLauncher() {
  guard inMeasuringMode else { return }
  inMeasuringMode = false
  settingWhite = false
  if state == .hold || state == .scan { backToWatching(cool: 0.6) }
  win.orderOut(nil)
  app.presentationOptions = []
  launcherWindow.makeKeyAndOrderFront(nil)
  app.activate(ignoringOtherApps: true)
  NSCursor.unhide()
  playEntrance()
}
func enterMeasuringMode() {
  guard !inMeasuringMode else { return }
  inMeasuringMode = true
  toast?.orderOut(nil)
  app.setActivationPolicy(.regular)
  start = Date()
  cooldownUntil = Date().addingTimeInterval(0.8)
  launcherWindow.orderOut(nil)
  win.setFrame(screen.frame, display: true)
  win.makeKeyAndOrderFront(nil)
  app.presentationOptions = [.hideDock, .hideMenuBar]
  NSCursor.setHiddenUntilMouseMoves(true)
  app.activate(ignoringOtherApps: true)
  if calibratePending {
    calibratePending = false
    DispatchQueue.main.asyncAfter(deadline: .now() + 1) { if inMeasuringMode { setWhite() } }
  }
}
func fade(_ v: NSView, _ a: CGFloat, _ d: Double = 0.45) { NSAnimationContext.runAnimationGroup { c in c.duration = d; v.animator().alphaValue = a } }

// MARK: sound: short tones generated here rather than loaded from files (mallet notes, a rising chord, a drop). M turns them off.
final class Sfx {
  let engine = AVAudioEngine(), fmt = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
  var players: [AVAudioPlayerNode] = [], riser = AVAudioPlayerNode(), next = 0, buf: [String: AVAudioPCMBuffer] = [:], on = true
  init() {
    for p in (0..<5).map({ _ in AVAudioPlayerNode() }) + [riser] { engine.attach(p); engine.connect(p, to: engine.mainMixerNode, format: fmt); if p !== riser { players.append(p) } }
    engine.mainMixerNode.outputVolume = 0.7
  }
  func start() { if (try? engine.start()) != nil { (players + [riser]).forEach { $0.play() } } }
  func make(_ name: String, _ dur: Double, _ f: (Double) -> Double) {
    let n = AVAudioFrameCount(dur * 48_000), b = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: n)!
    b.frameLength = n
    for i in 0..<Int(n) { let v = Float(f(Double(i) / 48_000)); b.floatChannelData![0][i] = v; b.floatChannelData![1][i] = v }
    buf[name] = b
  }
  func play(_ name: String) {
    guard on, engine.isRunning, let b = buf[name] else { return }
    let p = players[next]; next = (next + 1) % players.count
    p.scheduleBuffer(b, at: nil, options: .interrupts)
  }
  func rise() { guard on, engine.isRunning, let b = buf["rise"] else { return }; riser.scheduleBuffer(b, at: nil, options: .interrupts); riser.volume = 1 }
  func stopRise() { riser.stop(); riser.play() }
}
let sfx = Sfx()
// a mallet: a soft attack and the partials of a wooden bar (1 : 3.93 : 9.2), each dying away faster than the last
func mallet(_ t: Double, _ f: Double, _ d: Double) -> Double {
  guard t >= 0 else { return 0 }
  let p1 = sin(2 * .pi * f * t) * exp(-t / d)
  let p2 = 0.32 * sin(2 * .pi * f * 3.93 * t) * exp(-t / (d * 0.35))
  let p3 = 0.08 * sin(2 * .pi * f * 9.2 * t) * exp(-t / (d * 0.12))
  return min(1, t / 0.003) * (p1 + p2 + p3)
}
sfx.make("tick", 0.08) { 0.09 * mallet($0, 2_637, 0.02) }                                          // a key, a step
sfx.make("lock", 0.5) { 0.2 * (mallet($0, 1_318.5, 0.12) + 0.8 * mallet($0 - 0.06, 1_975.5, 0.14)) } // it found something
sfx.make("blink", 0.3) { t in                                                                      // the black blink:
  let phase: Double = 2 * Double.pi * (170 * t - 300 * t * t)                                      // a low thump, falling
  return 0.4 * sin(phase) * exp(-t / 0.06) * min(1, t / 0.004)
}
sfx.make("rise", 2.0) { t in                                                                       // the measurement:
  let g = pow(2, t / 1.9), env = min(1, t / 0.35) * max(0, min(1, (1.95 - t) / 0.15))              // a chord rising an octave
  let trem = 1 + 0.12 * sin(2 * .pi * 5 * t), k = 2 * Double.pi * 220 * (1.9 / log(2)) * (g - 1)
  return 0.035 * env * trem * (sin(k) + 0.5 * sin(1.5 * k) + 0.35 * sin(2 * k))
}
sfx.make("done", 1.6) { t in                                                                       // got it: four notes up
  let notes: [(Double, Double)] = [(1_046.5, 0), (1_318.5, 0.07), (1_568, 0.14), (2_093, 0.21)]
  var v = 0.0
  for (f, o) in notes { v += 0.17 * mallet(t - o, f, 0.45) }
  let after = max(0, t - 0.2), swell = min(1, after / 0.15) * exp(-after / 0.7)                   // and a soft chord under them
  for (f, _) in notes.prefix(3) { v += 0.018 * swell * sin(2 * .pi * f * t) }
  return v
}
sfx.make("pop", 0.12) { t in                                                                       // copied: a water drop
  let phase: Double = 2 * Double.pi * (600 * t + 8_000 * t * t)
  return 0.17 * sin(phase) * exp(-t / 0.03) * min(1, t / 0.002)
}
sfx.make("fail", 0.6) { 0.16 * (mallet($0, 880, 0.15) + mallet($0 - 0.12, 698.5, 0.2)) }          // try again: two notes down
sfx.on = flag("oc.sound")
sfx.start()
// headphones plugged in or unplugged: the engine stops, so start it again
NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: sfx.engine, queue: .main) { _ in sfx.start() }
func haptic(_ p: NSHapticFeedbackManager.FeedbackPattern) { NSHapticFeedbackManager.defaultPerformer.perform(p, performanceTime: .now) }

// MARK: the motion sensor (pauses while the Mac is being moved; read-only, no admin password)
var acc: V3 = (0, 0, 0), accSlow: V3 = (0, 0, 0), accSeen = false, lastMove = Date.distantPast, accEnergy = 0.0
do {
  var it: io_iterator_t = 0
  IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("AppleSPUHIDDriver"), &it)
  while case let svc = IOIteratorNext(it), svc != 0 {
    for (k, v) in [("SensorPropertyReportingState", 1), ("SensorPropertyPowerState", 1), ("ReportInterval", 10_000)] {
      IORegistryEntrySetCFProperty(svc, k as CFString, v as CFNumber)
    }
    IOObjectRelease(svc)
  }
}
let hid = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
IOHIDManagerSetDeviceMatching(hid, [kIOHIDPrimaryUsagePageKey: 0xFF00, kIOHIDPrimaryUsageKey: 3] as CFDictionary)
IOHIDManagerRegisterInputReportCallback(hid, { _, _, _, _, _, report, len in
  guard len >= 18 else { return }
  func i32(_ o: Int) -> Double { var v: Int32 = 0; memcpy(&v, report + o, 4); return Double(Int32(littleEndian: v)) / 65536.0 }
  acc = (i32(6), i32(10), i32(14))
  if !accSeen { accSlow = acc; accSeen = true }
}, nil)
IOHIDManagerScheduleWithRunLoop(hid, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
IOHIDManagerOpen(hid, IOOptionBits(kIOHIDOptionsTypeNone))
// Moving: sustained motion, not a single bump.
func moving(_ now: Date) -> Bool {
  guard accSeen else { return false }
  accSlow = (accSlow.0 + 0.02 * (acc.0 - accSlow.0), accSlow.1 + 0.02 * (acc.1 - accSlow.1), accSlow.2 + 0.02 * (acc.2 - accSlow.2))
  let dx = acc.0 - accSlow.0, dy = acc.1 - accSlow.1, dz = acc.2 - accSlow.2
  // Pressing something against the screen, a wobbly table or typing gives short jolts that fade within a fraction
  // of a second, while carrying or tilting the Mac keeps going. So this follows a smoothed level of motion (over
  // about a quarter second) with each jolt capped, and only sustained motion counts. Small shifts during a scan
  // are caught anyway by comparing its two white readings.
  let d = min((dx * dx + dy * dy + dz * dz).squareRoot(), 0.3)
  accEnergy += 0.06 * (d - accEnergy)
  if accEnergy > 0.05 { lastMove = now }
  return now.timeIntervalSince(lastMove) < 0.6
}

// MARK: how bright the screen is
// The brightness setting (0 to 1, the one the brightness keys and auto-brightness change), read through
// DisplayServices, the private framework the brightness keys use. Below half, the screen can't reach its cap even at
// its HDR maximum (at 22%, a red hat read 30 times dimmer than at 100%), so nocamera asks for at least half.
typealias GetBrightness = @convention(c) (UInt32, UnsafeMutablePointer<Float>) -> Int32
let getBrightness: GetBrightness? = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_NOW)
  .flatMap { dlsym($0, "DisplayServicesGetBrightness") }.map { unsafeBitCast($0, to: GetBrightness.self) }
let displayID = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? CGMainDisplayID()
func brightnessSetting() -> Double? {
  guard let f = getBrightness else { return nil }
  var b: Float = 0
  return f(displayID, &b) == 0 ? Double(b) : nil
}
var setting = -1.0, dimBlocked = false, brightNow = -1.0, lastBrightCheck = Date.distantPast

// MARK: the sequence
// The steps: watching → hold (something is close and still) → scan (bright white, one black blink, white again)
// → pour (the color fills the screen) → watching again, over the new color.
//
// How it knows something is there. `room` is what the sensor reads with nothing close. It's learned only while nothing
// is close and kept until the screen or the room changes.
//
// In a dim room the screen is the main light, so a thing held to the glass reads well above the room: the screen's
// light bounces back off it. "There" is far above the room and "gone" is back near it, with a gap between the two
// lines, so a reading that wobbles near one of them can't flip back and forth. A reading that falls is the room
// getting darker (or the screen, once a color fills it), so the room level follows it down.
//
// In a lit room the room's light is most of the reading. A thing pressed flat blocks that light and bounces back
// the screen's, and the two can come out about even, so the level alone can miss it. Two more signs are used there:
//   - a deep fall below the room (something covering the sensor), and
//   - a probe: every 1.3 seconds the glow brightens for a moment. Room light doesn't change with the glow, but light
//     bounced off something against the glass does. If the reading rises with the glow, something is there.
//
// After a measurement it waits for the thing to be taken away before it will measure again.
enum S { case watching, hold, scan, pour }
enum Lock { case rise, cover, probe }              // how it knew something was there
var state = S.watching, t0 = Date(), near = 0, settingWhite = false, measureNow = false, lockKind = Lock.rise, byKey = false
var bg: V3 = (1, 1, 1), chip: V3? = nil, newC: V3 = (1, 1, 1), prox = 0.0, lastSensorText = Date.distantPast
var recent: [Double] = [], samples: [[V3]] = [[], [], []], scanPeak = 1.0, edr = 1.0, live: V3 = (0, 0, 0)
var room = -1.0, armed = true, awayFrames = 0, fails = 0, liftHintAt = Date.distantFuture, lastCancel = Date.distantPast
var cooldownUntil = Date().addingTimeInterval(0.6), msgUntil: Date? = nil, wasMoving = false, sensorMissing = 0
let LIT = 25.0                                     // a room this bright (with the white page) counts as lit
func lit() -> Bool { room >= LIT }
func presentLine() -> Double { max(room * 1.8, room + 10) }
func awayLine() -> Double { max(room * 1.35, room + 5) }
func coverLine() -> Double { lit() ? room * 0.45 : -1 }

// The probe (lit rooms only) compares the reading just before the glow brightens with the reading at its peak. What
// a probe adds with nothing there (the glow's own light reaching the sensor) is learned as it goes: it's taken as
// the second smallest of the last eight. Until a scan has confirmed one, it's assumed to be at most 10%.
let PROBE = 0.6
var probeAt = Date(), probePre: [Double] = [], probeTop: [Double] = [], probeDeltas: [Double] = []
var probeCalibrated = false, probeLast = 0.0, probeBase = 0.0, probeStrong = false
var hits = 0, nopes = 0, lastProbe: Bool? = nil, probeSaysThere = false
func probing() -> Bool { state == .watching && lit() && !overlayOpen() && !dimBlocked }
func probeLevel(_ now: Date) -> Double {           // 0 to 1: how bright the probe has made the glow right now
  guard probing() else { return 0 }
  let x = now.timeIntervalSince(probeAt)
  guard x >= 0, x <= PROBE else { return 0 }
  let s = sin(.pi * x / PROBE); return s * s
}
func inProbe(_ now: Date) -> Bool { let x = now.timeIntervalSince(probeAt); return x >= -0.02 && x < PROBE + 0.3 }
func resetProbe(_ at: Date) { probeAt = at; probePre = []; probeTop = []; hits = 0; nopes = 0; lastProbe = nil; probeSaysThere = false }
// called every frame while probing; returns whether something is there when a probe ends
func probe(_ now: Date, _ y: Double) -> Bool? {
  let x = now.timeIntervalSince(probeAt)
  if x >= -0.2 && x < 0 { probePre.append(y) }
  else if x >= 0.22 && x < 0.4 { probeTop.append(y) }
  else if x >= PROBE + 0.1 {
    probeAt = now.addingTimeInterval(0.6)
    defer { probePre = []; probeTop = [] }
    guard probePre.count >= 6, probeTop.count >= 6 else { return nil }
    let b = probePre.reduce(0, +) / Double(probePre.count), t = probeTop.reduce(0, +) / Double(probeTop.count)
    let d = max(0, t - b)
    probeBase = b; probeLast = d; probeDeltas = Array((probeDeltas + [d]).suffix(8))
    let pool = (probeDeltas + (probeCalibrated ? [] : [0.1 * b])).sorted()
    let empty = pool.count >= 3 ? pool[1] : pool[0]
    probeStrong = d > empty * 3 + max(6, 0.15 * b)
    return d > empty * 2 + max(4, 0.12 * b)
  }
  return nil
}
// the scan's three steps: white (rising from the page's white), black (the blink), then white again. The last
// TAIL seconds of each step are read.
var STEPS: [Double] = [0.9, 0.7, 0.8], RAMP = 0.12, TAIL = 0.35, POUR = 1.25, HOLD = 0.45
var TOTAL: Double { HOLD + STEPS.reduce(0, +) }     // about two seconds from "Hold still" to the color
var hintNow = ""
func ease(_ x: Double) -> Double { let c = max(0, min(1, x)); return c * c * (3 - 2 * c) }
func linV(_ c: V3) -> V3 { (lin(c.0), lin(c.1), lin(c.2)) }
let PROMPT = "Hold something against the top of the screen", SUB = "Press it flat on the glass, right where it glows.\nThe screen blinks once, then shows its color."
func inkNow(gray: Bool = false) -> NSColor {
  if let c = chip { return ns(ink(c), gray ? 0.82 : 1) }
  return NSColor(white: gray ? 0.36 : 0.07, alpha: 1)
}
// the prompt: one large centered line, with up to three lines of plain instructions under it in dark gray
func say(_ s: String, gray: Bool = false, sub subText: String = "") {
  let center = NSMutableParagraphStyle(); center.alignment = .center
  prompt.attributedStringValue = NSAttributedString(string: s, attributes: [
    .font: NSFont.systemFont(ofSize: 46, weight: .semibold), .kern: -1.3, .foregroundColor: inkNow(gray: gray), .paragraphStyle: center])
  fade(prompt, 1)
  let lines = NSMutableParagraphStyle(); lines.alignment = .center; lines.lineHeightMultiple = 1.3
  let subInk: NSColor = chip.map { ns(ink($0), 0.82) } ?? NSColor(white: 0.27, alpha: 1)
  sub.attributedStringValue = NSAttributedString(string: subText, attributes: [
    .font: NSFont.systemFont(ofSize: 18), .foregroundColor: subInk, .paragraphStyle: lines])
  fade(sub, subText.isEmpty ? 0 : 1)
}
func scanWord(_ s: String, onBlack: Bool) {
  let center = NSMutableParagraphStyle(); center.alignment = .center
  prompt.attributedStringValue = NSAttributedString(string: s, attributes: [
    .font: NSFont.systemFont(ofSize: 46, weight: .semibold), .kern: -1.3,
    .foregroundColor: NSColor(white: onBlack ? 0.42 : 0.3, alpha: 1), .paragraphStyle: center])
  prompt.alphaValue = 1
}
func sayIdle() {
  if !calibrated {
    say("Calibrate first: hold up plain white paper", sub: "Press it flat against the top of the screen. You only need to do this once."); fade(arrow, 1); return
  }
  if chip == nil { say(PROMPT, sub: SUB); fade(arrow, 1) }
  else { say("Hold up the next thing", gray: true); fade(arrow, 0) }
}
// the corner pieces and the keys take the chip's text color, or gray on the white page
func paintChrome() {
  let k: NSColor = chip.map { ns(ink($0)) } ?? NSColor(white: 0.07, alpha: 1)
  paintHints(chip == nil ? NSColor(white: 0.2, alpha: 1) : k); layoutHints()
  sensorL.textColor = chip == nil ? NSColor(white: 0.45, alpha: 1) : k.withAlphaComponent(0.72)
  arrow.textColor = chip == nil ? NSColor(white: 0.07, alpha: 0.5) : k.withAlphaComponent(0.7)
  tintProgress(chip == nil ? NSColor(white: 0.46, alpha: 1) : k)
}
func chrome(_ on: Bool, _ d: Double = 0.45) { for v in [sensorL, hintBar] as [NSView] { fade(v, on ? 1 : 0, d) } }

func showLabels(_ on: Bool) { for v in [name, meta] as [NSView] { fade(v, on && chip != nil ? 1 : 0, 0.3) } }
func note(_ s: String, sub subText: String = "", for secs: Double = 3) { say(s, gray: false, sub: subText); fade(arrow, 0); msgUntil = Date().addingTimeInterval(secs) }
func backToWatching(cool: Double) {
  state = .watching; near = 0; bg = chip ?? (1, 1, 1); recent = []; measureNow = false
  cooldownUntil = Date().addingTimeInterval(cool)
  chrome(true); showLabels(true); fade(progWrap, 0, 0.25); hintNow = ""; paintChrome(); sfx.stopRise()
  resetProbe(Date().addingTimeInterval(cool + 0.3))
}
var lastStep = -1
func startScan() {
  state = .scan; t0 = Date(); samples = [[], [], []]; lastStep = -1
  for v in [sub, arrow, pill, name, meta, sensorL, hintBar] as [NSView] { v.alphaValue = 0 }
  scanWord("Lighting it", onBlack: false)
  // light the object with everything the screen can give: it asks for more than any screen can show (see `ref`)
  edr = max(1, Double(screen.maximumExtendedDynamicRangeColorComponentValue)); scanPeak = 16
  setting = brightnessSetting() ?? -1
  tintProgress(NSColor(white: 0.5, alpha: 1))       // reads on both the white and the black
}
// a small pill for short messages, tinted faintly with its own text color so it sits lightly on the color under it
var flashID = 0
func flash(_ text: String, on under: V3? = nil, sound: String = "pop") {
  let c = under ?? chip ?? (1, 1, 1), k = ink(c)
  copied.textColor = ns(k); copied.stringValue = text; copied.alignment = .center
  let tw = ceil(copied.attributedStringValue.size().width) + 34
  pill.frame = NSRect(x: W / 2 - tw / 2, y: promptY + 96, width: tw, height: 30); copied.frame = NSRect(x: 0, y: 6, width: tw, height: 18)
  pill.layer?.backgroundColor = ns(k, isLight(c) ? 0.08 : 0.18).cgColor
  pill.layer?.borderColor = ns(k, isLight(c) ? 0.14 : 0.24).cgColor; pill.layer?.borderWidth = 1
  root.addSubview(pill, positioned: .above, relativeTo: nil)
  fade(pill, 1, 0.25); sfx.play(sound)
  flashID += 1; let id = flashID
  DispatchQueue.main.asyncAfter(deadline: .now() + 2) { if id == flashID { fade(pill, 0, 0.6) } }
}
// the color's value, large: hex, rgb or oklch (C switches); the longer ones are set a little smaller
func setValue(_ c: V3) {
  let v = FORMATS[fmt](c)
  name.attributedStringValue = NSAttributedString(string: v, attributes: [
    .font: NSFont.systemFont(ofSize: fmt == 0 ? 56 : 40, weight: .semibold), .kern: fmt == 0 ? -1.0 : -0.5, .foregroundColor: name.textColor ?? .black])
}
func showChip(_ c: V3) {
  let k = ink(c), inkC = ns(k)
  let p = Pick(c: c, n: (picks.last?.n ?? 0) + 1, when: Date()); picks.append(p)
  let df = DateFormatter(); df.dateFormat = "MMM d, HH:mm"
  meta.stringValue = String(format: "%04d", p.n) + " · " + df.string(from: p.when)
  for l in [name, copied] { l.textColor = inkC }
  setValue(c)
  meta.textColor = ns(k, 0.78); paintChrome()
  NSPasteboard.general.clearContents(); NSPasteboard.general.setString(FORMATS[fmt](c), forType: .string)
  for v in [name, meta] as [NSView] { fade(v, 1, 0.5) }; chrome(true, 0.5)
  flash("✓  Copied " + FORMATS[fmt](c))
  out("    " + swatch(c) + bold(hexOf(c)) + "  " + dim("copied")); shownPicks += 1
}
// the average with the highest and lowest fifth of each channel left out, so one odd reading can't skew it
func trimmedMean(_ a: [V3]) -> V3 {
  func trim(_ v: [Double]) -> Double {
    let s = v.sorted(), k = s.count / 5, kept = s.dropFirst(k).dropLast(k)
    return kept.reduce(0, +) / Double(max(kept.count, 1))
  }
  return (trim(a.map { $0.0 }), trim(a.map { $0.1 }), trim(a.map { $0.2 }))
}
func finishScan() {
  let w1 = trimmedMean(samples[0]), b = trimmedMean(samples[1]), w2 = trimmedMean(samples[2])
  let w = ((w1.0 + w2.0) / 2, (w1.1 + w2.1) / 2, (w1.2 + w2.2) / 2)
  let d = (max(w.0 - b.0, 0), max(w.1 - b.1, 0), max(w.2 - b.2, 0))
  let drift = abs(w1.1 - w2.1) / max(w.1 - b.1, 1e-6)          // the object moved if the two whites disagree
  if debug { out(String(format: "    brightness %.0f%%, headroom %.2f, room %.1f, white %.1f / %.1f, black %.1f, bounced X %.1f Y %.1f Z %.1f, drift %.0f%%, found by %@", setting * 100, edr, room, w1.1, w2.1, b.1, d.0, d.1, d.2, drift * 100, byKey ? "space" : "\(lockKind)")) }
  if d.1 < ref.1 * 0.07 {
    room = -1                      // nothing was there after all, so learn the room again from the lit page
    if lockKind == .probe && !byKey { probeCalibrated = true; probeDeltas = [probeLast * 1.2] }    // a probe that found "something" here shows what an empty probe looks like
    backToWatching(cool: 1.2); sfx.play("fail")
    if setting >= 0 && setting < 0.45 {
      note("Turn the brightness up", sub: "At this brightness the screen is too dim to light it. Above about half works best."); return
    }
    note("Nothing came back", sub: "Press it flat on the glass, right where it glows. Very dark things can't be read."); return
  }
  if drift > 0.2 {
    fails += 1; backToWatching(cool: 1.2); sfx.play("fail")
    if fails >= 2 { armed = false; liftHintAt = Date().addingTimeInterval(3); note("It kept moving", sub: "Take it away, then hold it still against the glass.") }
    else { note("It moved", sub: "Keep holding it still. Trying again.") }
    return
  }
  fails = 0
  if settingWhite || !calibrated {
    var repeated = false
    if let old = lastRejected, d.1 > factoryWhite.1 * 0.12 {
      let closeX = abs(d.0 - old.0) <= 0.1 * old.0, closeY = abs(d.1 - old.1) <= 0.1 * old.1, closeZ = abs(d.2 - old.2) <= 0.1 * old.2
      repeated = closeX && closeY && closeZ
    }
    if !looksWhite(d) && !repeated {
      lastRejected = d
      backToWatching(cool: 1.2); sfx.play("fail"); armed = false; liftHintAt = Date().addingTimeInterval(3)
      note("Once more to confirm", sub: "Not saved yet. Take the paper away, then press it flat again, with brightness at full.", for: 5); return
    }
    calibrated = true; ref = d; UserDefaults.standard.set([d.0, d.1, d.2], forKey: "nocamera.white"); UserDefaults.standard.synchronize(); lastRejected = nil; settingWhite = false; backToWatching(cool: 0.5); sfx.play("done"); haptic(.generic)
    armed = false; liftHintAt = Date().addingTimeInterval(3.5); note("White is set", sub: "Every color is now measured against it. Hold up anything.")
    if onboarding != nil {       // first launch: go back and finish the introduction
      DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) {
        guard let intro = onboarding, inMeasuringMode else { return }
        showLauncher()
        if intro.step == .calibrate { intro.advance() }
      }
    }
    return
  }
  progress(1, ""); fade(progWrap, 0, 0.9); scanWord("Got it", onBlack: false); sfx.play("done"); haptic(.generic)
  DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { if state == .pour { fade(prompt, 0, 0.7) } }   // the word fades as the color fills in
  lastBounce = d; newC = rgb(d); state = .pour; t0 = Date(); bg = (1, 1, 1); chip = nil
  armed = false; awayFrames = 0; liftHintAt = Date().addingTimeInterval(POUR + 3)
}

func quit() {
  if shownPicks > 0 { out() }
  out("  ✓ " + bold("Closed") + "  " + dim(picks.isEmpty ? "nothing measured" : "\(picks.count) color\(picks.count == 1 ? "" : "s") saved"))
  if picks.count > 1 { out("    " + picks.suffix(10).map { swatch($0.c) }.joined()) }
  out()
  exit(0)
}
func toggleDeck() {
  guard state == .watching || state == .hold, !deckTransitioning else { return }
  if state == .hold { backToWatching(cool: 0.5) }
  if !how.isHidden { how.isHidden = true }
  deck.sel = max(0, min(picks.count, DECK_N) - 1)
  deck.needsDisplay = true
  root.addSubview(hintBar, positioned: .above, relativeTo: deck)

  deckTransitioning = true
  if deck.isHidden {
    deck.isHidden = false
    deck.alphaValue = 0
    paintHints(hintInk()); layoutHints()
    NSAnimationContext.runAnimationGroup({ context in
      context.duration = 0.32
      context.timingFunction = CAMediaTimingFunction(name: .easeOut)
      deck.animator().alphaValue = 1
    }, completionHandler: { deckTransitioning = false })
  } else {
    NSAnimationContext.runAnimationGroup({ context in
      context.duration = 0.24
      context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
      deck.animator().alphaValue = 0
    }, completionHandler: {
      deck.isHidden = true
      paintHints(hintInk()); layoutHints()
      deckTransitioning = false
      cooldownUntil = Date().addingTimeInterval(0.6)
    })
  }
}
func cycleFormat() {
  guard state == .watching else { return }
  fmt = (fmt + 1) % FORMATS.count
  let target: V3? = deck.isHidden ? chip : deckPick()?.c
  if let c = target {
    if deck.isHidden { setValue(c) }
    NSPasteboard.general.clearContents(); NSPasteboard.general.setString(FORMATS[fmt](c), forType: .string)
    flash("✓  Copied " + FORMATS[fmt](c), on: onDeck())
  }
  deck.needsDisplay = true
}
// the selected color in your colors (it shows the most recent ones)
func deckPick() -> Pick? {
  let shown = picks.suffix(DECK_N); guard !shown.isEmpty else { return nil }
  return shown[shown.startIndex + min(deck.sel, shown.count - 1)]
}
func toggleHow() {
  guard state == .watching || state == .hold else { return }
  if state == .hold { backToWatching(cool: 0.5) }
  if !deck.isHidden { deck.isHidden = true }
  if how.isHidden { how.refresh(); how.update(live) }
  how.isHidden.toggle(); sfx.play("tick")
  if how.isHidden { cooldownUntil = Date().addingTimeInterval(0.6) }
}
let WHITE: V3 = (1, 1, 1)
func onDeck() -> V3? { deck.isHidden ? nil : WHITE }
func deckCopy() {
  guard !deck.isHidden, let p = deckPick() else { return }
  NSPasteboard.general.clearContents(); NSPasteboard.general.setString(FORMATS[fmt](p.c), forType: .string)
  flash("✓  Copied " + FORMATS[fmt](p.c), on: WHITE)
}
// Command-C: copy what's shown, in the current format, without switching formats
func copyNow() {
  if !deck.isHidden { deckCopy(); return }
  guard state == .watching, let c = chip else { return }
  NSPasteboard.general.clearContents(); NSPasteboard.general.setString(FORMATS[fmt](c), forType: .string)
  flash("✓  Copied " + FORMATS[fmt](c))
}
// the keys take the chip's text color, or dark gray on the white page and over your colors
func hintInk() -> NSColor { deck.isHidden ? (chip.map { ns(ink($0)) } ?? NSColor(white: 0.2, alpha: 1)) : NSColor(white: 0.2, alpha: 1) }
func deleteFromDeck() {
  guard !deck.isHidden, let p = deckPick(), let i = picks.firstIndex(where: { $0.n == p.n && $0.when == p.when }) else { return }
  picks.remove(at: i); deck.sel = max(0, min(deck.sel, min(picks.count, DECK_N) - 1)); deck.needsDisplay = true; sfx.play("tick")
}
addHint("esc", "Return to window") { if !how.isHidden { toggleHow() } else if !deck.isHidden { toggleDeck() } else { showLauncher() } }
addHint("D", "Your colors") { sfx.play("tick"); toggleDeck() }
addHint("C", "Copy as hex, rgb or oklch") { cycleFormat() }
func setWhite() {
  guard state == .watching || state == .hold, !overlayOpen(), !noColorShown else { return }
  if state == .hold { backToWatching(cool: 0.5) }
  sfx.play("tick"); settingWhite = true; showLabels(false); msgUntil = nil; fade(arrow, 1)
  say("Hold something white against the top of the screen", sub: "Paper, a white shirt, a napkin. Every color is then measured against it.")
}
addHint("W", "Calibrate") { setWhite() }
// while calibrating, Esc is the only control
func calibrating() -> Bool { settingWhite || !calibrated }
var hintsLocked = false
func lockHints() {
  guard hintsLocked != calibrating() else { return }
  hintsLocked = calibrating()
  for (b, key, _) in hintButtons { b.isHidden = hintsLocked && key != "esc" }
  hintBar.layoutSubtreeIfNeeded(); layoutHints()
}
addHint("?", "How it works") { toggleHow() }
func toggleSound() {
  sfx.on.toggle(); UserDefaults.standard.set(sfx.on, forKey: "oc.sound"); if !sfx.on { sfx.stopRise() } else { sfx.play("tick") }
  if let i = hintButtons.firstIndex(where: { $0.1 == "M" }) { hintButtons[i].2 = sfx.on ? "Sound on" : "Sound off" }
  paintHints(hintInk()); layoutHints()
}
addHint("M", sfx.on ? "Sound on" : "Sound off") { toggleSound() }
paintChrome(); sayIdle(); chrome(true, 0)
// MARK: - Launcher (animated start screen)
let calm = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
func gray(_ w: CGFloat, _ a: CGFloat = 1) -> CGColor { paper(w, a).cgColor }
func hue(_ h: CGFloat, _ a: CGFloat = 1) -> CGColor { NSColor(hue: h, saturation: 0.72, brightness: 1, alpha: a).cgColor }
let spectrum: [CGColor] = (0...12).map { hue(CGFloat($0 % 12) / 12) }

func loop(_ layer: CALayer, _ path: String, from: Double, to: Double, time: Double, reverses: Bool = false) {
  if calm { return }
  let a = CABasicAnimation(keyPath: path)
  a.fromValue = from; a.toValue = to; a.duration = time
  a.autoreverses = reverses; a.repeatCount = .infinity; a.isRemovedOnCompletion = false
  if reverses { a.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut) }
  layer.add(a, forKey: path)
}
// fade in and rise into place after a delay
func rise(_ layer: CALayer?, delay: Double) {
  guard let layer = layer else { return }
  let fadeIn = CABasicAnimation(keyPath: "opacity"); fadeIn.fromValue = 0; fadeIn.toValue = 1
  let move = CABasicAnimation(keyPath: "transform.translation.y"); move.fromValue = calm ? 0 : -22; move.toValue = 0
  let group = CAAnimationGroup()
  group.animations = [fadeIn, move]; group.duration = 0.65
  group.beginTime = CACurrentMediaTime() + delay; group.fillMode = .backwards
  group.timingFunction = CAMediaTimingFunction(controlPoints: 0.16, 1, 0.3, 1)
  layer.add(group, forKey: "rise")
}
func circle(_ d: CGFloat, in size: CGFloat) -> CGPath {
  CGPath(ellipseIn: CGRect(x: (size - d) / 2, y: (size - d) / 2, width: d, height: d), transform: nil)
}

// The OpenColor mark: an open spectrum ring that turns around a dot.
final class LensView: NSView {
  var run: () -> Void = {}       // easter egg: click the turning ring to hunt for a color on the screen
  override var mouseDownCanMoveWindow: Bool { false }
  override func mouseUp(with e: NSEvent) {
    let p = convert(e.locationInWindow, from: nil)
    if hypot(p.x - bounds.midX, p.y - bounds.midY) <= bounds.width * 0.41 { run() }     // on the circle itself
  }
  override func mouseDown(with e: NSEvent) {}
  let body = CALayer(), ring = CAGradientLayer(), ringMask = CAShapeLayer(), spinner = CALayer(), dot = CAShapeLayer()
  override init(frame: NSRect) {
    super.init(frame: frame)
    wantsLayer = true
    let S = frame.width, full = CGRect(x: 0, y: 0, width: S, height: S)
    body.frame = full; layer?.addSublayer(body)
    ring.type = .conic; ring.frame = full
    ring.startPoint = CGPoint(x: 0.5, y: 0.5); ring.endPoint = CGPoint(x: 0.5, y: 1); ring.colors = spectrum
    ringMask.frame = full; ringMask.path = circle(S * 0.68, in: S)
    ringMask.fillColor = nil; ringMask.strokeColor = gray(0); ringMask.lineWidth = S * 0.14
    ringMask.lineCap = .round; ringMask.strokeEnd = 0.8
    spinner.frame = full; spinner.mask = ringMask; spinner.addSublayer(ring)
    body.addSublayer(spinner)
    dot.frame = full; dot.path = circle(S * 0.24, in: S); dot.fillColor = gray(0.12); body.addSublayer(dot)
  }
  required init?(coder: NSCoder) { fatalError() }
  func resume() {
    loop(spinner, "transform.rotation.z", from: 0, to: -2 * .pi, time: 8)
    loop(dot, "transform.scale", from: 0.85, to: 1.08, time: 1.8, reverses: true)
  }
  func play() {
    resume()
    if calm { return }
    let pop = CASpringAnimation(keyPath: "transform.scale")
    pop.fromValue = 0.6; pop.toValue = 1; pop.damping = 13; pop.stiffness = 130; pop.duration = pop.settlingDuration
    body.add(pop, forKey: "pop")
  }
  // the easter egg's little celebration: the ring whirls, drops of color fly out, then `then` runs
  var bursting = false
  func burst(_ then: @escaping () -> Void) {
    if calm { then(); return }
    if bursting { return }
    bursting = true
    let S = bounds.width, mid = CGPoint(x: S / 2, y: S / 2)
    // Turn from wherever it is to the resting pose and stay there, so the still you pick from matches the window.
    let angle = (spinner.presentation()?.value(forKeyPath: "transform.rotation.z") as? NSNumber)?.doubleValue ?? 0
    spinner.removeAllAnimations(); dot.removeAllAnimations()
    let home = CABasicAnimation(keyPath: "transform.rotation.z")
    home.fromValue = angle; home.toValue = -2 * Double.pi; home.duration = 0.6
    home.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
    spinner.add(home, forKey: "home")
    for i in 0..<14 {
      let angle = CGFloat(i) / 14 * 2 * .pi, size: CGFloat = i % 2 == 0 ? 16 : 10, far = S * (i % 2 == 0 ? 0.46 : 0.41)
      let drop = CALayer()
      drop.bounds = CGRect(x: 0, y: 0, width: size, height: size); drop.cornerRadius = size / 2
      drop.backgroundColor = hue(CGFloat(i) / 14); drop.position = mid; drop.opacity = 0
      layer?.addSublayer(drop)
      let fly = CABasicAnimation(keyPath: "position")
      fly.fromValue = NSValue(point: NSPoint(x: mid.x + cos(angle) * S * 0.34, y: mid.y + sin(angle) * S * 0.34))
      fly.toValue = NSValue(point: NSPoint(x: mid.x + cos(angle) * far, y: mid.y + sin(angle) * far))
      let show = CAKeyframeAnimation(keyPath: "opacity"); show.values = [0, 1, 1, 0]; show.keyTimes = [0, 0.15, 0.6, 1]
      let group = CAAnimationGroup(); group.animations = [fly, show]; group.duration = 0.6
      group.timingFunction = CAMediaTimingFunction(name: .easeOut)
      drop.add(group, forKey: "fly")
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.62) { drop.removeFromSuperlayer() }
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.65) { [weak self] in self?.bursting = false; then() }
  }
}

func text(_ s: String, _ size: CGFloat, _ weight: NSFont.Weight, _ white: CGFloat, _ frame: NSRect) -> NSTextField {
  let t = NSTextField(labelWithString: s)
  t.font = .systemFont(ofSize: size, weight: weight); t.textColor = paper(white)
  t.alignment = .center; t.frame = frame; t.wantsLayer = true
  return t
}

// One "how to" step that lifts when the pointer is over it.
final class StepCard: NSView {
  init(frame: NSRect, number: String, title: String, detail: String) {
    super.init(frame: frame)
    wantsLayer = true
    layer?.backgroundColor = gray(0, 0.035); layer?.cornerRadius = 14
    layer?.borderWidth = 1; layer?.borderColor = gray(0, 0.06)
    let n = text(number, 13, .bold, 1, NSRect(x: 14, y: frame.height - 30, width: 20, height: 18))
    n.textColor = paper(0.45)
    addSubview(n)
    let t = text(title, 13, .semibold, 0.07, NSRect(x: 40, y: frame.height - 30, width: frame.width - 50, height: 18))
    t.alignment = .left; addSubview(t)
    let d = text(detail, 11.5, .regular, 0.4, NSRect(x: 40, y: 12, width: frame.width - 52, height: 32))
    d.alignment = .left; d.maximumNumberOfLines = 2; d.lineBreakMode = .byWordWrapping; addSubview(d)
    addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways], owner: self, userInfo: nil))
  }
  required init?(coder: NSCoder) { fatalError() }
  func lift(_ up: Bool) {
    CATransaction.begin(); CATransaction.setAnimationDuration(0.22)
    layer?.backgroundColor = gray(0, up ? 0.07 : 0.035)
    layer?.borderColor = gray(0, up ? 0.14 : 0.06)
    CATransaction.commit()
  }
  override func mouseEntered(with event: NSEvent) { lift(true) }
  override func mouseExited(with event: NSEvent) { lift(false) }
}

// Pill button with a moving shine; grows on hover and dips when pressed.
final class GlowButton: NSView {
  let pill = CAGradientLayer(), shine = CAGradientLayer()
  var run: () -> Void = {}
  init(frame: NSRect, label: String) {
    super.init(frame: frame)
    wantsLayer = true
    pill.frame = bounds; pill.cornerRadius = bounds.height / 2; pill.masksToBounds = true
    pill.colors = [gray(0.07), gray(0.07)]
    pill.startPoint = CGPoint(x: 0, y: 0.5); pill.endPoint = CGPoint(x: 1, y: 0.5)
    layer?.addSublayer(pill)
    shine.frame = bounds; shine.colors = [gray(1, 0), gray(1, 0.18), gray(1, 0)]
    shine.startPoint = CGPoint(x: 0, y: 0.5); shine.endPoint = CGPoint(x: 1, y: 0.5)
    shine.locations = [-0.4, -0.2, 0]; pill.addSublayer(shine)
    let title = CATextLayer()
    title.string = NSAttributedString(string: label, attributes: [
      .font: NSFont.systemFont(ofSize: 17, weight: .semibold), .foregroundColor: paper(1)])
    title.alignmentMode = .center; title.contentsScale = NSScreen.main?.backingScaleFactor ?? 2
    title.frame = CGRect(x: 0, y: (bounds.height - 22) / 2, width: bounds.width, height: 22)
    pill.addSublayer(title)
    addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways], owner: self, userInfo: nil))
    setAccessibilityElement(true); setAccessibilityRole(.button); setAccessibilityLabel(label)
  }
  required init?(coder: NSCoder) { fatalError() }
  override var mouseDownCanMoveWindow: Bool { false }
  func play() {
    if calm { return }
    let sweep = CABasicAnimation(keyPath: "locations")
    sweep.fromValue = [-0.4, -0.2, 0]; sweep.toValue = [1, 1.2, 1.4]; sweep.duration = 1.4
    let cycle = CAAnimationGroup()
    cycle.animations = [sweep]; cycle.duration = 3.2; cycle.repeatCount = .infinity; cycle.isRemovedOnCompletion = false
    shine.add(cycle, forKey: "sweep")
  }
  func size(_ s: CGFloat) {
    CATransaction.begin(); CATransaction.setAnimationDuration(0.18)
    pill.transform = CATransform3DMakeScale(s, s, 1)
    CATransaction.commit()
  }
  override func mouseEntered(with event: NSEvent) { size(1.05) }
  override func mouseExited(with event: NSEvent) { size(1) }
  override func mouseDown(with event: NSEvent) { size(0.96) }
  override func mouseUp(with event: NSEvent) {
    let inside = bounds.contains(convert(event.locationInWindow, from: nil))
    size(1)
    if inside { run() }
  }
  override func accessibilityPerformPress() -> Bool { run(); return true }
}

let launcherRect = NSRect(x: 0, y: 0, width: 920, height: 700)
launcherWindow = KeyWindow(contentRect: launcherRect, styleMask: [.titled, .closable, .miniaturizable, .fullSizeContentView], backing: .buffered, defer: false)
launcherWindow.title = "OpenColor"
launcherWindow.titleVisibility = .hidden
launcherWindow.titlebarAppearsTransparent = true
launcherWindow.appearance = uiAppearance()
launcherWindow.isMovableByWindowBackground = true
launcherWindow.isReleasedWhenClosed = false
launcherWindow.backgroundColor = paper(1)
launcherWindow.center()

let launchRoot = NSView(frame: launcherRect)
launchRoot.wantsLayer = true
launcherWindow.contentView = launchRoot
launchRoot.layer?.backgroundColor = gray(1)

struct Scene { let pieces: [NSView]; let lens: LensView; let start: GlowButton; let pick: GlowButton }
func makeScene() -> Scene {
  let eyebrow = text("OPENCOLOR", 11, .bold, 0.45, NSRect(x: 260, y: 650, width: 400, height: 16))
  let lens = LensView(frame: NSRect(x: 320, y: 340, width: 280, height: 280))
  let headline = text("Hold it up. Get the color.", 34, .bold, 0.07, NSRect(x: 60, y: 266, width: 800, height: 44))
  let subline = text("Your MacBook reads it with its light sensor. The camera stays off.", 14, .regular, 0.3,
                     NSRect(x: 60, y: 236, width: 800, height: 20))
  let cards: [NSView] = [
    StepCard(frame: NSRect(x: 36, y: 130, width: 272, height: 82), number: "1", title: "Brighten the screen",
             detail: "At least halfway up. The screen is the lamp."),
    StepCard(frame: NSRect(x: 324, y: 130, width: 272, height: 82), number: "2", title: "Press it flat",
             detail: "Against the glass, just under the camera."),
    StepCard(frame: NSRect(x: 612, y: 130, width: 272, height: 82), number: "3", title: "Paste the color",
             detail: "The code is copied to your clipboard.")
  ]
  let startButton = GlowButton(frame: NSRect(x: 196, y: 54, width: 256, height: 52), label: "Measure an object  →")
  let pickButton = GlowButton(frame: NSRect(x: 468, y: 54, width: 256, height: 52), label: "Pick from screen")
  let keysHint = text("return  Measure          Closing this window keeps OpenColor in the menu bar", 12, .medium, 0.4, NSRect(x: 160, y: 22, width: 600, height: 16))
  func quiet(_ title: String, _ frame: NSRect, _ run: @escaping () -> Void) -> KeyButton {
    let b = KeyButton(title: "", target: nil, action: nil)
    b.isBordered = false; b.refusesFirstResponder = true; b.target = b; b.action = #selector(KeyButton.go); b.run = run
    b.attributedTitle = NSAttributedString(string: title, attributes: [
      .font: NSFont.systemFont(ofSize: 12, weight: .medium), .foregroundColor: paper(0.4)])
    b.frame = frame; b.wantsLayer = true
    return b
  }
  let links: [NSView] = [quiet("All colors  D", NSRect(x: 672, y: 662, width: 110, height: 22)) { showLibrary() },
                         quiet("Settings  ⌘,", NSRect(x: 790, y: 662, width: 110, height: 22)) { showSettings() }]
  let pieces: [NSView] = [eyebrow, lens, headline, subline] + cards + [startButton, pickButton, keysHint] + links
  return Scene(pieces: pieces, lens: lens, start: startButton, pick: pickButton)
}
let scene = makeScene()
var pieces = scene.pieces, lens = scene.lens, startButton = scene.start, pickButton = scene.pick
pieces.forEach { launchRoot.addSubview($0) }

var launcherBusy = false
func playEntrance() {
  launcherBusy = false
  launcherWindow.alphaValue = 1
  for (view, delay) in zip(pieces, [0.05, 0.0, 0.2, 0.28, 0.38, 0.46, 0.54, 0.66, 0.72, 0.8, 0.1, 0.14]) { rise(view.layer, delay: delay) }
  lens.play()
  startButton.play()
  pickButton.play()
}
func fadeLauncher(_ then: @escaping () -> Void) {
  guard !launcherBusy else { return }
  launcherBusy = true
  NSAnimationContext.runAnimationGroup({ context in
    context.duration = calm ? 0.1 : 0.28
    context.timingFunction = CAMediaTimingFunction(name: .easeIn)
    launcherWindow.animator().alphaValue = 0
  }, completionHandler: then)
}
func startMeasuring() {
  if !calibrated && !calibratePending { askToCalibrate(); return }
  fadeLauncher { enterMeasuringMode() }
}
// The red button and Command-W: fade out and stay in the menu bar.
func closeLauncher() {
  fadeLauncher { launcherWindow.orderOut(nil); app.setActivationPolicy(.accessory) }
}

// MARK: - Menu bar, screen picker and color card
func byte(_ v: Double) -> Int { Int((max(0, min(1, v)) * 255).rounded()) }
// every way of writing a color that can be copied
func formats(_ c: V3) -> [(String, String)] {
  let (r, g, b) = c
  let hi = max(r, g, b), lo = min(r, g, b), d = hi - lo
  var h = 0.0
  if d > 0 {
    if hi == r { h = (g - b) / d } else if hi == g { h = (b - r) / d + 2 } else { h = (r - g) / d + 4 }
    h *= 60
    if h < 0 { h += 360 }
  }
  let l = (hi + lo) / 2
  let sl = d == 0 ? 0 : d / (1 - abs(2 * l - 1)), sv = hi == 0 ? 0 : d / hi
  let k = 1 - hi
  func ink(_ v: Double) -> Int { hi == 0 ? 0 : Int(((1 - v - k) / hi * 100).rounded()) }
  func pct(_ v: Double) -> Int { Int((v * 100).rounded()) }
  let nums = String(format: "red: %.3f, green: %.3f, blue: %.3f", r, g, b)
  let hue = Int(h.rounded()) % 360
  let red = String(format: "%.3f", r), green = String(format: "%.3f", g), blue = String(format: "%.3f", b)
  var list: [(String, String)] = []
  list.append(("HEX", hexOf(c)))
  list.append(("RGB", "rgb(\(byte(r)), \(byte(g)), \(byte(b)))"))
  list.append(("HSL", "hsl(\(hue), \(pct(sl))%, \(pct(l))%)"))
  list.append(("HSB", "hsb(\(hue), \(pct(sv))%, \(pct(hi))%)"))
  list.append(("CMYK", "cmyk(\(ink(r))%, \(ink(g))%, \(ink(b))%, \(pct(k))%)"))
  list.append(("OKLCH", oklch(c)))
  list.append(("SwiftUI", "Color(red: \(red), green: \(green), blue: \(blue))"))
  list.append(("UIKit", "UIColor(red: \(red), green: \(green), blue: \(blue), alpha: 1)"))
  list.append(("AppKit", "NSColor(srgbRed: \(red), green: \(green), blue: \(blue), alpha: 1)"))
  return list
}
func copyText(_ s: String) { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(s, forType: .string) }
func dotImage(_ c: V3) -> NSImage {
  NSImage(size: NSSize(width: 14, height: 14), flipped: false) { r in
    ns(c).setFill(); NSBezierPath(ovalIn: r.insetBy(dx: 1, dy: 1)).fill()
    NSColor.gray.withAlphaComponent(0.5).setStroke(); NSBezierPath(ovalIn: r.insetBy(dx: 1, dy: 1)).stroke()
    return true
  }
}

final class CopyButton: NSButton {
  var value = ""
  @objc func go() {
    copyText(value)
    let old = title; title = "Copied ✓"
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) { [weak self] in self?.title = old }
  }
}
var colorCard: NSPanel?
func showColorCard(_ c: V3) {
  colorCard?.close()
  let rows = formats(c)
  let W0: CGFloat = 460, H0 = CGFloat(rows.count) * 34 + 190
  let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: W0, height: H0), styleMask: [.titled, .closable], backing: .buffered, defer: false)
  panel.title = "OpenColor"; panel.appearance = uiAppearance(); panel.isReleasedWhenClosed = false; panel.level = .floating; panel.hidesOnDeactivate = false
  let view = NSView(frame: NSRect(x: 0, y: 0, width: W0, height: H0)); view.wantsLayer = true
  let sw = NSView(frame: NSRect(x: 20, y: H0 - 130, width: W0 - 40, height: 110)); sw.wantsLayer = true
  sw.layer?.backgroundColor = ns(c).cgColor; sw.layer?.cornerRadius = 14
  sw.layer?.borderWidth = 1; sw.layer?.borderColor = NSColor.gray.withAlphaComponent(0.3).cgColor
  view.addSubview(sw)
  func button(_ title: String, _ value: String, _ frame: NSRect) {
    let b = CopyButton(title: title, target: nil, action: nil)
    b.value = value; b.target = b; b.action = #selector(CopyButton.go); b.bezelStyle = .rounded; b.frame = frame
    view.addSubview(b)
  }
  var y = H0 - 170
  for (name, value) in rows {
    let n = NSTextField(labelWithString: name); n.font = .systemFont(ofSize: 11, weight: .semibold)
    n.textColor = .secondaryLabelColor; n.frame = NSRect(x: 20, y: y + 6, width: 62, height: 16); view.addSubview(n)
    let v = NSTextField(labelWithString: value); v.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
    v.isSelectable = true; v.lineBreakMode = .byTruncatingTail; v.toolTip = value
    v.frame = NSRect(x: 84, y: y + 6, width: 270, height: 16); view.addSubview(v)
    button("Copy", value, NSRect(x: W0 - 100, y: y, width: 86, height: 28))
    y -= 34
  }
  button("Copy all", rows.map { "\($0.0): \($0.1)" }.joined(separator: "\n"), NSRect(x: 14, y: 10, width: W0 - 28, height: 30))
  panel.contentView = view; panel.center()
  colorCard = panel
  app.activate(ignoringOtherApps: true)
  panel.makeKeyAndOrderFront(nil)
}

// a small "copied" notice in the corner; it never takes focus and leaves on its own
var toast: NSPanel?
var toastID = 0
// A solid card. (A blurred background showed the screen behind its square corners, like a pasted screenshot.)
func toastCard(width: CGFloat) -> (NSPanel, NSView) {
  let size = NSSize(width: width, height: 58)
  let panel = NSPanel(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
  panel.isReleasedWhenClosed = false; panel.level = .statusBar; panel.hidesOnDeactivate = false
  panel.backgroundColor = .clear; panel.isOpaque = false; panel.hasShadow = true
  panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
  panel.appearance = uiAppearance()
  let view = NSView(frame: NSRect(origin: .zero, size: size))
  view.wantsLayer = true
  view.layer?.backgroundColor = paper(1).cgColor
  view.layer?.cornerRadius = 16; view.layer?.masksToBounds = true
  view.layer?.borderWidth = 1; view.layer?.borderColor = paper(0, 0.12).cgColor
  panel.contentView = view
  return (panel, view)
}
func showToast(_ c: V3) {
  toast?.orderOut(nil)
  let (panel, view) = toastCard(width: 250)
  let size = panel.frame.size
  let dot = NSImageView(frame: NSRect(x: 14, y: 14, width: 30, height: 30))
  dot.image = dotImage(c); dot.imageScaling = .scaleProportionallyUpOrDown; view.addSubview(dot)
  let title = NSTextField(labelWithString: hexOf(c))
  title.font = .monospacedSystemFont(ofSize: 14, weight: .bold); title.frame = NSRect(x: 54, y: 29, width: 120, height: 18); view.addSubview(title)
  let sub = NSTextField(labelWithString: "\(pickFormat()) copied and saved")
  sub.font = .systemFont(ofSize: 11); sub.textColor = .secondaryLabelColor; sub.frame = NSRect(x: 54, y: 11, width: 120, height: 15); view.addSubview(sub)
  let more = KeyButton(title: "More", target: nil, action: nil)
  more.bezelStyle = .rounded; more.target = more; more.action = #selector(KeyButton.go)
  more.frame = NSRect(x: 172, y: 14, width: 68, height: 30)
  more.run = { toast?.orderOut(nil); showColorCard(c) }
  view.addSubview(more)
  let mouse = NSEvent.mouseLocation
  let area = (NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) }) ?? NSScreen.main)?.visibleFrame ?? .zero
  panel.setFrameOrigin(NSPoint(x: area.maxX - size.width - 14, y: area.maxY - size.height - 14))
  panel.orderFrontRegardless()
  toast = panel
  toastID += 1; let id = toastID
  DispatchQueue.main.asyncAfter(deadline: .now() + 3.5) { if id == toastID { toast?.orderOut(nil) } }
}

// MARK: live inspector: a label follows the pointer over a still of the screen; click to save that color
let sampler = NSColorSampler()      // fallback when Screen Recording isn't allowed, or before macOS 14
var sampling = false, reopenAfterPick = false
var afterPick: (() -> Void)?
var inspector: KeyWindow?

func endPick(_ c: V3?) {
  inspector?.orderOut(nil); inspector = nil
  sampling = false
  afterPick?(); afterPick = nil
  if reopenAfterPick { launcherWindow.makeKeyAndOrderFront(nil); playEntrance() }
  else if launcherWindow.isVisible { launcherWindow.makeKeyAndOrderFront(nil) }      // it stayed open the whole time
  guard let c = c else { return }
  picks.append(Pick(c: c, n: (picks.last?.n ?? 0) + 1, when: Date()))
  deck.needsDisplay = true
  copyText(formats(c).first(where: { $0.0 == pickFormat() })?.1 ?? hexOf(c))
  sfx.play("done")
  if flag("oc.popup") { showToast(c) }
}
func useEyedropper() {
  sampler.show { picked in
    guard let s = picked?.usingColorSpace(.sRGB) else { endPick(nil); return }
    endPick((Double(s.redComponent), Double(s.greenComponent), Double(s.blueComponent)))
  }
}

// the screenshot redrawn into plain sRGB bytes, so any pixel can be read directly
struct Pixels {
  let width: Int, height: Int
  let ctx: CGContext
  init?(_ image: CGImage) {
    width = image.width; height = image.height
    guard let space = CGColorSpace(name: CGColorSpace.sRGB),
          let c = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                            space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
    c.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    ctx = c
  }
  // x from the left, y from the top
  func color(_ x: Int, _ y: Int) -> V3 {
    guard let data = ctx.data else { return (0, 0, 0) }
    let px = max(0, min(width - 1, x)), py = max(0, min(height - 1, y))
    let p = data.bindMemory(to: UInt8.self, capacity: width * height * 4) + (py * width + px) * 4
    return (Double(p[0]) / 255, Double(p[1]) / 255, Double(p[2]) / 255)
  }
}

// a round magnifier ringed in the color under the pointer, with its codes underneath
final class Loupe: NSView {
  var cells: [V3] = [], color: V3 = (0, 0, 0)
  override func hitTest(_ point: NSPoint) -> NSView? { nil }
  override func draw(_ dirty: NSRect) {
    let circle = NSRect(x: (bounds.width - 120) / 2, y: 64, width: 120, height: 120)
    NSGraphicsContext.saveGraphicsState()
    NSBezierPath(ovalIn: circle).addClip()
    let step = circle.width / 11
    for (i, c) in cells.enumerated() {
      ns(c).setFill()
      NSRect(x: circle.minX + CGFloat(i % 11) * step, y: circle.maxY - CGFloat(i / 11 + 1) * step,
             width: step + 0.5, height: step + 0.5).fill()
    }
    NSGraphicsContext.restoreGraphicsState()
    let ring = NSBezierPath(ovalIn: circle); ring.lineWidth = 8; ns(color).setStroke(); ring.stroke()
    let edge = NSBezierPath(ovalIn: circle.insetBy(dx: -4.5, dy: -4.5)); edge.lineWidth = 1.5; NSColor.white.setStroke(); edge.stroke()
    let center = NSBezierPath(rect: NSRect(x: circle.midX - step / 2, y: circle.midY - step / 2, width: step, height: step))
    center.lineWidth = 1.5; ns(ink(color)).setStroke(); center.stroke()

    let pill = NSRect(x: 10, y: 4, width: bounds.width - 20, height: 46)
    NSColor.white.setFill(); NSBezierPath(roundedRect: pill, xRadius: 23, yRadius: 23).fill()
    ns(color).setFill(); NSBezierPath(ovalIn: NSRect(x: pill.minX + 9, y: pill.minY + 9, width: 28, height: 28)).fill()
    NSAttributedString(string: hexOf(color), attributes: [
      .font: NSFont.monospacedSystemFont(ofSize: 15, weight: .bold), .foregroundColor: NSColor.black])
      .draw(at: NSPoint(x: pill.minX + 46, y: pill.minY + 22))
    NSAttributedString(string: "rgb(\(byte(color.0)), \(byte(color.1)), \(byte(color.2)))", attributes: [
      .font: NSFont.monospacedSystemFont(ofSize: 11, weight: .regular), .foregroundColor: NSColor.darkGray])
      .draw(at: NSPoint(x: pill.minX + 46, y: pill.minY + 7))
  }
}

final class InspectorView: NSView {
  let pixels: Pixels, scale: CGFloat
  let loupe = Loupe(frame: NSRect(x: 0, y: 0, width: 200, height: 194))
  init(frame: NSRect, image: CGImage, pixels: Pixels) {
    self.pixels = pixels
    scale = CGFloat(image.width) / frame.width
    super.init(frame: frame)
    wantsLayer = true
    let still = CALayer(); still.frame = bounds; still.contents = image; layer?.addSublayer(still)
    loupe.wantsLayer = true; addSubview(loupe)
    addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseMoved, .activeAlways], owner: self, userInfo: nil))
  }
  required init?(coder: NSCoder) { fatalError() }
  override var acceptsFirstResponder: Bool { true }
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  override func resetCursorRects() { addCursorRect(bounds, cursor: .crosshair) }
  func read(_ p: NSPoint) -> (Int, Int) { (Int(p.x * scale), Int((bounds.height - p.y) * scale)) }
  func follow(_ p: NSPoint) {
    let (x, y) = read(p)
    loupe.color = pixels.color(x, y)
    var cells: [V3] = []
    for row in -5...5 { for column in -5...5 { cells.append(pixels.color(x + column, y + row)) } }
    loupe.cells = cells
    // below and right of the pointer, flipping near an edge
    var origin = NSPoint(x: p.x + 14, y: p.y - loupe.frame.height - 14)
    if origin.x + loupe.frame.width > bounds.width { origin.x = p.x - loupe.frame.width - 14 }
    if origin.y < 0 { origin.y = p.y + 14 }
    loupe.setFrameOrigin(origin)
    loupe.needsDisplay = true
  }
  override func mouseMoved(with e: NSEvent) { follow(convert(e.locationInWindow, from: nil)) }
  override func mouseDragged(with e: NSEvent) { follow(convert(e.locationInWindow, from: nil)) }
  override func mouseUp(with e: NSEvent) {
    let (x, y) = read(convert(e.locationInWindow, from: nil))
    endPick(pixels.color(x, y))
  }
  override func rightMouseDown(with e: NSEvent) { endPick(nil) }
  override func keyDown(with e: NSEvent) { if e.keyCode == 53 { endPick(nil) } }
}

func showInspector(_ image: CGImage, on target: NSScreen) {
  guard let pixels = Pixels(image) else { useEyedropper(); return }
  let w = KeyWindow(contentRect: target.frame, styleMask: [.borderless], backing: .buffered, defer: false)
  w.isReleasedWhenClosed = false
  w.level = .screenSaver
  w.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
  w.acceptsMouseMovedEvents = true
  let view = InspectorView(frame: NSRect(origin: .zero, size: target.frame.size), image: image, pixels: pixels)
  w.contentView = view
  w.setFrame(target.frame, display: true)
  inspector = w
  app.activate(ignoringOtherApps: true)
  w.makeKeyAndOrderFront(nil)
  w.makeFirstResponder(view)
  view.follow(w.mouseLocationOutsideOfEventStream)
}

// one still of the screen the pointer is on; it stays in memory and is dropped when picking ends
@available(macOS 14.0, *)
func captureAndInspect() {
  let mouse = NSEvent.mouseLocation
  guard let target = NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) }) ?? NSScreen.main,
        let number = target.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { useEyedropper(); return }
  Task { @MainActor in
    do {
      let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
      guard let display = content.displays.first(where: { $0.displayID == number.uint32Value }) else { useEyedropper(); return }
      let config = SCStreamConfiguration()
      config.width = Int(target.frame.width * target.backingScaleFactor)
      config.height = Int(target.frame.height * target.backingScaleFactor)
      config.showsCursor = false
      config.colorSpaceName = CGColorSpace.sRGB
      let filter = SCContentFilter(display: display, excludingWindows: [])
      let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
      showInspector(image, on: target)
    } catch {
      useEyedropper()
    }
  }
}

// keepWindow leaves the OpenColor window on screen, so its own colors can be picked too
func pickFromScreen(keepWindow: Bool = false) {
  guard !sampling else { return }
  if inMeasuringMode { showLauncher() }
  sampling = true
  toast?.orderOut(nil)                // or it would be frozen into the still you pick from
  reopenAfterPick = launcherWindow.isVisible && !keepWindow
  if reopenAfterPick { launcherWindow.orderOut(nil) }        // out of the way of what you're picking
  if #available(macOS 14.0, *) {
    if CGPreflightScreenCaptureAccess() {
      DispatchQueue.main.asyncAfter(deadline: .now() + (keepWindow ? 0.05 : 0.25)) { captureAndInspect() }
      return
    }
    _ = CGRequestScreenCaptureAccess()
    let ask = NSAlert()
    ask.messageText = "Allow Screen Recording for live preview"
    ask.informativeText = "In System Settings > Privacy & Security > Screen & System Audio Recording, turn on OpenColor, then quit and reopen it. Until then you can use the basic eyedropper."
    ask.addButton(withTitle: "Use Basic Eyedropper")
    ask.addButton(withTitle: "Cancel")
    app.activate(ignoringOtherApps: true)
    if ask.runModal() != .alertFirstButtonReturn { endPick(nil); return }
  }
  useEyedropper()
}
func openWindow() {
  app.setActivationPolicy(.regular)
  if inMeasuringMode { showLauncher(); return }
  playEntrance()
  launcherWindow.makeKeyAndOrderFront(nil)
  app.activate(ignoringOtherApps: true)
}

// MARK: all colors
// Every saved color in a normal window: click to copy, right-click for the rest.
final class ColorGrid: NSView {
  override var isFlipped: Bool { true }
  override func setFrameSize(_ size: NSSize) {
    let changed = size.width != frame.width
    super.setFrameSize(size)
    if changed { reload() }
  }
  func reload() {
    subviews.forEach { $0.removeFromSuperview() }
    let cw: CGFloat = 136, ch: CGFloat = 124, gap: CGFloat = 14
    let columns = max(1, Int((frame.width - gap) / (cw + gap)))
    let left = (frame.width - CGFloat(columns) * (cw + gap) + gap) / 2
    let date = DateFormatter(); date.dateFormat = "MMM d, HH:mm"
    for (i, p) in picks.reversed().enumerated() {
      let card = Tap(NSRect(x: left + CGFloat(i % columns) * (cw + gap), y: gap + CGFloat(i / columns) * (ch + gap), width: cw, height: ch),
                     radius: 12, fill: paper(0, 0.045), over: paper(0, 0.1))
      let color = NSView(frame: NSRect(x: 0, y: 0, width: cw, height: 78))
      color.wantsLayer = true; color.layer?.backgroundColor = ns(p.c).cgColor
      card.addSubview(color); card.layer?.masksToBounds = true
      let code = NSTextField(labelWithString: hexOf(p.c))
      code.font = .monospacedSystemFont(ofSize: 13, weight: .semibold); code.textColor = paper(0.1)
      code.frame = NSRect(x: 10, y: 84, width: cw - 16, height: 18); card.addSubview(code)
      let when = NSTextField(labelWithString: date.string(from: p.when))
      when.font = .systemFont(ofSize: 10.5); when.textColor = paper(0.46)
      when.frame = NSRect(x: 10, y: 103, width: cw - 16, height: 15); card.addSubview(when)
      card.run = { [weak code] in
        copyText(formats(p.c).first(where: { $0.0 == pickFormat() })?.1 ?? hexOf(p.c))
        sfx.play("pop"); code?.stringValue = "Copied ✓"
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) { code?.stringValue = hexOf(p.c) }
      }
      card.context = { menuBar?.options(p) ?? NSMenu() }
      addSubview(card)
    }
    let rows = CGFloat((picks.count + columns - 1) / columns)
    super.setFrameSize(NSSize(width: frame.width, height: max(gap + rows * (ch + gap), superview?.frame.height ?? 0)))
  }
}
var library: NSWindow?
func fillLibrary() {
  guard let w = library else { return }
  w.appearance = uiAppearance(); w.backgroundColor = paper(1)
  let size = w.contentView?.frame.size ?? NSSize(width: 640, height: 460)
  let root = NSView(frame: NSRect(origin: .zero, size: size))
  let count = NSTextField(labelWithString: picks.isEmpty ? "No colors yet. Pick one and it shows up here." :
    "\(picks.count) color\(picks.count == 1 ? "" : "s") · click to copy, right-click for more")
  count.font = .systemFont(ofSize: 12); count.textColor = paper(0.46)
  count.frame = NSRect(x: 16, y: size.height - 30, width: size.width - 130, height: 17)
  count.autoresizingMask = [.width, .minYMargin]; root.addSubview(count)
  let all = KeyButton(title: "Copy all", target: nil, action: nil)
  all.bezelStyle = .rounded; all.target = all; all.action = #selector(KeyButton.go)
  all.frame = NSRect(x: size.width - 108, y: size.height - 37, width: 96, height: 30)
  all.autoresizingMask = [.minXMargin, .minYMargin]; all.isEnabled = !picks.isEmpty
  all.run = { [weak all] in copyText(picks.map { hexOf($0.c) }.joined(separator: "\n")); all?.title = "Copied ✓" }
  root.addSubview(all)
  let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: size.width, height: size.height - 44))
  scroll.autoresizingMask = [.width, .height]; scroll.hasVerticalScroller = true; scroll.drawsBackground = false
  let grid = ColorGrid(frame: NSRect(origin: .zero, size: NSSize(width: 0, height: scroll.frame.height)))
  grid.autoresizingMask = [.width]
  scroll.documentView = grid
  root.addSubview(scroll)
  w.contentView = root
  grid.setFrameSize(NSSize(width: scroll.contentSize.width, height: scroll.contentSize.height))
}
func showLibrary() {
  if inMeasuringMode { showLauncher() }
  if library == nil {
    let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 460), styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
    w.title = "All Colors"; w.isReleasedWhenClosed = false; w.contentMinSize = NSSize(width: 360, height: 280)
    w.center()
    library = w
    picksChanged = { fillLibrary() }
  }
  fillLibrary()
  app.activate(ignoringOtherApps: true)
  library?.makeKeyAndOrderFront(nil)
}

// MARK: settings
final class Settings: NSObject {
  let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 440, height: 456), styleMask: [.titled, .closable], backing: .buffered, defer: false)
  let status = NSTextField(labelWithString: "")
  @objc func checkNow() {
    status.stringValue = "Checking…"
    checkForUpdates(manual: true) { [weak self] answer in self?.status.stringValue = answer }
  }
  override init() {
    super.init()
    window.title = "OpenColor Settings"; window.isReleasedWhenClosed = false
    window.center()
  }
  func build() {
    window.appearance = uiAppearance(); window.backgroundColor = paper(1)
    let view = PanelView(frame: NSRect(x: 0, y: 0, width: 440, height: 456))
    func words(_ s: String, _ y: CGFloat, small: Bool = false) {
      let t = NSTextField(labelWithString: s)
      t.font = .systemFont(ofSize: small ? 11 : 13, weight: small ? .regular : .medium)
      t.textColor = paper(small ? 0.46 : 0.1); t.frame = NSRect(x: 24, y: y, width: 392, height: 18)
      view.addSubview(t)
    }
    words("Appearance", 28)
    let theme = NSSegmentedControl(labels: ["System", "Light", "Dark"], trackingMode: .selectOne, target: self, action: #selector(themed(_:)))
    theme.selectedSegment = ["system", "light", "dark"].firstIndex(of: themeChoice()) ?? 0
    theme.frame = NSRect(x: 180, y: 24, width: 236, height: 26); view.addSubview(theme)
    words("The measuring screen stays white in dark mode, because it is the lamp.", 56, small: true)
    words("Copy after picking", 94)
    let format = NSPopUpButton(frame: NSRect(x: 178, y: 90, width: 240, height: 26))
    format.addItems(withTitles: PICK_FORMATS); format.selectItem(withTitle: pickFormat())
    format.target = self; format.action = #selector(formatted(_:)); view.addSubview(format)
    func toggle(_ title: String, _ key: String, _ y: CGFloat) {
      let b = NSButton(checkboxWithTitle: title, target: self, action: #selector(switched(_:)))
      b.identifier = NSUserInterfaceItemIdentifier(key); b.state = flag(key) ? .on : .off
      b.frame = NSRect(x: 24, y: y, width: 392, height: 22); view.addSubview(b)
    }
    toggle("Play sounds", "oc.sound", 138)
    toggle("Show a pop-up after picking", "oc.popup", 168)
    toggle("Check for new versions once a day", "oc.updates", 198)
    let check = NSButton(title: "Check Now", target: self, action: #selector(checkNow))
    check.frame = NSRect(x: 310, y: 194, width: 110, height: 30); view.addSubview(check)
    status.font = .systemFont(ofSize: 11); status.textColor = paper(0.46); status.stringValue = "You're running version \(VERSION)."
    status.frame = NSRect(x: 24, y: 226, width: 392, height: 18); view.addSubview(status)
    let line = NSBox(frame: NSRect(x: 24, y: 256, width: 392, height: 1)); line.boxType = .separator; view.addSubview(line)
    func button(_ title: String, _ y: CGFloat, _ action: Selector) {
      let b = NSButton(title: title, target: self, action: action)
      b.frame = NSRect(x: 20, y: y, width: 180, height: 30); view.addSubview(b)
    }
    button("Reset Preferences", 278, #selector(resetPreferences))
    words("Puts the settings above back to how they started. Your colors stay.", 312, small: true)
    button("Erase All Data…", 358, #selector(erase))
    words("Deletes saved colors, calibration and settings, then restarts OpenColor.", 392, small: true)
    window.contentView = view
  }
  func soundChanged() {
    sfx.on = flag("oc.sound")
    if !sfx.on { sfx.stopRise() }
    if let i = hintButtons.firstIndex(where: { $0.1 == "M" }) { hintButtons[i].2 = sfx.on ? "Sound on" : "Sound off" }
    paintHints(hintInk()); layoutHints()
  }
  @objc func themed(_ c: NSSegmentedControl) {
    UserDefaults.standard.set(["system", "light", "dark"][max(0, c.selectedSegment)], forKey: "oc.theme")
    DispatchQueue.main.async { applyTheme() }
  }
  @objc func formatted(_ p: NSPopUpButton) { UserDefaults.standard.set(p.titleOfSelectedItem ?? "HEX", forKey: "oc.format") }
  @objc func switched(_ b: NSButton) {
    guard let key = b.identifier?.rawValue else { return }
    UserDefaults.standard.set(b.state == .on, forKey: key)
    if key == "oc.sound" { soundChanged() }
    if key == "oc.updates" {
      if b.state == .on { lastUpdateCheck = .distantPast; checkForUpdates() } else { newVersion = nil }
    }
  }
  @objc func resetPreferences() {
    for key in PREF_KEYS { UserDefaults.standard.removeObject(forKey: key) }
    soundChanged()
    DispatchQueue.main.async { applyTheme() }
  }
  @objc func erase() {
    let alert = NSAlert()
    alert.alertStyle = .warning
    alert.messageText = "Erase all OpenColor data?"
    alert.informativeText = "Your \(picks.count) saved color\(picks.count == 1 ? "" : "s"), calibration and settings will be deleted. This can't be undone. Screen Recording permission is managed in System Settings and stays as it is."
    alert.addButton(withTitle: "Cancel")          // first, so Return can't erase by accident
    alert.addButton(withTitle: "Erase and Restart")
    alert.beginSheetModal(for: window) { answer in
      guard answer == .alertSecondButtonReturn else { return }
      UserDefaults.standard.removePersistentDomain(forName: Bundle.main.bundleIdentifier ?? "local.sidequests.nocamera")
      UserDefaults.standard.synchronize()
      relaunch()
    }
  }
}
var settings: Settings?
func showSettings() {
  if inMeasuringMode { showLauncher() }
  if settings == nil { settings = Settings() }
  settings?.build()
  app.activate(ignoringOtherApps: true)
  settings?.window.makeKeyAndOrderFront(nil)
}

// MARK: theme
func wireScene() {
  startButton.run = { startMeasuring() }
  pickButton.run = { pickFromScreen() }
  lens.run = {       // the easter egg
    guard !sampling else { return }
    lens.burst {
      afterPick = { lens.resume() }
      pickFromScreen(keepWindow: true)
    }
  }
}
// draws the start window (and any open window) again in the chosen colors
func applyTheme() {
  isDark = darkNow()
  launcherWindow.appearance = uiAppearance(); launcherWindow.backgroundColor = paper(1)
  launchRoot.layer?.backgroundColor = gray(1)
  pieces.forEach { $0.removeFromSuperview() }
  let fresh = makeScene()
  pieces = fresh.pieces; lens = fresh.lens; startButton = fresh.start; pickButton = fresh.pick
  pieces.forEach { launchRoot.addSubview($0) }
  wireScene()
  if let intro = onboarding { intro.removeFromSuperview(); onboarding = nil; showOnboarding() }
  if launcherWindow.isVisible { playEntrance() }
  if settings?.window.isVisible == true { settings?.build() }
  if library?.isVisible == true { fillLibrary() }
}

// MARK: updates
// Once a day OpenColor asks GitHub for the newest release of this repository. Nothing about you is sent beyond
// an ordinary web request. A release tagged higher than this build's version (in make-app.sh) counts as an update.
let REPO = "zephyx-en/OpenColor"
let VERSION = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
var menuBar: MenuBar?
var newVersion: String? = nil
var lastUpdateCheck = Date.distantPast
func openReleases() { if let u = URL(string: "https://github.com/\(REPO)/releases/latest") { NSWorkspace.shared.open(u) } }
// "v1.2" is newer than "1.1.9", and "1.0.0" is the same as "1.0"
func isNewer(_ latest: String, than current: String) -> Bool {
  func parts(_ v: String) -> [Int] { v.drop(while: { !$0.isNumber }).split(separator: ".").map { Int($0.prefix(while: { $0.isNumber })) ?? 0 } }
  let a = parts(latest), b = parts(current)
  for i in 0..<max(a.count, b.count) {
    let x = i < a.count ? a[i] : 0, y = i < b.count ? b[i] : 0
    if x != y { return x > y }
  }
  return false
}
// Runs by itself once a day. `manual` is the Check Now button: it always asks and reports what it found.
func checkForUpdates(manual: Bool = false, report: @escaping (String) -> Void = { _ in }) {
  guard manual || (flag("oc.updates") && Date().timeIntervalSince(lastUpdateCheck) > 86_000),
        let url = URL(string: "https://api.github.com/repos/\(REPO)/releases/latest") else { return }
  lastUpdateCheck = Date()
  var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
  request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
  request.setValue("OpenColor/\(VERSION)", forHTTPHeaderField: "User-Agent")
  URLSession.shared.dataTask(with: request) { data, response, _ in
    let status = (response as? HTTPURLResponse)?.statusCode ?? 0
    let json = data.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
    DispatchQueue.main.async {
      guard status == 200, let tag = json?["tag_name"] as? String else {
        if status == 404 { report("No release has been published yet.") }
        else { lastUpdateCheck = .distantPast; report("Couldn't reach GitHub. Try again later.") }     // and retry within the hour
        return
      }
      let latest = String(tag.drop(while: { !$0.isNumber }))
      guard isNewer(latest, than: VERSION) else {
        newVersion = nil; menuBar?.refresh()
        report("You have the latest version (\(VERSION))."); return
      }
      newVersion = latest
      menuBar?.refresh()
      report("Version \(latest) is available.")
      if manual { openReleases(); return }
      if inMeasuringMode || sampling { lastUpdateCheck = .distantPast; return }     // show the pop-up later
      // the pop-up shows once per version; the line in the menu bar panel stays
      if UserDefaults.standard.string(forKey: "oc.notified") != latest {
        UserDefaults.standard.set(latest, forKey: "oc.notified")
        showUpdateToast(latest)
      }
    }
  }.resume()
}
func showUpdateToast(_ version: String) {
  toast?.orderOut(nil)
  let (panel, view) = toastCard(width: 270)
  let size = panel.frame.size
  let title = NSTextField(labelWithString: "OpenColor \(version) is out")
  title.font = .systemFont(ofSize: 13, weight: .semibold); title.frame = NSRect(x: 16, y: 29, width: 160, height: 18); view.addSubview(title)
  let sub = NSTextField(labelWithString: "You have \(VERSION)")
  sub.font = .systemFont(ofSize: 11); sub.textColor = .secondaryLabelColor; sub.frame = NSRect(x: 16, y: 11, width: 160, height: 15); view.addSubview(sub)
  let get = KeyButton(title: "View", target: nil, action: nil)
  get.bezelStyle = .rounded; get.target = get; get.action = #selector(KeyButton.go)
  get.frame = NSRect(x: 188, y: 14, width: 68, height: 30)
  get.run = { toast?.orderOut(nil); openReleases() }
  view.addSubview(get)
  let area = NSScreen.main?.visibleFrame ?? .zero
  panel.setFrameOrigin(NSPoint(x: area.maxX - size.width - 14, y: area.maxY - size.height - 14))
  panel.orderFrontRegardless()
  toast = panel
  toastID += 1; let id = toastID
  DispatchQueue.main.asyncAfter(deadline: .now() + 8) { if id == toastID { toast?.orderOut(nil) } }
}

// MARK: the menu bar panel
// A clickable block with a hover state. It takes every click inside it, labels included.
final class Tap: NSView {
  var run: (() -> Void)?
  var context: (() -> NSMenu)?
  var fill = NSColor.clear, over = NSColor.clear
  override var isFlipped: Bool { true }
  override func hitTest(_ p: NSPoint) -> NSView? { !isHidden && frame.contains(p) ? self : nil }
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  convenience init(_ frame: NSRect, radius: CGFloat, fill: NSColor, over: NSColor, border: NSColor? = nil) {
    self.init(frame: frame)
    self.fill = fill; self.over = over
    wantsLayer = true; layer?.cornerRadius = radius; layer?.backgroundColor = fill.cgColor
    if let b = border { layer?.borderWidth = 1; layer?.borderColor = b.cgColor }
    addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil))
  }
  override func mouseEntered(with e: NSEvent) { if run != nil { layer?.backgroundColor = over.cgColor } }
  override func mouseExited(with e: NSEvent) { layer?.backgroundColor = fill.cgColor }
  override func mouseDown(with e: NSEvent) {
    if e.modifierFlags.contains(.control) { rightMouseDown(with: e) }
  }
  override func mouseUp(with e: NSEvent) {
    if bounds.contains(convert(e.locationInWindow, from: nil)) && !e.modifierFlags.contains(.control) { run?() }
  }
  override func rightMouseDown(with e: NSEvent) {
    if let menu = context?() { NSMenu.popUpContextMenu(menu, with: e, for: self) }
  }
  override func resetCursorRects() { if run != nil { addCursorRect(bounds, cursor: .pointingHand) } }
}
// the app mark: an open ring and a dot
final class RingMark: NSView {
  var color = NSColor.black
  override func draw(_ r: NSRect) {
    color.setStroke(); color.setFill()
    let c = NSPoint(x: bounds.midX, y: bounds.midY), radius = bounds.width * 0.36
    let ring = NSBezierPath()
    ring.appendArc(withCenter: c, radius: radius, startAngle: 75, endAngle: 360)
    ring.lineWidth = bounds.width * 0.14; ring.lineCapStyle = .round; ring.stroke()
    let d = radius * 0.72
    NSBezierPath(ovalIn: NSRect(x: c.x - d / 2, y: c.y - d / 2, width: d, height: d)).fill()
  }
}
final class MenuPanel: NSPanel {
  var dismiss: () -> Void = {}
  override var canBecomeKey: Bool { true }
  override func keyDown(with e: NSEvent) { if e.keyCode == 53 { dismiss() } }
  override func performClose(_ sender: Any?) { dismiss() }
}
final class PanelView: NSView { override var isFlipped: Bool { true } }

final class MenuBar: NSObject {
  let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
  var panel: MenuPanel?
  var monitors: [Any] = []
  var chosen: Int? = nil, justCopied = false
  let W0: CGFloat = 300, pad: CGFloat = 14
  var dark: NSColor { paper(0.1) }
  var soft: NSColor { paper(0.46) }
  var hair: NSColor { paper(0, 0.09) }

  override init() {
    super.init()
    // the app icon's open ring and dot, as a template so it matches light and dark menu bars
    let icon = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { _ in
      NSColor.black.setStroke(); NSColor.black.setFill()
      let ring = NSBezierPath()
      ring.appendArc(withCenter: NSPoint(x: 9, y: 9), radius: 6.6, startAngle: 75, endAngle: 360)
      ring.lineWidth = 2.6; ring.lineCapStyle = .round; ring.stroke()
      NSBezierPath(ovalIn: NSRect(x: 6.6, y: 6.6, width: 4.8, height: 4.8)).fill()
      return true
    }
    icon.accessibilityDescription = "OpenColor"
    icon.isTemplate = true
    item.button?.image = icon
    item.button?.target = self
    item.button?.action = #selector(toggle)
    item.button?.sendAction(on: [.leftMouseDown, .rightMouseDown])
  }

  func refresh() { if panel != nil { build() } }
  @objc func toggle() { if panel == nil { open() } else { close() } }

  func open() {
    guard let button = item.button, let anchor = button.window else { return }
    chosen = picks.last?.n; justCopied = false
    let p = MenuPanel(contentRect: NSRect(x: 0, y: 0, width: W0, height: 400), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    p.isReleasedWhenClosed = false; p.level = .popUpMenu; p.hidesOnDeactivate = false
    p.backgroundColor = .clear; p.isOpaque = false; p.hasShadow = true
    p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
    p.appearance = uiAppearance()
    p.dismiss = { [weak self] in self?.close() }
    panel = p
    let spot = anchor.convertToScreen(button.convert(button.bounds, to: nil))
    let visible = (anchor.screen ?? screen).visibleFrame
    let x = max(visible.minX + 8, min(spot.midX - W0 / 2, visible.maxX - W0 - 8))
    p.setFrameTopLeftPoint(NSPoint(x: x, y: spot.minY - 6))
    build()
    let end = p.frame
    if !calm { p.alphaValue = 0; p.setFrame(end.offsetBy(dx: 0, dy: 8), display: false) }
    p.makeKeyAndOrderFront(nil)
    if !calm {
      NSAnimationContext.runAnimationGroup { c in
        c.duration = 0.18; p.animator().alphaValue = 1; p.animator().setFrame(end, display: true)
      }
    }
    DispatchQueue.main.async { button.highlight(true) }
    // a click anywhere else closes it
    if let m = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown], handler: { [weak self] _ in self?.close() }) { monitors.append(m) }
    if let m = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown], handler: { [weak self] e in
      if let me = self, e.window !== me.panel, e.window !== me.item.button?.window { me.close() }
      return e
    }) { monitors.append(m) }
  }

  func close() {
    for m in monitors { NSEvent.removeMonitor(m) }
    monitors = []
    panel?.orderOut(nil); panel = nil
    item.button?.highlight(false)
  }

  // closes the panel first, so it is not in the picture when the screen is captured
  func leave(_ then: @escaping () -> Void) {
    close()
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: then)
  }

  func words(_ s: String, _ font: NSFont, _ color: NSColor, _ frame: NSRect, in view: NSView, center: Bool = false) {
    let t = NSTextField(labelWithString: s)
    t.font = font; t.textColor = color; t.frame = frame; t.alignment = center ? .center : .left
    t.lineBreakMode = .byTruncatingTail
    view.addSubview(t)
  }
  func symbol(_ name: String, _ size: CGFloat, _ color: NSColor, _ frame: NSRect, in view: NSView) {
    let v = NSImageView(frame: frame)
    v.image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
      .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: size, weight: .medium))
    v.contentTintColor = color
    view.addSubview(v)
  }
  // draws the whole panel again; the top edge stays where it is.
  // The panel wears the color you're looking at: it fills the top, and everything under it stays quiet.
  func build() {
    guard let p = panel else { return }
    let body = PanelView(frame: NSRect(x: 0, y: 0, width: W0, height: 1000))
    body.wantsLayer = true
    let inner = W0 - pad * 2
    let current = picks.first(where: { $0.n == chosen }) ?? picks.last
    func copied(_ value: String, _ pick: Pick) { copyText(value); chosen = pick.n; justCopied = true; build() }

    // the color itself
    let paint = current.map { ns($0.c) } ?? paper(0.93, 1)
    let text = current.map { ns(ink($0.c)) } ?? dark
    let hero = Tap(NSRect(x: 0, y: 0, width: W0, height: 138), radius: 0, fill: paint, over: paint)
    let mark = RingMark(frame: NSRect(x: W0 - pad - 26, y: 14, width: 26, height: 26)); mark.color = text
    hero.addSubview(mark)
    if let c = current {
      words(String(format: "NO. %04d", c.n), .monospacedSystemFont(ofSize: 10, weight: .semibold), text.withAlphaComponent(0.75), NSRect(x: pad, y: 20, width: 160, height: 14), in: hero)
      words(hexOf(c.c), .monospacedSystemFont(ofSize: 30, weight: .semibold), text, NSRect(x: pad - 2, y: 76, width: inner, height: 38), in: hero)
      words(justCopied ? "Copied ✓" : "Click to copy", .systemFont(ofSize: 11.5, weight: .medium), text.withAlphaComponent(0.75), NSRect(x: pad, y: 114, width: inner, height: 16), in: hero)
      hero.run = { copied(hexOf(c.c), c) }
      hero.context = { [weak self] in self?.options(c) ?? NSMenu() }
    } else {
      words("No colors yet", .systemFont(ofSize: 22, weight: .semibold), text, NSRect(x: pad, y: 82, width: inner, height: 28), in: hero)
      words("Pick one and it fills this space.", .systemFont(ofSize: 12), soft, NSRect(x: pad, y: 112, width: inner, height: 16), in: hero)
    }
    body.addSubview(hero)
    var y: CGFloat = 138

    if let version = newVersion {
      y += 10
      let note = Tap(NSRect(x: pad, y: y, width: inner, height: 34), radius: 9,
                     fill: NSColor.systemBlue.withAlphaComponent(0.12), over: NSColor.systemBlue.withAlphaComponent(0.22))
      symbol("arrow.down.circle.fill", 14, .systemBlue, NSRect(x: 9, y: 8, width: 18, height: 18), in: note)
      words("Version \(version) is available", .systemFont(ofSize: 12, weight: .semibold), dark, NSRect(x: 34, y: 9, width: inner - 44, height: 16), in: note)
      note.run = { [weak self] in self?.close(); openReleases() }
      body.addSubview(note)
      y += 34
    }

    if let c = current {
      // the same color in other formats, one click each
      let wanted = ["RGB", "HSL", "OKLCH", "SwiftUI"]
      let all = formats(c.c), wide = inner / CGFloat(wanted.count)
      y += 8
      for (i, key) in wanted.enumerated() {
        guard let value = all.first(where: { $0.0 == key })?.1 else { continue }
        let b = Tap(NSRect(x: pad + CGFloat(i) * wide, y: y, width: wide, height: 26), radius: 7,
                    fill: .clear, over: paper(0, 0.07))
        words(key, .monospacedSystemFont(ofSize: 10.5, weight: .medium), soft, NSRect(x: 0, y: 6, width: wide, height: 14), in: b, center: true)
        b.toolTip = value
        b.run = { copied(value, c) }
        body.addSubview(b)
      }
      y += 34

      // recent colors as one paint strip, newest on the left
      let recent = Array(picks.suffix(12).reversed())
      let strip = PanelView(frame: NSRect(x: pad, y: y, width: inner, height: 36))
      strip.wantsLayer = true; strip.layer?.cornerRadius = 9; strip.layer?.masksToBounds = true
      let step = inner / CGFloat(recent.count)
      for (i, pick) in recent.enumerated() {
        let part = Tap(NSRect(x: CGFloat(i) * step, y: 0, width: step + 0.5, height: 36), radius: 0, fill: ns(pick.c), over: ns(pick.c, 0.8))
        if pick.n == c.n {
          let dot = NSView(frame: NSRect(x: step / 2 - 3, y: 15, width: 6, height: 6))
          dot.wantsLayer = true; dot.layer?.cornerRadius = 3; dot.layer?.backgroundColor = ns(ink(pick.c)).cgColor
          part.addSubview(dot)
        }
        part.toolTip = hexOf(pick.c)
        part.run = { copied(hexOf(pick.c), pick) }
        part.context = { [weak self] in self?.options(pick) ?? NSMenu() }
        strip.addSubview(part)
      }
      body.addSubview(strip)
      y += 36
    }

    // the two ways to find a color
    y += 10
    let half = (inner - 8) / 2
    func tile(_ x: CGFloat, _ icon: String, _ title: String, _ run: @escaping () -> Void) {
      let t = Tap(NSRect(x: x, y: y, width: half, height: 66), radius: 11,
                  fill: paper(0, 0.045), over: paper(0, 0.1))
      symbol(icon, 18, dark, NSRect(x: 0, y: 11, width: half, height: 24), in: t)
      words(title, .systemFont(ofSize: 12, weight: .medium), dark, NSRect(x: 0, y: 40, width: half, height: 16), in: t, center: true)
      t.run = run
      body.addSubview(t)
    }
    tile(pad, "eyedropper", "Pick from screen") { [weak self] in self?.leave { pickFromScreen() } }
    tile(pad + half + 8, "light.max", "Measure object") { [weak self] in self?.leave { self?.measure() } }
    y += 76

    // quiet text buttons
    func link(_ i: Int, _ title: String, _ run: @escaping () -> Void) {
      let width = inner / 4
      let b = Tap(NSRect(x: pad + CGFloat(i) * width, y: y, width: width, height: 24), radius: 6, fill: .clear, over: paper(0, 0.07))
      words(title, .systemFont(ofSize: 11.5), soft, NSRect(x: 0, y: 4, width: width, height: 16), in: b, center: true)
      b.run = run
      body.addSubview(b)
    }
    link(0, "All colors") { [weak self] in self?.close(); showLibrary() }
    link(1, "Settings") { [weak self] in self?.close(); showSettings() }
    link(2, "Open app") { [weak self] in self?.openApp() }
    link(3, "Quit") { [weak self] in self?.stop() }
    y += 24 + 10

    // glass behind, corners rounded
    let size = NSSize(width: W0, height: y), radius: CGFloat = 16
    body.frame = NSRect(origin: .zero, size: size)
    let holder = NSView(frame: body.frame)
    let glass = NSVisualEffectView(frame: holder.bounds)
    glass.material = .popover; glass.blendingMode = .behindWindow; glass.state = .active
    let mask = NSImage(size: NSSize(width: radius * 2 + 1, height: radius * 2 + 1), flipped: false) { r in
      NSColor.black.setFill(); NSBezierPath(roundedRect: r, xRadius: radius, yRadius: radius).fill()
      return true
    }
    mask.capInsets = NSEdgeInsets(top: radius, left: radius, bottom: radius, right: radius); mask.resizingMode = .stretch
    glass.maskImage = mask
    holder.addSubview(glass)
    body.layer?.cornerRadius = radius; body.layer?.masksToBounds = true
    body.layer?.backgroundColor = paper(0.98, 0.8).cgColor
    holder.addSubview(body)

    let top = p.frame.maxY, left = p.frame.minX
    p.contentView = holder
    p.setFrame(NSRect(x: left, y: top - size.height, width: size.width, height: size.height), display: true)
    p.invalidateShadow()
  }

  func add(_ menu: NSMenu, _ title: String, _ action: Selector, _ value: Any? = nil) -> NSMenuItem {
    let i = NSMenuItem(title: title, action: action, keyEquivalent: ""); i.target = self; i.representedObject = value
    menu.addItem(i); return i
  }
  func options(_ p: Pick) -> NSMenu {
    let menu = NSMenu()
    for (name, value) in formats(p.c) { _ = add(menu, "Copy \(name):  \(value)", #selector(copyValue(_:)), value) }
    menu.addItem(.separator())
    _ = add(menu, "Show Color Card", #selector(card(_:)), p.n)
    _ = add(menu, "Delete", #selector(remove(_:)), p.n)
    return menu
  }
  func measure() {
    if inMeasuringMode { return }
    if calibrated { enterMeasuringMode() } else { openWindow(); askToCalibrate() }
  }
  @objc func copyValue(_ i: NSMenuItem) { if let v = i.representedObject as? String { copyText(v) } }
  @objc func card(_ i: NSMenuItem) {
    if let p = picks.first(where: { $0.n == i.representedObject as? Int }) { close(); showColorCard(p.c) }
  }
  @objc func remove(_ i: NSMenuItem) {
    picks.removeAll { $0.n == i.representedObject as? Int }; deck.needsDisplay = true; justCopied = false; build()
  }
  @objc func openApp() { close(); openWindow() }
  @objc func stop() { close(); quit() }
}
func setUpMenuBar() { menuBar = MenuBar() }

// MARK: - First-launch introduction
// welcome → screen recording (macOS 14+) → calibration → done. The step is saved, because allowing
// Screen Recording needs the app reopened.
enum Step: Int { case welcome, screen, calibrate, done }
// a helper that waits for this process to be gone, then opens the app again
func reopenAfterExit() {
  let task = Process()
  task.executableURL = URL(fileURLWithPath: "/bin/sh")
  task.arguments = ["-c", "while kill -0 $1 2>/dev/null; do sleep 0.2; done; sleep 0.5; /usr/bin/open \"$0\"",
                    Bundle.main.bundlePath, String(ProcessInfo.processInfo.processIdentifier)]
  try? task.run()
}
func relaunch() { reopenAfterExit(); quit() }

final class Onboarding: NSView {
  var step = Step.welcome, page = NSView(), asked = false
  var primary: () -> Void = {}
  let dots = (0..<4).map { _ in CALayer() }
  override init(frame: NSRect) {
    super.init(frame: frame)
    wantsLayer = true; layer?.backgroundColor = gray(1)
    for (i, dot) in dots.enumerated() {
      dot.frame = CGRect(x: frame.midX - 33 + CGFloat(i) * 20, y: 34, width: 7, height: 7)
      dot.cornerRadius = 3.5; layer?.addSublayer(dot)
    }
  }
  required init?(coder: NSCoder) { fatalError() }
  // clicks stop here, so nothing underneath can be pressed
  override func mouseDown(with e: NSEvent) {}
  override var mouseDownCanMoveWindow: Bool { true }

  func words(_ title: String, _ body: String, in view: NSView) {
    view.addSubview(text(title, 32, .bold, 0.07, NSRect(x: 60, y: 300, width: 800, height: 42)))
    let t = text(body, 15, .regular, 0.35, NSRect(x: 210, y: 215, width: 500, height: 70))
    t.maximumNumberOfLines = 3; t.lineBreakMode = .byWordWrapping; t.cell?.wraps = true
    view.addSubview(t)
  }
  func symbol(_ name: String, in view: NSView) {
    let image = NSImageView(frame: NSRect(x: 390, y: 390, width: 140, height: 140))
    image.image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
      .withSymbolConfiguration(.init(pointSize: 84, weight: .light))
    image.contentTintColor = paper(0.1); image.wantsLayer = true
    view.addSubview(image)
  }
  func button(_ title: String, in view: NSView, _ action: @escaping () -> Void) {
    let b = GlowButton(frame: NSRect(x: 320, y: 130, width: 280, height: 52), label: title)
    b.run = action; primary = action
    view.addSubview(b); b.play()
  }
  func link(_ title: String, in view: NSView, _ action: @escaping () -> Void) {
    let b = KeyButton(title: "", target: nil, action: nil)
    b.isBordered = false; b.refusesFirstResponder = true; b.target = b; b.action = #selector(KeyButton.go); b.run = action
    b.attributedTitle = NSAttributedString(string: title, attributes: [
      .font: NSFont.systemFont(ofSize: 13, weight: .medium), .foregroundColor: paper(0.45)])
    b.frame = NSRect(x: 320, y: 90, width: 280, height: 24); b.wantsLayer = true
    view.addSubview(b)
  }

  func show(_ next: Step) {
    step = next
    UserDefaults.standard.set(next.rawValue, forKey: "oc.step")
    let old = page
    page = NSView(frame: bounds); page.wantsLayer = true
    switch next {
    case .welcome:
      let mark = LensView(frame: NSRect(x: 350, y: 380, width: 220, height: 220))
      page.addSubview(mark); mark.play()
      words("Welcome to OpenColor", "Pick any color on your screen, or hold up a real object and your MacBook will read it.", in: page)
      button("Get started  →", in: page) { [weak self] in self?.advance() }
    case .screen:
      symbol("rectangle.dashed.badge.record", in: page)
      if CGPreflightScreenCaptureAccess() {
        words("Screen Recording is on", "The live color finder is ready.", in: page)
        button("Continue  →", in: page) { [weak self] in self?.advance() }
      } else if !asked {
        words("See colors as you hover", "To show colors under your pointer, OpenColor needs Screen Recording. It takes a still only while you're picking, and never saves or sends it.", in: page)
        button("Allow Screen Recording", in: page) { [weak self] in
          self?.asked = true
          _ = CGRequestScreenCaptureAccess()
          self?.show(.screen)
        }
        link("Skip and use the basic eyedropper", in: page) { [weak self] in self?.advance() }
      } else {
        words("Turn it on, then reopen", "In System Settings, turn on OpenColor under Screen & System Audio Recording. Then reopen the app to carry on from here.", in: page)
        button("Quit and Reopen", in: page) { relaunch() }
        link("Open System Settings", in: page) {
          if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") { NSWorkspace.shared.open(url) }
        }
      }
    case .calibrate:
      symbol("doc.plaintext", in: page)
      if calibrated {
        words("Already calibrated", "Your white is saved on this Mac.", in: page)
        button("Continue  →", in: page) { [weak self] in self?.advance() }
      } else {
        words("Teach it what white is", "Grab plain white paper, set brightness to full and turn off Night Shift and True Tone. This is needed before measuring objects.", in: page)
        button("Calibrate now", in: page) { calibratePending = true; startMeasuring() }
        link("Later, I only need screen colors for now", in: page) { [weak self] in self?.advance() }
      }
    case .done:
      symbol("checkmark.circle", in: page)
      words("You're all set", "OpenColor also lives in your menu bar. Look for the ring.", in: page)
      button("Open OpenColor", in: page) { finishOnboarding() }
    }
    addSubview(page)
    for (i, dot) in dots.enumerated() { dot.backgroundColor = gray(0, i == next.rawValue ? 0.8 : 0.15) }
    for (i, view) in page.subviews.enumerated() { rise(view.layer, delay: 0.12 + Double(i) * 0.08) }
    // the old page slides up and fades while the new one rises in
    if let gone = old.layer {
      CATransaction.begin()
      CATransaction.setCompletionBlock { old.removeFromSuperview() }
      let fadeOut = CABasicAnimation(keyPath: "opacity"); fadeOut.toValue = 0
      let lift = CABasicAnimation(keyPath: "transform.translation.y"); lift.toValue = calm ? 0 : 24
      let group = CAAnimationGroup(); group.animations = [fadeOut, lift]; group.duration = 0.25
      group.fillMode = .forwards; group.isRemovedOnCompletion = false
      gone.add(group, forKey: "leave")
      CATransaction.commit()
    } else { old.removeFromSuperview() }
  }
  func advance() {
    var next = Step(rawValue: step.rawValue + 1) ?? .done
    if next == .screen, #unavailable(macOS 14.0) { next = .calibrate }
    show(next)
  }
}

var onboarding: Onboarding?
func showOnboarding() {
  let view = Onboarding(frame: launcherRect)
  launchRoot.addSubview(view)
  onboarding = view
  view.show(Step(rawValue: UserDefaults.standard.integer(forKey: "oc.step")) ?? .welcome)
}
func finishOnboarding() {
  UserDefaults.standard.set(true, forKey: "oc.onboarded")
  guard let view = onboarding else { return }
  onboarding = nil
  playEntrance()
  NSAnimationContext.runAnimationGroup({ context in
    context.duration = 0.35
    view.animator().alphaValue = 0
  }, completionHandler: { view.removeFromSuperview() })
}

launcherAction = LauncherAction()
launcherWindow.delegate = launcherAction
app.delegate = launcherAction
wireScene()
DistributedNotificationCenter.default().addObserver(forName: NSNotification.Name("AppleInterfaceThemeChangedNotification"), object: nil, queue: .main) { _ in
  DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { if themeChoice() == "system" { applyTheme() } }
}
setUpMenuBar()
checkForUpdates()
Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { _ in checkForUpdates() }     // it only asks once a day
playEntrance()
launcherWindow.makeKeyAndOrderFront(nil)
func askToCalibrate() {
  guard launcherWindow.attachedSheet == nil else { return }
  let alert = NSAlert()
  alert.messageText = "Calibrate before measuring"
  alert.informativeText = "Grab a sheet of plain white paper. Set brightness to full, and turn off Night Shift and True Tone. Then press the paper flat against the top of the screen.\n\nThis makes colors more accurate and is saved on this Mac. You can do it any time by pressing W while measuring."
  if lastRejected != nil {
    alert.messageText = "One more reading to finish calibrating"
    alert.informativeText = "Your first reading needs a matching second one before it is saved. Press the same white paper flat against the top of the screen, with brightness at full."
  }
  alert.addButton(withTitle: "Calibrate")
  alert.addButton(withTitle: "Not Now")
  alert.beginSheetModal(for: launcherWindow) { answer in
    if answer == .alertFirstButtonReturn { calibratePending = true; startMeasuring() }
  }
}
if !UserDefaults.standard.bool(forKey: "oc.onboarded") { showOnboarding() }
app.activate(ignoringOtherApps: true)
if ProcessInfo.processInfo.environment["NOCAMERA_AGAIN"] == nil {
  out("  ✓ " + bold("Open on your MacBook's screen"))
  out("    " + dim("Hold something against the top of the screen. Esc returns to the launcher."))
  out()
}

NSEvent.addLocalMonitorForEvents(matching: .keyDown) { e in
  let key = e.charactersIgnoringModifiers?.lowercased() ?? ""
  // on the start screen, the measuring shortcuts are off
  if !inMeasuringMode {
    if app.keyWindow !== launcherWindow {
      if e.modifierFlags.contains(.command) && key == "w" { app.keyWindow?.performClose(nil); return nil }
      if e.modifierFlags.contains(.command) && key == "q" { quit() }
      return e
    }
    if e.modifierFlags.contains(.command) {
      if key == "q" { quit() } else if key == "w" { closeLauncher() } else if key == "m" { launcherWindow.miniaturize(nil) } else if key == "," { showSettings() }
      return nil
    }
    if let intro = onboarding, e.keyCode == 36 || e.keyCode == 76 { intro.primary(); return nil }
    if onboarding == nil && key == "d" { showLibrary(); return nil }
    if launcherWindow.attachedSheet == nil && (e.keyCode == 36 || e.keyCode == 76) { startMeasuring(); return nil }
    return e
  }
  if calibrating() {
    if key == "\u{1b}" { showLauncher() } else if key == "q" && e.modifierFlags.contains(.command) { quit() }
    return nil
  }
  // with Command held, only the usual Mac shortcuts: Command-Q and Command-W quit, Command-C copies
  if e.modifierFlags.contains(.command) {
    if key == "q" || key == "w" { quit() } else if key == "c" { copyNow() }
    return nil
  }
  switch key {
  case "\u{1b}": if !how.isHidden { toggleHow() } else if !deck.isHidden { toggleDeck() } else { showLauncher() }
  case "?", "/", "h": toggleHow()
  case "q": quit()
  case "d": sfx.play("tick"); toggleDeck()
  case "c": cycleFormat()
  case "\r": deckCopy()
  case "m": toggleSound()
  case "w": setWhite()
  case " ":   // measure now; the scan itself shows whether anything is there
    guard !overlayOpen(), !noColorShown, !dimBlocked, state == .watching || state == .hold else { break }
    measureNow = true
  default:
    if e.keyCode == 51 || e.keyCode == 117 { deleteFromDeck() }
    if e.keyCode == 123, !deck.isHidden { deck.sel = max(0, deck.sel - 1); deck.needsDisplay = true }
    if e.keyCode == 124, !deck.isHidden, !picks.isEmpty { deck.sel = min(min(picks.count, DECK_N) - 1, deck.sel + 1); deck.needsDisplay = true }
  }
  return nil
}
// ctrl-c in the terminal closes it the same way esc does, with the summary
var signalSources: [DispatchSourceSignal] = []
for sig in [SIGINT, SIGTERM] {
  signal(sig, SIG_IGN)
  let src = DispatchSource.makeSignalSource(signal: sig, queue: .main); src.setEventHandler { quit() }; src.resume()
  signalSources.append(src)
}
// switched to another app mid-measurement: the screen light it was using is gone, so stop cleanly
NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { _ in
  if state == .hold || state == .scan { backToWatching(cool: 0.6); sfx.stopRise() }
}
// after the Mac sleeps or the display wakes, the room may have changed: learn it again
NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { _ in
  room = -1; cooldownUntil = Date().addingTimeInterval(1); if state == .hold { backToWatching(cool: 1) }
}
NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { _ in
  room = -1; cooldownUntil = Date().addingTimeInterval(1); if state == .hold { backToWatching(cool: 1) }
}
// The lid closed with a display plugged in, a display was plugged in or out, or the resolution changed. Checked
// again a second later, since the screens can disappear for a moment while macOS rearranges them.
func screensChanged() {
  guard let s = NSScreen.screens.first(where: isBuiltIn) else {
    showLauncher()     // lid closed: stop measuring, keep the menu bar and the screen picker working
    return
  }
  if s.frame.size != screen.frame.size {
    // a new resolution: start over, laid out for it (same process, so the terminal and the install folder stay)
    _ = setenv("NOCAMERA_AGAIN", "1", 1)
    let path = Bundle.main.executablePath ?? CommandLine.arguments[0]
    var args = CommandLine.arguments.map { strdup($0) } + [nil]
    _ = execv(path, &args)
  } else if s.frame != win.frame { win.setFrame(s.frame, display: true) }
}
// This also fires whenever the screen's HDR range changes, which every scan causes, so it acts only when the
// built-in screen is really gone or has changed size.
NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { _ in
  DispatchQueue.main.asyncAfter(deadline: .now() + 1) { screensChanged() }
}
// if another app takes over the screen (Cmd-Tab, Mission Control), the window comes back when you return
NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
  if inMeasuringMode { win.makeKeyAndOrderFront(nil) }; cooldownUntil = Date().addingTimeInterval(0.6); if state == .hold { backToWatching(cool: 0.6) }
}

var start = Date()
Timer.scheduledTimer(withTimeInterval: 1.0 / 60, repeats: true) { _ in
  guard inMeasuringMode else { return }
  lockHints()
  let now = Date(), t = now.timeIntervalSince(start), e = now.timeIntervalSince(t0)
  if let r = readXYZ() { live = r; sensorMissing = 0 }
  else { sensorMissing += 1; if sensorMissing % 60 == 0, let s = findSensor() { sensor = s } }   // lost (after sleep): find it again
  if now.timeIntervalSince(lastBrightCheck) > 0.25 { lastBrightCheck = now; brightNow = brightnessSetting() ?? -1 }
  // A sensor that still reads no color after 4 seconds of a lit white page only measures brightness (a MacBook
  // without True Tone). With the brightness very low it may just be too dark, so that waits for the brightness.
  if live.0 + live.1 + live.2 > 0 {
    sawColor = true
    if noColorShown { noColorShown = false; sayIdle() }
  } else if !sawColor && t > 4 && !(brightNow >= 0 && brightNow < 0.45) {
    if !noColorShown {
      noColorShown = true
      say("This Mac's light sensor can't see color", sub: "It needs a MacBook with True Tone: a MacBook Pro from 2018 on,\nor a MacBook Air from 2019 on. Press esc to go back.")
    }
    return
  }
  let v = live, mov = moving(now)
  let pulse = sin(t * .pi * 2 / 4.2)
  // The light at the top breathes in size, not brightness, because the sensor compares readings and needs a steady
  // light. It's fainter over a color, and brightens briefly for each probe in a lit room.
  let baseI = (chip == nil ? 1.4 : 0.5) + probeLevel(now) * (chip == nil ? 2.4 : 1.2)
  let baseR = chip == nil ? 92.0 + 10 * pulse : 70.0 + 7 * pulse
  var haloI = baseI, haloR = baseR, swellI = 0.0, swellR = baseR, breath = 0.0, scan = false, pourR = 0.0, rimI = 0.0
  if let m = msgUntil, now > m, state == .watching {
    msgUntil = nil
    if settingWhite { say("Hold something white against the top of the screen", sub: SUB) } else if !armed { fade(prompt, 0); fade(sub, 0) } else { sayIdle() }
  }
  switch state {
  case .watching, .hold:
    if overlayOpen() { prox = 0; break }
    // in the background, under another window, the screen saver or a sleeping display: nothing is lit to measure
    if !app.isActive || !win.occlusionState.contains(.visible) {
      if state == .hold { backToWatching(cool: 1) }
      prox *= 0.9; near = 0; measureNow = false; break
    }
    // too dim to light anything: say so, with a meter that fills as the brightness goes up (blocks below 45%,
    // clears at 50%, so it can't flicker at the line)
    if brightNow >= 0 && (brightNow < 0.45 || (dimBlocked && brightNow < 0.5)) {
      if !dimBlocked {
        dimBlocked = true; hintNow = "dim"; msgUntil = nil
        if state == .hold { state = .watching; sfx.stopRise() }
        showLabels(false); fade(arrow, 0); placeProgress(underSub: true); tintProgress(NSColor(white: 0.5, alpha: 1)); fade(progWrap, 1, 0.2)
        say("Turn the brightness up", sub: "It needs the screen at least halfway up to light what you hold. Press the brightness key a few times.")
      }
      progress(brightNow / 0.5, String(format: "Brightness %.0f%%  ·  needs 50%%", brightNow * 100))
      prox *= 0.9; near = 0; measureNow = false
      break
    }
    if dimBlocked {
      dimBlocked = false; hintNow = ""; fade(progWrap, 0, 0.3); flash("✓  Bright enough", sound: "lock")
      room = -1; cooldownUntil = now.addingTimeInterval(0.8); showLabels(true); resetProbe(now.addingTimeInterval(1.1))
      if armed { sayIdle() } else { fade(prompt, 0); fade(sub, 0) }
      break
    }
    recent.append(v.1); if recent.count > 30 { recent.removeFirst() }     // the last half second
    // being carried or tilted: pause, then relearn the room where it was set down
    if mov {
      if !wasMoving {
        wasMoving = true
        if state == .hold { state = .watching; showLabels(true); fade(progWrap, 0, 0.25); sfx.stopRise() }
        say("Set the Mac down to measure", gray: true); fade(arrow, 0); msgUntil = nil
      }
      near = 0; measureNow = false; prox *= 0.9; room = -1; cooldownUntil = now.addingTimeInterval(0.8)
      resetProbe(now.addingTimeInterval(1.1))
      break
    }
    if wasMoving { wasMoving = false; hintNow = "moved"; msgUntil = now.addingTimeInterval(0.01) }
    if now < cooldownUntil { prox *= 0.9; break }
    if room < 0 { room = v.1; recent = [v.1] }
    var probeLock = false
    if probing() {
      if let there = probe(now, v.1) {
        hits = there ? hits + 1 : 0; nopes = there ? 0 : nopes + 1; lastProbe = there
        probeSaysThere = hits >= 2 || (there && probeStrong)
        // the level says something is there (or covering), but two probes in a row find nothing: the room's own
        // light changed (a lamp switched on or off, a cloud), so take the new level as the room
        if !there && nopes >= 2 && ((v.1 < coverLine() && !armed) || v.1 > presentLine()) {
          room = v.1; recent = [v.1]; if !armed { armed = true; fails = 0 }
        }
        probeLock = there && probeStrong && armed && now.timeIntervalSince(lastCancel) > 0.6    // a clear answer: measure now
      }
      // the probe's answer holds only while the reading stays near where it was when the probe ran
      if probeSaysThere && abs(v.1 - probeBase) > 0.35 * probeBase + 3 { probeSaysThere = false; hits = 0 }
    } else if state == .watching {
      if probeAt < now.addingTimeInterval(0.3) { probeAt = now.addingTimeInterval(0.3) }
      probePre = []; probeTop = []; probeSaysThere = false; hits = 0
    }
    // while a probe brightens the glow, its light reaches the sensor too, so the level means nothing until it's over
    let quiet = !(probing() && inProbe(now))
    if !quiet && !recent.isEmpty { recent.removeLast() }
    let low = v.1 < coverLine()
    let present = v.1 > presentLine() || low || probeSaysThere, away = v.1 < awayLine() && !low
    if quiet && state == .watching {
      if v.1 < room && !low && !lit() { room += 0.15 * (v.1 - room) }   // darker: follow quickly (dim rooms)
      else if away { room += 0.02 * (v.1 - room) }                      // follows the room's light while nothing is close
      else if !present { room += 0.002 * (v.1 - room) }                 // and, slowly, a room that got brighter
    }
    let lo = recent.min() ?? 0, hi = recent.max() ?? 0, steady = recent.count >= 20 && hi - lo < max(0.25 * hi, 1.5)
    if quiet { awayFrames = away ? awayFrames + 1 : 0 }
    // taken away for 0.3 s (and, in a lit room, the last probe agrees): ready to measure the next thing
    if !armed && awayFrames > 18 && (!lit() || lastProbe == false) {
      armed = true; fails = 0
      if msgUntil == nil { hintNow = ""; if settingWhite { say("Hold something white against the top of the screen", sub: SUB) } else { sayIdle() } }
    }
    // so it never gets stuck waiting: if something still seems to be there 5 s after the hint, unchanged, and no
    // probe agrees, the room level is wrong, so learn it again and get ready
    if !armed && present && steady && now > liftHintAt.addingTimeInterval(5) && !probeSaysThere {
      room = v.1; armed = true; fails = 0; liftHintAt = .distantFuture
      if msgUntil == nil { hintNow = ""; sayIdle() }
    }
    // how close it is, which sets how far the glow reaches down the screen; a margin above the room keeps small
    // changes from moving it
    var target = min(1, max(0, (v.1 - room - max(room * 0.2, 3)) / max(room * 0.6, 6)))
    if lit() { target = max(target, min(1, max(0, (room * 0.8 - v.1) / (room * 0.35)))) }
    if !armed { target = 0 }
    if quiet { prox += (target - prox) * 0.12 }
    if state == .watching {
      if quiet { near = armed && present && steady ? near + 1 : 0 } else if probeSaysThere && armed { near += 1 }
      if probeLock || (near > 12 && now.timeIntervalSince(lastCancel) > 0.6) || measureNow {
        lockKind = probeLock ? .probe : v.1 > presentLine() ? .rise : low ? .cover : .probe; byKey = measureNow && !probeLock
        state = .hold; t0 = now; msgUntil = nil; showLabels(false); hintNow = ""
        placeProgress(underSub: false); tintProgress(NSColor(white: 0.45, alpha: 1)); progress(0, ""); fade(progWrap, 1, 0.2); fade(sub, 0)
        say(settingWhite ? "Hold the white thing still" : "Hold still", gray: true); fade(arrow, 0)
        sfx.play("lock"); sfx.rise(); haptic(.alignment)
      }
    } else if !measureNow && ((lockKind == .rise && v.1 < room + 0.8 * (presentLine() - room)) || (lockKind == .cover && v.1 > room * 0.8)) {
      // pulled away before the scan started (when a probe found it, the level can't tell it's gone; the scan will)
      state = .watching; near = 0; lastCancel = now; showLabels(true); fade(progWrap, 0, 0.25); sfx.stopRise()
      if settingWhite { say("Hold something white against the top of the screen", sub: SUB) } else if chip == nil { sayIdle() } else { say("Hold up the next thing", gray: true) }
    } else if e > HOLD { measureNow = false; startScan() }
    else { progress(e / TOTAL, "") }
    // hints while you hold something up, shown only when it's ready to measure and nothing else is on screen
    var hint = ""
    if state == .watching && msgUntil == nil {
      if !armed { hint = present && now > liftHintAt ? "lift" : "" }
      else { hint = present ? (steady ? "" : "still") : (target > 0.25 ? "closer" : "") }
    }
    if hint != hintNow {
      hintNow = hint
      switch hint {
      case "closer": say("Closer", sub: "Press it flat on the glass where it glows, or press space."); fade(arrow, 1)
      case "still": say("Hold it still", gray: true); fade(arrow, 0)
      case "lift": say("Take it away to measure the next thing", gray: true); fade(arrow, 0)
      default:
        if state == .watching {
          if !armed { fade(prompt, 0); fade(sub, 0) }
          else if settingWhite { say("Hold something white against the top of the screen", sub: SUB) } else { sayIdle() }
        }
      }
    }
    swellI = prox * 3.6; swellR = baseR + prox * 230
    if state == .hold { haloI += 1.2 * min(1, e / HOLD); haloR += 40 * min(1, e / HOLD) }   // the glow builds just before the scan
  case .scan:
    scan = true; haloI = 0
    if mov { backToWatching(cool: 1); sfx.play("fail"); note("The Mac moved", sub: "Keep it still while it measures."); break }
    var acc0 = 0.0, step = 0
    while step < STEPS.count && e >= acc0 + STEPS[step] { acc0 += STEPS[step]; step += 1 }
    if step >= STEPS.count { finishScan(); break }
    let x = e - acc0
    if step != lastStep {
      lastStep = step
      if step == 1 { haptic(.levelChange); sfx.play("blink"); scanWord("Reading the room", onBlack: true); track.backgroundColor = NSColor(white: 0.42, alpha: 0.3).cgColor }
      else if step == 2 { sfx.play("tick"); scanWord("Reading its color", onBlack: false); track.backgroundColor = NSColor(white: 0.45, alpha: 0.25).cgColor }
    }
    let page = 1 / scanPeak
    switch step {
    case 0: breath = page + (1 - page) * ease(x / 0.3)       // from page white up to full HDR white
    case 1: breath = 1 - ease(x / RAMP)                      // the blink
    default: breath = ease(x / RAMP)
    }
    if x > STEPS[step] - TAIL { samples[step].append(v) }
    progress((HOLD + e) / TOTAL, "")
    // As the answer comes in: once there's a white reading, the progress line takes on the color (at first with no
    // room light taken out, then against the black reading). The pour finishes it.
    if !samples[0].isEmpty {
      let w = mean(samples[0] + samples[2]), b = samples[1].isEmpty ? (0.0, 0.0, 0.0) : mean(samples[1])
      let est = (max(0, w.0 - b.0), max(0, w.1 - b.1), max(0, w.2 - b.2))
      if est.1 > ref.1 * 0.07 {
        let c = ns(rgb(est))
        CATransaction.begin(); CATransaction.setAnimationDuration(0.35); fill.backgroundColor = c.cgColor; CATransaction.commit()
      }
    }
  case .pour:
    let q = ease(e / POUR), R = hypot(Double(W) / 2, Double(H)) * 1.12 * (q * 0.97 + 0.03)
    pourR = R; rimI = 2.6 * pow(1 - q, 1.5); haloI = (1 - q) * 3; haloR = 160
    if e > POUR {
      chip = newC; bg = newC; showChip(newC); fade(prompt, 0); fade(sub, 0)
      state = .watching; near = 0; prox = 0; recent = []; hintNow = ""; resetProbe(now.addingTimeInterval(0.6))
    }
  }
  let s = light.window?.backingScaleFactor ?? 2
  let bgL = linV(bg), pc = linV(newC), mk = linV(chip.map { ink($0) } ?? (0.07, 0.07, 0.07))
  light.render([Float(swellI), Float(swellR * Double(s)), Float(t), Float(haloI), Float(haloR * Double(s)), Float(breath), scan ? 1 : 0,
                Float(pourR * Double(s)), Float(rimI), Float(W * s / 2), Float(16 * s), Float(scanPeak),
                Float(bgL.0), Float(bgL.1), Float(bgL.2), 1, Float(pc.0), Float(pc.1), Float(pc.2), 1,
                Float(mk.0), Float(mk.1), Float(mk.2), Float(state == .hold ? 1 : prox)])
  if now.timeIntervalSince(lastSensorText) > 0.12 {
    lastSensorText = now
    sensorL.stringValue = String(format: "sensor  X %5.1f  Y %5.1f  Z %5.1f   camera off", live.0, live.1, live.2)
    if !how.isHidden { how.update(live) }
  }
}
app.run()
