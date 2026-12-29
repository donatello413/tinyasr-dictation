import AppKit
import ApplicationServices
import Carbon.HIToolbox

private func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
  var value: CFTypeRef?
  guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else {
    return nil
  }
  return value
}

private func child(_ element: AXUIElement, _ name: String) -> AXUIElement? {
  guard let value = attribute(element, name), CFGetTypeID(value) == AXUIElementGetTypeID() else {
    return nil
  }
  return (value as! AXUIElement)
}

struct InputTarget {
  let pid: pid_t
  let element: AXUIElement?
  let window: AXUIElement?
  let secure: Bool

  static func capture() -> InputTarget? {
    guard AXIsProcessTrusted(), let app = NSWorkspace.shared.frontmostApplication,
      app.processIdentifier != getpid()
    else { return nil }
    let application = AXUIElementCreateApplication(app.processIdentifier)
    AXUIElementSetMessagingTimeout(application, 0.25)
    let element = child(application, kAXFocusedUIElementAttribute)
    var secure = IsSecureEventInputEnabled()
    var window = child(application, kAXFocusedWindowAttribute)
    if let element {
      AXUIElementSetMessagingTimeout(element, 0.25)
      let role = attribute(element, kAXRoleAttribute) as? String ?? ""
      let subrole = attribute(element, kAXSubroleAttribute) as? String ?? ""
      secure = secure || role.contains("Secure") || subrole.contains("Secure")
      if window == nil && role == kAXWindowRole { window = element }
    }
    guard element != nil || window != nil else { return nil }
    return InputTarget(
      pid: app.processIdentifier, element: element, window: window, secure: secure)
  }

  // A custom editor can expose only its AXWindow. Its own Paste command
  // knows the caret, even if Accessibility has no text range to report.
  func matches(_ current: InputTarget?) -> Bool {
    guard let current, !secure, !current.secure, pid == current.pid else { return false }
    if let window {
      guard let next = current.window else { return false }
      return CFEqual(window, next)
    }
    guard let element, let next = current.element else { return false }
    return CFEqual(element, next)
  }

  private func destination() -> InputTarget? {
    guard let current = Self.capture(), matches(current), !IsSecureEventInputEnabled(),
      NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
    else { return nil }
    return current
  }

  enum Delivery: Equatable { case inserted, pasteSent, unavailable }

  func insert(
    _ text: String, restoring: Bool, pasteOnly: Bool = false,
    canPaste: () -> Bool = { true }
  ) -> Delivery {
    guard let current = destination() else { return .unavailable }
    var writable = DarwinBoolean(false)
    if !pasteOnly, let element = current.element,
      AXUIElementIsAttributeSettable(element, kAXSelectedTextAttribute as CFString, &writable)
        == .success,
      writable.boolValue
    {
      let result = AXUIElementSetAttributeValue(
        element, kAXSelectedTextAttribute as CFString, text as CFString)
      if result == .success { return .inserted }
      // A timed-out write may still complete. Never send the same text twice.
      guard result == .attributeUnsupported || result == .notImplemented else {
        return .unavailable
      }
    }

    guard NSEvent.modifierFlags.intersection([.option, .command, .control, .shift]).isEmpty,
      let down = CGEvent(
        keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: true),
      let up = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: false)
    else { return .unavailable }

    let board = NSPasteboard.general
    let generation = board.changeCount
    let snapshot = restoring ? Clipboard.snapshot(board) : []
    guard let snapshot, destination() != nil, canPaste(),
      board.changeCount == generation
    else { return .unavailable }
    board.clearContents()
    guard board.setString(text, forType: .string) else {
      if restoring { Clipboard.restore(snapshot, to: board) }
      return .unavailable
    }
    let pasted = board.changeCount
    down.flags = .maskCommand
    up.flags = .maskCommand
    down.postToPid(pid)
    up.postToPid(pid)
    if restoring {
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.65) {
        if board.changeCount == pasted { Clipboard.restore(snapshot, to: board) }
      }
    }
    return .pasteSent
  }
}

enum Clipboard {
  static func snapshot(_ board: NSPasteboard) -> [NSPasteboardItem]? {
    var items: [NSPasteboardItem] = []
    var remaining = 8 * 1024 * 1024
    for source in board.pasteboardItems ?? [] {
      let item = NSPasteboardItem()
      if source.types.contains(where: { $0.rawValue == "org.nspasteboard.ConcealedType" }) {
        return nil
      }
      for type in source.types {
        guard let data = source.data(forType: type), data.count <= remaining,
          item.setData(data, forType: type)
        else { return nil }
        remaining -= data.count
      }
      items.append(item)
    }
    return items
  }

  static func restore(_ items: [NSPasteboardItem], to board: NSPasteboard) {
    board.clearContents()
    if !items.isEmpty { board.writeObjects(items) }
  }
}

// UTF-16 offsets match the macOS Accessibility text APIs. A preview only owns
// the range it inserted, never the rest of the document or an existing selection.
enum DraftWrite {
  case sent, refused, uncertain
}

protocol DraftField {
  var caret: Int? { get }
  var length: Int? { get }
  func contains(_ text: String, at start: Int) -> Bool
  func replace(_ range: NSRange, with text: String) -> DraftWrite
}

private struct AccessibleField: DraftField {
  let target: InputTarget
  let element: AXUIElement

