import AppKit
import Carbon.HIToolbox
import SwiftUI

private struct KeyRecorder: View {
  @ObservedObject var app: Dictation
  @State private var monitor: Any?
  @State private var hint = ""

  var body: some View {
    VStack(alignment: .leading, spacing: 2) {
      Button {
        if app.choosingKey { end() } else { begin() }
      } label: {
        Label(
          app.choosingKey ? "Нажмите клавиши…" : app.settings.shortcut.title,
          systemImage: app.choosingKey ? "keyboard" : "pencil")
      }
      .controlSize(.regular)
      .font(.system(.body, design: .rounded, weight: .medium))
      .help("Нажмите и введите новое сочетание. Esc — отменить.")
      if !hint.isEmpty {
        Text(hint).font(.caption).lineLimit(1).minimumScaleFactor(0.8).foregroundStyle(.secondary)
      }
    }
    .onDisappear { end() }
    .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { _ in
      end()
    }
    .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in
      end()
    }
  }

  private func end() {
    if let monitor { NSEvent.removeMonitor(monitor) }
    monitor = nil
    if app.choosingKey { app.choosingKey = false }
    hint = ""
  }

  private func begin() {
    app.choosingKey = true
    hint = "Esc — отменить"
    // Only the settings window, and only while the user is choosing a shortcut.
    monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
      if event.keyCode == kVK_Escape {
        end()
        return nil
      }
      if event.isARepeat { return nil }
      let flags = event.modifierFlags
      guard !flags.intersection([.control, .option, .command]).isEmpty else {
        hint = "Нужен ⌃, ⌥ или ⌘ вместе с клавишей"
        return nil
      }
      let key =
        event.keyCode == kVK_Space
        ? "Space" : (event.charactersIgnoringModifiers ?? "").uppercased()
      guard key == "Space" || (key.count == 1 && key.allSatisfy({ $0.isLetter || $0.isNumber }))
      else {
        hint = "Выберите букву, цифру или пробел"
        return nil
      }
      var modifiers: UInt32 = 0
      var title = ""
      let mapping: [(NSEvent.ModifierFlags, Int, String)] = [
        (.control, controlKey, "⌃"), (.option, optionKey, "⌥"),
        (.shift, shiftKey, "⇧"), (.command, cmdKey, "⌘"),
      ]
      for (flag, modifier, symbol) in mapping where flags.contains(flag) {
        modifiers |= UInt32(modifier)
        title += symbol
      }
      app.settings.shortcut = Shortcut(
        key: UInt32(event.keyCode), modifiers: modifiers, title: title + key)
      end()
      return nil
    }
  }
}

struct SettingsView: View {
  static let size = NSSize(width: 700, height: 496)
  @State private var showRecording = false
  @ObservedObject var app: Dictation
  @Environment(\.colorScheme) private var scheme

  private var dark: Bool { scheme == .dark }
  private var accent: Color {
    dark ? Color(red: 0.49, green: 0.47, blue: 1) : Color(red: 0.31, green: 0.26, blue: 0.94)
  }

