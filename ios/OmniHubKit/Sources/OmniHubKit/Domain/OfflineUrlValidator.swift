import Foundation

/// 离线链接收集与防污染校验结果。
public struct OfflineUrlCollectionResult: Sendable, Equatable {
  public let validUrls: [String]
  public let panShareUrls: [String]
  public let invalidMagnetUrls: [String]
  public let droppedTexts: [String]

  /// 被拦截或丢弃的非合法离线条目总数。
  public var droppedCount: Int {
    panShareUrls.count + invalidMagnetUrls.count + droppedTexts.count
  }

  public init(
    validUrls: [String] = [],
    panShareUrls: [String] = [],
    invalidMagnetUrls: [String] = [],
    droppedTexts: [String] = []
  ) {
    self.validUrls = validUrls
    self.panShareUrls = panShareUrls
    self.invalidMagnetUrls = invalidMagnetUrls
    self.droppedTexts = droppedTexts
  }
}

/// 磁力、电驴与网盘分享链接防污染校验器。
public enum OfflineUrlValidator {
  /// 禁止进入离线任务队列的网盘分享域名集合。
  public static let panShareDomains: [String] = [
    "115.com",
    "115cdn.com",
    "anxia.com",
    "quark.cn",
    "alipan.com",
    "aliyundrive.com",
    "baidu.com",
    "xunlei.com",
    "drive.uc.cn",
    "189.cn",
    "123pan.com",
  ]

  /// 校验磁力链接哈希是否合法：支持 `btih` 40 位十六进制或 32 位 Base32，及 `btmh` 8 位以上十六进制。
  public static func isValidMagnetLink(_ raw: String) -> Bool {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    let lower = trimmed.lowercased()
    guard lower.hasPrefix("magnet:?") else { return false }

    let queryPart = String(trimmed.dropFirst("magnet:?".count))
    let parts = queryPart.split(separator: "&", omittingEmptySubsequences: true)
    for part in parts {
      let kv = part.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
      guard kv.count == 2 else { continue }
      let key = kv[0].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      guard key == "xt" else { continue }
      let value = String(kv[1]).trimmingCharacters(in: .whitespacesAndNewlines)
      let lowerValue = value.lowercased()
      if lowerValue.hasPrefix("urn:btih:") {
        let hash = String(value.dropFirst("urn:btih:".count))
        if matchesRegex(hash, pattern: "^[0-9a-fA-F]{40}$")
          || matchesRegex(hash.uppercased(), pattern: "^[A-Z2-7]{32}$")
        {
          return true
        }
      } else if lowerValue.hasPrefix("urn:btmh:") {
        let hash = String(value.dropFirst("urn:btmh:".count))
        if matchesRegex(hash, pattern: "^[0-9a-fA-F]{8,}$") {
          return true
        }
      }
    }
    return false
  }

  /// 校验电驴链接是否符合 `ed2k://|file|...` 基本结构。
  public static func isValidEd2kLink(_ raw: String) -> Bool {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    let lower = trimmed.lowercased()
    guard lower.hasPrefix("ed2k://") else { return false }
    let body = trimmed.dropFirst("ed2k://".count)
    return !body.isEmpty && lower.contains("|file|")
  }

  /// 判定是否为网盘分享域名；`magnet:?` 与 `ed2k://` 协议链接绝不被判定为网盘分享。
  public static func isPanShareDomain(_ raw: String) -> Bool {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    let lower = trimmed.lowercased()
    if lower.isEmpty || lower.hasPrefix("magnet:?") || lower.hasPrefix("ed2k://") {
      return false
    }

    if let parsed = URL(string: trimmed), let host = parsed.host?.lowercased(), !host.isEmpty {
      return matchesAnyPanDomain(host: host)
    }

    // 兼容未带 scheme 的分享域名文本（如 `115.com/s/xxx`）。
    let hostCandidate = lower.split(separator: "/", maxSplits: 1).first.map(String.init) ?? lower
    return matchesAnyPanDomain(host: hostCandidate)
  }

