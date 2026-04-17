import Cocoa
import CoreWLAN
import CoreLocation
import UserNotifications

// MARK: - Data

struct Row {
    let ts: String
    let host: String
    let ssid: String
    let bssid: String
    let rssi: Int?
    let noise: Int?
    let snr: Int?           // rssi - noise (both negative dBm → positive dB)
    let phyMode: String     // e.g. "802.11ax", "802.11ac", "N/A"
    let widthMHz: Int?      // channel width: 20, 40, 80, 160
    let channel: Int?
    let txRate: Int?
    let pingMs: Double?
    let loss: Double
    let neighbors: String   // "bssid@rssi|bssid@rssi" — top-3 nearby APs excl. current
    let events: [String]

    var csv: String {
        [ts, host, ssid, bssid,
         rssi?.description     ?? "N/A",
         noise?.description    ?? "N/A",
         snr?.description      ?? "N/A",
         phyMode,
         widthMHz?.description ?? "N/A",
         channel?.description  ?? "N/A",
         txRate?.description   ?? "N/A",
         pingMs.map { String(format: "%.1f", $0) } ?? "N/A",
         String(format: "%.0f", loss),
         neighbors.isEmpty ? "N/A" : neighbors,
         events.joined(separator: ";")
        ].joined(separator: ",")
    }
}

// MARK: - Shell helpers

func shellOut(_ path: String, _ args: [String], timeout: TimeInterval = 10) -> String {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: path)
    p.arguments = args
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError  = Pipe()
    try? p.run()
    // Hard deadline — kills the process if it hasn't exited (e.g. ping blocking at wake)
    let deadline = DispatchTime.now() + timeout
    DispatchQueue.global().asyncAfter(deadline: deadline) {
        if p.isRunning { p.terminate() }
    }
    p.waitUntilExit()
    return String(data: pipe.fileHandleForReading.readDataToEndOfFile(),
                  encoding: .utf8) ?? ""
}

func defaultGateway() -> String? {
    for line in shellOut("/sbin/route", ["-n", "get", "default"])
            .components(separatedBy: "\n") {
        let t = line.trimmingCharacters(in: .whitespaces)
        if t.hasPrefix("gateway:") {
            let gw = t.dropFirst("gateway:".count)
                      .trimmingCharacters(in: .whitespaces)
            return gw.isEmpty ? nil : gw
        }
    }
    return nil
}

func pingStats(host: String) -> (avg: Double?, loss: Double) {
    let out = shellOut("/sbin/ping", ["-c", "3", "-W", "500", host])
    var avg: Double? = nil
    var loss = 100.0
    for line in out.components(separatedBy: "\n") {
        // "round-trip min/avg/max/stddev = 3.1/4.2/5.3/0.4 ms"
        if line.contains("min/avg/max"), let eq = line.range(of: "= ") {
            let nums = String(line[eq.upperBound...])
                .components(separatedBy: " ").first?
                .components(separatedBy: "/") ?? []
            if nums.count >= 2 { avg = Double(nums[1]) }
        }
        // "3 packets transmitted, 3 received, 0.0% packet loss"
        if line.contains("% packet loss") {
            for seg in line.components(separatedBy: ",") {
                let s = seg.trimmingCharacters(in: .whitespaces)
                if s.hasSuffix("% packet loss"),
                   let v = Double(s.replacingOccurrences(of: "% packet loss", with: "")
                                   .trimmingCharacters(in: .whitespaces)) {
                    loss = v
                }
            }
        }
    }
    return (avg, loss)
}

// MARK: - Monitor (background thread)

class Monitor {
    let csvPath: String
    var onRow:      ((Row)    -> Void)?
    var onAutoRoam: ((String) -> Void)?

