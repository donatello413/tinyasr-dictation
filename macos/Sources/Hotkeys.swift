import AppKit
import Carbon.HIToolbox

private let signature: OSType = 0x5441_5352  // TASR

enum ModifierEdge: Equatable { case down, up, other }

extension Trigger {
  var flag: NSEvent.ModifierFlags {
    switch self {
    case .leftOption, .rightOption: return .option
    case .leftControl, .rightControl: return .control
    case .leftCommand, .rightCommand: return .command
    case .custom: return []
    }
  }

  func edge(code: UInt16, flags: NSEvent.ModifierFlags) -> ModifierEdge {
    guard keyCode == code else { return .other }
    let active = flags.intersection([.option, .control, .shift, .command, .function])
    if active.isEmpty { return .up }
    guard active == flag else { return .other }

    // Some external keyboards provide only generic flags. If side-specific
    // flags exist, require the chosen side to be down alone.
    let left: UInt
    let right: UInt
    switch flag {
    case .option: (left, right) = (0x20, 0x40)
    case .control: (left, right) = (0x01, 0x2000)
    case .command: (left, right) = (0x08, 0x10)
    default: return .other
    }
    let selected =
      self == .rightOption || self == .rightControl || self == .rightCommand ? right : left
    let sides = flags.rawValue & (left | right)
    return sides == 0 || sides == selected ? .down : .other
  }
}

// Only modifiers are observed globally. Other key presses and clicks are
// detected by counters, without reading typed characters or individual keys.
struct Activity {
  var keys = CGEventSource.counterForEventType(.combinedSessionState, eventType: .keyDown)
  var left = CGEventSource.counterForEventType(.combinedSessionState, eventType: .leftMouseDown)
  var right = CGEventSource.counterForEventType(.combinedSessionState, eventType: .rightMouseDown)
  var other = CGEventSource.counterForEventType(.combinedSessionState, eventType: .otherMouseDown)

  func interrupts(_ mode: Gesture.Mode, now: Activity) -> Bool {
    // A click before the hold threshold is a shortcut. During recording
    // it lets the user move the insertion point without losing the audio.
    keys != now.keys || right != now.right || other != now.other
      || (left != now.left && mode != .holding)
  }
}

final class Hotkeys {
  var onAction: ((Gesture.Action) -> Void)?
  var onEscape: (() -> Void)?
  var enabled = true {
    didSet { if !enabled { reset() } }
  }
  var onPressChanged: ((Bool) -> Void)?
  private var state = Gesture(Preferences()) {
    didSet {
      let down = state.downAt != nil
      if down != (oldValue.downAt != nil) { onPressChanged?(down) }
    }
  }
  private var activity: Activity?
  private var clock: Timer?
  private var observers = [Any]()
  private var eventHandler: EventHandlerRef?
  private var hotkey: EventHotKeyRef?
  private var escapes = [EventHotKeyRef]()
  private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

