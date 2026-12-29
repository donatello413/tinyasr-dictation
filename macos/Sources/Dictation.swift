import AVFoundation
import AppKit
import Carbon.HIToolbox
import ServiceManagement

@MainActor
final class Dictation: ObservableObject {
  enum Phase: Equatable { case idle, holding, locked, decoding }

  @Published private(set) var phase = Phase.idle { didSet { onChange?() } }
  @Published private(set) var keyPressed = false
  @Published private(set) var engineReady: Bool?
  @Published private(set) var micAccess = AVCaptureDevice.authorizationStatus(for: .audio)
  @Published private(set) var trusted = AXIsProcessTrusted()
  @Published private(set) var login = SMAppService.mainApp.status
  @Published private(set) var inputs = [AudioInput]()
  @Published private(set) var paused = false { didSet { onChange?() } }
  @Published private(set) var testing = false
  @Published private(set) var testText = ""
  @Published private(set) var preview = ""
  @Published private(set) var streamUnavailable = false
  @Published private(set) var inlineUnavailable = false { didSet { onChange?() } }
  var liveInterrupted: Bool { liveField?.interrupted == true }
  var previewStyle: PreviewStyle { settings.previewStyle }
  @Published private(set) var level = 0.0
  @Published private(set) var elapsed = 0
  @Published private(set) var notice = "" { didSet { onChange?() } }
  @Published private(set) var pending: String?
  private var lastPaste: String?
  var canCopyLast: Bool { pending != nil || lastPaste != nil }
  @Published private(set) var bindingProblem = ""
  @Published var choosingKey = false { didSet { bind() } }
  @Published var settings: Preferences {
    didSet {
      guard settings != oldValue else { return }
      UserDefaults.standard.set(try? JSONEncoder().encode(settings), forKey: "preferences")
      if oldValue.trigger != settings.trigger || oldValue.shortcut != settings.shortcut {
        bindingProblem = ""
      }
      bind()
    }
  }

  var onChange: (() -> Void)?
  var onSetupNeeded: (() -> Void)?
  var ready: Bool { trusted && micAccess == .authorized }
  var recording: Bool { phase == .holding || phase == .locked }
  var clockText: String { String(format: "%02d:%02d", elapsed / 60, elapsed % 60) }
  private let hotkeys = Hotkeys()
  private let microphone = Microphone()
  private var timer: Timer?
  private var transcription: Transcription?
  private var processing: Task<Void, Never>?
  private var expiry: Task<Void, Never>?
  private var check: Task<Void, Never>?
  private var liveField: LiveInsertion?
  private var clock = RecordingClock(RecordingOptions())
  private var now: Double { ProcessInfo.processInfo.systemUptime }

  init() {
    let data = UserDefaults.standard.data(forKey: "preferences") ?? Data()
    settings = (try? JSONDecoder().decode(Preferences.self, from: data)) ?? Preferences()
  }

  func start() {
    refreshInputs()
    hotkeys.onPressChanged = { [weak self] in self?.keyPressed = $0 }
    hotkeys.onAction = { [weak self] action in
      guard let self else { return }
      switch action {
      case .start(let mode): self.begin(locked: mode == .locked)
      case .togglePause: self.togglePause()
      case .finish: self.finish()
      case .cancel: self.cancel(silent: true)
      }
    }
    hotkeys.onEscape = { [weak self] in self?.cancel() }
    bind()
    prepareEngine()
  }

  private func bind() {
    let active = ready && !choosingKey
    let success = hotkeys.configure(settings, allowed: active)
    bindingProblem = success ? "" : "Не удалось назначить клавишу. Выберите другую."
  }

  func refreshPermissions() {
    let newMic = AVCaptureDevice.authorizationStatus(for: .audio)
    let newTrust = AXIsProcessTrusted()
    if micAccess != newMic || trusted != newTrust {
      micAccess = newMic
      trusted = newTrust
      if !ready && (!testing || newMic != .authorized) { cancel(silent: true) }
      bind()
    }
    if login != SMAppService.mainApp.status { login = SMAppService.mainApp.status }
  }

  func requestMic() {
    if micAccess == .notDetermined {
      AVCaptureDevice.requestAccess(for: .audio) { [weak self] _ in
        Task { @MainActor in self?.refreshPermissions() }
      }
    } else {
      NSWorkspace.shared.open(
        URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!)
    }
  }

  func requestAccessibility() {
    refreshPermissions()
    guard !trusted else { return }
    // Open only the pane. Asking AX to prompt too leaves a second dialog behind.
    let pane = "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
    if !NSWorkspace.shared.open(URL(string: pane)!) {
      show("Откройте «Конфиденциальность и безопасность» → «Универсальный доступ».")
    }
  }