    private let hostname: String
    private var prevBSSID      = ""
    private var active         = false
    private var generation     = 0          // increments on each start()
    private var stickyCount  = 0   // consecutive weak samples without ROAM
    private var lastNotifyAt = 0   // stickyCount value when last notification was sent
    private let queue      = DispatchQueue(label: "se.wifi.analyzer", qos: .utility)
    private let fmt: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        return f
    }()

    init() {
        hostname = Host.current().localizedName
                ?? ProcessInfo.processInfo.hostName
                    .components(separatedBy: ".").first
                ?? "Mac"
        let safe = hostname
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
        csvPath = NSHomeDirectory() + "/Desktop/wifi_log_\(safe).csv"
        if !FileManager.default.fileExists(atPath: csvPath) {
            try? "timestamp,hostname,ssid,bssid,rssi_dbm,noise_dbm,snr,phy_mode,width_mhz,channel,tx_rate_mbit,gateway_ping_ms,packet_loss_pct,neighbors,event\n"
                .write(toFile: csvPath, atomically: true, encoding: .utf8)
        }
    }

    func start() {
        active       = true
        stickyCount  = 0
        lastNotifyAt = 0
        generation  += 1
        let gen = generation
        queue.async { [weak self] in self?.loop(gen: gen) }
    }

    func stop() {
        active       = false
        stickyCount  = 0
        lastNotifyAt = 0
    }

    private func loop(gen: Int) {
        // generation check prevents stale loops from a previous start() from
        // continuing to run after a stop()/start() cycle.
        while active && generation == gen {
            let row = sample()
            appendCSV(row)
            checkStickyAlert(row)
            DispatchQueue.main.async { [weak self] in self?.onRow?(row) }
            // Sleep in 1-second ticks so stop() is responsive within 1 second
            var ticks = 0
            while active && generation == gen && ticks < 15 {
                Thread.sleep(forTimeInterval: 1)
                ticks += 1
            }
        }
    }

    // Fires once when SNR has been below threshold for 2 min (8 samples at 15 s).
    // Resets when signal recovers or a ROAM happens, allowing a new alert next period.
    private func checkStickyAlert(_ row: Row) {
        let isWeak = row.events.contains("SVAG")
        let isRoam = row.events.contains("ROAM")
        if isWeak && !isRoam {
            stickyCount += 1
            if stickyCount == 8 {
                lastNotifyAt = stickyCount
                sendStickyNotification(row, duration: 2)
                attemptAutoRoam(row)
            }
        } else {
            stickyCount  = 0
            lastNotifyAt = 0
        }
    }

    // Disassociates from the current AP if a significantly better neighbor is visible.
    // macOS then reconnects automatically to the best available AP.
    // Only triggers if best neighbor is >= 15 dB stronger than current RSSI.
    private func attemptAutoRoam(_ row: Row) {
        guard !row.neighbors.isEmpty, row.neighbors != "N/A" else { return }
        let parts = row.neighbors.components(separatedBy: "|")[0]
                                  .components(separatedBy: "@")
        guard parts.count == 2,
              let nbRssi = Int(parts[1]),
              let curRssi = row.rssi,
              nbRssi - curRssi >= 15 else { return }

        CWWiFiClient.shared().interface()?.disassociate()
        let gap = nbRssi - curRssi
        let msg = "↻ Auto-roam: kopplade från \(row.bssid) — granne \(parts[0]) är +\(gap) dB starkare"
        DispatchQueue.main.async { [weak self] in self?.onAutoRoam?(msg) }
    }

    private func sendStickyNotification(_ row: Row, duration: Int) {
        let content   = UNMutableNotificationContent()
        content.title = "Sticky client — \(duration) min"
        let snrStr    = row.snr.map    { "\($0) dB"     } ?? "N/A"
        let txStr     = row.txRate.map { "\($0) Mbit/s" } ?? "N/A"
        content.body  = "Svag signal utan AP-byte — SNR \(snrStr), Tx \(txStr)\nAP: \(row.bssid)"
        content.sound = .default
        // timeSensitive breaks through Focus and stays more prominent than a plain banner
        content.interruptionLevel = .timeSensitive
        let req = UNNotificationRequest(identifier: UUID().uuidString,
                                         content: content, trigger: nil)
        UNUserNotificationCenter.current().add(req)
    }

    private func sample() -> Row {
        let iface = CWWiFiClient.shared().interface()

        // CoreWLAN exposes these as methods on this macOS version
        let ssid  = iface.flatMap { $0.ssid()  } ?? "N/A"
        let bssid = iface.flatMap { $0.bssid() } ?? "N/A"

        let rssiRaw:  Int?    = iface?.rssiValue()
        let noiseRaw: Int?    = iface?.noiseMeasurement()
        let txRaw:    Double? = iface?.transmitRate()

        let rssi:  Int? = rssiRaw.flatMap  { $0 != 0 ? $0      : nil }
        let noise: Int? = noiseRaw.flatMap { $0 != 0 ? $0      : nil }
        let tx:    Int? = txRaw.flatMap    { $0 > 0  ? Int($0) : nil }
        let snr:   Int? = (rssi != nil && noise != nil) ? rssi! - noise! : nil
        let cwChannel: CWChannel? = iface.flatMap { $0.wlanChannel() }
        let ch:        Int?        = cwChannel.map { $0.channelNumber }

        // PHY mode (802.11ax / ac / n / g / a / b)
        let phyStr: String
        switch iface?.activePHYMode() {
        case .mode11ax: phyStr = "802.11ax"
        case .mode11ac: phyStr = "802.11ac"
        case .mode11n:  phyStr = "802.11n"
        case .mode11g:  phyStr = "802.11g"
        case .mode11a:  phyStr = "802.11a"
        case .mode11b:  phyStr = "802.11b"
        default:        phyStr = "N/A"
        }

        // Channel width in MHz
        let widthMHz: Int?
        switch cwChannel?.channelWidth {
        case .width20MHz:  widthMHz = 20
        case .width40MHz:  widthMHz = 40
        case .width80MHz:  widthMHz = 80
        case .width160MHz: widthMHz = 160
        default:           widthMHz = nil
        }

        // Neighbors: top-3 by RSSI, excluding the currently associated BSSID
        let cached: Set<CWNetwork> = iface.flatMap { $0.cachedScanResults() } ?? []
        let neighbors: String = cached
            .filter { ($0.bssid ?? "") != bssid && !($0.bssid ?? "").isEmpty }
            .sorted { $0.rssiValue > $1.rssiValue }
            .prefix(3)
            .map { "\($0.bssid ?? "?")@\($0.rssiValue)" }
            .joined(separator: "|")

        let gw = defaultGateway()
        let (pingMs, loss) = gw.map { pingStats(host: $0) } ?? (nil, 100.0)

        var events: [String] = []
        let valid = bssid != "N/A" && !bssid.isEmpty
        if !prevBSSID.isEmpty && valid && bssid != prevBSSID { events.append("ROAM") }
        // SNR < 20 dB is the threshold for poor link quality (falls back to RSSI if noise unavailable)
        if let s = snr { if s < 20 { events.append("SVAG") } }
        else if let r = rssi, r < -72 { events.append("SVAG") }
        if let t = tx, t < 50 { events.append("LÅGT") }
        // Narrow channel: 20 MHz on 5 GHz (ch 36+) means suboptimal negotiation
        if widthMHz == 20, let c = ch, c >= 36 { events.append("SMAL") }
        if valid { prevBSSID = bssid }

        return Row(ts: fmt.string(from: Date()),
                   host: hostname, ssid: ssid, bssid: bssid,
                   rssi: rssi, noise: noise, snr: snr,
                   phyMode: phyStr, widthMHz: widthMHz,
                   channel: ch, txRate: tx,
                   pingMs: pingMs, loss: loss,
                   neighbors: neighbors,
                   events: events)
    }

    private func appendCSV(_ row: Row) {
        guard let data = (row.csv + "\n").data(using: .utf8) else { return }
        let url = URL(fileURLWithPath: csvPath)
        if let fh = try? FileHandle(forWritingTo: url) {
            defer { try? fh.close() }
            fh.seekToEndOfFile()
            fh.write(data)
        } else {
            // File missing (e.g. iCloud eviction or manual deletion) — recreate with header
            let header = "timestamp,hostname,ssid,bssid,rssi_dbm,noise_dbm,snr," +
                         "phy_mode,width_mhz,channel,tx_rate_mbit," +
                         "gateway_ping_ms,packet_loss_pct,neighbors,event\n"
            try? (header + row.csv + "\n").write(toFile: csvPath, atomically: true, encoding: .utf8)
        }
    }
}

