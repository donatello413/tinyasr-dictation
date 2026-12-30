import AVFoundation
import AppKit
import SwiftUI

@main
enum Main {
  @MainActor static func main() {
    // Launch via macOS Launch Services to query this signed app's own grants.
    // Do not start recording, register shortcuts or display any authorization prompt.
    if CommandLine.arguments.dropFirst().contains("--check-permissions") {
      let mic = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
      print("microphone=\(mic) accessibility=\(AXIsProcessTrusted())")
      return
    }
    if CommandLine.arguments.dropFirst().contains("--check-engine") {
      guard SpeechEngine.verifyBundle() else {
        print("engine=unavailable")
        exit(1)
      }
      print("engine=embedded languages=ru,en,auto")
      return
    }
    let app = NSApplication.shared
    let delegate = Delegate()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    withExtendedLifetime(delegate) { app.run() }
  }
}

// Keep the waveform templated for light and dark menu bars. A separate view
// preserves the dot's color and passes every click through to the status button.
private final class PendingTextDot: NSView {
  override func hitTest(_ point: NSPoint) -> NSView? { nil }

  override func draw(_ dirtyRect: NSRect) {
    NSColor.windowBackgroundColor.setFill()
    NSBezierPath(ovalIn: bounds).fill()
    NSColor.systemOrange.setFill()
    NSBezierPath(ovalIn: bounds.insetBy(dx: 1, dy: 1)).fill()
  }
}

@MainActor
private final class Delegate: NSObject, NSApplicationDelegate, NSMenuDelegate, NSWindowDelegate {
  private let model = Dictation()
  private let status = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
  private let pendingDot = PendingTextDot(frame: .zero)
  private var preferences: NSWindow?
  private var overlay: NSPanel?
  private var refresh: Timer?

  func applicationDidFinishLaunching(_ notification: Notification) {
    let menu = NSMenu()
    menu.delegate = self
    status.menu = menu
    if let button = status.button {
      pendingDot.isHidden = true
      pendingDot.translatesAutoresizingMaskIntoConstraints = false
      button.addSubview(pendingDot)
      NSLayoutConstraint.activate([
        pendingDot.widthAnchor.constraint(equalToConstant: 7),
        pendingDot.heightAnchor.constraint(equalToConstant: 7),
        pendingDot.centerXAnchor.constraint(equalTo: button.centerXAnchor, constant: 7),
        pendingDot.centerYAnchor.constraint(equalTo: button.centerYAnchor, constant: -5),
      ])
    }
    model.onChange = { [weak self] in self?.updateStatus() }
    model.onSetupNeeded = { [weak self] in self?.openSettings() }
    model.start()
    updateStatus()
    let workspace = NSWorkspace.shared.notificationCenter
    for event in [
      NSWorkspace.willSleepNotification, NSWorkspace.sessionDidResignActiveNotification,
      NSWorkspace.screensDidSleepNotification,
    ] {
      workspace.addObserver(self, selector: #selector(suspend), name: event, object: nil)
    }
    refresh = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
      MainActor.assumeIsolated {
        guard let self else { return }
        self.model.refreshPermissions()
        self.model.refreshInputs()
      }
    }
    if !model.ready || !model.bindingProblem.isEmpty
      || !UserDefaults.standard.bool(forKey: "didShowSetup")
    {
      openSettings()
      UserDefaults.standard.set(true, forKey: "didShowSetup")
    }
  }

  @objc private func suspend() { model.cancel(silent: true) }

  func applicationDidBecomeActive(_ notification: Notification) {
    model.refreshPermissions()
  }

  func applicationWillTerminate(_ notification: Notification) {
    refresh?.invalidate()
    NSWorkspace.shared.notificationCenter.removeObserver(self)
    model.stop()
  }

  func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool
  {
    openSettings()
    return true
  }

  func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

  func windowWillClose(_ notification: Notification) { model.dismissTest() }

  @objc private func openSettings() {
    if preferences == nil {
      let controller = NSHostingController(rootView: SettingsView(app: model))
      controller.sizingOptions = []
      let window = NSWindow(contentViewController: controller)
      window.title = "Настройки диктовки"
      window.styleMask = [.titled, .closable, .miniaturizable, .fullSizeContentView]
      window.titleVisibility = .hidden
      window.titlebarAppearsTransparent = true
      window.isMovableByWindowBackground = true
      window.isReleasedWhenClosed = false
      window.delegate = self
      window.setContentSize(SettingsView.size)
      window.center()
      preferences = window
    }
    model.refreshPermissions()
    NSApp.activate(ignoringOtherApps: true)
    preferences?.makeKeyAndOrderFront(nil)
  }