  init?(_ target: InputTarget?) {
    guard let target, !target.secure, let field = target.element,
      let role = attribute(field, kAXRoleAttribute) as? String,
      [kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole].contains(role)
    else { return nil }
    for name in [kAXSelectedTextRangeAttribute, kAXSelectedTextAttribute] {
      var writable = DarwinBoolean(false)
      guard AXUIElementIsAttributeSettable(field, name as CFString, &writable) == .success,
        writable.boolValue
      else { return nil }
    }
    // Do not begin live writes in editors where we cannot verify the previous result.
    var attributes: CFArray?
    guard AXUIElementCopyParameterizedAttributeNames(field, &attributes) == .success,
      let supported = attributes as? [String],
      supported.contains(kAXStringForRangeParameterizedAttribute)
    else { return nil }
    self.target = target
    self.element = field
  }

  private var focused: Bool {
    guard let current = InputTarget.capture(), target.matches(current),
      let field = current.element
    else { return false }
    return CFEqual(element, field)
  }

  private var selection: NSRange? {
    guard let raw = attribute(element, kAXSelectedTextRangeAttribute),
      CFGetTypeID(raw) == AXValueGetTypeID()
    else { return nil }
    var range = CFRange()
    guard AXValueGetValue(raw as! AXValue, .cfRange, &range), range.location >= 0, range.length >= 0
    else { return nil }
    return NSRange(location: range.location, length: range.length)
  }

  var caret: Int? {
    guard focused, let range = selection, range.length == 0 else { return nil }
    return range.location
  }

  var length: Int? { attribute(element, kAXNumberOfCharactersAttribute) as? Int }

  func contains(_ text: String, at start: Int) -> Bool {
    if text.isEmpty { return true }
    var range = CFRange(location: start, length: text.utf16.count)
    var actual: CFTypeRef?
    guard let value = AXValueCreate(.cfRange, &range),
      AXUIElementCopyParameterizedAttributeValue(
        element,
        kAXStringForRangeParameterizedAttribute as CFString, value, &actual) == .success,
      let contents = actual as? String
    else { return false }
    return contents.utf16.elementsEqual(text.utf16)
  }

  func replace(_ range: NSRange, with text: String) -> DraftWrite {
    guard caret == NSMaxRange(range) else { return .uncertain }
    if range.length > 0 {
      var span = CFRange(location: range.location, length: range.length)
      guard let value = AXValueCreate(.cfRange, &span),
        AXUIElementSetAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, value)
          == .success,
        focused, selection == range
      else { return .uncertain }
    }
    let status = AXUIElementSetAttributeValue(
      element, kAXSelectedTextAttribute as CFString, text as CFString)
    switch status {
    case .success: return .sent
    case .attributeUnsupported, .notImplemented, .illegalArgument, .failure: return .refused
    default: return .uncertain  // A timed-out AX write may still arrive.
    }
  }
}

final class LiveInsertion {
  private let field: DraftField
  private let start: Int
  private let originalLength: Int
  private var written = ""
  private var pendingWrite: (text: String, result: DraftWrite)?
  enum Completion: Equatable { case done, paste, recover }
  private(set) var interrupted = false

  static func capture(_ target: InputTarget?) -> LiveInsertion? {
    guard let field = AccessibleField(target) else { return nil }
    return LiveInsertion(field)
  }

  init?(_ field: DraftField) {
    guard let position = field.caret, let size = field.length, position >= 0, position <= size
    else { return nil }
    self.field = field
    start = position
    originalLength = size
  }

  private func matches(_ draft: String) -> Bool {
    field.caret == start + draft.utf16.count && field.length == originalLength + draft.utf16.count
      && field.contains(draft, at: start)
  }

  // A number of editors advertise AXSelectedText but refuse the first
  // write or report success before updating the accessible value.
  var canPasteInstead: Bool {
    guard !interrupted, written.isEmpty, let attempt = pendingWrite,
      attempt.result != .uncertain
    else { return false }
    return matches("")
  }

  private func confirmPending() -> Bool {
    guard let attempt = pendingWrite else { return true }
    guard matches(attempt.text) else { return false }
    written = attempt.text
    pendingWrite = nil
    return true
  }

  @discardableResult
  func update(_ next: String) -> Bool {
    guard !interrupted else { return false }
    guard confirmPending() else {
      // Cancellation before a refused first write has nothing to undo.
      return next.isEmpty && canPasteInstead
    }
    if written.utf16.elementsEqual(next.utf16) { return true }
    guard matches(written) else {
      interrupted = true
      return false
    }
    var prefix = 0
    for (old, new) in zip(written, next) {
      guard old.utf16.elementsEqual(new.utf16) else { break }
      prefix += old.utf16.count
    }
    let range = NSRange(location: start + prefix, length: written.utf16.count - prefix)
    let tail = (next as NSString).substring(from: prefix)
    let result = field.replace(range, with: tail)
    pendingWrite = (next, result)
    return confirmPending()
  }

  // Never paste the entire text over an existing draft, an uncertain
  // write, or a changed selection. Only retry in a verified empty range.
  func complete(_ text: String) async throws -> Completion {
    try Task.checkCancellation()
    for attempt in 0...4 {
      if update(text) { return matches(text) ? .done : .recover }
      guard !interrupted, let pendingWrite else { return .recover }
      if pendingWrite.result == .refused || attempt == 4 { break }
      try await Task.sleep(for: .milliseconds(40))
    }
    return canPasteInstead ? .paste : .recover
  }
}
