import Cocoa
import Darwin

final class LockHUDApp: NSObject, NSApplicationDelegate {
    private let lockDir = "/tmp/voicist-device.lock"
    private let ownerFile = "/tmp/voicist-device.lock/owner"
    private let manualLabel = "human-manual"

    private var statusItem: NSStatusItem!
    private var timer: Timer?
    private var lastSignature: String = ""

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.font = NSFont.monospacedSystemFont(ofSize: 12, weight: .medium)
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            self?.refresh()
        }
    }

    private func parseOwner() -> (exists: Bool, label: String, by: String, since: String) {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: lockDir, isDirectory: &isDir), isDir.boolValue else {
            return (false, "", "", "")
        }
        guard let content = try? String(contentsOfFile: ownerFile, encoding: .utf8) else {
            return (true, "", "", "")
        }
        var label = ""
        var by = ""
        var since = ""
        for raw in content.split(separator: "\n", omittingEmptySubsequences: true) {
            let line = String(raw)
            if line.hasPrefix("label=") {
                label = String(line.dropFirst("label=".count))
            } else if line.hasPrefix("by=") {
                by = String(line.dropFirst("by=".count))
            } else if line.hasPrefix("since=") {
                since = String(line.dropFirst("since=".count))
            }
        }
        return (true, label, by, since)
    }

    private func refresh() {
        let state = parseOwner()
        let sig = "\(state.exists)|\(state.label)|\(state.by)|\(state.since)"
        if sig == lastSignature {
            return
        }
        lastSignature = sig

        let menu = NSMenu()
        if !state.exists {
            statusItem.button?.title = "🟢 FREE"
            let header = NSMenuItem(title: "voicist-macmini: 空き（操作可能）", action: nil, keyEquivalent: "")
            header.isEnabled = false
            menu.addItem(header)
            menu.addItem(.separator())
            let lockItem = NSMenuItem(
                title: "手動操作用にロック取得",
                action: #selector(acquireManualLock),
                keyEquivalent: ""
            )
            lockItem.target = self
            menu.addItem(lockItem)
        } else {
            let shortLabel: String
            if state.label.isEmpty {
                shortLabel = "LOCKED"
            } else if state.label.count > 24 {
                shortLabel = String(state.label.prefix(24)) + "…"
            } else {
                shortLabel = state.label
            }
            statusItem.button?.title = "🔴 \(shortLabel)"

            let header = NSMenuItem(title: "voicist-macmini: 使用中", action: nil, keyEquivalent: "")
            header.isEnabled = false
            menu.addItem(header)

            if !state.label.isEmpty {
                let item = NSMenuItem(title: "label: \(state.label)", action: nil, keyEquivalent: "")
                item.isEnabled = false
                menu.addItem(item)
            }
            if !state.by.isEmpty {
                let item = NSMenuItem(title: "by: \(state.by)", action: nil, keyEquivalent: "")
                item.isEnabled = false
                menu.addItem(item)
            }
            if !state.since.isEmpty {
                let item = NSMenuItem(title: "since: \(state.since)", action: nil, keyEquivalent: "")
                item.isEnabled = false
                menu.addItem(item)
            }

            menu.addItem(.separator())
            if state.label == manualLabel {
                let unlockItem = NSMenuItem(
                    title: "手動ロックを解除",
                    action: #selector(releaseManualLock),
                    keyEquivalent: ""
                )
                unlockItem.target = self
                menu.addItem(unlockItem)
            } else {
                let note = NSMenuItem(title: "他作業がロック中（閲覧のみ）", action: nil, keyEquivalent: "")
                note.isEnabled = false
                menu.addItem(note)
            }
        }
        statusItem.menu = menu
    }

    @objc private func acquireManualLock() {
        if mkdir(lockDir, 0o755) == 0 {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
            let now = formatter.string(from: Date())
            let body = "label=\(manualLabel)\nby=TailRemote (手動操作)\nsince=\(now)\n"
            try? body.write(toFile: ownerFile, atomically: true, encoding: .utf8)
        }
        lastSignature = ""
        refresh()
    }

    @objc private func releaseManualLock() {
        let state = parseOwner()
        if state.exists && state.label == manualLabel {
            try? FileManager.default.removeItem(atPath: lockDir)
        }
        lastSignature = ""
        refresh()
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = LockHUDApp()
app.delegate = delegate
app.run()
