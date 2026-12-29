import Foundation

// A local request must never be redirected to an external server.
private final class LocalOnly: NSObject, URLSessionTaskDelegate {
  func urlSession(
    _ session: URLSession, task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse,
    newRequest request: URLRequest,
    completionHandler: @escaping (URLRequest?) -> Void
  ) {
    completionHandler(nil)
  }
}

enum API {
  #if DICTATION_TESTS
    static let port = UInt16(ProcessInfo.processInfo.environment["TINYASR_TEST_PORT"] ?? "") ?? 8765
  #else
    static let port = 8765
  #endif
  static let base = URL(string: "http://127.0.0.1:\(port)")!
  private static let session = localSession(timeout: 75)
  fileprivate static let liveSession = localSession(timeout: 0)

  private static func localSession(timeout: TimeInterval) -> URLSession {
    let config = URLSessionConfiguration.ephemeral
    config.urlCache = nil
    config.httpCookieStorage = nil
    config.urlCredentialStorage = nil
    config.connectionProxyDictionary = [:]
    if timeout > 0 { config.timeoutIntervalForResource = timeout }
    return URLSession(configuration: config, delegate: LocalOnly(), delegateQueue: nil)
  }

  private struct Health: Decodable {
    let status: String
    let languages: [String]
  }

  private struct Result: Decodable {
    struct Content: Decodable {
      let text: String
      let language: String
    }
    let data: Content
  }

  static func healthy() async -> Bool {
    let request = URLRequest(url: base.appendingPathComponent("health"), timeoutInterval: 2)
    guard let (data, response) = try? await session.data(for: request),
      (response as? HTTPURLResponse)?.statusCode == 200,
      let health = try? JSONDecoder().decode(Health.self, from: data)
    else { return false }
    return health.status == "ok" && health.languages.contains("ru")
      && health.languages.contains("en")
  }

  static func accepts(requested: String, detected: String, text: String) -> Bool {
    if requested == "auto" && detected == "und" { return text.isEmpty }
    guard detected == "ru" || detected == "en" else { return false }
    return requested == "auto" || requested == detected
  }

  static func transcribe(_ audio: Data, language: String) async throws -> String {
    let url = base.appendingPathComponent("api/v1/speech/transcribe")
      .appending(queryItems: [URLQueryItem(name: "lang", value: language)])
    var request = URLRequest(url: url, timeoutInterval: 60)
    request.httpMethod = "POST"
    request.setValue("audio/wav", forHTTPHeaderField: "Content-Type")
    request.httpBody = audio
    let (data, response) = try await session.data(for: request)
    switch (response as? HTTPURLResponse)?.statusCode {
    case 200: break
    case 503: throw RecognitionBusy()
    case 413: throw UserIssue("Запись превышает лимит сервера.")
    default: throw UserIssue("Сервер не смог обработать запись.")
    }
    guard let result = try? JSONDecoder().decode(Result.self, from: data),
      accepts(requested: language, detected: result.data.language, text: result.data.text)
    else { throw UserIssue("Неожиданный ответ TinyASR.") }
    return result.data.text.trimmingCharacters(in: .whitespacesAndNewlines)
  }
}

// One request/reply at a time keeps microphone capture independent of socket speed.
// The caller keeps the whole uncommitted phrase in memory until the final reply.
@MainActor
final class SpeechSocket {
  private struct Reply: Decodable {
    let type: String
    let text: String
  }
  private let language: String
  private var connection: URLSessionWebSocketTask?
  private(set) var sent = 0

  init(language: String) { self.language = language }

  func close() {
    connection?.cancel(with: .goingAway, reason: nil)
    connection = nil
    sent = 0
  }

  private func exchange(_ message: URLSessionWebSocketTask.Message, expecting type: String)
    async throws -> String
  {
    try Task.checkCancellation()
    if connection == nil {
      let url = URL(string: "ws://127.0.0.1:\(API.port)/api/v1/speech/stream")!
        .appending(queryItems: [URLQueryItem(name: "lang", value: language)])
      connection = API.liveSession.webSocketTask(with: url)
      connection?.maximumMessageSize = 256 * 1024
      connection?.resume()
    }
    guard let socket = connection else { throw CancellationError() }
    let timeout = Task {
      try await Task.sleep(for: .seconds(12))
      socket.cancel()
    }
    defer { timeout.cancel() }
    try await socket.send(message)
    let response = try await socket.receive()
    try Task.checkCancellation()
    guard case .string(let json) = response,
      let reply = try? JSONDecoder().decode(Reply.self, from: Data(json.utf8)),
      reply.type == type
    else { throw UserIssue("Неожиданный ответ потока диктовки.") }
    return reply.text.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  func feed(_ data: Data) async throws -> String {
    let text = try await exchange(.data(data), expecting: "partial")
    sent += data.count
    return text
  }

  func finish(bytes: Int) async throws -> String {
    let text = try await exchange(.string("finish:\(bytes)"), expecting: "final")
    sent = 0
    return text
  }
}
