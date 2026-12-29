import AVFoundation
import AudioToolbox
import CoreAudio
import Foundation

enum PreviewStyle: String, Codable, CaseIterable {
  case none, phrase, lines, full

  func content(text: String, phrase: String) -> String {
    switch self {
    case .none: return ""
    case .phrase: return phrase
    case .lines, .full: return text
    }
  }

  var label: String {
    switch self {
    case .none: return "Не показывать"
    case .phrase: return "Последний фрагмент"
    case .lines: return "Три строки"
    case .full: return "Весь текст"
    }
  }
}

extension Preferences {
  var previewStyle: PreviewStyle { showPanel ? recording.preview : .none }
  var inlineEnabled: Bool { automaticPaste && recording.inline }
  var needsStreaming: Bool { inlineEnabled || previewStyle != .none }
}

struct RecordingOptions: Codable, Equatable {
  var inputUID = ""
  var limitEnabled = false
  var minutes = 30
  var silenceEnabled = false
  var silenceSeconds = 5
  var preview = PreviewStyle.none
  var inline = false

  var activeLimit: Int? { limitEnabled ? max(1, minutes) : nil }
  var quietLimit: Int? { silenceEnabled ? max(3, silenceSeconds) : nil }
}

// Use the same level threshold for pause segmentation and the stop timer,
// but keep the latter across segment boundaries. This only classifies silence.
struct VoiceMeter {
  static let frame = Wave.bytesPerSecond / 50
  private var peak = 0.0

  mutating func measure(_ pcm: Data, at offset: Int) -> (level: Double, quiet: Bool) {
    let rms = pcm.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) -> Double in
      var sum = 0.0
      for i in stride(from: offset, to: offset + Self.frame, by: 2) {
        let sample = Double(bytes.loadUnaligned(fromByteOffset: i, as: Int16.self))
        sum += sample * sample
      }
      return (sum / Double(Self.frame / 2)).squareRoot()
    }
    peak = max(rms, peak * 0.995)
    return (rms, rms < max(100, min(600, peak * 0.14)))
  }
}

// Only microphone samples count. An explicit pause stops the audio engine.
struct RecordingClock {
  let options: RecordingOptions
  private var meter = VoiceMeter()
  private var remaining = Data()
  private var quietFrames = 0
  private(set) var bytes = 0
  private(set) var finished = false
  var seconds: Int { bytes / Wave.bytesPerSecond }

  init(_ options: RecordingOptions) { self.options = options }

  mutating func resetSilence() {
    quietFrames = 0
    remaining = Data()
    meter = VoiceMeter()
  }

  mutating func take(_ samples: Data) -> Data {
    guard !finished, !samples.isEmpty else { return Data() }
    var count = samples.count
    if let limit = options.activeLimit {
      let maxBytes = min(limit, Int.max / (60 * Wave.bytesPerSecond)) * 60 * Wave.bytesPerSecond
      count = min(count, maxBytes - bytes)
      finished = count == maxBytes - bytes
    }
    if let timeout = options.quietLimit {
      remaining.append(samples.prefix(count))
      var index = 0
      while remaining.count - index >= VoiceMeter.frame {
        let quiet = meter.measure(remaining, at: index).quiet
        quietFrames = quiet ? quietFrames + 1 : 0
        index += VoiceMeter.frame
        if quietFrames / 50 >= timeout {
          count -= remaining.count - index
          finished = true
          break
        }
      }
      remaining = Data(remaining.dropFirst(index))
    }
    bytes += count
    return samples.prefix(count)
  }
}

struct AudioInput: Identifiable, Equatable {
  let id: String  // persistent Core Audio UID, not the transient numeric device ID
  let name: String
  let device: AudioDeviceID

  private static func address(
    _ key: AudioObjectPropertySelector,
    scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
  ) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(
      mSelector: key, mScope: scope, mElement: kAudioObjectPropertyElementMain)
  }

  private static func property(_ device: AudioDeviceID, _ key: AudioObjectPropertySelector)
    -> String?
  {
    var addr = address(key)
    var value: Unmanaged<CFString>?
    var size = UInt32(MemoryLayout.size(ofValue: value))
    guard AudioObjectGetPropertyData(device, &addr, 0, nil, &size, &value) == noErr,
      let value
    else { return nil }
    return value.takeRetainedValue() as String
  }

  static func available() -> [Self] {
    let system = AudioObjectID(kAudioObjectSystemObject)
    var addr = address(kAudioHardwarePropertyDevices)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(system, &addr, 0, nil, &size) == noErr, size > 0 else {
      return []
    }
    var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.stride)
    guard AudioObjectGetPropertyData(system, &addr, 0, nil, &size, &ids) == noErr else { return [] }
    return ids.compactMap { device in
      var streams = address(kAudioDevicePropertyStreams, scope: kAudioDevicePropertyScopeInput)
      var bytes: UInt32 = 0
      guard AudioObjectGetPropertyDataSize(device, &streams, 0, nil, &bytes) == noErr, bytes > 0,
        let uid = property(device, kAudioDevicePropertyDeviceUID), !uid.isEmpty,
        let name = property(device, kAudioObjectPropertyName)
      else { return nil }
      return Self(id: uid, name: name, device: device)
    }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
  }

  static func select(_ uid: String, on node: AVAudioInputNode) throws {
    guard !uid.isEmpty else { return }
    guard var device = available().first(where: { $0.id == uid })?.device,
      let unit = node.audioUnit
    else { throw UserIssue("Выбранный микрофон недоступен.") }
    let status = AudioUnitSetProperty(
      unit, kAudioOutputUnitProperty_CurrentDevice,
      kAudioUnitScope_Global, 0, &device, UInt32(MemoryLayout<AudioDeviceID>.size))
    guard status == noErr else {
      throw UserIssue("Не удалось выбрать микрофон. Проверьте настройки записи.")
    }
  }
}
