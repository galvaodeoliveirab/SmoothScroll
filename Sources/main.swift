// SmoothScroll — rolagem suave para mouses com roda "de clique" no macOS.
// Intercepta eventos de roda discretos (mouse comum), descarta o original e
// reemite a rolagem em pixels, animada a cada frame. Trackpad e Magic Mouse
// (eventos contínuos) passam direto, sem alteração.

import Cocoa
import ServiceManagement

// MARK: - Configurações

enum Smoothness: Int, CaseIterable {
    case low = 0, medium, high
    var title: String { ["Baixa", "Média", "Alta"][rawValue] }
    /// Constante de tempo da desaceleração (segundos).
    var tau: Double { [0.06, 0.10, 0.16][rawValue] }
}

enum Speed: Int, CaseIterable {
    case slow = 0, normal, fast
    var title: String { ["Lenta", "Normal", "Rápida"][rawValue] }
    /// Pixels por "clique" da roda.
    var pixelsPerLine: Double { [40, 60, 90][rawValue] }
}

final class Settings {
    static let shared = Settings()
    private let d = UserDefaults.standard

    var enabled: Bool {
        get { d.object(forKey: "enabled") as? Bool ?? true }
        set { d.set(newValue, forKey: "enabled") }
    }
    var reverse: Bool {
        get { d.bool(forKey: "reverse") }
        set { d.set(newValue, forKey: "reverse") }
    }
    var acceleration: Bool {
        get { d.object(forKey: "acceleration") as? Bool ?? true }
        set { d.set(newValue, forKey: "acceleration") }
    }
    var smoothness: Smoothness {
        get { Smoothness(rawValue: d.object(forKey: "smoothness") as? Int ?? 1) ?? .medium }
        set { d.set(newValue.rawValue, forKey: "smoothness") }
    }
    var speed: Speed {
        get { Speed(rawValue: d.object(forKey: "speed") as? Int ?? 1) ?? .normal }
        set { d.set(newValue.rawValue, forKey: "speed") }
    }
}

// MARK: - Motor de rolagem

/// Valor gravado nos eventos que nós mesmos geramos, para não reprocessá-los.
let kSyntheticMarker: Int64 = 0x5343_524C // "SCRL"

final class ScrollEngine {
    static let shared = ScrollEngine()

    private var pendingY = 0.0, pendingX = 0.0   // pixels ainda por rolar
    private var remY = 0.0, remX = 0.0           // frações de pixel acumuladas
    private var lastTick = 0.0
    private var lastWheelTime = 0.0
    private var lastWheelSign = 0.0
    private var streak = 0
    private var timer: Timer?
    private var gestureActive = false
    private var flags: CGEventFlags = []

    /// Recebe um "clique" da roda (em linhas).
    func addWheel(lines dy: Double, _ dx: Double, flags: CGEventFlags) {
        let s = Settings.shared
        var dy = dy, dx = dx
        if s.reverse { dy = -dy; dx = -dx }

        // Aceleração: cliques rápidos e seguidos na mesma direção rolam mais.
        let now = CACurrentMediaTime()
        let sign = (dy != 0 ? dy : dx).sign == .minus ? -1.0 : 1.0
        if now - lastWheelTime < 0.12 && sign == lastWheelSign {
            streak += 1
        } else {
            streak = 0
            // Mudou de direção: cancela o que faltava rolar.
            if sign != lastWheelSign { pendingY = 0; pendingX = 0 }
        }
        lastWheelTime = now
        lastWheelSign = sign

        var mult = s.speed.pixelsPerLine
        if s.acceleration { mult *= min(1.0 + Double(streak) * 0.25, 4.0) }

        pendingY += dy * mult
        pendingX += dx * mult
        self.flags = flags
        start()
    }

