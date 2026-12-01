import Cocoa

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    let controller = UsageController(provider: Providers.selected)

    func applicationDidFinishLaunching(_ n: Notification) {
        item.button?.imagePosition = .imageLeading
        let menu = NSMenu(); menu.delegate = self
        item.menu = menu
        controller.onChange = { [weak self] in self?.render() }
        render()
        if Settings.setupComplete {
            refresh(.startup)
        } else {
            DispatchQueue.main.async { self.showWizard() }
        }
        Timer.scheduledTimer(withTimeInterval: UsageController.pollInterval, repeats: true) { [weak self] _ in self?.refresh(.timer) }
        Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in self?.render() }
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { self?.refresh(.wake) }
        }
    }

    var wizard: WizardController?

    func showWizard(provider target: UsageProvider? = nil) {
        if let w = wizard { w.window.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true); return }
        let w = WizardController()
        w.onFinish = { [weak self] p, s in
            guard let self = self else { return }
            self.controller.reset(to: p, snapshot: s)
            self.render()
        }
        w.onClose = { [weak self] in self?.wizard = nil; self?.render() }
        wizard = w
        w.show(provider: target)
    }

    func refresh(_ t: UsageController.Trigger) {
        guard Settings.setupComplete else { return }
        Task { @MainActor in
            await controller.refresh(t)
            render()
        }
    }

    func render() {
        guard let b = item.button else { return }
        let c = controller
        let pct = c.snapshot?.primary?.percent
        b.image = ringImage(percent: pct)
        b.toolTip = "\(c.provider.name) usage"
        let text = pct.map { " \(Int($0.rounded()))%" }
            ?? (!Settings.setupComplete ? " Set up" : (c.error == nil || c.backoffRemaining != nil) ? " …" : " !")
        b.attributedTitle = NSAttributedString(string: text, attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)])
        if let m = item.menu { buildMenu(m) }
    }

    func menuWillOpen(_ menu: NSMenu) {
        refresh(.menuOpen)
        buildMenu(menu)
    }

    func buildMenu(_ menu: NSMenu) {
        MenuBuilder.build(menu, controller: controller, target: self)
    }

    @objc func chooseProvider(_ sender: NSMenuItem) {
        let p = Providers.all[sender.tag]
        guard p.id != controller.provider.id || !Settings.setupComplete else { return }
        guard case .signedIn = p.setupStatus() else { showWizard(provider: p); return }
        Providers.selected = p
        Settings.setupComplete = true
        controller.reset(to: p)
        render()
        refresh(.manual)
    }

    @objc func openWizard() { showWizard() }
    @objc func refreshNow() { refresh(.manual) }
    @objc func signInAgain(_ sender: NSMenuItem) {
        if let c = sender.representedObject as? String { WizardController.runInTerminal(c) } else { showWizard(provider: controller.provider) }
    }
    @objc func openUsage() { NSWorkspace.shared.open(controller.provider.usagePageURL) }
    @objc func quit() { NSApp.terminate(nil) }
}

