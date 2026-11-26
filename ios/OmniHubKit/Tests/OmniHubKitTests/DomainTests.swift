import Foundation
import Testing

@testable import OmniHubKit

/// 验证核心领域算法：ResourceKey XOR、磁力/电驴/网盘域名防污染、提取码优先级与 PanSou 元数据解析。
struct DomainTests {
  // MARK: - Dian115ResourceKey

  @Test func resourceKeyMatchesExactXORAndURLSafeBase64Vectors() throws {
    // 向量 1: "1|tmdb|movie|550|0" XOR [55, 161, 92, 233]
    let movieRaw = Array("1|tmdb|movie|550|0".utf8)
    let keys: [UInt8] = [55, 161, 92, 233]
    let expectedMovieBytes = movieRaw.enumerated().map { $0.element ^ keys[$0.offset % 4] }
    let expectedMovieKey = Data(expectedMovieBytes)
      .base64EncodedString()
      .replacingOccurrences(of: "+", with: "-")
      .replacingOccurrences(of: "/", with: "_")
      .replacingOccurrences(of: "=", with: "")

    let actualMovieKey = Dian115ResourceKey.encode(mediaType: "movie", tmdbId: 550, season: 0)
    #expect(actualMovieKey == expectedMovieKey)
    #expect(!actualMovieKey.contains("+"))
    #expect(!actualMovieKey.contains("/"))
    #expect(!actualMovieKey.contains("="))

    // 电影即便传入非 0 季数也必须规范化为 season = 0
    #expect(
      Dian115ResourceKey.encode(mediaType: "movie", tmdbId: 550, season: 3) == expectedMovieKey)

    // 向量 2: "1|tmdb|tv|1399|2"
    let tvRaw = Array("1|tmdb|tv|1399|2".utf8)
    let expectedTVBytes = tvRaw.enumerated().map { $0.element ^ keys[$0.offset % 4] }
    let expectedTVKey = Data(expectedTVBytes)
      .base64EncodedString()
      .replacingOccurrences(of: "+", with: "-")
      .replacingOccurrences(of: "/", with: "_")
      .replacingOccurrences(of: "=", with: "")
    #expect(Dian115ResourceKey.encode(mediaType: "tv", tmdbId: 1399, season: 2) == expectedTVKey)

