import Foundation
import Testing

@testable import OmniHubKit

extension OmniHubNetworkTests {
  /// PanSou 客户端与 115 免登快照测容离线测试。
  @Suite(.serialized)
  struct PansouClientTests {
    @Test func searchAppliesProtocolPriorityAndNeverFeedsPansouUrlsToOfflineCollector() async throws
    {
      let client = PansouClient(
        baseURL: "https://pansou.example.test",
        bearerToken: "secret-token",
        configuration: MockURLProtocol.makeConfiguration(),
        snapBatchDelay: .milliseconds(5)
      )

      MockURLProtocol.reset { captured in
        let url = captured.request.url!
        if url.path == "/api/health" {
          return MockURLProtocol.jsonResponse(url: url, json: #"{"status":"ok"}"#)
        }
        if url.path == "/api/search" {
          return MockURLProtocol.jsonResponse(
            url: url,
            json: """
              {
                "code": 0,
                "data": {
                  "total": 3,
                  "merged_by_type": {
                    "custom_drive": [
                      {
                        "url": "https://custom.example.com/s/abc",
                        "note": "Custom Share 1080P"
                      }
                    ],
                    "115": [
                      {
                        "url": "https://115.com/s/sw111?pwd=abcd",
                        "urls": [
                          "https://115.com/s/sw111?pwd=abcd",
                          "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567"
                        ],
                        "note": "【标题】：沙丘2 4K 中字 18.5G"
                      },
                      {
                        "url": "magnet:?xt=urn:btih:fedcba9876543210fedcba9876543210fedcba98&tr=udp://tracker.115.com:8090/announce",
                        "note": "🎬沙丘2 磁力版 HEVC 12G"
                      }
                    ]
                  }
                }
              }
              """
          )
        }
        throw URLError(.badURL)
      }

      let health = try await client.health()
      #expect(health.isHealthy)

      let resp = try await client.search(
        keyword: "沙丘2",
        cloudTypes: ["115", "quark"],
        refresh: true
      )
      let searchReq = try #require(MockURLProtocol.requests().last?.request)
      #expect(searchReq.value(forHTTPHeaderField: "Authorization") == "Bearer secret-token")
      let components = try #require(
        URLComponents(url: searchReq.url!, resolvingAgainstBaseURL: false))
      #expect(components.queryItems?.first(where: { $0.name == "res" })?.value == "merge")
      #expect(components.queryItems?.first(where: { $0.name == "refresh" })?.value == "true")

      // 渠道顺序：115 -> magnet -> custom_drive（未在列表内的渠道完整保留）
      #expect(resp.orderedChannels == [.pan115, .magnet, PansouItemType(rawValue: "custom_drive")])

      let pan115Item = try #require(resp.groupedByType[.pan115]?.first)
      #expect(pan115Item.password == "abcd")
      // PansouItem.urls 保留用于展示，但 magnetUrl 绝不可从 urls 中抽取
      #expect(pan115Item.urls.count == 2)
      #expect(pan115Item.magnetUrl == nil)

      // 携带 tracker.115.com 的磁力即便最初在 "115" 桶下也必须重分类为 .magnet
      let magnetItem = try #require(resp.groupedByType[.magnet]?.first)
      #expect(magnetItem.type == .magnet)
      #expect(magnetItem.magnetUrl == magnetItem.url)

      // 即使只把 Pan115Item 的 magnetUrl 喂给采集器，PansouItem.urls 绝不进入离线采集
      let offlineCollected = OfflineUrlValidator.collectOfflineUrls(
        magnetUrl: pan115Item.magnetUrl,
        magnetUrls: []
      )
      #expect(offlineCollected.validUrls.isEmpty)
    }

    @Test func shareSnapProbeCachesSuccessAndReportsExpiredShares() async throws {
      let client = PansouClient(
        baseURL: "https://pansou.example.test",
        configuration: MockURLProtocol.makeConfiguration(),
        snapBatchDelay: .milliseconds(1)
      )

      MockURLProtocol.reset { captured in
        let url = captured.request.url!
        let comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let code = comps?.queryItems?.first(where: { $0.name == "share_code" })?.value ?? ""
        if code == "bad" {
          return MockURLProtocol.jsonResponse(
            url: url,
            json: #"{"state":false,"error":"分享已取消"}"#
          )
        }
        return MockURLProtocol.jsonResponse(
          url: url,
          json: """
            {
              "state": true,
              "data": {
                "count": 4,
                "shareinfo": {
                  "share_title": "Sample-\(code)",
                  "file_size": 2147483648
                }
              }
            }
            """
        )
      }

      let results = await client.probeShareSnapshots([
        ("good1", "1234"),
        ("good2", nil),
        ("good3", nil),
        ("bad", nil),
        ("good1", "1234"),  // 重复 code 去重且命中缓存
      ])
      #expect(results.count == 4)
      #expect(results["good1"]?.isValid == true)
      #expect(results["good1"]?.formattedSize == "2.00 GB")
      #expect(results["good1"]?.fileCount == 4)
      #expect(results["bad"]?.isValid == false)
      #expect(results["bad"]?.errorMessage == "分享已取消")
      #expect(MockURLProtocol.requests().count == 4)

      // 再次请求 good1 必须完全命中内存缓存（不新增网络请求）
      let cached = try await client.fetchShareSnap(shareCode: "good1", receiveCode: "1234")
      #expect(cached.title == "Sample-good1")
      #expect(MockURLProtocol.requests().count == 4)
    }
  }
}
