import AppKit
// usage: key <bundle-id> <keycode>[+cmd][+shift] ...  前面にしてから、セッション宛てにキーを送る。
let args = CommandLine.arguments
if let app = NSRunningApplication.runningApplications(withBundleIdentifier: args[1]).first { app.activate(options: []) }
usleep(500000)
for spec in args.dropFirst(2) {
  let parts = spec.split(separator: "+"); let code = CGKeyCode(parts[0])!
  var flags: CGEventFlags = []
  if parts.contains("cmd") { flags.insert(.maskCommand) }
  if parts.contains("shift") { flags.insert(.maskShift) }
  for down in [true, false] {
    let e = CGEvent(keyboardEventSource: CGEventSource(stateID: .combinedSessionState), virtualKey: code, keyDown: down)!
    e.flags = flags; e.post(tap: .cgSessionEventTap); usleep(40000)
  }
  usleep(150000)
}
