import Foundation

enum Trigger: String, CaseIterable, Codable, Identifiable {
  case rightOption, leftOption, leftControl, rightControl, leftCommand, rightCommand, custom
  var id: Self { self }

  var label: String {
    switch self {
    case .rightOption: return "Правый Option  ⌥"
    case .leftOption: return "Левый Option  ⌥"
    case .leftControl: return "Левый Control  ⌃"
    case .rightControl: return "Правый Control  ⌃"
    case .leftCommand: return "Левый Command  ⌘"
    case .rightCommand: return "Правый Command  ⌘"
    case .custom: return "Своё сочетание"
    }
  }

  // macOS virtual key codes, independent of the current keyboard layout.
  var keyCode: UInt16? {
    switch self {
    case .rightOption: return 61
    case .leftOption: return 58
    case .leftControl: return 59
    case .rightControl: return 62
    case .leftCommand: return 55
    case .rightCommand: return 54
    case .custom: return nil
    }
  }
}

struct Shortcut: Codable, Equatable {
  var key: UInt32 = 49
  var modifiers: UInt32 = (1 << 12) | (1 << 11)  // Carbon controlKey | optionKey
  var title = "⌃⌥Space"
}

struct Preferences: Codable, Equatable {
  var trigger = Trigger.rightOption
  var shortcut = Shortcut()
  var hold = true
  var doubleTap = true {
    didSet {
      if doubleTap { holdMS = max(holdMS, minimumHoldMS) }
    }
  }
  var minimumHoldMS: Int { doubleTap ? 150 : 0 }
  var holdMS = 300
  var doubleMS = 300
  var language = "ru"
  var automaticPaste = true
  var restoreClipboard = true
  var showPanel = true
  var sounds = false
  // Older preference blobs do not have a recording section.
  private var recordingOptions: RecordingOptions?
  var recording: RecordingOptions {
    get { recordingOptions ?? RecordingOptions() }
    set { recordingOptions = newValue }
  }

  var keyName: String { trigger == .custom ? shortcut.title : trigger.label }
  // KeyRecorder stores the modifier glyphs followed by one key name (e.g. ⌃⌥Space).
  var keyLegends: [String] {
    switch trigger {
    case .leftOption, .rightOption: return ["⌥"]
    case .leftControl, .rightControl: return ["⌃"]
    case .leftCommand, .rightCommand: return ["⌘"]
    case .custom:
      let prefix = shortcut.title.prefix { "⌃⌥⇧⌘".contains($0) }
      let key = String(shortcut.title.dropFirst(prefix.count))
      return prefix.map(String.init) + [key == "Space" ? "␣" : key]
    }
  }

  var keyHint: String {
    switch trigger {
    case .rightOption: return "правый ⌥"
    case .leftOption: return "левый ⌥"
    case .leftControl: return "левый ⌃"
    case .rightControl: return "правый ⌃"
    case .leftCommand: return "левый ⌘"
    case .rightCommand: return "правый ⌘"
    case .custom: return shortcut.title
    }
  }
}

// Explicit times allow testing both gestures without installing a keyboard monitor.
struct Gesture {
  enum Mode: Equatable { case idle, holding, locked }
  enum Action: Equatable {
    case start(Mode)
    case finish
    case togglePause
    case cancel
  }

  let config: Preferences
  private(set) var mode = Mode.idle
  private(set) var downAt: TimeInterval?
  private var firstTap: TimeInterval?
  private var second = false

  init(_ config: Preferences) { self.config = config }
  var pending: Bool { downAt != nil || firstTap != nil }
  var holdTime: Double { Double(max(config.minimumHoldMS, config.holdMS)) / 1000 }
  var interval: Double { Double(config.doubleMS) / 1000 }

  @discardableResult
  mutating func down(_ now: TimeInterval) -> Action? {
    guard downAt == nil else { return nil }
    second = firstTap.map { now >= $0 && now - $0 <= interval } ?? false
    firstTap = nil
    downAt = now
    // An explicit zero-delay hold starts on key-down, before the first timer tick.
    return tick(now)
  }

  mutating func tick(_ now: TimeInterval) -> Action? {
    if let t = firstTap, now - t > interval {
      firstTap = nil
      if mode == .locked { return .togglePause }
    }
    guard config.hold, mode == .idle, let t = downAt, now - t >= holdTime else { return nil }
    mode = .holding
    return .start(.holding)
  }

  mutating func up(_ now: TimeInterval) -> Action? {
    guard let start = downAt else { return nil }
    downAt = nil
    if mode == .holding {
      mode = .idle
      return .finish
    }
    guard config.doubleTap, now >= start, now - start < holdTime else { return nil }
    if !second {
      firstTap = now
      return nil
    }
    second = false
    if mode == .locked {
      mode = .idle
      return .finish
    }
    mode = .locked
    return .start(.locked)
  }

  // The system flags can reflect key-up one run-loop turn before flagsChanged.
  // A delayed up() is harmless once the hold has been consumed.
  mutating func missingRelease(_ now: TimeInterval, otherModifiers: Bool) -> Action? {
    guard mode == .holding, !otherModifiers else { return interrupt() }
    return up(now)
  }

  // A shortcut must not be mistaken for dictation. In hands-free mode only
  // abandon a tentative stop gesture; leave the ongoing recording intact.
  mutating func interrupt() -> Action? {
    downAt = nil
    firstTap = nil
    second = false
    guard mode == .holding else { return nil }
    mode = .idle
    return .cancel
  }

  mutating func reset() { self = Gesture(config) }
}
