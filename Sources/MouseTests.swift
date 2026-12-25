// Janela "Testar mouse": identifica botões e mede o polling rate lendo os
// relatórios HID direto do mouse, sem passar por navegador nem por outros apps.

import Cocoa
import IOKit.hid

// MARK: - Medição de polling rate

/// Calcula a taxa de leitura a partir do horário de cada relatório do mouse.
struct PollingMeter {
    /// Pausas maiores que isto são o mouse parado, não um intervalo entre leituras.
    static let maxGap = 0.05
    static let standardRates = [125.0, 250, 500, 1000, 2000, 4000, 8000]
    private static let window = 2000
    private static let minSamples = 50

    private var last: Double?
    private var intervals: [Double] = []   // segundos, buffer circular
    private var next = 0
    private(set) var samples = 0

    /// `time` em segundos.
    mutating func add(time: Double) {
        defer { last = time }
        guard let last, time > last, time - last < Self.maxGap else { return }
        if intervals.count < Self.window { intervals.append(time - last) }
        else { intervals[next] = time - last; next = (next + 1) % Self.window }
        samples += 1
    }

    struct Result {
        let typicalHz, averageHz, intervalMs: Double
        let nominalHz: Double
    }

    /// `nil` até haver leituras suficientes.
    var result: Result? {
        guard intervals.count >= Self.minSamples else { return nil }
        let sorted = intervals.sorted()
        let median = sorted[sorted.count / 2]
        let mean = sorted.reduce(0, +) / Double(sorted.count)
        let hz = 1 / median
        let nominal = Self.standardRates.min { abs(log($0 / hz)) < abs(log($1 / hz)) }!
        return Result(typicalHz: hz, averageHz: 1 / mean, intervalMs: median * 1000, nominalHz: nominal)
    }
}

// MARK: - Leitura do mouse

final class MouseReader {
    final class Mouse {
        let name: String
        var meter = PollingMeter()
        var pressed = Set<Int>()
        var clicks: [Int: Int] = [:]
        var lastButton: Int?
        init(name: String) { self.name = name }
    }

    private var manager: IOHIDManager?
    private var mice: [ObjectIdentifier: Mouse] = [:]
    /// Mouse que enviou o sinal mais recente.
    private(set) var current: Mouse?

    private static let secondsPerTick: Double = {
        var tb = mach_timebase_info()
        mach_timebase_info(&tb)
        return Double(tb.numer) / Double(tb.denom) / 1e9
    }()