  init() {
    var types = [UInt32(kEventHotKeyPressed), UInt32(kEventHotKeyReleased)].map {
      EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: $0)
    }
    InstallEventHandler(
      GetApplicationEventTarget(),
      { _, event, context in
        guard let event, let context else { return OSStatus(eventNotHandledErr) }
        var key = EventHotKeyID()
        guard
          GetEventParameter(
            event, EventParamName(kEventParamDirectObject),
            EventParamType(typeEventHotKeyID), nil,
            MemoryLayout<EventHotKeyID>.size, nil, &key) == noErr,
          key.signature == signature
        else { return OSStatus(eventNotHandledErr) }
        let instance = Unmanaged<Hotkeys>.fromOpaque(context).takeUnretainedValue()
        instance.hotkeyEvent(id: key.id, down: GetEventKind(event) == kEventHotKeyPressed)
        return noErr
      }, 2, &types, Unmanaged.passUnretained(self).toOpaque(), &eventHandler)
  }

  private func hotkeyEvent(id: UInt32, down: Bool) {
    guard enabled else { return }
    if id >= 2 {
      if down { onEscape?() }
    } else if state.config.trigger == .custom {
      edge(down)
    }
  }

  private func register(_ code: UInt32, modifiers: UInt32, id: UInt32) -> EventHotKeyRef? {
    guard eventHandler != nil else { return nil }
    var ref: EventHotKeyRef?
    let status = RegisterEventHotKey(
      code, modifiers, EventHotKeyID(signature: signature, id: id),
      GetApplicationEventTarget(), UInt32(kEventHotKeyExclusive), &ref)
    return status == noErr ? ref : nil
  }

  func watchEscape(_ active: Bool) {
    for ref in escapes { UnregisterEventHotKey(ref) }
    escapes.removeAll()
    guard active else { return }
    let mods: [UInt32]
    switch state.config.trigger {
    case .leftControl, .rightControl: mods = [0, UInt32(controlKey)]
    case .leftOption, .rightOption: mods = [0, UInt32(optionKey)]
    case .leftCommand, .rightCommand: mods = [0, UInt32(cmdKey)]
    case .custom: mods = [0, state.config.shortcut.modifiers]
    }
    for (index, mask) in mods.enumerated() {
      if let ref = register(UInt32(kVK_Escape), modifiers: mask, id: UInt32(2 + index)) {
        escapes.append(ref)
      }
    }
  }

  @discardableResult
  func configure(_ config: Preferences, allowed: Bool) -> Bool {
    removeBinding()
    state = Gesture(config)
    guard allowed else { return true }
    if config.trigger == .custom {
      hotkey = register(config.shortcut.key, modifiers: config.shortcut.modifiers, id: 1)
      return hotkey != nil
    }
    if let global = NSEvent.addGlobalMonitorForEvents(
      matching: .flagsChanged,
      handler: { [weak self] event in
        self?.modifierChanged(event)
      })
    {
      observers.append(global)
    }
    if let local = NSEvent.addLocalMonitorForEvents(
      matching: .flagsChanged,
      handler: { [weak self] event in
        self?.modifierChanged(event)
        return event
      })
    {
      observers.append(local)
    }
    return observers.count == 2
  }

  private func modifierChanged(_ event: NSEvent) {
    guard enabled else { return }
    switch state.config.trigger.edge(code: event.keyCode, flags: event.modifierFlags) {
    case .down: edge(true)
    case .up: edge(false)
    case .other: if state.pending { interrupt() }
    }
  }

  private func edge(_ down: Bool) {
    guard enabled else { return }
    if interrupted { interrupt() }
    if down {
      if state.config.trigger != .custom { activity = Activity() }
      dispatch(state.down(now))
    } else {
      dispatch(state.up(now))
    }
    updateTimer()
  }

  private var interrupted: Bool {
    guard let activity else { return false }
    return activity.interrupts(state.mode, now: Activity())
  }

  private func interrupt() {
    activity = nil
    dispatch(state.interrupt())
    updateTimer()
  }

  private func dispatch(_ action: Gesture.Action?) {
    if let action { onAction?(action) }
  }

  private func updateTimer() {
    guard state.pending else {
      activity = nil
      clock?.invalidate()
      clock = nil
      return
    }
    guard clock == nil else { return }
    let timer = Timer(timeInterval: 0.015, repeats: true) { [weak self] _ in
      guard let self else { return }
      if self.interrupted {
        self.interrupt()
        return
      }
      // If key-up is delayed, end an active hold exactly as the event would.
      let flags = NSEvent.modifierFlags
      if self.state.config.trigger != .custom, let t = self.state.downAt,
        self.now - t > 0.08, !flags.contains(self.state.config.trigger.flag)
      {
        let chord = !flags.intersection([.command, .option, .control, .shift, .function]).isEmpty
        self.activity = nil
        self.dispatch(self.state.missingRelease(self.now, otherModifiers: chord))
        self.updateTimer()
        return
      }
      self.dispatch(self.state.tick(self.now))
      self.updateTimer()
    }
    clock = timer
    RunLoop.main.add(timer, forMode: .common)
  }

  func reset() {
    state.reset()
    activity = nil
    updateTimer()
  }

  func removeBinding() {
    reset()
    for observer in observers { NSEvent.removeMonitor(observer) }
    observers.removeAll()
    if let hotkey { UnregisterEventHotKey(hotkey) }
    hotkey = nil
    watchEscape(false)
  }

  deinit {
    removeBinding()
    if let eventHandler { RemoveEventHandler(eventHandler) }
  }
}