    private func start() {
        guard timer == nil else { return }
        lastTick = CACurrentMediaTime()
        let t = Timer(timeInterval: 1.0 / 120.0, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private func stop() {
        timer?.invalidate()
        timer = nil
        pendingX = 0; pendingY = 0; remX = 0; remY = 0
        if gestureActive {
            post(dy: 0, dx: 0, phase: 4) // ended
            gestureActive = false
        }
    }

    private func tick() {
        let now = CACurrentMediaTime()
        let dt = max(now - lastTick, 1.0 / 240.0)
        lastTick = now

        // Desaceleração exponencial: anda uma fração do que falta a cada frame.
        let k = 1.0 - exp(-dt / Settings.shared.smoothness.tau)
        var stepY = pendingY * k
        var stepX = pendingX * k
        pendingY -= stepY
        pendingX -= stepX

        if abs(pendingY) < 0.5 && abs(pendingX) < 0.5 {
            stepY += pendingY; stepX += pendingX
            pendingY = 0; pendingX = 0
        }

        stepY += remY; stepX += remX
        let iy = stepY.rounded(.towardZero), ix = stepX.rounded(.towardZero)
        remY = stepY - iy; remX = stepX - ix

        if iy != 0 || ix != 0 {
            post(dy: iy, dx: ix, phase: gestureActive ? 2 : 1) // changed / began
            gestureActive = true
        }
        if pendingY == 0 && pendingX == 0 { stop() }
    }

    private func post(dy: Double, dx: Double, phase: Int64) {
        guard let ev = CGEvent(scrollWheelEvent2Source: nil, units: .pixel,
                               wheelCount: 2, wheel1: Int32(dy), wheel2: Int32(dx), wheel3: 0)
        else { return }
        ev.setIntegerValueField(.eventSourceUserData, value: kSyntheticMarker)
        ev.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        ev.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase)
        ev.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1, value: dy)
        ev.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2, value: dx)
        ev.flags = flags.subtracting(.maskShift)
        ev.post(tap: .cgSessionEventTap)
    }
}

// MARK: - Event tap

var eventTap: CFMachPort?
/// Só engolimos o evento original se o sistema nos deixa postar o substituto;
/// assim a roda nunca fica "morta" se a permissão faltar.
var canPostEvents = false

func tapCallback(proxy: CGEventTapProxy, type: CGEventType, event: CGEvent,
                 refcon: UnsafeMutableRawPointer?) -> Unmanaged<CGEvent>? {
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
        if let tap = eventTap { CGEvent.tapEnable(tap: tap, enable: true) }
        return Unmanaged.passUnretained(event)
    }
    guard type == .scrollWheel, Settings.shared.enabled, canPostEvents else {
        return Unmanaged.passUnretained(event)
    }
    // Ignora o que nós mesmos postamos.
    if event.getIntegerValueField(.eventSourceUserData) == kSyntheticMarker {
        return Unmanaged.passUnretained(event)
    }
    // Trackpad / Magic Mouse: já são suaves, deixa passar.
    if event.getIntegerValueField(.scrollWheelEventIsContinuous) != 0 {
        return Unmanaged.passUnretained(event)
    }

    var dy = Double(event.getIntegerValueField(.scrollWheelEventDeltaAxis1))
    var dx = Double(event.getIntegerValueField(.scrollWheelEventDeltaAxis2))
    if dy == 0 && dx == 0 { return Unmanaged.passUnretained(event) }

    // Shift + roda = rolagem horizontal.
    if event.flags.contains(.maskShift) && dx == 0 { dx = dy; dy = 0 }

    ScrollEngine.shared.addWheel(lines: dy, dx, flags: event.flags)
    return nil // engole o evento original
}

func installTap() -> Bool {
    let mask = CGEventMask(1 << CGEventType.scrollWheel.rawValue)
    guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap,
                                      options: .defaultTap, eventsOfInterest: mask,
                                      callback: tapCallback, userInfo: nil)
    else { return false }
    eventTap = tap
    let src = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
    CFRunLoopAddSource(CFRunLoopGetMain(), src, .commonModes)
    CGEvent.tapEnable(tap: tap, enable: true)
    return true
}

// MARK: - App / menu

final class AppDelegate: NSObject, NSApplicationDelegate {
    var statusItem: NSStatusItem!
    var permissionTimer: Timer?