enum MenuBuilder {
    static func build(_ menu: NSMenu, controller c: UsageController, target: AnyObject?) {
        menu.removeAllItems()
        let provider = c.provider
        let ready = Settings.setupComplete
        func add(_ title: String, _ sel: Selector?, _ key: String = "") -> NSMenuItem {
            let mi = NSMenuItem(title: title, action: sel, keyEquivalent: key)
            if sel != nil { mi.target = target }
            menu.addItem(mi)
            return mi
        }
        let header = add(ready ? "\(provider.name) usage" : "AI Usage Bar", nil)
        header.isEnabled = false
        if !ready { add("Not set up yet — choose a provider to start", nil).isEnabled = false }
        if let s = c.snapshot {
            for info in [s.primary].compactMap({ $0 }) + s.others {
                let mi = NSMenuItem(); mi.view = BarRowView(info); menu.addItem(mi)
            }
        }
        if let line = c.statusLine {
            let mi = add(line, nil)
            mi.isEnabled = false
            if c.backoffRemaining != nil {
                mi.attributedTitle = NSAttributedString(string: line, attributes: [
                    .font: NSFont.systemFont(ofSize: 12), .foregroundColor: NSColor.secondaryLabelColor])
            }
        }
        if let title = c.signInTitle {
            let mi = add(title, #selector(AppDelegate.signInAgain(_:)))
            mi.representedObject = c.signInCommand
        }
        menu.addItem(.separator())
        add(c.snapshot.map { "Updated \(clockTime($0.fetchedAt))" } ?? "Not updated yet", nil).isEnabled = false
        if let r = c.backoffRemaining {
            add("Refresh now (available in \(UsageController.wait(r)))", nil).isEnabled = false
        } else {
            _ = add("Refresh now", #selector(AppDelegate.refreshNow), "r")
        }
        _ = add("Open \(provider.name) usage page", #selector(AppDelegate.openUsage), "u")

        let providerMenu = NSMenu()
        for (i, p) in Providers.all.enumerated() {
            let mi = NSMenuItem(title: p.name, action: #selector(AppDelegate.chooseProvider(_:)), keyEquivalent: "")
            mi.target = target
            mi.tag = i
            mi.state = p.id == provider.id ? .on : .off
            providerMenu.addItem(mi)
        }
        let providerItem = NSMenuItem(title: "Provider", action: nil, keyEquivalent: "")
        providerItem.submenu = providerMenu
        menu.addItem(providerItem)
        _ = add("Set up provider…", #selector(AppDelegate.openWizard))
        menu.addItem(.separator())
        _ = add("Quit", #selector(AppDelegate.quit), "q")
    }

    static func preview(_ menu: NSMenu, to out: String) {
        let width: CGFloat = 380
        var rows: [(NSView, CGFloat)] = []
        for mi in menu.items {
            if mi.isSeparatorItem {
                let l = NSView(); l.wantsLayer = true
                l.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.15).cgColor
                l.frame = NSRect(x: 10, y: 5, width: width - 20, height: 1)
                let host = NSView(frame: NSRect(x: 0, y: 0, width: width, height: 11)); host.addSubview(l)
                rows.append((host, 11))
            } else if let v = mi.view {
                let hh = v.frame.height
                v.removeFromSuperview()
                v.frame.origin = .zero
                let host = NSView(frame: NSRect(x: 0, y: 0, width: width, height: hh)); host.addSubview(v)
                rows.append((host, hh))
            } else {
                let t = mi.attributedTitle.map { NSTextField(labelWithAttributedString: $0) }
                    ?? NSTextField(labelWithString: mi.title)
                if mi.attributedTitle == nil {
                    t.font = .menuFont(ofSize: 0)
                    t.textColor = mi.isEnabled ? .labelColor : .secondaryLabelColor
                }
                t.lineBreakMode = .byTruncatingTail
                t.frame = NSRect(x: 16, y: 3, width: width - 32, height: 17)
                let host = NSView(frame: NSRect(x: 0, y: 0, width: width, height: 23)); host.addSubview(t)
                rows.append((host, 23))
            }
        }
        let h = rows.reduce(CGFloat(8)) { $0 + $1.1 }
        let v = NSView(frame: NSRect(x: 0, y: 0, width: width, height: h))
        v.appearance = NSAppearance(named: .darkAqua)
        v.wantsLayer = true
        v.layer?.backgroundColor = NSColor(white: 0.16, alpha: 1).cgColor
        var y = h - 4
        for (row, rh) in rows { y -= rh; row.frame.origin = NSPoint(x: 0, y: y); v.addSubview(row) }
        let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds)!
        v.cacheDisplay(in: v.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out))
    }
}

func runSimulate(providerID: String, out: String, steps: [String]) {
    guard let p = Providers.all.first(where: { $0.id == providerID }) else { print("unknown provider"); exit(2) }
    let c = UsageController(provider: p)
    Task {
        for step in steps {
            let parts = step.split(separator: ":", maxSplits: 2).map(String.init)
            switch parts[0] {
            case "wait":
                try? await Task.sleep(nanoseconds: UInt64((Double(parts[1]) ?? 1) * 1e9))
                print("wait \(parts[1])s")
            case "copy":
                try? FileManager.default.removeItem(atPath: parts[2])
                try? FileManager.default.copyItem(atPath: parts[1], toPath: parts[2])
                print("copy creds")
            default:
                let trigger: UsageController.Trigger = ["timer": .timer, "menu": .menuOpen, "now": .manual, "wake": .wake][parts[0]] ?? .manual
                let did = await c.refresh(trigger)
                print("\(parts[0]): attempted=\(did) percent=\(c.snapshot?.primary.map { String(Int($0.percent.rounded())) } ?? "-") status=\(c.statusLine ?? "ok") signin=\(c.signInTitle ?? "-")")
            }
        }
        await MainActor.run {
            let menu = NSMenu()
            MenuBuilder.build(menu, controller: c, target: nil)
            print("menu:")
            for mi in menu.items where !mi.isSeparatorItem && mi.view == nil { print("  | \(mi.title)\(mi.isEnabled ? "" : "  [disabled]")") }
            MenuBuilder.preview(menu, to: out)
            exit(0)
        }
    }
}

func runSnapshot(providerID: String, out: String) {
    guard let p = Providers.all.first(where: { $0.id == providerID }) else {
        print("unknown provider \(providerID); options: \(Providers.all.map(\.id).joined(separator: ", "))")
        exit(2)
    }
    Task {
        do {
            let s = try await p.fetch()
            await MainActor.run {
                let rows = ([s.primary].compactMap { $0 } + s.others).map(BarRowView.init)
                let h = max(CGFloat(rows.count) * 50, 1)
                let v = NSView(frame: NSRect(x: 0, y: 0, width: 280, height: h))
                v.appearance = NSAppearance(named: .darkAqua)
                v.wantsLayer = true
                v.layer?.backgroundColor = NSColor(white: 0.16, alpha: 1).cgColor
                for (i, r) in rows.enumerated() { r.frame.origin.y = h - CGFloat(i + 1) * 50; v.addSubview(r) }
                let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds)!
                v.cacheDisplay(in: v.bounds, to: rep)
                try? rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out))
                for r in [s.primary].compactMap({ $0 }) + s.others {
                    print("\(r.label): \(Int(r.percent.rounded()))% \(resetsIn(r.resetsAt))")
                }
                exit(0)
            }
        } catch {
            print("error: \(error)")
            exit(1)
        }
    }
}

let app = NSApplication.shared
let args = CommandLine.arguments
if args.count == 5, args[1] == "--simulate" {
    guard ProcessInfo.processInfo.environment["AI_USAGE_BAR_DEFAULTS_SUITE"] != nil else {
        print("--simulate needs AI_USAGE_BAR_DEFAULTS_SUITE so real settings stay untouched")
        exit(2)
    }
    Settings.setupComplete = true
    runSimulate(providerID: args[2], out: args[3], steps: args[4].split(separator: ",").map(String.init))
    app.run()
}
if args.count == 4, args[1] == "--snapshot" {
    runSnapshot(providerID: args[2], out: args[3])
    app.run()
}
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
