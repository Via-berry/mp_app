import Foundation
import Testing

@testable import OmniHubKit

extension OmniHubNetworkTests {
  /// 癫影网关客户端离线测试（使用 MockURLProtocol，不访问真实网络）。
  @Suite(.serialized)
  struct Dian115ClientTests {
    @Test func healthAndStatusAndTodaySignedParsing() async throws {
      let client = Dian115Client(
        baseURL: "https://dian115.example.test",
        configuration: MockURLProtocol.makeConfiguration()
      )

      MockURLProtocol.reset { captured in
        let url = captured.request.url!
        if url.path == "/health" {
          return MockURLProtocol.jsonResponse(
            url: url,
            json: #"{"status":"healthy","initialized":true}"#
          )
        }
        if url.path == "/api/status" {
          return MockURLProtocol.jsonResponse(
            url: url,
            json: """
              {
                "service": "dian115",
                "is_authenticated": true,
                "account": {
                  "nickname": "Tester",
                  "points": 120,
                  "vip": true,
                  "last_signin_date": "2026-11-26 08:30:00",
                  "consecutive_signin": 5
                },
                "proxy": {"enabled": true}
              }
              """
          )
        }
        throw URLError(.badURL)
      }

      let health = try await client.health()
      #expect(health.isHealthy)

      let status = try await client.status()
      #expect(status.isAuthenticated)
      #expect(status.points == 120)
      #expect(status.isVip)
      #expect(status.account?.nickname == "Tester")
      #expect(status.account?.consecutiveSignin == 5)

      var comps = DateComponents(year: 2026, month: 11, day: 26, hour: 22, minute: 0)
      comps.timeZone = TimeZone(secondsFromGMT: 8 * 3600)
      let sameDay = Calendar(identifier: .gregorian).date(from: comps)!
      #expect(status.isTodaySigned(now: sameDay, timeZone: TimeZone(secondsFromGMT: 8 * 3600)!))

      let nextDay = sameDay.addingTimeInterval(24 * 60 * 60)
      #expect(!status.isTodaySigned(now: nextDay, timeZone: TimeZone(secondsFromGMT: 8 * 3600)!))

      let firstReq = try #require(MockURLProtocol.requests().first?.request)
      #expect(firstReq.value(forHTTPHeaderField: "Accept") == "application/json")
      #expect(firstReq.value(forHTTPHeaderField: "User-Agent") == "OmnihubMobile/1.0")
    }

    @Test func mediaSharesFallbackByTitleAndFilterSortAndCacheRefresh() async throws {
      let clock = TestClock()
      let unlockCache = UnlockCache(
        storage: InMemoryOmniHubKeyValueStore(),
        now: { clock.now() }
      )
      let client = Dian115Client(
        baseURL: "https://dian115.example.test",
        unlockCache: unlockCache,
        configuration: MockURLProtocol.makeConfiguration()
      )

      MockURLProtocol.reset { captured in
        let url = captured.request.url!
        if url.path == "/api/search" {
          return MockURLProtocol.jsonResponse(
            url: url,
            json: """
              {
                "query": "沙丘",
                "page": 1,
                "total_results": 1,
                "results": [{
                  "tmdb_id": 438631,
                  "title": "沙丘",
                  "year": 2021,
                  "media_type": "movie",
                  "vote_average": 7.8
                }]
              }
              """
          )
        }
        if url.path == "/api/media/shares" {
          return MockURLProtocol.jsonResponse(
            url: url,
            json: """
              {
                "available_seasons": [{"season": 1, "share_count": 2}],
                "shares_count": 2,
                "total_shares_count": 2,
                "shares": [
                  {
                    "id": "s-4k",
                    "share_kind": "115",
                    "share_kind_label": "115分享",
                    "season": 1,
                    "seasons": "1,2-3",
                    "resolution": "2160p",
                    "has_chinese_subtitle": true,
                    "total_size_bytes": 2000,
                    "use_count": 10,
                    "created_at": "2026-11-20",
                    "is_unlocked": true,
                    "url_115": "https://115.com/s/sw4k?pwd=9999",
                    "receive_code": "9999"
                  },
                  {
                    "id": "s-mag",
                    "share_kind": "magnet",
                    "share_kind_label": "磁力离线",
                    "resolution": "1080p",
                    "has_chinese_subtitle": false,
                    "total_size_bytes": 5000,
                    "use_count": 99,
                    "created_at": "2026-11-25",
                    "is_unlocked": false,
                    "tag_raw": "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567"
                  }
                ]
              }
              """
          )
        }
        throw URLError(.badURL)
      }

      let (resolvedId, response) = try await client.mediaSharesWithFallback(
        title: "沙丘",
        tmdbId: nil,
        mediaType: "movie"
      )
      #expect(resolvedId == 438631)
      #expect(response.shares.count == 2)
      // 已解锁条目自动写入 24h 缓存
      #expect(unlockCache.get(shareId: "s-4k")?.shareUrl == "https://115.com/s/sw4k?pwd=9999")

      // 兼容 share_kind == "magnet" 且从 tag_raw 抽取 magnet:?
      let magItem = try #require(response.shares.last)
      #expect(magItem.isMagnet)
      #expect(
        magItem.resolvedOfflineUrls
          == ["magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567"]
      )

      // 筛选与排序
      let only4K = Dian115ShareFilterOptions(resolution: .ultraHD4K, channel: .pan115, season: 2)
        .apply(to: response.shares)
      #expect(only4K.map(\.id) == ["s-4k"])

      let byHeat = Dian115ShareFilterOptions(sortOrder: .useDesc).apply(to: response.shares)
      #expect(byHeat.map(\.id) == ["s-mag", "s-4k"])
    }