    /// Devolve `false` se o macOS não deixar ler o mouse.
    func start() -> Bool {
        stop()
        let m = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        IOHIDManagerSetDeviceMatching(m, [kIOHIDDeviceUsagePageKey: kHIDPage_GenericDesktop,
                                          kIOHIDDeviceUsageKey: kHIDUsage_GD_Mouse] as CFDictionary)
        let me = Unmanaged.passUnretained(self).toOpaque()

        IOHIDManagerRegisterInputReportWithTimeStampCallback(m, { ctx, _, sender, _, _, _, _, time in
            guard let ctx, let sender else { return }
            let device = Unmanaged<IOHIDDevice>.fromOpaque(sender).takeUnretainedValue()
            let reader = Unmanaged<MouseReader>.fromOpaque(ctx).takeUnretainedValue()
            reader.mouse(for: device).meter.add(time: Double(time) * MouseReader.secondsPerTick)
        }, me)

        IOHIDManagerRegisterInputValueCallback(m, { ctx, _, _, value in
            guard let ctx else { return }
            let element = IOHIDValueGetElement(value)
            guard IOHIDElementGetUsagePage(element) == UInt32(kHIDPage_Button) else { return }
            let mouse = Unmanaged<MouseReader>.fromOpaque(ctx).takeUnretainedValue()
                .mouse(for: IOHIDElementGetDevice(element))
            mouse.setButton(Int(IOHIDElementGetUsage(element)), down: IOHIDValueGetIntegerValue(value) != 0)
        }, me)

        IOHIDManagerRegisterDeviceRemovalCallback(m, { ctx, _, _, device in
            guard let ctx else { return }
            let reader = Unmanaged<MouseReader>.fromOpaque(ctx).takeUnretainedValue()
            if let gone = reader.mice.removeValue(forKey: ObjectIdentifier(device)), gone === reader.current {
                reader.current = nil
            }
        }, me)

        IOHIDManagerScheduleWithRunLoop(m, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
        manager = m
        return IOHIDManagerOpen(m, IOOptionBits(kIOHIDOptionsTypeNone)) == kIOReturnSuccess
    }

    func stop() {
        if let m = manager {
            IOHIDManagerUnscheduleFromRunLoop(m, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
            IOHIDManagerClose(m, IOOptionBits(kIOHIDOptionsTypeNone))
        }
        manager = nil
        reset()
    }

    func reset() { mice = [:]; current = nil }

    private func mouse(for device: IOHIDDevice) -> Mouse {
        let id = ObjectIdentifier(device)
        let mouse = mice[id] ?? Mouse(name: IOHIDDeviceGetProperty(device, kIOHIDProductKey as CFString)
                                      as? String ?? "Mouse sem nome")
        mice[id] = mouse
        current = mouse
        return mouse
    }
}

extension MouseReader.Mouse {
    func setButton(_ n: Int, down: Bool) {
        if down {
            if pressed.insert(n).inserted { clicks[n, default: 0] += 1; lastButton = n }
        } else {
            pressed.remove(n)
        }
    }

    static func buttonName(_ n: Int) -> String {
        switch n {
        case 1: return "Esquerdo"
        case 2: return "Direito"
        case 3: return "Meio (roda)"
        case 4: return "Voltar"
        case 5: return "Avançar"
        default: return "Botão \(n)"
        }
    }
}

// MARK: - Janela

final class MouseTestWindow: NSObject, NSWindowDelegate {
    private static let buttonCount = 8

    let window: NSWindow
    private let reader = MouseReader()
    private var timer: Timer?
    private var canRead = true

    private let nameLabel = NSTextField(labelWithString: "")
    private let rateLabel = NSTextField(labelWithString: "")
    private let detailLabel = NSTextField(wrappingLabelWithString: "")
    private let lastLabel = NSTextField(labelWithString: "")
    private var boxes: [NSBox] = []
    private var counts: [NSTextField] = []

    override init() {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 460, height: 420),
                          styleMask: [.titled, .closable], backing: .buffered, defer: false)
        super.init()
        window.title = "Testar mouse"
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.contentView = makeContent()
        update(mouse: nil)
        window.center()
    }

    func show() {
        if timer == nil {
            canRead = reader.start()
            let t = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
                guard let self else { return }
                self.update(mouse: self.reader.current)
            }
            RunLoop.main.add(t, forMode: .common)
            timer = t
        }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    /// Só lê o mouse enquanto a janela está aberta.
    func windowWillClose(_ n: Notification) {
        timer?.invalidate()
        timer = nil
        reader.stop()
        update(mouse: nil)
    }

    @objc private func restart() {
        if canRead { reader.reset() } else { canRead = reader.start() }
        update(mouse: nil)
    }