  var body: some View {
    HStack(spacing: 0) {
      sidebar
        .frame(width: 234)
        .background(
          dark
            ? Color(red: 0.176, green: 0.165, blue: 0.248)
            : Color(red: 0.9, green: 0.895, blue: 0.992))
      Divider()
      VStack(alignment: .leading, spacing: 0) {
        HStack(spacing: 15) {
          tab("Диктовка", input: false)
          tab("Запись", input: true)
          Spacer()
          engineStatus
        }
        .padding(.bottom, 6)
        if showRecording {
          recordingOptions
        } else {
          gesture(
            "Удержание", enabled: $app.settings.hold, alternative: app.settings.doubleTap,
            value: $app.settings.holdMS, range: app.settings.minimumHoldMS...800,
            help: "Для старта без задержки отключите двойное нажатие и выберите 0 мс.")
          Divider()
          gesture(
            "Двойное нажатие", enabled: $app.settings.doubleTap, alternative: app.settings.hold,
            value: $app.settings.doubleMS, range: 200...650,
            help: "Дважды — начать или завершить. Один раз во время записи — пауза или продолжение."
          )
          Text(
            app.settings.doubleTap
              ? "Дважды — старт и стоп, один раз — пауза. Esc — отмена."
              : app.settings.holdMS == 0
                ? "Микрофон включается при каждом нажатии. Esc — отмена."
                : "Для старта сразу выберите 0 мс. Esc — отмена."
          ).font(.system(size: 13)).foregroundStyle(.secondary)
            .padding(.top, 6).padding(.bottom, 22)
          Divider()
          Text("Приложение").font(.system(size: 18, weight: .bold))
            .padding(.top, 18).padding(.bottom, 6)
          options
        }
        Spacer(minLength: 0)
        activity
      }
      .padding(.horizontal, 26).padding(.top, 30).padding(.bottom, 10)
      .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
    .font(.system(size: 14))
    .frame(width: Self.size.width, height: Self.size.height)
    .background(dark ? Color(red: 0.105, green: 0.105, blue: 0.13) : .white)
    .tint(accent)
    .ignoresSafeArea()
    .onAppear {
      app.refreshPermissions()
      app.refreshInputs()
    }
  }

  private func tab(_ title: String, input: Bool) -> some View {
    Button {
      if showRecording && !input { app.dismissTest() }
      showRecording = input
    } label: {
      Text(title).font(.system(size: 17, weight: .semibold))
        .foregroundStyle(input == showRecording ? accent : .secondary)
        .padding(.vertical, 5)
        .overlay(alignment: .bottom) {
          if input == showRecording { Capsule().fill(accent).frame(height: 2) }
        }
    }
    .buttonStyle(.plain)
    .accessibilityAddTraits(input == showRecording ? .isSelected : [])
  }

  private func timing(
    _ title: String, enabled: Binding<Bool>, number: Binding<Int>,
    minimum: Int, unit: String
  ) -> some View {
    let value = Binding(
      get: { max(minimum, number.wrappedValue) },
      set: { number.wrappedValue = max(minimum, min(9999, $0)) })
    return HStack {
      Toggle(title, isOn: enabled)
        .toggleStyle(SettingToggle(checkbox: true, accent: accent))
      Spacer()
      HStack(spacing: 5) {
        TextField(title, value: value, format: .number.grouping(.never))
          .labelsHidden().multilineTextAlignment(.trailing).monospacedDigit()
          .frame(width: 58)
        Text(unit).foregroundStyle(.secondary).frame(width: 30, alignment: .leading)
        Stepper(title, value: value, in: minimum...9999).labelsHidden()
      }.disabled(!enabled.wrappedValue)
    }.frame(height: 36)
  }

  private var recordingOptions: some View {
    let settings = $app.settings.recording
    let selected = app.settings.recording.inputUID
    let missing = !selected.isEmpty && !app.inputs.contains { $0.id == selected }
    return VStack(alignment: .leading, spacing: 0) {
      Text("Микрофон").fontWeight(.semibold).padding(.bottom, 6)
      HStack {
        Picker("Микрофон", selection: settings.inputUID) {
          Text("Системный по умолчанию").tag("")
          ForEach(app.inputs) { device in Text(device.name).tag(device.id) }
          if missing { Text("Микрофон недоступен").tag(selected) }
        }
        .labelsHidden().disabled(app.phase != .idle)
        .onChange(of: selected) { _, _ in app.dismissTest() }
        Button(app.testing ? "Завершить тест" : "Проверить") { app.testInput() }
          .disabled(
            missing || app.engineReady != true || app.micAccess != .authorized || (app.phase != .idle && !app.testing)
              || app.phase == .decoding)
      }
      Group {
        if app.testing && app.recording {
          HStack {
            ProgressView(value: app.level)
            Text("Говорите · \(max(0, 10 - app.elapsed)) с").monospacedDigit()
          }
        } else {
          Text(
            missing
              ? "Подключите выбранный микрофон или выберите другой."
              : app.testText.isEmpty
                ? "Тест до 10 секунд. Результат останется в этом окне." : app.testText
          )
          .lineLimit(2).help(app.testText)
        }
      }
      .font(.callout).foregroundStyle(.secondary)
      .frame(height: 42, alignment: .leading)
      Divider()
      VStack(alignment: .leading, spacing: 0) {
        timing(
          "Ограничить запись", enabled: settings.limitEnabled, number: settings.minutes,
          minimum: 1, unit: "мин")
        Divider()
        timing(
          "Завершать после тишины", enabled: settings.silenceEnabled,
          number: settings.silenceSeconds,
          minimum: 3, unit: "сек")
        Text("Минимум 3 секунды тишины. Пауза не входит в лимит.")
          .font(.callout).foregroundStyle(.secondary).padding(.bottom, 12)
        Divider()
        Text("Текст во время записи").font(.system(size: 16, weight: .semibold))
          .padding(.top, 14).padding(.bottom, 8)
        HStack {
          Text("В индикаторе")
          Spacer()
          Picker("В индикаторе", selection: settings.preview) {
            ForEach(PreviewStyle.allCases, id: \.self) { style in Text(style.label).tag(style) }
          }.labelsHidden().frame(width: 210)
            .disabled(!app.settings.showPanel)
        }
        .frame(height: 30)
        option("Вставлять сразу у каретки", settings.inline)
          .disabled(!app.settings.automaticPaste)
        Text(
          !app.settings.automaticPaste
            ? "Включите вставку в активное поле на вкладке «Диктовка»."
            : !app.settings.showPanel
              ? "Предпросмотр доступен при включённом индикаторе записи."
              : "Если редактор не даёт проверить каретку, текст вставится после остановки."
        )
        .font(.callout).foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
      }.disabled(app.phase != .idle)
    }.padding(.top, 8)
  }

  @ViewBuilder private var engineStatus: some View {
    let color: Color = app.engineReady == nil ? .secondary : app.engineReady == true ? .green : .orange
    Group {
      switch app.engineReady {
      case .some(true):
        Label("На этом Mac", systemImage: "checkmark.circle.fill")
          .help("Речь распознаётся на этом Mac без подключения к сети.")
      case .some(false):
        Button { app.prepareEngine() } label: {
          Label("Повторить", systemImage: "arrow.clockwise")
        }.buttonStyle(.plain).help("Повторить загрузку встроенных моделей")
      case .none:
        Label("Загрузка…", systemImage: "hourglass")
      }
    }
    .font(.system(size: 12, weight: .medium))
    .foregroundStyle(color)
    .padding(.horizontal, 10)
    .frame(height: 24)
    .background(color.opacity(dark ? 0.14 : 0.1), in: Capsule())
  }

  private var sidebar: some View {
    VStack(alignment: .leading, spacing: 0) {
      HStack(spacing: 5) {
        Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 50, height: 50)
          .accessibilityHidden(true)
        Text("TinyASR Dictation").font(.system(size: 16, weight: .bold))
          .lineLimit(1).minimumScaleFactor(0.92)
      }
      .padding(.leading, -3)
      ShortcutPreview(settings: app.settings, pressed: app.keyPressed)
        .frame(height: app.settings.trigger == .custom ? 100 : 144)
      VStack(alignment: .leading, spacing: 0) {
        Text("Клавиша").fontWeight(.semibold).padding(.bottom, 4)
        Picker("Клавиша активации", selection: $app.settings.trigger) {
          ForEach(Trigger.allCases) { trigger in
            Text(trigger.label).tag(trigger)
          }
        }
        .labelsHidden().frame(maxWidth: .infinity)
        if app.settings.trigger == .custom {
          KeyRecorder(app: app).frame(height: 44)
        }
        Text("Язык").fontWeight(.semibold).padding(.top, 12).padding(.bottom, 4)
        Picker("Язык речи", selection: $app.settings.language) {
          Text("Автоматически").tag("auto")
          Text("Русский").tag("ru")
          Text("Английский").tag("en")
        }
        .labelsHidden().frame(maxWidth: .infinity)
        .help("В автоматическом режиме язык определяется для каждого фрагмента между паузами.")
      }
      .controlSize(.large)
      .disabled(app.phase != .idle)
      Spacer(minLength: 8)
      Divider().padding(.bottom, 8)
      Text("Разрешения")
        .font(.system(size: 12, weight: .semibold))
        .foregroundStyle(.secondary)
        .frame(height: 25)
        .accessibilityAddTraits(.isHeader)
      permission(
        "Микрофон", granted: app.micAccess == .authorized,
        actionTitle: app.micAccess == .notDetermined ? "Разрешить" : "Открыть настройки",
        reason: "Для записи голоса. Микрофон выбирается в настройках звука macOS.",
        action: app.requestMic)
      permission(
        "Универсальный доступ", granted: app.trusted, actionTitle: "Открыть настройки",
        reason: "Для горячих клавиш и вставки текста.", action: app.requestAccessibility)
    }
    .font(.system(size: 13.5))
    .padding(.horizontal, 19).padding(.top, 42).padding(.bottom, 20)
  }

