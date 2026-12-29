import Foundation

@MainActor
enum LiveChecks {
  static func controls() async throws {
    var prefs = Preferences()
    for style in PreviewStyle.allCases {
      for panel in [false, true] {
        for inline in [false, true] {
          for paste in [false, true] {
            prefs.showPanel = panel
            prefs.recording.preview = style
            prefs.recording.inline = inline
            prefs.automaticPaste = paste
            let visible = panel && style != .none
            precondition(prefs.previewStyle == (panel ? style : .none))
            precondition(prefs.inlineEnabled == (inline && paste))
            precondition(prefs.needsStreaming == (visible || (inline && paste)))
            let shown = prefs.previewStyle.content(text: "Раз. Два.", phrase: "Два.")
            precondition(shown == (visible ? (style == .phrase ? "Два." : "Раз. Два.") : ""))
          }
        }
      }
    }
    precondition(PreviewStyle.phrase.content(text: "Раз.", phrase: "").isEmpty)
    print("OK • independent panel, preview, inline insertion and streaming in 32 combinations")
    prefs = Preferences()
    var old = try JSONSerialization.jsonObject(with: JSONEncoder().encode(prefs)) as! [String: Any]
    old["language"] = "auto"
    old["trigger"] = "leftCommand"
    old.removeValue(forKey: "recordingOptions")
    let migrated = try JSONDecoder().decode(
      Preferences.self, from: JSONSerialization.data(withJSONObject: old))
    precondition(migrated.trigger == .leftCommand && migrated.language == "auto")
    precondition(!migrated.recording.inline && migrated.recording.activeLimit == nil)
    prefs.recording.limitEnabled = true
    prefs.recording.minutes = 1
    prefs.recording.inputUID = "test-device"
    prefs.recording.preview = .lines
    prefs.recording.inline = true
    let saved = try JSONDecoder().decode(Preferences.self, from: JSONEncoder().encode(prefs))
    precondition(saved == prefs)
    var gesture = Gesture(prefs)
    func tap(_ t: Double) -> Gesture.Action? {
      gesture.down(t)
      return gesture.up(t + 0.05)
    }
    precondition(tap(0) == nil && tap(0.2) == .start(.locked))
    precondition(tap(1) == nil && gesture.tick(1.2) == nil && gesture.tick(1.36) == .togglePause)
    precondition(gesture.tick(1.6) == nil && gesture.mode == .locked)
    precondition(tap(2) == nil && gesture.tick(2.4) == .togglePause)
    precondition(tap(3) == nil && tap(3.24) == .finish && gesture.tick(4) == nil)

    let one = Wave.bytesPerSecond
    var clock = RecordingClock(prefs.recording)
    _ = clock.take(Data(count: one * 47))
    clock.resetSilence()
    let end = clock.take(Data(count: one * 14))
    precondition(clock.seconds == 60 && clock.finished && end.count == one * 13)
    precondition(clock.take(Data(count: one)).isEmpty)

    prefs.recording.silenceEnabled = true
    prefs.recording.silenceSeconds = 1
    clock = RecordingClock(prefs.recording)
    _ = clock.take(Data(count: one * 2))
    precondition(!clock.finished)
    _ = clock.take(Data(repeating: 96, count: one / 4))
    _ = clock.take(Data(count: one * 2 + 50))
    clock.resetSilence()
    _ = clock.take(Data(count: one * 3 - 2))
    precondition(!clock.finished)
    precondition(clock.take(Data(count: 1300)).count == 2 && clock.finished)
    var quiet = RecordingClock(prefs.recording)
    _ = quiet.take(Data(repeating: 16, count: one / 2))
    _ = quiet.take(Data(count: one * 2))
    precondition(!quiet.finished)
    _ = quiet.take(Data(repeating: 20, count: one))
    precondition(!quiet.finished)
    _ = quiet.take(Data(count: one * 3))
    precondition(quiet.finished)
    let session = Transcription(language: "ru") { wav, _ in String(wav.count - 44) }
    session.append(Data(repeating: 8, count: 500))
    session.pause(Data(repeating: 8, count: 100))
    session.append(Data(repeating: 8, count: 900))
    session.resume()
    session.append(Data(repeating: 8, count: 100))
    session.pause(Data(repeating: 8, count: 150))
    let result = try await session.finish(Data())
    precondition(result == "600 250")
    let devices = AudioInput.available()
    precondition(devices.allSatisfy { !$0.id.isEmpty && !$0.name.isEmpty })
    print(
      "OK • preference migration, single vs double tap, 60s limit, 3s silence, pause, \(devices.count) inputs"
    )
  }

