import Foundation
import Testing

/// 串行网络测试根套件，确保共享 `MockURLProtocol` 桩件在并发测试下完全隔离。
@Suite(.serialized)
struct OmniHubNetworkTests {}

/// 捕获到的测试请求记录（含读取后的 HTTP 请求体）。
struct CapturedHTTPRequest: Sendable {
  let request: URLRequest
  let bodyData: Data?

  var bodyString: String? {
    bodyData.flatMap { String(data: $0, encoding: .utf8) }
  }

  func jsonDictionary() -> [String: Any]? {
    guard let bodyData,
      let obj = try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any]
    else { return nil }
    return obj
  }

  func formDictionary() -> [String: String] {
    guard let bodyString else { return [:] }
    var result: [String: String] = [:]
    for pair in bodyString.split(separator: "&") {
      let kv = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
      guard kv.count == 2 else { continue }
      let key = String(kv[0]).removingPercentEncoding ?? String(kv[0])
      let value = String(kv[1]).removingPercentEncoding ?? String(kv[1])
      result[key] = value
    }
    return result
  }
}

/// 离线单测专用的线程安全 `URLProtocol` 桩件，严禁发起任何真实网络访问。
final class MockURLProtocol: URLProtocol, @unchecked Sendable {
  typealias Handler = @Sendable (CapturedHTTPRequest) throws -> (HTTPURLResponse, Data)

  private static let lock = NSLock()
  nonisolated(unsafe) private static var currentHandler: Handler?
  nonisolated(unsafe) private static var recordedRequests: [CapturedHTTPRequest] = []

  static func makeConfiguration() -> URLSessionConfiguration {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [MockURLProtocol.self]
    return config
  }

  static func reset(handler: @escaping Handler) {
    lock.lock()
    currentHandler = handler
    recordedRequests = []
    lock.unlock()
  }

  static func requests() -> [CapturedHTTPRequest] {
    lock.lock()
    defer { lock.unlock() }
    return recordedRequests
  }

  static func jsonResponse(
    url: URL,
    statusCode: Int = 200,
    json: String
  ) -> (HTTPURLResponse, Data) {
    let response = HTTPURLResponse(
      url: url,
      statusCode: statusCode,
      httpVersion: "HTTP/1.1",
      headerFields: ["Content-Type": "application/json"]
    )!
    return (response, Data(json.utf8))
  }

  override class func canInit(with request: URLRequest) -> Bool {
    true
  }

  override class func canonicalRequest(for request: URLRequest) -> URLRequest {
    request
  }

  override func startLoading() {
    let bodyData = Self.readBody(from: request)
    let captured = CapturedHTTPRequest(request: request, bodyData: bodyData)

    Self.lock.lock()
    Self.recordedRequests.append(captured)
    let handler = Self.currentHandler
    Self.lock.unlock()

    guard let handler else {
      client?.urlProtocol(
        self,
        didFailWithError: URLError(.badServerResponse)
      )
      return
    }

    do {
      let (response, data) = try handler(captured)
      client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
      client?.urlProtocol(self, didLoad: data)
      client?.urlProtocolDidFinishLoading(self)
    } catch {
      client?.urlProtocol(self, didFailWithError: error)
    }
  }

  override func stopLoading() {}

  private static func readBody(from request: URLRequest) -> Data? {
    if let body = request.httpBody {
      return body
    }
    guard let stream = request.httpBodyStream else { return nil }
    stream.open()
    defer { stream.close() }
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 4096)
    while stream.hasBytesAvailable {
      let read = stream.read(&buffer, maxLength: buffer.count)
      if read > 0 {
        data.append(buffer, count: read)
      } else {
        break
      }
    }
    return data
  }
}

/// 线程安全的可变测试时钟，用于精确验证 TTL 与超时逻辑。
final class TestClock: @unchecked Sendable {
  private let lock = NSLock()
  private var current: Date

  init(_ initial: Date = Date(timeIntervalSince1970: 1_700_000_000)) {
    self.current = initial
  }

  func now() -> Date {
    lock.lock()
    defer { lock.unlock() }
    return current
  }

  func advance(by seconds: TimeInterval) {
    lock.lock()
    current = current.addingTimeInterval(seconds)
    lock.unlock()
  }
}

/// 记录异步休眠时长的确定性测试时钟，避免真实等待耗时。
final class RecordedSleepClock: @unchecked Sendable {
  private let lock = NSLock()
  private var recorded: [Duration] = []

  var sleeps: [Duration] {
    lock.lock()
    defer { lock.unlock() }
    return recorded
  }

  func sleep(_ duration: Duration) async throws {
    try Task.checkCancellation()
    record(duration)
  }

  private func record(_ duration: Duration) {
    lock.lock()
    recorded.append(duration)
    lock.unlock()
  }
}