  /// 仅从 `magnetUrl` 与 `magnetUrls` 安全采集离线下载链接，严禁传入 `PansouItem.urls`。
  public static func collectOfflineUrls(
    magnetUrl: String? = nil,
    magnetUrls: [String] = []
  ) -> OfflineUrlCollectionResult {
    var candidates: [String] = []
    if let magnetUrl {
      candidates.append(magnetUrl)
    }
    candidates.append(contentsOf: magnetUrls)

    var validUrls: [String] = []
    var panShareUrls: [String] = []
    var invalidMagnetUrls: [String] = []
    var droppedTexts: [String] = []
    var seenValid = Set<String>()

    for raw in candidates {
      let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmed.isEmpty else { continue }
      let lower = trimmed.lowercased()

      if lower.hasPrefix("magnet:?") {
        if isValidMagnetLink(trimmed) {
          if seenValid.insert(trimmed).inserted {
            validUrls.append(trimmed)
          }
        } else {
          invalidMagnetUrls.append(trimmed)
        }
        continue
      }

      if lower.hasPrefix("ed2k://") {
        if isValidEd2kLink(trimmed) {
          if seenValid.insert(trimmed).inserted {
            validUrls.append(trimmed)
          }
        } else {
          droppedTexts.append(trimmed)
        }
        continue
      }

      if isPanShareDomain(trimmed) {
        panShareUrls.append(trimmed)
        continue
      }

      if lower.hasPrefix("http://") || lower.hasPrefix("https://") || lower.hasPrefix("ftp://") {
        if seenValid.insert(trimmed).inserted {
          validUrls.append(trimmed)
        }
        continue
      }

      droppedTexts.append(trimmed)
    }

    return OfflineUrlCollectionResult(
      validUrls: validUrls,
      panShareUrls: panShareUrls,
      invalidMagnetUrls: invalidMagnetUrls,
      droppedTexts: droppedTexts
    )
  }

  /// 按 `password` → `pwd` → `pass` 优先级提取 URL query 中的提取码。
  public static func extractReceiveCode(from rawUrl: String) -> String {
    let trimmed = rawUrl.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return "" }

    let priorityKeys = ["password", "pwd", "pass"]
    if let components = URLComponents(string: trimmed), let items = components.queryItems {
      for targetKey in priorityKeys {
        if let item = items.first(where: {
          $0.name.lowercased() == targetKey
            && !($0.value?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        }),
          let value = item.value?.trimmingCharacters(in: .whitespacesAndNewlines),
          !value.isEmpty
        {
          return value
        }
      }
      return ""
    }

    // URLComponents 无法解析未转义字符时的手动 query 兜底。
    guard let qIndex = trimmed.firstIndex(of: "?") else { return "" }
    let queryString = String(trimmed[trimmed.index(after: qIndex)...])
    let fragmentRemoved =
      queryString.split(separator: "#", maxSplits: 1).first.map(String.init)
      ?? queryString
    var pairs: [String: String] = [:]
    for pair in fragmentRemoved.split(separator: "&") {
      let kv = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
      guard kv.count == 2 else { continue }
      let key = String(kv[0]).lowercased()
      let val =
        (String(kv[1]).removingPercentEncoding ?? String(kv[1]))
        .trimmingCharacters(in: .whitespacesAndNewlines)
      if pairs[key] == nil && !val.isEmpty {
        pairs[key] = val
      }
    }
    for key in priorityKeys {
      if let value = pairs[key], !value.isEmpty {
        return value
      }
    }
    return ""
  }

  /// 从 115 分享链接中解析 `shareCode` 与 `receiveCode`。
  public static func extractShareCode(
    from shareUrl: String
  ) -> (shareCode: String, receiveCode: String)? {
    let trimmed = shareUrl.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let url = URL(string: trimmed) else { return nil }
    let segments = url.pathComponents.filter { $0 != "/" && !$0.isEmpty }
    guard let sIndex = segments.firstIndex(of: "s"), sIndex + 1 < segments.count else {
      return nil
    }
    let code = segments[sIndex + 1].trimmingCharacters(in: .whitespacesAndNewlines)
    guard !code.isEmpty else { return nil }
    let receiveCode = extractReceiveCode(from: trimmed)
    return (code, receiveCode)
  }

  private static func matchesAnyPanDomain(host: String) -> Bool {
    let cleanHost = host.split(separator: ":").first.map(String.init) ?? host
    for domain in panShareDomains {
      if cleanHost == domain || cleanHost.hasSuffix(".\(domain)") {
        return true
      }
    }
    return false
  }

  private static func matchesRegex(_ text: String, pattern: String) -> Bool {
    guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else {
      return false
    }
    let range = NSRange(text.startIndex..<text.endIndex, in: text)
    return regex.firstMatch(in: text, options: [], range: range) != nil
  }
}