  private final class Field: DraftField {
    var content = "А🙂 Б"
    var caret: Int? = 3
    var length: Int? { content.utf16.count }
    var writes = 0
    var behavior: DraftWrite?
    func contains(_ text: String, at start: Int) -> Bool {
      let range = NSRange(location: start, length: text.utf16.count)
      return (content as NSString).substring(with: range) == text
    }
    func replace(_ range: NSRange, with text: String) -> DraftWrite {
      if let behavior { return behavior }
      content = (content as NSString).replacingCharacters(in: range, with: text)
      caret = range.location + text.utf16.count
      writes += 1
      return .sent
    }
  }

  static func releaseAndPaste() async throws {
    for trigger in [Trigger.rightOption, .leftControl, .rightCommand] {
      var p = Preferences()
      p.trigger = trigger
      var gesture = Gesture(p)
      gesture.down(0)
      precondition(gesture.tick(0.4) == .start(.holding))
      precondition(gesture.missingRelease(2, otherModifiers: false) == .finish)
      precondition(gesture.up(2.01) == nil && gesture.mode == .idle)
      gesture.down(3)
      precondition(gesture.tick(3.5) == .start(.holding))
      precondition(gesture.missingRelease(4, otherModifiers: true) == .cancel)
      gesture.down(5)
      precondition(gesture.missingRelease(5.1, otherModifiers: false) == nil)
      precondition(!gesture.pending && gesture.tick(5.8) == nil)
    }
    print("OK • timer-first modifier release finishes once, chords still cancel")

    let rejected = Field()
    rejected.behavior = .refused
    let blocked = LiveInsertion(rejected)!
    precondition(!blocked.update("при") && !blocked.update("привет"))
    let paste = try await blocked.complete("Привет!")
    precondition(paste == .paste && blocked.canPasteInstead && rejected.writes == 0)
    rejected.caret = 2
    precondition(!blocked.canPasteInstead)

    let stale = Field()
    stale.behavior = .sent
    let slow = LiveInsertion(stale)!
    precondition(!slow.update("при"))
    let noOp = try await slow.complete("привет")
    precondition(noOp == .paste && stale.writes == 0)

    let delayed = Field()
    delayed.behavior = .sent
    let accepted = LiveInsertion(delayed)!
    precondition(!accepted.update("начало"))
    delayed.behavior = nil
    let settle = Task { @MainActor in
      try await Task.sleep(for: .milliseconds(15))
      _ = delayed.replace(NSRange(location: 3, length: 0), with: "начало")
    }
    let corrected = try await accepted.complete("Начало.")
    try await settle.value
    precondition(corrected == .done && delayed.content == "А🙂Начало. Б")
    precondition(!accepted.canPasteInstead && delayed.writes == 2)

    let unknown = Field()
    unknown.behavior = .uncertain
    let ambiguous = LiveInsertion(unknown)!
    let afterTimeout = try await ambiguous.complete("текст")
    precondition(afterTimeout == .recover && !ambiguous.canPasteInstead)

    let partial = Field()
    let part = LiveInsertion(partial)!
    precondition(part.update("слово"))
    partial.behavior = .refused
    let afterWrite = try await part.complete("слово и ещё")
    precondition(afterWrite == .recover && !part.canPasteInstead && partial.writes == 1)

    let modified = Field()
    let changed = LiveInsertion(modified)!
    precondition(changed.update("слово"))
    modified.content = "А🙂друго Б"
    let same = try await changed.complete("слово")
    precondition(same == .recover && modified.writes == 1)
    let lostFocus = Field()
    lostFocus.behavior = .refused
    let moved = LiveInsertion(lostFocus)!
    precondition(!moved.update("при"))
    lostFocus.caret = nil
    let lost = try await moved.complete("Привет!")
    precondition(lost == .recover && !moved.canPasteInstead)
    print("OK • refused/no-op/late draft, timeout, partial write, field and caret verification")
  }

