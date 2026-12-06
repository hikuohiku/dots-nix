import AppKit
// usage: fn [hold-seconds]  fn を押して離す。fn は修飾キーなので flagsChanged として、セッション宛てに送る。
let hold = CommandLine.arguments.count > 1 ? Double(CommandLine.arguments[1])! : 0.1
let src = CGEventSource(stateID: .combinedSessionState)
for down in [true, false] {
  let e = CGEvent(keyboardEventSource: src, virtualKey: 63, keyDown: down)!
  e.type = .flagsChanged; e.flags = down ? .maskSecondaryFn : []
  e.post(tap: .cgSessionEventTap)
  if down { usleep(useconds_t(hold * 1_000_000)) }
}