    func update(mouse: MouseReader.Mouse?) {
        guard canRead else {
            nameLabel.stringValue = "Sem acesso ao mouse"
            rateLabel.stringValue = "—"
            detailLabel.stringValue = "Ative o SmoothScroll em Privacidade e Segurança > Monitoração de Entrada e abra o app de novo. "
                + "Se ele já estiver ligado, remova com − e adicione outra vez."
            return
        }
        nameLabel.stringValue = mouse?.name ?? "Mexa o mouse que você quer testar"

        if let r = mouse?.meter.result {
            rateLabel.stringValue = "\(Int(r.typicalHz.rounded())) Hz"
            detailLabel.stringValue = "Mais próximo de um mouse de \(Int(r.nominalHz)) Hz. "
                + "Uma leitura a cada \(String(format: "%.2f", r.intervalMs).replacingOccurrences(of: ".", with: ",")) ms, "
                + "média de \(Int(r.averageHz.rounded())) Hz em movimento."
        } else {
            rateLabel.stringValue = "—"
            detailLabel.stringValue = "Mova o mouse em círculos rápidos por alguns segundos."
        }

        for (i, box) in boxes.enumerated() {
            let n = i + 1
            let clicks = mouse?.clicks[n] ?? 0
            let down = mouse?.pressed.contains(n) ?? false
            box.fillColor = down ? .controlAccentColor
                : clicks > 0 ? .controlAccentColor.withAlphaComponent(0.2) : .quaternaryLabelColor
            counts[i].stringValue = "\(clicks)"
        }
        lastLabel.stringValue = mouse?.lastButton.map {
            "Último botão: \(MouseReader.Mouse.buttonName($0)) (nº \($0))"
        } ?? "Aperte cada botão do mouse."
    }

    private func makeContent() -> NSView {
        func heading(_ s: String) -> NSTextField {
            let l = NSTextField(labelWithString: s); l.font = .boldSystemFont(ofSize: 13); return l
        }
        nameLabel.font = .systemFont(ofSize: 15, weight: .semibold)
        rateLabel.font = .monospacedDigitSystemFont(ofSize: 36, weight: .bold)
        detailLabel.textColor = .secondaryLabelColor
        lastLabel.textColor = .secondaryLabelColor

        var rows: [[NSView]] = [[], []]
        for i in 0..<Self.buttonCount {
            let title = NSTextField(labelWithString: MouseReader.Mouse.buttonName(i + 1))
            title.font = .systemFont(ofSize: 11)
            let count = NSTextField(labelWithString: "0")
            count.font = .monospacedDigitSystemFont(ofSize: 16, weight: .semibold)
            let stack = NSStackView(views: [title, count])
            stack.orientation = .vertical
            stack.spacing = 2
            stack.translatesAutoresizingMaskIntoConstraints = false

            let box = NSBox()
            box.boxType = .custom
            box.borderWidth = 0
            box.cornerRadius = 8
            box.contentView?.addSubview(stack)
            NSLayoutConstraint.activate([
                box.widthAnchor.constraint(equalToConstant: 99),
                box.heightAnchor.constraint(equalToConstant: 48),
                stack.centerXAnchor.constraint(equalTo: box.centerXAnchor),
                stack.centerYAnchor.constraint(equalTo: box.centerYAnchor),
            ])
            boxes.append(box)
            counts.append(count)
            rows[i / 4].append(box)
        }
        let grid = NSStackView(views: rows.map { let s = NSStackView(views: $0); s.spacing = 8; return s })
        grid.orientation = .vertical
        grid.spacing = 8

        let note = NSTextField(wrappingLabelWithString:
            "Os botões que o Logi Options+ controla podem não aparecer aqui, porque ele os recebe por outro canal.")
        note.font = .systemFont(ofSize: 11)
        note.textColor = .secondaryLabelColor
        let button = NSButton(title: "Recomeçar", target: self, action: #selector(restart))

        let all = NSStackView(views: [nameLabel, heading("Polling rate"), rateLabel, detailLabel,
                                      heading("Botões"), grid, lastLabel, note, button])
        all.orientation = .vertical
        all.alignment = .leading
        all.spacing = 8
        all.setCustomSpacing(16, after: nameLabel)
        all.setCustomSpacing(18, after: detailLabel)
        all.edgeInsets = NSEdgeInsets(top: 18, left: 20, bottom: 18, right: 20)
        for l in [detailLabel, note] { l.widthAnchor.constraint(equalToConstant: 420).isActive = true }
        return all
    }
}