  static func insertion() {
    let field = Field()
    let edit = LiveInsertion(field)!
    precondition(edit.update("сло") && edit.update("слово 🧑‍💻") && edit.update("слово!"))
    precondition(field.content == "А🙂слово! Б" && field.writes == 3)
    precondition(edit.update("слово!") && field.writes == 3)
    precondition(edit.update("") && field.content == "А🙂 Б")
    precondition(edit.update("первый"))
    field.content = "А🙂второй Б"
    precondition(!edit.update("новое") && !edit.update("") && field.content == "А🙂второй Б")
    let changed = Field()
    let inserted = LiveInsertion(changed)!
    precondition(inserted.update("да"))
    changed.caret = 1
    precondition(!inserted.update("да.") && changed.content == "А🙂да Б")
    changed.caret = nil
    precondition(LiveInsertion(changed) == nil)
    print(
      "OK • inline updates, UTF-16, cancel, no duplicate final, changed content/caret and unsupported field"
    )
  }

  static func server(_ russian: String, _ english: String, _ short: String) async throws {
    let ru = Data(try Checks.recording(russian).dropFirst(44))
    let en = Data(try Checks.recording(english).dropFirst(44))
    let word = Data(try Checks.recording(short).dropFirst(44))
    let socket = SpeechStream(language: "ru")
    defer { socket.close() }
    var drafts = 0
    for i in stride(from: 0, to: ru.count, by: 5120) {
      let draft = try await socket.feed(ru.subdata(in: i..<min(i + 5120, ru.count)))
      if !draft.isEmpty { drafts += 1 }
    }
    guard drafts > 0 else { throw UserIssue("Нет черновика до конца фразы.") }
    _ = try await socket.feed(Data(count: 4096))
    let first = try await socket.finish(bytes: ru.count)
    _ = try await socket.feed(word)
    let last = try await socket.finish(bytes: word.count)
    guard first.lowercased().contains("провер"), last.lowercased().contains("привет")
    else { throw UserIssue("Сбой фиксации фрагмента.") }
    print("OK • Preview · \(drafts) nonempty snapshots, cut within pause, short word")
    #if SERVER_TESTS
      // The existing socket owns the one live slot. A busy upgrade must leave
      // the buffered recording intact, including the previous short-phrase fix.
      let busy = Transcription(language: "ru", streaming: true)
      let recovered = try await busy.finish(word)
      guard busy.usingPhraseFallback, recovered.lowercased().contains("привет") else {
        throw UserIssue("Не сработал резервный HTTP-запрос для занятого потока.")
      }
      busy.cancel()
      print("OK • busy stream → HTTP preserved the short recording")
    #else
      let parallel = Transcription(language: "ru", streaming: true)
      let other = try await parallel.finish(word)
      guard !parallel.usingPhraseFallback, other.lowercased().contains("привет") else {
        throw UserIssue("Независимое распознавание не завершилось.")
      }
      parallel.cancel()
      print("OK • independent embedded streams, no HTTP or shared draft")
    #endif
    socket.close()
    try await Task.sleep(for: .milliseconds(150))

    let session = Transcription(language: "auto", streaming: true)
    defer { session.cancel() }
    var preview = false
    session.onPreview = { text, _ in if !text.isEmpty { preview = true } }
    let pause = Data(count: Wave.bytesPerSecond)
    for i in stride(from: 0, to: ru.count, by: 3200) {
      session.append(ru.subdata(in: i..<min(i + 3200, ru.count)))
      try await Task.sleep(for: .milliseconds(15))
    }
    for _ in 0..<150 where !preview { try await Task.sleep(for: .milliseconds(10)) }
    session.append(pause + en + pause)
    let text = try await session.finish(ru).lowercased()
    let pieces = text.components(separatedBy: "speech")
    guard preview, !session.usingPhraseFallback, pieces.count == 2,
      pieces.allSatisfy({ $0.contains("провер") })
    else { throw UserIssue("Проверка потока RU → EN → RU не прошла.") }
    print("OK • Swift → TinyASR, previews, RU → EN → RU without fallback")
    session.cancel()
    try await Task.sleep(for: .milliseconds(150))
    let paused = Transcription(language: "ru", streaming: true)
    paused.append(ru)
    paused.pause(Data())
    paused.append(en)
    for _ in 0..<300 where paused.text.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
    guard !paused.text.isEmpty else { throw UserIssue("При паузе пропала незавершённая фраза.") }
    try await Task.sleep(for: .milliseconds(150))
    paused.resume()
    let resumed = try await paused.finish(word).lowercased()
    guard resumed.contains("провер"), resumed.contains("привет"),
      !resumed.contains("speech"), !paused.usingPhraseFallback
    else { throw UserIssue("Не удалось продолжить поток диктовки после паузы.") }
    paused.cancel()
    print("OK • Stream paused, released, resumed, no speech from paused interval")

  }
}
