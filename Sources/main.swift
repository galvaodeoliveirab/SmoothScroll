// SmoothScroll — rolagem suave para mouses com roda "de clique" no macOS.
// Intercepta eventos de roda discretos (mouse comum), descarta o original e
// reemite a rolagem em pixels, animada a cada frame. Trackpad e Magic Mouse
// (eventos contínuos) passam direto, sem alteração. A exceção é o Logi Options+,
// que reenvia a roda comum como evento contínuo: esse também é suavizado.

import Cocoa
import IOKit.hid
import IOKit.hidsystem
import ServiceManagement

// MARK: - Configurações

/// Faixas dos controles deslizantes.
enum Limits {
    /// Pixels rolados por "clique" da roda.
    static let distance = 20.0...300.0
    /// Constante de tempo da desaceleração (segundos).
    static let tau = 0.04...0.40
    /// Velocidade do ponteiro, na mesma escala dos Ajustes do macOS.
    static let pointer = 0.0...3.0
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
    /// Pixels por "clique" da roda.
    var distance: Double {
        get {
            // Sem valor novo: aproveita a escolha da versão antiga (lenta/normal/rápida).
            let v = d.object(forKey: "distance") as? Double
                ?? Self.legacy(d.object(forKey: "speed"), [40, 60, 90])
            return v.clamped(to: Limits.distance)
        }
        set { d.set(newValue.clamped(to: Limits.distance), forKey: "distance") }
    }
    /// Constante de tempo da desaceleração (segundos): maior = mais suave.
    var tau: Double {
        get {
            let v = d.object(forKey: "tau") as? Double
                ?? Self.legacy(d.object(forKey: "smoothness"), [0.06, 0.10, 0.16])
            return v.clamped(to: Limits.tau)
        }
        set { d.set(newValue.clamped(to: Limits.tau), forKey: "tau") }
    }

    private static func legacy(_ value: Any?, _ options: [Double]) -> Double {
        let i = value as? Int ?? 1
        return options.indices.contains(i) ? options[i] : options[1]
    }
}

extension Comparable {
    func clamped(to r: ClosedRange<Self>) -> Self { min(max(self, r.lowerBound), r.upperBound) }
}

/// Converte um evento do Logi Options+ (em pixels) na distância a rolar.
/// O Logi manda só ~13 px num clique lento e ~116 px por evento num giro rápido,
/// com vários eventos a cada ~8 ms. O clique isolado rola a distância escolhida;
/// no meio de um giro rápido o ganho é limitado, para a página não disparar.
func logiDistance(pixels px: Double, inBurst: Bool, distance: Double) -> Double {
    guard px != 0 else { return 0 }
    let gain = min(distance / 90, 1.5)
    let size = abs(px) * gain
    return (inBurst ? size : max(size, distance)) * (px < 0 ? -1 : 1)
}

// MARK: - Sensibilidade do ponteiro

/// Ajusta a velocidade do ponteiro do macOS. Vale para todos os mouses, não para o trackpad.
enum PointerSpeed {
    private static let client = IOHIDEventSystemClientCreateSimpleClient(kCFAllocatorDefault)
    private static let hidKey = "HIDMouseAcceleration" as CFString
    private static let prefKey = "com.apple.mouse.scaling" as CFString

