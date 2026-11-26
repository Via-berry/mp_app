import Foundation

/// PanSou 搜索结果 `note` 与 `url` 智能正则解析器。
public enum PansouMetadataParser {
  /// 从 `note` 与 `url` 解析标题、分辨率、音视频编码、HDR、中字、季数与体积标签。
  public static func parse(note: String, url: String) -> PansouParsedMetadata {
    let combined = "\(note)\n\(url)"
    let lowerCombined = combined.lowercased()

    return PansouParsedMetadata(
      cleanTitle: cleanTitle(from: note),
      resolution: parseResolution(lowerCombined),
      videoCodec: parseVideoCodec(lowerCombined),
      audioCodec: parseAudioCodec(lowerCombined),
      hdr: parseHDR(lowerCombined),
      hasChineseSubtitle: parseChineseSubtitle(combined),
      season: parseSeason(combined),
      sizeText: parseSize(combined)
    )
  }

  /// 取 `note` 首行，依次剥离前缀 `【标题】：`、`名称:`、`🎬`、`📺`、`📢`。
  public static func cleanTitle(from note: String) -> String {
    let lines = note.components(separatedBy: .newlines)
    let firstLine =
      lines.first(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) ?? ""
    var result = firstLine.trimmingCharacters(in: .whitespacesAndNewlines)

    let prefixes = [
      "【标题】：",
      "【标题】:",
      "名称:",
      "名称：",
      "🎬",
      "📺",
      "📢",
    ]
    var changed = true
    while changed {
      changed = false
      result = result.trimmingCharacters(in: .whitespacesAndNewlines)
      for prefix in prefixes where result.hasPrefix(prefix) {
        result.removeFirst(prefix.count)
        result = result.trimmingCharacters(in: .whitespacesAndNewlines)
        changed = true
      }
    }
    return result
  }

  /// 格式化字节数为人类可读文本（`B`/`KB`/`MB`/`GB`/`TB`）。
  public static func formatByteSize(_ bytes: Int64) -> String {
    guard bytes > 0 else { return "0 B" }
    let units = ["B", "KB", "MB", "GB", "TB"]
    var value = Double(bytes)
    var unitIndex = 0
    while value >= 1024, unitIndex < units.count - 1 {
      value /= 1024
      unitIndex += 1
    }
    if unitIndex == 0 {
      return "\(bytes) B"
    }
    return String(format: "%.2f %@", value, units[unitIndex])
  }

  private static func parseResolution(_ lower: String) -> String? {
    if lower.contains("4k") || lower.contains("2160") || lower.contains("uhd") {
      return "4K"
    }
    if lower.contains("1080") || lower.contains("fhd") {
      return "1080P"
    }
    if lower.contains("720") {
      return "720P"
    }
    return nil
  }

  private static func parseVideoCodec(_ lower: String) -> String? {
    if lower.contains("hevc") || lower.contains("h.265") || lower.contains("h265")
      || lower.contains("x265")
    {
      return "HEVC"
    }
    if lower.contains("avc") || lower.contains("h.264") || lower.contains("h264")
      || lower.contains("x264")
    {
      return "H.264"
    }
    if matchesRegex(lower, pattern: #"(?:^|[^a-z0-9])av1(?:[^a-z0-9]|$)"#) {
      return "AV1"
    }
    return nil
  }

  private static func parseAudioCodec(_ lower: String) -> String? {
    if lower.contains("atmos") || lower.contains("全景声") {
      return "Atmos"
    }
    if lower.contains("dts-hd") || lower.contains("dtshd") {
      return "DTS-HD"
    }
    if matchesRegex(lower, pattern: #"(?:^|[^a-z0-9])dts(?:[^a-z0-9]|$)"#) || lower.contains("dts")
    {
      return "DTS"
    }
    if lower.contains("truehd") {
      return "TrueHD"
    }
    if matchesRegex(lower, pattern: #"(?:^|[^a-z0-9])aac(?:[^a-z0-9]|$)"#) || lower.contains("aac")
    {
      return "AAC"
    }
    if lower.contains("ac3") || lower.contains("eac3") || lower.contains("ddp") {
      return "DDP"
    }
    return nil
  }

  private static func parseHDR(_ lower: String) -> String? {
    if matchesRegex(lower, pattern: #"(?:^|[^a-z0-9])dv(?:[^a-z0-9]|$)"#)
      || lower.contains("dovi")
      || lower.contains("dolby vision")
      || lower.contains("杜比视界")
    {
      return "DV"
    }
    if lower.contains("hdr10+") {
      return "HDR10+"
    }
    if lower.contains("hdr") {
      return "HDR"
    }
    return nil
  }

  private static func parseChineseSubtitle(_ text: String) -> Bool {
    let keywords = ["中字", "官中", "内封中字", "中文字幕", "国语", "国配", "简繁"]
    return keywords.contains { text.contains($0) }
  }

  private static func parseSeason(_ text: String) -> Int? {
    let pattern =
      #"(?:^|[^a-zA-Z0-9])[sS](0?[1-9]\d?)(?![0-9a-df-zA-DF-Z])|第\s*([一二三四五六七八九十\d]+)\s*季"#
    guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else {
      return nil
    }
    let range = NSRange(text.startIndex..<text.endIndex, in: text)
    guard let match = regex.firstMatch(in: text, options: [], range: range) else {
      return nil
    }
    if let r1 = Range(match.range(at: 1), in: text) {
      return Int(text[r1])
    }
    if let r2 = Range(match.range(at: 2), in: text) {
      return parseChineseOrArabicNumber(String(text[r2]))
    }
    return nil
  }

  private static func parseChineseOrArabicNumber(_ token: String) -> Int? {
    if let direct = Int(token) {
      return direct
    }
    let mapping: [Character: Int] = [
      "一": 1, "二": 2, "三": 3, "四": 4, "五": 5,
      "六": 6, "七": 7, "八": 8, "九": 9, "十": 10,
    ]
    if token.count == 1, let single = token.first {
      return mapping[single]
    }
    if token.hasPrefix("十") {
      let rest = String(token.dropFirst())
      if rest.isEmpty { return 10 }
      if let unit = rest.first, let val = mapping[unit] { return 10 + val }
    }
    if token.hasSuffix("十"), token.count == 2, let tens = token.first, let val = mapping[tens] {
      return val * 10
    }
    if token.count == 3, token[token.index(after: token.startIndex)] == "十",
      let tens = token.first.flatMap({ mapping[$0] }),
      let ones = token.last.flatMap({ mapping[$0] })
    {
      return tens * 10 + ones
    }
    return nil
  }

  private static func parseSize(_ text: String) -> String? {
    let pattern = #"(?i)(\d+(?:\.\d+)?)\s*(GB|MB|TB|G|M|T)(?![a-zA-Z])"#
    guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else {
      return nil
    }
    let range = NSRange(text.startIndex..<text.endIndex, in: text)
    guard let match = regex.firstMatch(in: text, options: [], range: range),
      let numberRange = Range(match.range(at: 1), in: text),
      let unitRange = Range(match.range(at: 2), in: text)
    else {
      return nil
    }
    let number = String(text[numberRange])
    var unit = String(text[unitRange]).uppercased()
    if unit.count == 1 {
      unit += "B"
    }
    return "\(number) \(unit)"
  }

  private static func matchesRegex(_ text: String, pattern: String) -> Bool {
    guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else {
      return false
    }
    let range = NSRange(text.startIndex..<text.endIndex, in: text)
    return regex.firstMatch(in: text, options: [], range: range) != nil
  }
}