// MARK: - Window

// Column widths (must match header and row exactly)
private let colW = (time: 8, bssid: 17, snr: 7, width: 4, tx: 7, ping: 8, loss: 5)

class AppWindow: NSWindowController, NSWindowDelegate, CLLocationManagerDelegate {
    private let monitor         = Monitor()
    private let locationManager = CLLocationManager()
    private var tv   = NSTextView()
    private var lbl  = NSTextField(labelWithString: "Startar…")
    private var btn  = NSButton(title: "Stoppa", target: nil, action: nil)
    private var monitoring = true

    convenience init() {
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 700, height: 520),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: false
        )
        win.title = "WiFi Analyzer (\(buildDate))"
        win.minSize = NSSize(width: 560, height: 300)
        win.center()
        win.isReleasedWhenClosed = false
        self.init(window: win)
        win.delegate = self
        buildUI()
        startMonitor()
    }

    private func buildUI() {
        guard let cv = window?.contentView else { return }

        lbl.font            = .systemFont(ofSize: 12)
        lbl.textColor       = .secondaryLabelColor
        lbl.lineBreakMode   = .byTruncatingTail
        lbl.translatesAutoresizingMaskIntoConstraints = false
        cv.addSubview(lbl)

        let sv = NSScrollView()
        sv.hasVerticalScroller = true
        sv.autohidesScrollers  = true
        sv.borderType          = .bezelBorder
        sv.translatesAutoresizingMaskIntoConstraints = false
        tv.isEditable   = false
        tv.isSelectable = true
        tv.font         = .monospacedSystemFont(ofSize: 12, weight: .regular)
        tv.backgroundColor = .textBackgroundColor
        tv.autoresizingMask = .width
        tv.textContainer?.widthTracksTextView = true
        sv.documentView = tv
        cv.addSubview(sv)

        btn.bezelStyle = .rounded
        btn.target     = self
        btn.action     = #selector(toggleMonitor)
        btn.translatesAutoresizingMaskIntoConstraints = false
        cv.addSubview(btn)

        // Header built with the same pad() and same widths as each data row
        let hdr = "\(pad("Tid", colW.time))  \(pad("BSSID", colW.bssid))  " +
                  "\(pad("SNR", colW.snr))  \(pad("MHz", colW.width))  " +
                  "\(pad("Hastigh", colW.tx))  \(pad("Ping", colW.ping))  " +
                  "\(pad("Förl.", colW.loss))  Status"
        log(hdr, .secondaryLabelColor)
        log(String(repeating: "─", count: 80), .separatorColor)

        NSLayoutConstraint.activate([
            lbl.topAnchor.constraint(equalTo: cv.topAnchor, constant: 12),
            lbl.leadingAnchor.constraint(equalTo: cv.leadingAnchor, constant: 12),
            lbl.trailingAnchor.constraint(equalTo: cv.trailingAnchor, constant: -12),
            sv.topAnchor.constraint(equalTo: lbl.bottomAnchor, constant: 8),
            sv.leadingAnchor.constraint(equalTo: cv.leadingAnchor, constant: 12),
            sv.trailingAnchor.constraint(equalTo: cv.trailingAnchor, constant: -12),
            sv.bottomAnchor.constraint(equalTo: btn.topAnchor, constant: -12),
            btn.centerXAnchor.constraint(equalTo: cv.centerXAnchor),
            btn.bottomAnchor.constraint(equalTo: cv.bottomAnchor, constant: -16),
            btn.widthAnchor.constraint(equalToConstant: 100),
        ])
    }

    private func startMonitor() {
        locationManager.delegate = self
        if locationManager.authorizationStatus == .notDetermined {
            locationManager.requestWhenInUseAuthorization()
        }
        UNUserNotificationCenter.current()
            .requestAuthorization(options: [.alert, .sound]) { _, _ in }
        monitor.onRow = { [weak self] row in
            guard let self else { return }
            self.display(row)
            let net  = row.ssid == "N/A" ? "Inget nätverk" : row.ssid
            let path = self.monitor.csvPath
                .replacingOccurrences(of: NSHomeDirectory(), with: "~")
            self.lbl.stringValue = "Nätverk: \(net)   Loggar: \(path)"
        }
        monitor.onAutoRoam = { [weak self] msg in
            self?.log(msg, .systemBlue)
        }
        monitor.start()
    }

    // Fires on app launch (if status already determined) and when user changes
    // permission in System Settings. Shows a clearly separated status banner.
    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        switch manager.authorizationStatus {
        case .authorizedAlways, .authorizedWhenInUse:
            logBanner("✓ Platstillstånd beviljat — BSSID/SSID tillgängligt", .systemGreen)
        case .denied, .restricted:
            logBanner("⚠ Platstillstånd saknas — BSSID/SSID blir N/A\n" +
                      "  Åtgärda: Systeminställningar → Integritet → Platstjänster → WiFiAnalyzer",
                      .systemOrange)
        default:
            break
        }
    }

    private func display(_ row: Row) {
        let time  = String(row.ts.suffix(8))
        let bssid = row.bssid == "N/A" ? "—" : row.bssid
        let snr   = row.snr.map    { "\($0) dB"  } ?? "N/A"
        let width = row.widthMHz.map { "\($0)M"  } ?? "---"
        let tx    = row.txRate.map { "\($0) Mb"  } ?? "N/A"
        let ping  = row.pingMs.map { String(format: "%.1f ms", $0) } ?? "N/A"
        let loss  = String(format: "%.0f%%", row.loss)
        let roam  = row.events.contains("ROAM")
        let bad   = !row.events.isEmpty
        let mark  = roam ? "⚠ AP-BYTE!"
                         : (bad ? "⚠ \(row.events.joined(separator: " "))" : "✓")
        let col: NSColor = roam ? .systemRed : (bad ? .systemOrange : .labelColor)

        // Column widths match the header exactly
        let line = "\(pad(time, colW.time))  \(pad(bssid, colW.bssid))  " +
                   "\(pad(snr, colW.snr))  \(pad(width, colW.width))  " +
                   "\(pad(tx, colW.tx))  \(pad(ping, colW.ping))  " +
                   "\(pad(loss, colW.loss))  \(mark)"
        log(line, col)
        if roam { log("  ↑ Ny accesspunkt — AP-byte registrerat", .systemRed) }
        tv.scrollRangeToVisible(NSRange(location: tv.string.count, length: 0))
    }

    // Plain log line
    private func log(_ text: String, _ color: NSColor) {
        let a = NSMutableAttributedString(string: text + "\n")
        a.addAttributes([
            .font: NSFont.monospacedSystemFont(ofSize: 12, weight: .regular),
            .foregroundColor: color,
        ], range: NSRange(location: 0, length: a.length))
        // Trim old content when buffer grows too large (prevents layout recursion after extended use)
        if let storage = tv.textStorage, storage.length > 80_000 {
            let s  = storage.string as NSString
            let nl = s.range(of: "\n", options: [],
                             range: NSRange(location: storage.length - 60_000, length: 60_000))
            if nl.location != NSNotFound {
                storage.deleteCharacters(in: NSRange(location: 0, length: nl.location + 1))
            }
        }
        tv.textStorage?.append(a)
        tv.scrollRangeToVisible(NSRange(location: tv.string.count, length: 0))
    }

    // Status banner with separator lines — used for location permission changes
    private func logBanner(_ text: String, _ color: NSColor) {
        let sep = String(repeating: "─", count: 60)
        log(sep, .separatorColor)
        log(text, color)
        log(sep, .separatorColor)
    }

    // Pad string to fixed column width
    private func pad(_ s: String, _ len: Int) -> String {
        s.count >= len ? s : s + String(repeating: " ", count: len - s.count)
    }

    // Toggle between running and paused
    @objc private func toggleMonitor() {
        if monitoring {
            monitor.stop()
            btn.title  = "Starta"
            monitoring = false
            let path = monitor.csvPath.replacingOccurrences(of: NSHomeDirectory(), with: "~")
            log("— Pausad. Loggfil: \(path)", .secondaryLabelColor)
        } else {
            monitor.start()
            btn.title  = "Stoppa"
            monitoring = true
            log("— Återupptar mätning…", .secondaryLabelColor)
        }
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if monitoring { monitor.stop() }
        return true
    }
}

// MARK: - App delegate + entry point

class AppDelegate: NSObject, NSApplicationDelegate {
    var wc: AppWindow?

    func applicationDidFinishLaunching(_ n: Notification) {
        setupMenu()
        wc = AppWindow()
        wc?.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ s: NSApplication) -> Bool { true }

    private func setupMenu() {
        let main = NSMenu()

        // App menu — first item becomes the application name menu (Cmd+Q lives here)
        let appItem = NSMenuItem()
        main.addItem(appItem)
        let appMenu = NSMenu()
        appItem.submenu = appMenu
        appMenu.addItem(withTitle: "Avsluta WiFiAnalyzer",
                        action: #selector(NSApplication.terminate(_:)),
                        keyEquivalent: "q")

        // Arkiv menu
        let arkivItem = NSMenuItem()
        main.addItem(arkivItem)
        let arkivMenu = NSMenu(title: "Arkiv")
        arkivItem.submenu = arkivMenu
        arkivMenu.addItem(withTitle: "Stäng fönster",
                          action: #selector(NSWindow.performClose(_:)),
                          keyEquivalent: "w")

        NSApp.mainMenu = main
    }
}

let app      = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