    func applicationDidFinishLaunching(_ n: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = NSImage(systemSymbolName: "computermouse",
                                           accessibilityDescription: "SmoothScroll")
        rebuildMenu()

        // macOS 27: pede as permissões de "escutar" e "postar" eventos de entrada.
        // O sistema mostra o aviso e indica o painel certo em Privacidade e Segurança.
        canPostEvents = CGPreflightPostEventAccess()
        if !canPostEvents { canPostEvents = CGRequestPostEventAccess() }
        if !CGPreflightListenEventAccess() { _ = CGRequestListenEventAccess() }
        _ = installTap()
        rebuildMenu()

        // Fica verificando até a permissão ser concedida, e então ativa sozinho.
        permissionTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] t in
            canPostEvents = CGPreflightPostEventAccess()
            if eventTap == nil { _ = installTap() }
            if eventTap != nil && canPostEvents { t.invalidate() }
            self?.rebuildMenu()
        }
    }

    func rebuildMenu() {
        let s = Settings.shared
        let m = NSMenu()

        if eventTap == nil || !canPostEvents {
            let w = NSMenuItem(title: "⚠️ Falta permissão — abrir Privacidade e Segurança…",
                               action: #selector(openAccessibility), keyEquivalent: "")
            w.target = self
            m.addItem(w)
            m.addItem(.separator())
        }

        m.addItem(item("Rolagem suave ativada", #selector(toggleEnabled), s.enabled))
        m.addItem(item("Inverter direção", #selector(toggleReverse), s.reverse))
        m.addItem(item("Aceleração", #selector(toggleAccel), s.acceleration))
        m.addItem(.separator())

        let sm = NSMenu()
        for v in Smoothness.allCases {
            let i = item(v.title, #selector(setSmoothness(_:)), s.smoothness == v)
            i.tag = v.rawValue; sm.addItem(i)
        }
        let smItem = NSMenuItem(title: "Suavidade", action: nil, keyEquivalent: "")
        smItem.submenu = sm; m.addItem(smItem)

        let sp = NSMenu()
        for v in Speed.allCases {
            let i = item(v.title, #selector(setSpeed(_:)), s.speed == v)
            i.tag = v.rawValue; sp.addItem(i)
        }
        let spItem = NSMenuItem(title: "Velocidade", action: nil, keyEquivalent: "")
        spItem.submenu = sp; m.addItem(spItem)

        m.addItem(.separator())
        m.addItem(item("Abrir ao iniciar sessão", #selector(toggleLogin),
                       SMAppService.mainApp.status == .enabled))
        m.addItem(.separator())
        let q = NSMenuItem(title: "Sair", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        m.addItem(q)
        statusItem.menu = m
        statusItem.button?.appearsDisabled = !s.enabled || eventTap == nil || !canPostEvents
    }

    private func item(_ title: String, _ sel: Selector, _ on: Bool) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: sel, keyEquivalent: "")
        i.target = self
        i.state = on ? .on : .off
        return i
    }

    @objc func toggleEnabled() { Settings.shared.enabled.toggle(); rebuildMenu() }
    @objc func toggleReverse() { Settings.shared.reverse.toggle(); rebuildMenu() }
    @objc func toggleAccel() { Settings.shared.acceleration.toggle(); rebuildMenu() }
    @objc func setSmoothness(_ s: NSMenuItem) { Settings.shared.smoothness = Smoothness(rawValue: s.tag)!; rebuildMenu() }
    @objc func setSpeed(_ s: NSMenuItem) { Settings.shared.speed = Speed(rawValue: s.tag)!; rebuildMenu() }

    @objc func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() }
            else { try SMAppService.mainApp.register() }
        } catch {
            let a = NSAlert()
            a.messageText = "Não foi possível alterar o início automático"
            a.informativeText = "\(error.localizedDescription)\n\nMova o app para a pasta Aplicativos e tente de novo."
            a.runModal()
        }
        rebuildMenu()
    }

    @objc func openAccessibility() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security")!)
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