    @Test func unlockShareHandlesTurnstileAndFallbackRequeryAndCaching() async throws {
      let unlockCache = UnlockCache(storage: InMemoryOmniHubKeyValueStore())
      let client = Dian115Client(
        baseURL: "https://dian115.example.test",
        unlockCache: unlockCache,
        configuration: MockURLProtocol.makeConfiguration()
      )

      // 1. turnstile_required 必须抛 turnstileRequired
      MockURLProtocol.reset { captured in
        MockURLProtocol.jsonResponse(
          url: captured.request.url!,
          json: #"{"code":"turnstile_required","message":"需要人机验证"}"#
        )
      }
      await #expect(throws: Dian115Error.turnstileRequired(message: "需要人机验证")) {
        try await client.unlockShare(shareId: "s1")
      }

      // 2. code == "ok" 但缺链接时回退重查 /api/media/shares 匹配 share_id，随后刷新 /api/status 并缓存
      MockURLProtocol.reset { captured in
        let url = captured.request.url!
        if url.path == "/api/shares/unlock" {
          return MockURLProtocol.jsonResponse(
            url: url,
            json: #"{"code":"ok","code_pwd":"7788","cost":5}"#
          )
        }
        if url.path == "/api/media/shares" {
          return MockURLProtocol.jsonResponse(
            url: url,
            json: """
              {
                "available_seasons": [],
                "shares_count": 1,
                "total_shares_count": 1,
                "shares": [{
                  "id": "s1",
                  "share_kind": "115",
                  "share_url": "https://115.com/s/swrecovered",
                  "share_code": "swrecovered"
                }]
              }
              """
          )
        }
        if url.path == "/api/status" {
          return MockURLProtocol.jsonResponse(
            url: url, json: #"{"is_authenticated":true,"points":95}"#)
        }
        throw URLError(.badURL)
      }

      let unlocked = try await client.unlockShare(
        shareId: "s1",
        turnstileToken: "cf-tok",
        tmdbId: 100,
        mediaType: "movie"
      )
      #expect(unlocked.isSuccess)
      #expect(unlocked.shareUrl == "https://115.com/s/swrecovered")
      #expect(unlocked.receiveCode == "7788")
      #expect(unlocked.pointsCost == 5)
      #expect(unlockCache.get(shareId: "s1") == unlocked)
      #expect(
        MockURLProtocol.requests().map(\.request.url?.path) == [
          "/api/shares/unlock", "/api/media/shares", "/api/status",
        ])
    }

    @Test func signinDistinguishesOkAlreadySignedAndFailure() async throws {
      let client = Dian115Client(
        baseURL: "https://dian115.example.test",
        configuration: MockURLProtocol.makeConfiguration()
      )

      MockURLProtocol.reset { captured in
        MockURLProtocol.jsonResponse(
          url: captured.request.url!,
          json: #"{"code":"already_signed","points_added":0,"message":"今日已签"}"#
        )
      }
      let already = try await client.signin(mode: .lucky)
      #expect(already.isSuccess)
      #expect(already.isAlreadySigned)

      MockURLProtocol.reset { captured in
        MockURLProtocol.jsonResponse(
          url: captured.request.url!,
          json: #"{"code":"not_authenticated","points_added":0,"message":"未登录"}"#
        )
      }
      await #expect(
        throws: Dian115Error.signinFailed(code: "not_authenticated", message: "未登录")
      ) {
        try await client.signin()
      }
    }

    @Test func authSessionRejectsEmptyCookiesAndRetriesOnceOnTimeout() async throws {
      let client = Dian115Client(
        baseURL: "https://dian115.example.test",
        configuration: MockURLProtocol.makeConfiguration(),
        authSessionRetryDelay: .milliseconds(5)
      )

      // 禁止提交空 cookies（0 次网络请求）
      MockURLProtocol.reset { _ in throw URLError(.badURL) }
      await #expect(throws: Dian115Error.emptyCookies) {
        try await client.submitAuthSession(cookies: [])
      }
      #expect(MockURLProtocol.requests().isEmpty)

      // 首次超时后自动重试 1 次成功
      let lock = NSLock()
      nonisolated(unsafe) var attempt = 0
      MockURLProtocol.reset { captured in
        lock.lock()
        attempt += 1
        let currentAttempt = attempt
        lock.unlock()
        if currentAttempt == 1 {
          throw URLError(.timedOut)
        }
        return MockURLProtocol.jsonResponse(
          url: captured.request.url!,
          json: #"{"success":true,"message":"ok"}"#
        )
      }

      let cookie = Dian115AuthCookieItem(name: "portal", value: "abc", domain: "m.dian115.com")
      let resp = try await client.submitAuthSession(cookies: [cookie])
      #expect(resp.success)
      #expect(MockURLProtocol.requests().count == 2)

      // HTTP 500 与 非法 JSON 与 success == false 均不重试
      MockURLProtocol.reset { captured in
        MockURLProtocol.jsonResponse(
          url: captured.request.url!, statusCode: 500, json: "server error")
      }
      await #expect(throws: Dian115Error.httpError(statusCode: 500, message: "server error")) {
        try await client.submitAuthSession(cookies: [cookie])
      }
      #expect(MockURLProtocol.requests().count == 1)

      MockURLProtocol.reset { captured in
        MockURLProtocol.jsonResponse(url: captured.request.url!, statusCode: 200, json: "{not json")
      }
      do {
        _ = try await client.health()
        Issue.record("预期非法 JSON 抛出错误")
      } catch let error as Dian115Error {
        if case .invalidJSON = error {
        } else {
          Issue.record("错误类型不符: \(error)")
        }
      }
    }
  }
}
