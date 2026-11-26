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
      #expect(Dian115StatusResponse.offlineFallback.service == "offline")
      #expect(!Dian115StatusResponse.offlineFallback.isAuthenticated)

      var comps = DateComponents(year: 2026, month: 11, day: 26, hour: 22, minute: 0)
      comps.timeZone = TimeZone(secondsFromGMT: 8 * 3600)
      let sameDay = Calendar(identifier: .gregorian).date(from: comps)!
      #expect(status.isTodaySigned(now: sameDay, timeZone: TimeZone(secondsFromGMT: 8 * 3600)!))

      let nextDay = sameDay.addingTimeInterval(24 * 60 * 60)
      #expect(!status.isTodaySigned(now: nextDay, timeZone: TimeZone(secondsFromGMT: 8 * 3600)!))

      let requests = MockURLProtocol.requests()
      #expect(requests.map(\.request.url?.path) == ["/health", "/api/status"])
      let firstReq = try #require(requests.first?.request)
      #expect(firstReq.value(forHTTPHeaderField: "Accept") == "application/json")
      #expect(firstReq.value(forHTTPHeaderField: "User-Agent") == "OmnihubMobile/1.0")
    }

    @Test func mediaSharesSupportsOfflineKindMagnetFallbackAndFilters() async throws {
      let client = Dian115Client(
        baseURL: "https://dian115.example.test",
        configuration: MockURLProtocol.makeConfiguration()
      )

      MockURLProtocol.reset { captured in
        let url = captured.request.url!
        return MockURLProtocol.jsonResponse(
          url: url,
          json: """
            {
              "available_seasons": [{"season": 1, "share_count": 2}],
              "shares_count": 2,
              "total_shares_count": 2,
              "shares": [
                {
                  "id": "s-offline",
                  "share_kind": "offline",
                  "share_kind_label": "离线任务",
                  "resolution": "1080P",
                  "has_chinese_subtitle": false,
                  "total_size_bytes": 1500,
                  "use_count": 20,
                  "created_at": "2026-11-24",
                  "is_unlocked": true,
                  "magnet_url": "",
                  "magnet": "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567",
                  "magnet_urls": ["ed2k://|file|demo.mkv|1024|0123456789ABCDEF0123456789ABCDEF|/"]
                },
                {
                  "id": "s-115-label",
                  "share_kind": "",
                  "share_kind_label": "115网盘",
                  "resolution": "1080p",
                  "has_chinese_subtitle": true,
                  "total_size_bytes": 3000,
                  "use_count": 5,
                  "created_at": "2026-11-25",
                  "is_unlocked": true,
                  "share_url": "https://115.com/s/sw1080?password=1234",
                  "url_115": "https://115.com/s/legacy"
                }
              ]
            }
            """
        )
      }

      let resp = try await client.mediaShares(tmdbId: 550, mediaType: "tv", season: 1)
      let req = try #require(MockURLProtocol.requests().first?.request)
      let comps = try #require(URLComponents(url: req.url!, resolvingAgainstBaseURL: false))
      #expect(comps.path == "/api/media/shares")
      #expect(comps.queryItems?.first(where: { $0.name == "tmdb_id" })?.value == "550")
      #expect(comps.queryItems?.first(where: { $0.name == "media_type" })?.value == "tv")
      #expect(comps.queryItems?.first(where: { $0.name == "season" })?.value == "1")

      let offlineItem = try #require(resp.shares.first(where: { $0.id == "s-offline" }))
      #expect(offlineItem.isMagnet)
      #expect(!offlineItem.is115)
      #expect(
        offlineItem.resolvedOfflineUrls == [
          "ed2k://|file|demo.mkv|1024|0123456789ABCDEF0123456789ABCDEF|/",
          "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567",
        ])

      let panItem = try #require(resp.shares.first(where: { $0.id == "s-115-label" }))
      #expect(panItem.is115)
      #expect(panItem.resolvedShareUrl == "https://115.com/s/sw1080?password=1234")

      // 验证 1080P / offline / 中字 / 默认 sizeDesc / dateDesc
      #expect(
        Dian115ShareFilterOptions(resolution: .fullHD1080P, channel: .offline)
          .apply(to: resp.shares).map(\.id) == ["s-offline"]
      )
      #expect(
        Dian115ShareFilterOptions(chineseSubtitleOnly: true).apply(to: resp.shares).map(\.id)
          == ["s-115-label"]
      )
      #expect(Dian115ShareFilterOptions(sortOrder: .sizeDesc).apply(to: resp.shares).map(\.id) == [
        "s-115-label", "s-offline",
      ])
      #expect(Dian115ShareFilterOptions(sortOrder: .dateDesc).apply(to: resp.shares).map(\.id) == [
        "s-115-label", "s-offline",
      ])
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

      // 1. turnstile_required 与 turnstile_failed 均必须抛 turnstileRequired
      for code in ["turnstile_required", "turnstile_failed"] {
        MockURLProtocol.reset { captured in
          MockURLProtocol.jsonResponse(
            url: captured.request.url!,
            json: #"{"code":"\#(code)","message":"需要人机验证"}"#
          )
        }
        await #expect(throws: Dian115Error.turnstileRequired(message: "需要人机验证")) {
          try await client.unlockShare(shareId: "s1")
        }
      }

      // 1b. code == "success" 或空串带有效链接也视作成功；空串无链接则失败
      MockURLProtocol.reset { captured in
        let url = captured.request.url!
        if url.path == "/api/shares/unlock" {
          return MockURLProtocol.jsonResponse(
            url: url,
            json:
              #"{"code":"","url_115":"https://115.com/s/swemptycode","password":"4321","points_cost":2,"unlocked_at":1700000123000}"#
          )
        }
        return MockURLProtocol.jsonResponse(url: url, json: #"{"is_authenticated":true,"points":98}"#)
      }
      let emptyCodeRes = try await client.unlockShare(shareId: "s-empty-ok")
      #expect(emptyCodeRes.isSuccess)
      #expect(emptyCodeRes.shareUrl == "https://115.com/s/swemptycode")
      #expect(emptyCodeRes.receiveCode == "4321")
      #expect(emptyCodeRes.pointsCost == 2)
      #expect(emptyCodeRes.unlockedAtTimestamp == 1_700_000_123_000)

      MockURLProtocol.reset { captured in
        MockURLProtocol.jsonResponse(url: captured.request.url!, json: #"{"code":"","message":"缺少链接"}"#)
      }
      await #expect(throws: Dian115Error.unlockFailed(code: "", message: "缺少链接")) {
        try await client.unlockShare(shareId: "s-empty-fail")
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
          json: #"{"code":"ok","points_added":10,"message":"签到成功"}"#
        )
      }
      let okResult = try await client.signin(mode: .normal)
      #expect(okResult.isSuccess)
      #expect(!okResult.isAlreadySigned)
      #expect(okResult.pointsAdded == 10)
      let signinReq = try #require(MockURLProtocol.requests().first)
      #expect(signinReq.request.url?.path == "/api/signin")
      #expect(signinReq.jsonDictionary()?["mode"] as? String == "normal")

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

    @Test func fetchAuthCookiesSplitsForBothDian115Domains() async throws {
      let client = Dian115Client(
        baseURL: "https://dian115.example.test",
        configuration: MockURLProtocol.makeConfiguration()
      )

      MockURLProtocol.reset { captured in
        MockURLProtocol.jsonResponse(
          url: captured.request.url!,
          json: #"{"cookie_string":"portal_sid=abc123; theme=dark"}"#
        )
      }

      let resp = try await client.fetchAuthCookies()
      #expect(MockURLProtocol.requests().first?.request.url?.path == "/api/auth/cookies")
      let parsed = resp.parsedCookies()
      #expect(parsed.count == 4)
      #expect(
        parsed.contains(
          Dian115AuthCookieItem(name: "portal_sid", value: "abc123", domain: "m.dian115.com", path: "/")
        )
      )
      #expect(
        parsed.contains(
          Dian115AuthCookieItem(name: "portal_sid", value: "abc123", domain: ".dian115.com", path: "/")
        )
      )
    }

    @Test func authSessionRejectsEmptyCookiesAndRetriesOnceOnTimeout() async throws {
      let sleepClock = RecordedSleepClock()
      let client = Dian115Client(
        baseURL: "https://dian115.example.test",
        configuration: MockURLProtocol.makeConfiguration(),
        sleep: { try await sleepClock.sleep($0) }
      )
      #expect(client.authTransportTimeouts == (10, 20))

      // 禁止提交空 cookies（0 次网络请求）
      MockURLProtocol.reset { _ in throw URLError(.badURL) }
      await #expect(throws: Dian115Error.emptyCookies) {
        try await client.submitAuthSession(cookies: [])
      }
      #expect(MockURLProtocol.requests().isEmpty)

      // 首次超时后自动间隔 1s 重试 1 次成功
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
      let resp = try await client.submitAuthSession(
        cookies: [cookie],
        userData: ["portal_user": .string("u1")],
        cookieString: "portal=abc"
      )
      #expect(resp.success)
      #expect(sleepClock.sleeps == [.seconds(1)])
      let reqs = MockURLProtocol.requests()
      #expect(reqs.count == 2)
      let firstAuthReq = try #require(reqs.first)
      #expect(firstAuthReq.request.url?.path == "/api/auth/session")
      #expect(firstAuthReq.request.timeoutInterval == 10)
      let body = try #require(firstAuthReq.jsonDictionary())
      #expect(body["cookie_string"] as? String == "portal=abc")
      #expect((body["cookies"] as? [[String: Any]])?.count == 1)

      // HTTP 500、success == false、非瞬态网络错误(badURL)与非法 JSON 均不重试
      MockURLProtocol.reset { captured in
        MockURLProtocol.jsonResponse(
          url: captured.request.url!, statusCode: 500, json: "server error")
      }
      await #expect(throws: Dian115Error.httpError(statusCode: 500, message: "server error")) {
        try await client.submitAuthSession(cookies: [cookie])
      }
      #expect(MockURLProtocol.requests().count == 1)

      MockURLProtocol.reset { captured in
        MockURLProtocol.jsonResponse(
          url: captured.request.url!,
          statusCode: 200,
          json: #"{"success":false,"detail":"invalid session"}"#
        )
      }
      await #expect(throws: Dian115Error.authSessionRejected(message: "invalid session")) {
        try await client.submitAuthSession(cookies: [cookie])
      }
      #expect(MockURLProtocol.requests().count == 1)

      MockURLProtocol.reset { _ in throw URLError(.badURL) }
      do {
        _ = try await client.submitAuthSession(cookies: [cookie])
        Issue.record("预期 badURL 抛出 networkError")
      } catch let error as Dian115Error {
        if case .networkError = error {
        } else {
          Issue.record("错误类型不符: \(error)")
        }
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