  private func showOverlay() {
    let size = RecordingPanel.size(model)
    if overlay == nil {
      let panel = NSPanel(
        contentRect: NSRect(origin: .zero, size: size),
        styleMask: [.borderless, .nonactivatingPanel],
        backing: .buffered, defer: false)
      panel.backgroundColor = .clear
      panel.isOpaque = false
      panel.hidesOnDeactivate = false
      panel.ignoresMouseEvents = true
      panel.isReleasedWhenClosed = false
      panel.level = .floating
      panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
      panel.contentView = NSHostingView(rootView: RecordingPanel(app: model))
      overlay = panel
    }
    overlay?.setContentSize(size)
    overlay?.ignoresMouseEvents = model.phase != .locked && model.previewStyle != .full
    let screen =
      NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) }
      ?? NSScreen.main
    if let frame = screen?.visibleFrame {
      overlay?.setFrameOrigin(NSPoint(x: frame.midX - size.width / 2, y: frame.minY + 26))
    }
    overlay?.orderFrontRegardless()
  }

  private func updateStatus() {
    let symbol: String
    let title: String
    let needsCopy = model.phase == .idle && model.pending != nil
    pendingDot.isHidden = !needsCopy
    switch model.phase {
    case .idle:
      symbol = model.engineReady == false ? "waveform.slash" : "waveform"
      let hint = needsCopy ? "Текст можно скопировать из меню" : model.settings.keyName
      title = model.notice.isEmpty ? "TinyASR Dictation · \(hint)" : model.notice
    case .holding, .locked:
      symbol = "record.circle.fill"
      title = model.paused ? "Пауза. Esc — отменить" : "Идёт запись. Esc — отменить"
    case .decoding:
      symbol = "ellipsis.circle"
      title = "Распознавание…"
    }
    status.button?.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
    status.button?.image?.isTemplate = true
    status.button?.contentTintColor = model.recording ? .systemRed : nil
    status.button?.toolTip = title
    if (model.settings.showPanel && model.phase != .idle && !model.testing) || !model.notice.isEmpty
    {
      showOverlay()
    } else {
      overlay?.orderOut(nil)
    }
  }

  func menuNeedsUpdate(_ menu: NSMenu) {
    model.refreshPermissions()
    menu.removeAllItems()
    func item(_ title: String, _ action: Selector? = nil, _ shortcut: String = "") {
      let entry = NSMenuItem(title: title, action: action, keyEquivalent: shortcut)
      entry.target = self
      menu.addItem(entry)
    }
    item(
      model.engineReady == true
        ? "TinyASR · на этом Mac"
        : model.engineReady == nil ? "TinyASR · загрузка моделей…" : "TinyASR · ошибка загрузки")
    if !model.ready { item("Нужны разрешения в настройках") }
    if !model.bindingProblem.isEmpty { item(model.bindingProblem) }
    let language: String
    switch model.settings.language {
    case "auto": language = "Автоматически"
    case "en": language = "Английский"
    default: language = "Русский"
    }
    item("\(model.settings.keyName) · \(language)")
    if model.phase != .idle {
      menu.addItem(.separator())
      if model.phase == .locked {
        item(model.paused ? "Продолжить запись" : "Пауза", #selector(togglePause))
      }
      if model.recording { item("Завершить запись", #selector(finish)) }
      item("Отменить", #selector(cancel))
    } else if model.canCopyLast {
      menu.addItem(.separator())
      item("Скопировать последний текст", #selector(copyText))
      item("Забыть последний текст", #selector(clearText))
    }
    menu.addItem(.separator())
    item("Настройки…", #selector(openSettings), ",")
    item("Показать приложение в Finder", #selector(revealApplication))
    if model.engineReady == false { item("Повторить загрузку моделей", #selector(retryModels)) }
    menu.addItem(.separator())
    item("Завершить TinyASR Dictation", #selector(quit), "q")
  }

  @objc private func revealApplication() {
    NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
  }

  @objc private func togglePause() { model.togglePause() }
  @objc private func finish() { model.finish() }
  @objc private func cancel() { model.cancel() }
  @objc private func clearText() { model.clearPending() }
  @objc private func copyText() { model.copyPending() }
  @objc private func retryModels() { model.prepareEngine() }
  @objc private func quit() { NSApp.terminate(nil) }
}