  func updateLogin(_ enable: Bool) {
    do {
      if enable {
        try SMAppService.mainApp.register()
      } else {
        try SMAppService.mainApp.unregister()
      }
      login = SMAppService.mainApp.status
      if login == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
    } catch {
      show("Проверьте автозапуск в настройках macOS.")
    }
  }

  func prepareEngine() {
    guard check == nil, engineReady != true else { return }
    engineReady = nil
    check = Task {
      let result = await SpeechEngine.healthy()
      if engineReady != result {
        engineReady = result
        onChange?()
      }
      check = nil
    }
  }

  func refreshInputs() {
    let list = AudioInput.available()
    if list != inputs { inputs = list }
    let uid = settings.recording.inputUID
    if recording, !paused, !uid.isEmpty, !list.contains(where: { $0.id == uid }) {
      fail(UserIssue("Микрофон отключён."))
    }
  }

  func testInput() {
    if testing {
      finish()
      return
    }
    guard phase == .idle, micAccess == .authorized else { return }
    begin(locked: false, test: true)
  }

  func dismissTest() {
    if testing { cancel(silent: true) }
    testText = ""
  }

  private func begin(locked: Bool, test: Bool = false) {
    guard phase == .idle else {
      hotkeys.reset()
      return
    }
    refreshPermissions()
    guard test ? micAccess == .authorized : ready else {
      hotkeys.reset()
      onSetupNeeded?()
      return
    }
    guard engineReady == true else {
      hotkeys.reset()
      show(engineReady == false ? "Не удалось загрузить модели." : "Загружаю модели…")
      prepareEngine()
      return
    }
    let initial = test ? nil : InputTarget.capture()
    guard !IsSecureEventInputEnabled(), initial?.secure != true else {
      hotkeys.reset()
      show("В поле пароля диктовка отключена.")
      return
    }
    let options = settings.recording
    do {
      try microphone.start(inputUID: options.inputUID)
    } catch {
      hotkeys.reset()
      show(error.localizedDescription)
      return
    }
    testing = test
    testText = ""
    preview = ""
    paused = false
    streamUnavailable = false
    let inline = !test && settings.inlineEnabled
    liveField = inline ? LiveInsertion.capture(initial) : nil
    inlineUnavailable = inline && liveField == nil
    let live = !test && settings.needsStreaming
    let session = Transcription(language: settings.language, streaming: live)
    session.onPreview = { [weak self, weak session] text, phrase in
      guard let self, let session, self.transcription === session, self.recording else { return }
      self.streamUnavailable = session.usingPhraseFallback
      if let field = self.liveField, !field.update(text), !self.inlineUnavailable {
        self.inlineUnavailable = true
      }
      let visible = self.previewStyle.content(text: text, phrase: phrase)
      if self.preview != visible { self.preview = visible }
    }
    transcription = session
    if !test {
      pending = nil
      lastPaste = nil
    }
    expiry?.cancel()
    notice = ""
    clock = RecordingClock(test ? RecordingOptions() : options)
    level = 0
    elapsed = 0
    phase = locked ? .locked : .holding
    hotkeys.watchEscape(true)
    if !test && settings.sounds { NSSound(named: "Tink")?.play() }
    let timer = Timer(timeInterval: 0.08, repeats: true) { [weak self] _ in
      MainActor.assumeIsolated { self?.updateAudio() }
    }
    self.timer = timer
    RunLoop.main.add(timer, forMode: .common)
  }

  private func updateAudio() {
    guard recording, let transcription else { return }
    if IsSecureEventInputEnabled() {
      cancel(silent: true)
      show("Диктовка остановлена из-за защищённого ввода.")
      return
    }
    if let error = transcription.failure {
      fail(error)
      return
    }
    guard !paused, let status = microphone.status else { return }
    if let error = status.error {
      fail(error)
    } else if now - status.lastInput > 3 {
      fail(UserIssue("Микрофон перестал передавать звук."))
    } else {
      transcription.append(clock.take(microphone.drain()))
      if let error = transcription.failure {
        fail(error)
        return
      }
      level = max(status.level, level * 0.68)
      elapsed = clock.seconds
      if clock.finished || (testing && elapsed >= 10) { finish() }
    }
  }

  func togglePause() {
    guard phase == .locked, let transcription else { return }
    do {
      if paused {
        guard !IsSecureEventInputEnabled() else { return }
        try microphone.start(inputUID: settings.recording.inputUID)
        clock.resetSilence()
        transcription.resume()
        paused = false
      } else {
        guard let capture = microphone.stop() else { return }
        transcription.pause(clock.take(try capture.finish(allowEmpty: true)))
        elapsed = clock.seconds
        level = 0
        paused = true
        if clock.finished { finish() }
      }
    } catch {
      if paused { show(error.localizedDescription) } else { fail(error) }
    }
  }