  private func permission(
    _ name: String, granted: Bool, actionTitle: String, reason: String,
    action: @escaping () -> Void
  ) -> some View {
    Group {
      if granted {
        Label {
          Text(name)
        } icon: {
          Image(systemName: "checkmark.circle.fill").symbolRenderingMode(.palette)
            .foregroundStyle(Color.white, Color.green).font(.system(size: 15)).frame(width: 16)
        }
        .accessibilityLabel("\(name). Разрешено")
      } else {
        Button(action: action) {
          HStack(spacing: 9) {
            Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.orange)
              .font(.system(size: 15)).frame(width: 16)
            VStack(alignment: .leading, spacing: 1) {
              Text(name).lineLimit(1).minimumScaleFactor(0.9)
              Text(actionTitle).font(.caption).foregroundStyle(accent)
            }
            Spacer(minLength: 0)
            Image(systemName: "arrow.up.right").font(.caption.weight(.semibold))
          }
          .contentShape(Rectangle())
        }.buttonStyle(.plain)
      }
    }
    .frame(height: granted ? 28 : 37)
    .help(reason)
  }

  private func gesture(
    _ title: String, enabled: Binding<Bool>, alternative: Bool,
    value: Binding<Int>, range: ClosedRange<Int>, help: String
  ) -> some View {
    HStack(spacing: 8) {
      Toggle(title, isOn: enabled)
        .toggleStyle(SettingToggle(checkbox: true, accent: accent))
        .disabled(!alternative)
      Spacer()
      HStack(spacing: 0) {
        adjust(title, value: value, amount: -50, range: range)
        Divider()
        Text("\(value.wrappedValue) мс").monospacedDigit().frame(width: 69)
        Divider()
        adjust(title, value: value, amount: 50, range: range)
      }
      .frame(height: 26)
      .background(.primary.opacity(0.025), in: RoundedRectangle(cornerRadius: 6))
      .overlay(
        RoundedRectangle(cornerRadius: 6).strokeBorder(.primary.opacity(0.24), lineWidth: 0.7)
      )
      .disabled(!enabled.wrappedValue)
      .opacity(enabled.wrappedValue ? 1 : 0.5)
    }
    .disabled(app.phase != .idle)
    .frame(height: 45)
    .help(help)
  }

  private func adjust(_ title: String, value: Binding<Int>, amount: Int, range: ClosedRange<Int>)
    -> some View
  {
    Button {
      value.wrappedValue += amount
    } label: {
      Image(systemName: amount < 0 ? "minus" : "plus")
        .font(.system(size: 12, weight: .medium)).frame(width: 27, height: 26)
        .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .disabled(!range.contains(value.wrappedValue + amount))
    .accessibilityLabel("\(title). \(amount < 0 ? "Уменьшить" : "Увеличить") на 50 мс")
  }

  private var options: some View {
    VStack(spacing: 0) {
      option("Вставлять текст в активное поле", $app.settings.automaticPaste)
        .help("Если выключить, результат диктовки попадёт в буфер обмена.")
      Divider()
      option("Восстанавливать буфер обмена", $app.settings.restoreClipboard)
        .disabled(!app.settings.automaticPaste)
      Divider()
      option("Показывать индикатор записи", $app.settings.showPanel)
      Divider()
      option("Звуки начала и конца записи", $app.settings.sounds)
      Divider()
      option(
        "Запускать при входе в систему",
        Binding(
          get: { app.login == .enabled || app.login == .requiresApproval },
          set: app.updateLogin))
    }
    .disabled(app.phase != .idle)
  }

  private func option(_ name: String, _ setting: Binding<Bool>) -> some View {
    Toggle(isOn: setting) {
      Text(name).frame(maxWidth: .infinity, alignment: .leading)
    }
    .toggleStyle(SettingToggle(checkbox: false, accent: accent))
    .frame(height: 38)
  }

  @ViewBuilder private var activity: some View {
    HStack(spacing: 10) {
      if app.recording {
        Circle().fill(app.paused ? Color.orange : Color.red).frame(width: 8, height: 8)
        Text(app.clockText).monospacedDigit()
        Spacer()
        if app.phase == .locked {
          Button(app.paused ? "Продолжить" : "Пауза") { app.togglePause() }
        }
        Button("Отменить") { app.cancel() }
        Button("Завершить") { app.finish() }.buttonStyle(.borderedProminent)
      } else if app.phase == .decoding {
        ProgressView().controlSize(.small)
        Text("Распознавание…")
        Spacer()
        Button("Отменить") { app.cancel() }
      } else if app.pending != nil {
        Button("Скопировать готовый текст") { app.copyPending() }
      } else if !app.bindingProblem.isEmpty {
        Text(app.bindingProblem).foregroundStyle(.orange)
      } else if !app.ready {
        Text("Слева выберите разрешения, отмеченные оранжевым.")
          .foregroundStyle(.secondary)
      } else if app.engineReady == false {
        Text("Не удалось загрузить модели. Проверьте целостность приложения.").foregroundStyle(.secondary)
      }
    }
    .font(.callout)
    .frame(height: 28)
  }
}