    // 验证 URL 构造
    #expect(
      Dian115ResourceKey.verifyPageURL(mediaType: "tv", tmdbId: 1399, season: 2).absoluteString
        == "https://m.dian115.com/r/\(expectedTVKey)"
    )
    #expect(
      Dian115ResourceKey.verifyPageURL(mediaType: "movie", tmdbId: nil).absoluteString
        == "https://m.dian115.com/"
    )
    #expect(
      Dian115ResourceKey.verifyPageURL(mediaType: "movie", tmdbId: 0).absoluteString
        == "https://m.dian115.com/"
    )
  }

  // MARK: - 磁力 / ed2k / 网盘域名防污染

  @Test func magnetValidationAccepts40HexAnd32Base32AndRejectsTruncated() {
    let hex40 = "magnet:?xt=urn:btih:0123456789abcdefABCDEF0123456789abcdef01&dn=Demo"
    let base32 = "magnet:?xt=urn:btih:ABCDEFGHIJKLMNOPQRSTUVWXYZ234567&dn=Base32Demo"
    let btmh = "magnet:?xt=urn:btmh:1220abcdef0123456789&dn=V2Demo"

    #expect(OfflineUrlValidator.isValidMagnetLink(hex40))
    #expect(OfflineUrlValidator.isValidMagnetLink(base32))
    #expect(OfflineUrlValidator.isValidMagnetLink(btmh))

    // 截断或非法字符必须被拒绝
    let truncatedHex39 = "magnet:?xt=urn:btih:0123456789abcdefABCDEF0123456789abcdef0"
    let truncatedBase32 = "magnet:?xt=urn:btih:ABCDEFGHIJKLMNOPQRSTUVWXYZ23456"
    let invalidBase32WithDigits = "magnet:?xt=urn:btih:ABCDEFGHIJKLMNOPQRSTUVWXYZ0189AB"
    let missingXt = "magnet:?dn=NoHash"

    #expect(!OfflineUrlValidator.isValidMagnetLink(truncatedHex39))
    #expect(!OfflineUrlValidator.isValidMagnetLink(truncatedBase32))
    #expect(!OfflineUrlValidator.isValidMagnetLink(invalidBase32WithDigits))
    #expect(!OfflineUrlValidator.isValidMagnetLink(missingXt))
  }

  @Test func magnetWith115TrackerAndEd2kArePrioritizedOverPanDomains() {
    let magnetWith115Tracker =
      "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567&tr=udp://tracker.115.com:8090/announce"
    #expect(PansouItemType.fromRaw(magnetWith115Tracker, fallbackType: "115") == .magnet)
    #expect(!OfflineUrlValidator.isPanShareDomain(magnetWith115Tracker))

    let ed2kWith115Text =
      "ed2k://|file|115.com.sample.movie.2160p.mkv|4294967296|0123456789ABCDEF0123456789ABCDEF|/"
    #expect(PansouItemType.fromRaw(ed2kWith115Text, fallbackType: "115") == .ed2k)
    #expect(!OfflineUrlValidator.isPanShareDomain(ed2kWith115Text))

    let collection = OfflineUrlValidator.collectOfflineUrls(
      magnetUrl: magnetWith115Tracker,
      magnetUrls: [ed2kWith115Text]
    )
    #expect(collection.validUrls == [magnetWith115Tracker, ed2kWith115Text])
    #expect(collection.panShareUrls.isEmpty)
  }

  @Test func collectOfflineUrlsBlocksPanShareDomainsAndInvalidInputs() {
    let validMagnet = "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567"
    let truncatedMagnet = "magnet:?xt=urn:btih:0123456789"
    let panUrls = [
      "https://115.com/s/sw123?password=abcd",
      "https://115cdn.com/s/sw456",
      "https://anxia.com/s/sw789",
      "https://pan.quark.cn/s/abc",
      "https://www.alipan.com/s/xyz",
      "https://www.aliyundrive.com/s/uvw",
      "https://pan.baidu.com/s/1xxx",
      "https://pan.xunlei.com/s/1yyy",
      "https://drive.uc.cn/s/1zzz",
      "https://cloud.189.cn/t/1aaa",
      "https://www.123pan.com/s/1bbb",
    ]
    let plainText = "swsaoay36l0"

    let result = OfflineUrlValidator.collectOfflineUrls(
      magnetUrl: validMagnet,
      magnetUrls: [truncatedMagnet, plainText] + panUrls
    )
    #expect(result.validUrls == [validMagnet])
    #expect(result.panShareUrls == panUrls)
    #expect(result.invalidMagnetUrls == [truncatedMagnet])
    #expect(result.droppedTexts == [plainText])
    #expect(result.droppedCount == panUrls.count + 2)
  }

  @Test func extractReceiveCodeFollowsPasswordThenPwdThenPassOrder() {
    #expect(
      OfflineUrlValidator.extractReceiveCode(
        from: "https://115.com/s/sw1?pass=3333&pwd=2222&password=1111") == "1111"
    )
    #expect(
      OfflineUrlValidator.extractReceiveCode(from: "https://115.com/s/sw1?pass=3333&pwd=2222")
        == "2222"
    )
    #expect(
      OfflineUrlValidator.extractReceiveCode(from: "https://115.com/s/sw1?pass=3333") == "3333"
    )
    #expect(
      OfflineUrlValidator.extractReceiveCode(from: "https://115.com/s/sw1?password=&pwd=2222")
        == "2222"
    )
    #expect(OfflineUrlValidator.extractReceiveCode(from: "https://115.com/s/sw1") == "")
  }

  // MARK: - PanSou 元数据解析

  @Test func pansouMetadataParserExtractsCleanTitleAndAllMediaTags() {
    let note1 = """
      【标题】：🎬沙丘2 (2024) 4K HDR10+ HEVC 全景声 内封中字 24.5G
      📢点击关注频道防失联
      """
    let meta1 = PansouMetadataParser.parse(note: note1, url: "https://115.com/s/sw1")
    #expect(meta1.cleanTitle == "沙丘2 (2024) 4K HDR10+ HEVC 全景声 内封中字 24.5G")
    #expect(meta1.resolution == "4K")
    #expect(meta1.videoCodec == "HEVC")
    #expect(meta1.audioCodec == "Atmos")
    #expect(meta1.hdr == "HDR10+")
    #expect(meta1.hasChineseSubtitle)
    #expect(meta1.sizeText == "24.5 GB")
    #expect(meta1.season == nil)

    let note2 = "名称:📺某剧集 第三季 S03E01 1080P H.264 DTS-HD 杜比视界 850M"
    let meta2 = PansouMetadataParser.parse(note: note2, url: "https://quark.cn/s/q1")
    #expect(meta2.cleanTitle == "某剧集 第三季 S03E01 1080P H.264 DTS-HD 杜比视界 850M")
    #expect(meta2.resolution == "1080P")
    #expect(meta2.videoCodec == "H.264")
    #expect(meta2.audioCodec == "DTS-HD")
    #expect(meta2.hdr == "DV")
    #expect(meta2.season == 3)
    #expect(meta2.sizeText == "850 MB")
    #expect(!meta2.hasChineseSubtitle)

    let note3 = "📢Test Show 第十季 AV1 DDP HDR 国语 1.2T"
    let meta3 = PansouMetadataParser.parse(note: note3, url: "https://123pan.com/s/1")
    #expect(meta3.cleanTitle == "Test Show 第十季 AV1 DDP HDR 国语 1.2T")
    #expect(meta3.videoCodec == "AV1")
    #expect(meta3.audioCodec == "DDP")
    #expect(meta3.hdr == "HDR")
    #expect(meta3.season == 10)
    #expect(meta3.hasChineseSubtitle)
    #expect(meta3.sizeText == "1.2 TB")

    // DVD 不应误判为 DV
    let dvdMeta = PansouMetadataParser.parse(note: "DVD原盘 720p AAC", url: "")
    #expect(dvdMeta.hdr == nil)
    #expect(dvdMeta.resolution == "720P")
    #expect(dvdMeta.audioCodec == "AAC")
  }
}