  func finish() {
    guard recording, let transcription else { return }
    timer?.invalidate()
    timer = nil
    hotkeys.reset()
    let tail: Data
    do {
      if let capture = microphone.stop() {
        tail = clock.take(try capture.finish(allowEmpty: clock.bytes > 0))
      } else if paused {
        tail = Data()
      } else {
        throw UserIssue("Микрофон недоступен.")
      }
    } catch {
      fail(error)
      return
    }
    paused = false
    phase = .decoding
    if !testing && settings.sounds { NSSound(named: "Pop")?.play() }
    let options = settings
    let target =
      !testing && options.automaticPaste ? InputTarget.capture() : nil
    processing = Task {
      do {
        try Task.checkCancellation()
        let text = try await transcription.finish(tail)
        try Task.checkCancellation()
        if testing {
          testText = text.isEmpty ? "Речь не распознана." : text
          resetSession()
          return
        }
        // Wait for the physical modifier to clear before final AX edits or ⌘V.
        if options.automaticPaste && !text.isEmpty {
          for _ in 0..<15 {
            if NSEvent.modifierFlags.intersection([.control, .shift, .command, .option]).isEmpty {
              break
            }
            try await Task.sleep(for: .milliseconds(30))
          }
          try Task.checkCancellation()
        }
        if text.isEmpty {
          let restored = liveField?.update("") ?? true
          if !transcription.unconfirmed.isEmpty {
            pending = transcription.unconfirmed
            show(
              restored
                ? "Нет итогового текста. Черновик доступен в меню."
                : "Проверьте поле. Черновик доступен в меню.")
          } else {
            show(restored ? "Речь не распознана." : "Проверьте оставшийся черновик.")
          }
        } else if !options.automaticPaste {
          copy(text)
        } else {
          let field = liveField
          let route = try await field?.complete(text) ?? .paste
          try Task.checkCancellation()
          switch route {
          case .done: break
          case .recover:
            pending = text
            show("Вставка прервана. Проверьте черновик. Текст доступен в меню.")
          case .paste:
            // A failed streaming write must not go through the same AX setter again.
            let result =
              target?.insert(
                text, restoring: options.restoreClipboard, pasteOnly: options.recording.inline,
                canPaste: { field?.canPasteInstead ?? true }) ?? .unavailable
            switch result {
            case .inserted: break
            case .pasteSent:
              // Posting ⌘V does not guarantee the editor actually accepted it.
              lastPaste = text
            case .unavailable:
              pending = text
              show("Вставка недоступна. Текст сохранён в меню диктовки.")
            }
          }
        }
      } catch {
        guard !Task.isCancelled else { return }
        fail(error)
        return
      }
      resetSession()
    }
  }

  private func fail(_ error: Error) {
    microphone.stop()
    let message = error.localizedDescription
    if testing {
      testText = message
      resetSession()
      return
    }
    let restored = liveField?.update("") ?? true
    let reason = restored ? message : "Вставка прервана. Проверьте черновик."
    // Never paste a partial transcript as though the recording succeeded.
    if let partial = transcription?.recoverableText, !partial.isEmpty {
      pending = partial
      show(reason + " Часть текста доступна в меню.")
    } else {
      show(reason)
    }
    resetSession()
  }

  func cancel(silent: Bool = false) {
    let wasActive = phase != .idle
    processing?.cancel()
    microphone.stop()
    let restored = liveField?.update("") ?? true
    resetSession()
    if !restored {
      show("Поле изменилось. Проверьте оставшийся черновик.")
    } else if wasActive && !silent {
      show("Диктовка отменена")
    }
  }

  private func resetSession() {
    hotkeys.reset()
    hotkeys.watchEscape(false)
    timer?.invalidate()
    timer = nil
    processing = nil
    transcription?.cancel()
    transcription = nil
    liveField = nil
    preview = ""
    paused = false
    testing = false
    clock = RecordingClock(RecordingOptions())
    phase = .idle
  }

  func copyPending() {
    if let text = pending ?? lastPaste { copy(text) }
  }

  private func copy(_ text: String) {
    let board = NSPasteboard.general
    board.clearContents()
    lastPaste = nil
    if board.setString(text, forType: .string) {
      pending = nil
      show("Текст скопирован")
    } else {
      pending = text
      show("Не удалось скопировать текст.")
    }
  }

  func show(_ message: String) {
    expiry?.cancel()
    notice = message
    expiry = Task {
      try? await Task.sleep(for: .seconds(3))
      if !Task.isCancelled { notice = "" }
    }
  }

  func clearPending() {
    lastPaste = nil
    pending = nil
    onChange?()
  }

  func stop() {
    cancel(silent: true)
    expiry?.cancel()
    check?.cancel()
    hotkeys.removeBinding()
  }
}