// Preserve the native toggle semantics while keeping the accent visible
// when the settings window is behind the app receiving dictation.
private struct SettingToggle: ToggleStyle {
  let checkbox: Bool
  let accent: Color
  @Environment(\.isEnabled) private var enabled
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  func makeBody(configuration: Configuration) -> some View {
    let on = configuration.isOn
    return Button {
      configuration.isOn.toggle()
    } label: {
      HStack(spacing: 10) {
        if checkbox {
          RoundedRectangle(cornerRadius: 4)
            .fill(on ? accent : Color.primary.opacity(0.1))
            .overlay(
              RoundedRectangle(cornerRadius: 4).strokeBorder(.primary.opacity(0.16), lineWidth: 0.6)
            )
            .overlay {
              if on {
                Image(systemName: "checkmark").font(.system(size: 11, weight: .bold))
                  .foregroundStyle(.white)
              }
            }
            .frame(width: 18, height: 18)
        }
        configuration.label
        if !checkbox {
          Capsule().fill(on ? accent : Color.primary.opacity(0.15))
            .overlay(alignment: on ? .trailing : .leading) {
              Circle().fill(.white).shadow(color: .black.opacity(0.22), radius: 1.5, y: 1)
                .padding(1.5)
            }
            .frame(width: 41, height: 21)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: on)
        }
      }
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .opacity(enabled ? 1 : 0.72)
    .accessibilityRepresentation {
      Toggle(isOn: configuration.$isOn) { configuration.label }.toggleStyle(.automatic)
    }
  }
}