    static var value: Double {
        get {
            let raw = IOHIDEventSystemClientCopyProperty(client, hidKey) as? Double
            return ((raw ?? 65536) / 65536).clamped(to: Limits.pointer)
        }
        set {
            let v = newValue.clamped(to: Limits.pointer)
            // Vale na hora (número de ponto fixo 16.16)...
            _ = IOHIDEventSystemClientSetProperty(client, hidKey, Int(v * 65536) as CFNumber)
            // ...e fica salvo nos Ajustes do macOS para os próximos logins.
            CFPreferencesSetValue(prefKey, v as CFNumber, kCFPreferencesAnyApplication,
                                  kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
            CFPreferencesSynchronize(kCFPreferencesAnyApplication,
                                     kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
        }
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
    private var lastLogiTime = 0.0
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

        var mult = s.distance
        if s.acceleration { mult *= min(1.0 + Double(streak) * 0.25, 4.0) }

        pendingY += dy * mult
        pendingX += dx * mult
        self.flags = flags
        start()
    }

    /// Recebe rolagem já em pixels (Logi Options+). Não aplica a nossa
    /// aceleração, porque o Logi envia muitos eventos e já acelera por conta própria.
    func addPixels(_ dy: Double, _ dx: Double, flags: CGEventFlags) {
        let s = Settings.shared
        let now = CACurrentMediaTime()
        let inBurst = now - lastLogiTime < 0.04
        lastLogiTime = now

        let sign = s.reverse ? -1.0 : 1.0
        let dy = logiDistance(pixels: dy, inBurst: inBurst, distance: s.distance) * sign
        let dx = logiDistance(pixels: dx, inBurst: inBurst, distance: s.distance) * sign

        // Mudou de direção: cancela o que faltava rolar.
        if dy * pendingY < 0 { pendingY = 0 }
        if dx * pendingX < 0 { pendingX = 0 }

        pendingY += dy
        pendingX += dx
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
        let k = 1.0 - exp(-dt / Settings.shared.tau)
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

// MARK: - Logi Options+

/// Descobre se um evento foi enviado pelo agente do Logi Options+.
enum LogiAgent {
    private static var lastPID: pid_t = 0
    private static var lastResult = false

    static func isSource(of event: CGEvent) -> Bool {
        let pid = pid_t(truncatingIfNeeded: event.getIntegerValueField(.eventSourceUnixProcessID))
        guard pid > 0 else { return false } // 0 = veio direto do hardware
        if pid != lastPID {
            var path = [CChar](repeating: 0, count: 4096)
            let ok = proc_pidpath(pid, &path, UInt32(path.count)) > 0
            lastResult = ok && String(cString: path).hasSuffix("/logioptionsplus_agent")
            lastPID = pid
        }
        return lastResult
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
    if event.getIntegerValueField(.scrollWheelEventIsContinuous) != 0 {
        // Trackpad / Magic Mouse: já são suaves, deixa passar.
        guard event.getIntegerValueField(.scrollWheelEventScrollPhase) == 0,
              event.getIntegerValueField(.scrollWheelEventMomentumPhase) == 0,
              LogiAgent.isSource(of: event)
        else { return Unmanaged.passUnretained(event) }

        // Logi Options+: roda comum reenviada como contínua, já em pixels.
        var py = Double(event.getIntegerValueField(.scrollWheelEventPointDeltaAxis1))
        var px = Double(event.getIntegerValueField(.scrollWheelEventPointDeltaAxis2))
        // Só horizontal = roda do polegar: deixa passar.
        if py == 0 { return Unmanaged.passUnretained(event) }
        if event.flags.contains(.maskShift) && px == 0 { px = py; py = 0 }

        ScrollEngine.shared.addPixels(py, px, flags: event.flags)
        return nil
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

/// Item de menu com controle deslizante, no estilo do volume do Mac.
final class SliderView: NSView {
    private let valueLabel = NSTextField(labelWithString: "")
    private let format: (Double) -> String
    private let onChange: (Double) -> Void

    init(title: String, icons: (String, String), range: ClosedRange<Double>, value: Double,
         format: @escaping (Double) -> String, onChange: @escaping (Double) -> Void) {
        self.format = format
        self.onChange = onChange
        super.init(frame: NSRect(x: 0, y: 0, width: 260, height: 52))

        let label = NSTextField(labelWithString: title)
        label.font = .menuFont(ofSize: 0)
        label.frame = NSRect(x: 22, y: 28, width: 170, height: 18)
        valueLabel.font = .monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        valueLabel.textColor = .secondaryLabelColor
        valueLabel.alignment = .right
        valueLabel.frame = NSRect(x: 192, y: 28, width: 50, height: 18)
        valueLabel.stringValue = format(value)

        let slider = NSSlider(value: value, minValue: range.lowerBound, maxValue: range.upperBound,
                              target: self, action: #selector(changed(_:)))
        slider.isContinuous = true
        slider.setAccessibilityLabel(title)
        slider.frame = NSRect(x: 42, y: 5, width: 180, height: 20)

        for v in [label, valueLabel, slider] { addSubview(v) }
        for (name, x) in [(icons.0, 22.0), (icons.1, 228.0)] {
            let icon = NSImageView(frame: NSRect(x: x, y: 8, width: 14, height: 14))
            icon.image = NSImage(systemSymbolName: name, accessibilityDescription: nil)
            icon.contentTintColor = .secondaryLabelColor
            addSubview(icon)
        }
    }
    required init?(coder: NSCoder) { fatalError() }

    @objc private func changed(_ slider: NSSlider) {
        valueLabel.stringValue = format(slider.doubleValue)
        onChange(slider.doubleValue)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    var statusItem: NSStatusItem!
    var permissionTimer: Timer?
    var testWindow: MouseTestWindow?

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

        m.addItem(sliderItem("Distância por clique", ("minus", "plus"), Limits.distance, s.distance,
                             { "\(Int($0.rounded())) px" }) { Settings.shared.distance = $0 })
        m.addItem(sliderItem("Suavidade", ("minus", "plus"), Limits.tau, s.tau, {
            let r = Limits.tau
            return "\(Int((($0 - r.lowerBound) / (r.upperBound - r.lowerBound) * 100).rounded()))%"
        }) { Settings.shared.tau = $0 })
        m.addItem(.separator())
        m.addItem(sliderItem("Sensibilidade do ponteiro", ("tortoise", "hare"), Limits.pointer, PointerSpeed.value,
                             { "\(Int(($0 / Limits.pointer.upperBound * 100).rounded()))%" }) { PointerSpeed.value = $0 })
        let test = NSMenuItem(title: "Testar botões e polling rate…", action: #selector(openTests), keyEquivalent: "")
        test.target = self
        m.addItem(test)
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

    private func sliderItem(_ title: String, _ icons: (String, String), _ range: ClosedRange<Double>,
                            _ value: Double, _ format: @escaping (Double) -> String,
                            _ onChange: @escaping (Double) -> Void) -> NSMenuItem {
        let i = NSMenuItem()
        i.view = SliderView(title: title, icons: icons, range: range, value: value,
                            format: format, onChange: onChange)
        return i
    }

    @objc func openTests() {
        let w = testWindow ?? MouseTestWindow()
        testWindow = w
        w.show()
    }

    @objc func toggleEnabled() { Settings.shared.enabled.toggle(); rebuildMenu() }
    @objc func toggleReverse() { Settings.shared.reverse.toggle(); rebuildMenu() }
    @objc func toggleAccel() { Settings.shared.acceleration.toggle(); rebuildMenu() }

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
