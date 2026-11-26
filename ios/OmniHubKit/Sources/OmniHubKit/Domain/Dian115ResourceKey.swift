import Foundation

/// 癫影资源 Key（`ResourceKey`）XOR 编码与验证页地址生成器。
public enum Dian115ResourceKey {
  /// 固定 4 字节异或密钥。
  public static let xorKeys: [UInt8] = [55, 161, 92, 233]

  /// 按规范构造 `1|tmdb|<movie|tv>|<tmdbId>|<season>` 并执行逐字节 XOR 与 URL-safe Base64 编码。
  public static func encode(mediaType: String, tmdbId: Int, season: Int = 0) -> String {
    let normalizedType =
      mediaType.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "tv"
      ? "tv" : "movie"
    let effectiveSeason = normalizedType == "movie" ? 0 : max(0, season)
    let raw = "1|tmdb|\(normalizedType)|\(tmdbId)|\(effectiveSeason)"
    let rawBytes = Array(raw.utf8)
    var xored = [UInt8]()
    xored.reserveCapacity(rawBytes.count)
    for (index, byte) in rawBytes.enumerated() {
      xored.append(byte ^ xorKeys[index % xorKeys.count])
    }
    return Data(xored)
      .base64EncodedString()
      .replacingOccurrences(of: "+", with: "-")
      .replacingOccurrences(of: "/", with: "_")
      .replacingOccurrences(of: "=", with: "")
  }

  /// 生成 Turnstile 验证页地址：有效 `tmdbId > 0` 时加载 `/r/<key>`，否则回退根路径。
  public static func verifyPageURL(mediaType: String, tmdbId: Int?, season: Int = 0) -> URL {
    if let tmdbId, tmdbId > 0 {
      let key = encode(mediaType: mediaType, tmdbId: tmdbId, season: season)
      if let url = URL(string: "https://m.dian115.com/r/\(key)") {
        return url
      }
    }
    return URL(string: "https://m.dian115.com/")!
  }
}