struct RecordingPanel: View {
  @ObservedObject var app: Dictation
  @Environment(\.colorScheme) private var scheme

  @MainActor static func size(_ app: Dictation) -> NSSize {
    guard app.recording, !app.testing else { return NSSize(width: 472, height: 68) }
    switch app.previewStyle {
    case .none: return NSSize(width: 472, height: 68)
    case .full: return NSSize(width: 472, height: 260)
    case .phrase, .lines: return NSSize(width: 472, height: 150)
    }
  }

  private var caption: String {
    if app.liveInterrupted { return "Поле изменилось · вставка остановлена" }
    if app.inlineUnavailable { return "Вставлю после остановки" }
    if app.streamUnavailable { return "Распознавание по фразам" }
    return app.phase == .locked
      ? "Дважды \(app.settings.keyHint) · стоп" : "Отпустите \(app.settings.keyHint)"
  }

  var body: some View {
    let size = Self.size(app)
    VStack(alignment: .leading, spacing: 7) {
      if app.recording {
        HStack(spacing: 10) {
          Circle().fill(app.paused ? Color.orange : Color.red).frame(width: 9, height: 9)
          Text(app.clockText).monospacedDigit().fontWeight(.semibold)
          if app.paused {
            Text("Пауза").foregroundStyle(.secondary)
          } else {
            HStack(spacing: 3) {
              ForEach(0..<11, id: \.self) { n in
                Capsule().fill(Color.indigo).frame(
                  width: 3,
                  height: 4 + app.level * Double([6, 12, 8, 18, 14, 24, 12, 16, 7, 14, 6][n]))
              }
            }.frame(height: 28).animation(.easeOut(duration: 0.09), value: app.level)
          }
          Text(caption).foregroundStyle(.secondary).lineLimit(2).minimumScaleFactor(0.85)
          if app.phase == .locked {
            Spacer(minLength: 0)
            Button {
              app.togglePause()
            } label: {
              Image(systemName: app.paused ? "play.fill" : "pause.fill").frame(
                width: 25, height: 24)
            }
            .help(app.paused ? "Продолжить" : "Пауза")
            Button {
              app.finish()
            } label: {
              Image(systemName: "stop.fill").frame(width: 25, height: 24)
            }.help("Завершить диктовку")
          }
        }.buttonStyle(.borderless)
        if app.previewStyle != .none {
          Divider()
          ScrollViewReader { scroll in
            ScrollView {
              Text(app.preview.isEmpty ? "Ожидание речи…" : app.preview)
                .font(.system(size: 15))
                .foregroundStyle(app.preview.isEmpty ? .secondary : .primary)
                .frame(maxWidth: .infinity, alignment: .leading)
              Color.clear.frame(height: 1).id("tail")
            }
            .frame(height: app.previewStyle == .full ? 172 : 61)
            .onChange(of: app.preview, initial: true) { _, _ in
              scroll.scrollTo("tail", anchor: .bottom)
            }
          }
        }
      } else if app.phase == .decoding {
        HStack {
          ProgressView().controlSize(.small)
          Text("Распознавание…")
        }
      } else {
        Text(app.notice).multilineTextAlignment(.center).lineLimit(2)
      }
    }
    .font(.system(size: 13, weight: .medium))
    .foregroundStyle(.primary)
    .padding(.horizontal, 19).padding(.vertical, 10)
    .frame(minHeight: 48)
    .background(
      RoundedRectangle(cornerRadius: 19).fill(
        scheme == .dark ? Color(red: 0.14, green: 0.13, blue: 0.19) : Color(white: 0.99))
    )
    .overlay(RoundedRectangle(cornerRadius: 19).strokeBorder(.primary.opacity(0.15)))
    .frame(width: size.width, height: size.height)
  }
}
