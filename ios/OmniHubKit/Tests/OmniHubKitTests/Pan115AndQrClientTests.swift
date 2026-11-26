import Foundation
import Testing

@testable import OmniHubKit

extension OmniHubNetworkTests {
  /// 115 凭证探针、网关代理转存/直连兜底与 115 四设备扫码登录离线测试。
  @Suite(.serialized)
  struct Pan115AndQrClientTests {
    @Test func mediaTypeHelperRoutesMovieAndTvCidsCorrectly() {
      let tvShareBySeason = Dian115ShareItem(id: "1", season: 2)
      #expect(!Pan115MediaTypeHelper.isMovieType(mediaType: "movie", shareItem: tvShareBySeason))
      #expect(
        Pan115MediaTypeHelper.targetCid(mediaType: "movie", shareItem: tvShareBySeason)
          == Pan115Defaults.tvCid
      )

      let tvShareBySeasonsText = Dian115ShareItem(id: "2", seasons: "1,2")
      #expect(!Pan115MediaTypeHelper.isMovieType(mediaType: nil, shareItem: tvShareBySeasonsText))

      let tvShareByEpisodes = Dian115ShareItem(id: "3", episodeCount: 12)
      #expect(!Pan115MediaTypeHelper.isMovieType(mediaType: nil, shareItem: tvShareByEpisodes))

      #expect(Pan115MediaTypeHelper.targetCid(mediaType: "电影") == Pan115Defaults.movieCid)
      #expect(Pan115MediaTypeHelper.targetCid(mediaType: "剧集") == Pan115Defaults.tvCid)
    }

    @Test func probeCheckSetsOnlineAndOfflineWithoutTouchingRealKeychain() async throws {
      let keychain = Pan115KeychainStore(backend: InMemoryPan115KeychainStore())
      let settings = OmniHubSettingsStore(storage: InMemoryOmniHubKeyValueStore())
      let client = Pan115Client(
        keychainStore: keychain,
        settingsStore: settings,
        configuration: MockURLProtocol.makeConfiguration(),
        offlineThrottleDelay: .milliseconds(1)
      )

      // 无 Cookie 直接离线，零网络请求
      MockURLProtocol.reset { _ in throw URLError(.badURL) }
      #expect(try await client.checkCredentialStatus() == .offline)
      #expect(client.credentialStatus == .offline)
      #expect(MockURLProtocol.requests().isEmpty)

      try keychain.saveVerifiedCookie("UID=123; CID=456; SEID=789")

      // state == true -> online，同时核对探针精确路径、参数与 Cookie 头
      MockURLProtocol.reset { captured in
        MockURLProtocol.jsonResponse(url: captured.request.url!, json: #"{"state":true}"#)
      }
      #expect(try await client.checkCredentialStatus() == .online)
      #expect(client.credentialStatus == .online)
      let probeReq = try #require(MockURLProtocol.requests().first?.request)
      #expect(probeReq.url?.absoluteString == Pan115Client.probeURLString)
      #expect(probeReq.value(forHTTPHeaderField: "Cookie") == "UID=123; CID=456; SEID=789")

      // errno == 99 -> offline
      MockURLProtocol.reset { captured in
        MockURLProtocol.jsonResponse(
          url: captured.request.url!,
          json: #"{"state":false,"errno":99,"error":"请先登录"}"#
        )
      }
      #expect(try await client.checkCredentialStatus() == .offline)
      #expect(client.credentialStatus == .offline)

      // 非 JSON 文本含 "请重新登录" -> offline
      MockURLProtocol.reset { captured in
        MockURLProtocol.jsonResponse(url: captured.request.url!, json: "请重新登录后再试")
      }
      #expect(try await client.checkCredentialStatus() == .offline)
      #expect(client.credentialStatus == .offline)

      // HTTP 401 -> offline
      MockURLProtocol.reset { captured in
        MockURLProtocol.jsonResponse(url: captured.request.url!, statusCode: 401, json: "{}")
      }
      #expect(try await client.checkCredentialStatus() == .offline)
      #expect(client.credentialStatus == .offline)
    }

    @Test func gatewayCredentialInvalidDoesNotFallbackToDirect() async throws {
      let keychain = Pan115KeychainStore(
        backend: InMemoryPan115KeychainStore(initialCookie: "UID=1; CID=2; SEID=3")
      )
      let settings = OmniHubSettingsStore(storage: InMemoryOmniHubKeyValueStore())
      let client = Pan115Client(
        keychainStore: keychain,
        settingsStore: settings,
        configuration: MockURLProtocol.makeConfiguration(),
        offlineThrottleDelay: .milliseconds(1)
      )

      for (errno, msg) in [(990002, "未登录"), (4_100_026, "需要验证账号"), (911, "登录已超时")] {
        MockURLProtocol.reset { captured in
          MockURLProtocol.jsonResponse(
            url: captured.request.url!,
            json: #"{"state":false,"errno":\#(errno),"message":"\#(msg)"}"#
          )
        }

        do {
          _ = try await client.transfer(
            mediaType: "movie",
            shareUrl: "https://115.com/s/sw123?password=abcd"
          )
          Issue.record("预期抛出 credentialOffline")
        } catch let error as Pan115Error {
          guard case .credentialOffline(let err, _) = error else {
            Issue.record("错误类型不符: \(error)")
            continue
          }
          #expect(err == errno)
        }

        #expect(client.credentialStatus == .offline)
        // 严禁走直连兜底（仅发过 1 次网关请求）
        #expect(MockURLProtocol.requests().count == 1)
        #expect(
          MockURLProtocol.requests().first?.request.url?.path == "/dian115/api/pan115/transfer")
      }

      // 网关 HTTP 401 返回 JSON errno 990002（无中文关键字）同样严禁走直连兜底
      MockURLProtocol.reset { captured in
        MockURLProtocol.jsonResponse(
          url: captured.request.url!,
          statusCode: 401,
          json: #"{"state":false,"errno":990002,"message":"cookie expired"}"#
        )
      }
      await #expect(
        throws: Pan115Error.credentialOffline(errno: 990002, message: "cookie expired")
      ) {
        try await client.transfer(
          mediaType: "movie",
          shareUrl: "https://115.com/s/sw123?password=abcd"
        )
      }
      #expect(MockURLProtocol.requests().count == 1)

      // 网关返回中文关键词（无 errno）同样严禁走直连兜底
      MockURLProtocol.reset { captured in
        MockURLProtocol.jsonResponse(
          url: captured.request.url!,
          json: #"{"state":false,"message":"登录已超时，请更新"}"#
        )
      }
      await #expect(
        throws: Pan115Error.credentialOffline(errno: nil, message: "登录已超时，请更新")
      ) {
        try await client.transfer(
          mediaType: "movie",
          shareUrl: "https://115.com/s/sw123?password=abcd"
        )
      }
      #expect(MockURLProtocol.requests().count == 1)

      // 既无分享链接也无离线链接时直接拦截，零网络请求
      MockURLProtocol.reset { _ in throw URLError(.badURL) }
      await #expect(throws: Pan115Error.invalidOfflineUrls(OfflineUrlCollectionResult())) {
        try await client.transfer(mediaType: "movie")
      }
      #expect(MockURLProtocol.requests().isEmpty)
    }

    @Test func nonCredentialGatewayFailureFallsBackToDirectOfflineAndShare() async throws {
      let keychain = Pan115KeychainStore(
        backend: InMemoryPan115KeychainStore(initialCookie: "UID=1; CID=2; SEID=3")
      )
      let settings = OmniHubSettingsStore(storage: InMemoryOmniHubKeyValueStore())
      let sleepClock = RecordedSleepClock()
      let client = Pan115Client(
        keychainStore: keychain,
        settingsStore: settings,
        configuration: MockURLProtocol.makeConfiguration(),
        sleep: { try await sleepClock.sleep($0) }
      )

      // 1. 网关 502 后回落 115 直连离线（errcode == 10008 记为已存在成功，多链接固定 120ms 间隔）
      let validMag1 = "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567"
      let validMag2 = "magnet:?xt=urn:btih:fedcba9876543210fedcba9876543210fedcba98"
      let blockedPan = "https://115.com/s/swShouldBeBlocked"

      MockURLProtocol.reset { captured in
        let url = captured.request.url!
        if url.path == "/dian115/api/pan115/transfer" {
          return MockURLProtocol.jsonResponse(url: url, statusCode: 502, json: "bad gateway")
        }
        if url.host == "115.com" && url.path.hasPrefix("/web/lixian") {
          let form = captured.formDictionary()
          if form["url"] == validMag1 {
            return MockURLProtocol.jsonResponse(url: url, json: #"{"state":true}"#)
          }
          return MockURLProtocol.jsonResponse(url: url, json: #"{"state":false,"errcode":10008}"#)
        }
        throw URLError(.badURL)
      }

      let offlineRes = try await client.transfer(
        mediaType: "movie",
        magnetUrls: [validMag1, validMag2, blockedPan]
      )
      #expect(offlineRes.success)
      #expect(offlineRes.usedDirectFallback)
      #expect(offlineRes.addedCount == 1)
      #expect(offlineRes.alreadyExistsCount == 1)
      #expect(offlineRes.offlineCollectionReport?.panShareUrls == [blockedPan])
      #expect(sleepClock.sleeps == [.milliseconds(120)])

      // 1b. 直连离线返回 errno == 911 / 990002 时标记凭证离线
      MockURLProtocol.reset { captured in
        MockURLProtocol.jsonResponse(
          url: captured.request.url!,
          json: #"{"state":false,"errno":911,"error_msg":"请重新登录"}"#
        )
      }
      await #expect(throws: Pan115Error.credentialOffline(errno: 911, message: "请重新登录")) {
        try await client.addOfflineDirect(urls: [validMag1], cid: Pan115Defaults.movieCid, cookie: "UID=1")
      }
      #expect(client.credentialStatus == .offline)

      // 2. 网关失败后回落 115 直连分享（验证 Referer 与 file_id 逗号拼接）
      MockURLProtocol.reset { captured in
        let url = captured.request.url!
        if url.path == "/dian115/api/pan115/transfer" {
          throw URLError(.timedOut)
        }
        if url.host == "webapi.115.com" && url.path == "/share/snap" {
          return MockURLProtocol.jsonResponse(
            url: url,
            json: #"{"state":true,"data":{"list":[{"file_id":"f1"},{"fid":"f2"},{"cid":"c3"}]}}"#
          )
        }
        if url.host == "webapi.115.com" && url.path == "/share/receive" {
          return MockURLProtocol.jsonResponse(url: url, json: #"{"state":true}"#)
        }
        throw URLError(.badURL)
      }

      let shareRes = try await client.transfer(
        mediaType: "tv",
        shareUrl: "https://115.com/s/sw777?password=pass"
      )
      #expect(shareRes.success)
      #expect(shareRes.usedDirectFallback)
      #expect(shareRes.addedCount == 3)

      let receiveReq = try #require(MockURLProtocol.requests().last)
      #expect(
        receiveReq.request.value(forHTTPHeaderField: "Referer")
          == "https://115.com/s/sw777?password=pass"
      )
      let form = receiveReq.formDictionary()
      #expect(form["share_code"] == "sw777")
      #expect(form["receive_code"] == "pass")
      #expect(form["file_id"] == "f1,f2,c3")
      #expect(form["cid"] == Pan115Defaults.tvCid)
    }

    @Test func qrLoginSupportsAllFourDeviceIdentitiesAnd120sTTLAndMax3Refreshes() async throws {
      let clock = TestClock()
      let client = One115QrLoginClient(
        configuration: MockURLProtocol.makeConfiguration(),
        now: { clock.now() },
        deviceIdGenerator: { "0123456789abcdef0123456789abcdef" },
        pollDelay: .milliseconds(1)
      )

      // 1. 验证 4 种设备身份精确参数与 UID/CID/SEID 提取
      for deviceType in Pan115DeviceType.allCases {
        MockURLProtocol.reset { captured in
          let url = captured.request.url!
          return MockURLProtocol.jsonResponse(
            url: url,
            json: """
              {
                "state": true,
                "data": {
                  "cookie": {
                    "UID": "u100",
                    "CID": "c200",
                    "SEID": "s300"
                  }
                }
              }
              """
          )
        }

        let loginRes = try await client.exchangeCookie(uid: "qr-uid-1", deviceType: deviceType)
        #expect(loginRes.uid == "u100")
        #expect(loginRes.cid == "c200")
        #expect(loginRes.seid == "s300")
        #expect(loginRes.cookieString.contains("UID=u100"))
        #expect(loginRes.cookieString.contains("CID=c200"))
        #expect(loginRes.cookieString.contains("SEID=s300"))

        let captured = try #require(MockURLProtocol.requests().first)
        #expect(
          captured.request.url?.path
            == "/app/1.0/\(deviceType.channel)/\(deviceType.channelVer)/login/qrcode"
        )
        let form = captured.formDictionary()
        #expect(form["country"] == "CN")
        #expect(form["account"] == "qr-uid-1")
        #expect(form["passwd"] == "qr-uid-1")
        #expect(form["device_id"] == "0123456789abcdef0123456789abcdef")
        #expect(form["device"] == deviceType.device)
        #expect(form["os"] == deviceType.os)
        #expect(form["version"] == deviceType.version)
        #expect(form["app"] == deviceType.app)
      }

      // 2. 缺失 SEID 必须报错 incompleteCookie
      MockURLProtocol.reset { captured in
        MockURLProtocol.jsonResponse(
          url: captured.request.url!,
          json: #"{"state":true,"data":{"cookie":{"UID":"u1","CID":"c2"}}}"#
        )
      }
      await #expect(throws: One115QrLoginError.incompleteCookie) {
        try await client.exchangeCookie(uid: "qr-uid-1", deviceType: .ios)
      }

      // 3. 验证 120s TTL 本地判定
      let token = One115QrToken(uid: "u1", time: 1000, sign: "sig", fetchedAt: clock.now())
      #expect(token.qrContentUrl == "https://115.com/scan/dg-u1")
      clock.advance(by: 119)
      #expect(!token.isExpired(now: clock.now()))
      clock.advance(by: 1)
      #expect(token.isExpired(now: clock.now()))
      // 已超 120s 时 pollStatus 直接判定 expired 而不发无意义网络请求
      MockURLProtocol.reset { _ in throw URLError(.badURL) }
      #expect(try await client.pollStatus(token: token) == .expired)
      #expect(MockURLProtocol.requests().isEmpty)

      // 4. 验证最多自动刷新 3 次，第 4 次过期抛 maxRefreshExceeded
      MockURLProtocol.reset { captured in
        let url = captured.request.url!
        if url.path == "/api/1.0/web/1.0/token" {
          return MockURLProtocol.jsonResponse(
            url: url,
            json: #"{"data":{"uid":"uid-refreshed","time":1700000000,"sign":"s"}}"#
          )
        }
        if url.path.hasPrefix("/get/status") {
          return MockURLProtocol.jsonResponse(
            url: url, json: #"{"state":true,"data":{"status":-1}}"#)
        }
        throw URLError(.badURL)
      }

      nonisolated(unsafe) var refreshIndices: [Int] = []
      await #expect(throws: One115QrLoginError.maxRefreshExceeded) {
        try await client.pollUntilConfirmed(
          deviceType: .web,
          onTokenUpdated: { _, refreshCount in
            refreshIndices.append(refreshCount)
          }
        )
      }
      // 初始 0 + 自动刷新 1, 2, 3 共 4 个 token
      #expect(refreshIndices == [0, 1, 2, 3])
    }

    @Test func qrPollStatusMappingAndScenePhaseRecoveryStateMachine() async throws {
      let clock = TestClock()
      let client = One115QrLoginClient(
        configuration: MockURLProtocol.makeConfiguration(),
        now: { clock.now() },
        deviceIdGenerator: { "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" },
        pollDelay: .milliseconds(1)
      )

      // 1. 验证 status 值 0 / 1 / 2 / -1 / -2 / state=false 与 query 参数
      let token = One115QrToken(uid: "u-map", time: 1_700_000_000, sign: "sig-m", fetchedAt: clock.now())
      for (payload, expected) in [
        (#"{"state":true,"data":{"status":0}}"#, One115QrStatus.waiting),
        (#"{"state":true,"data":{"status":1}}"#, One115QrStatus.scanned),
        (#"{"state":true,"data":{"status":2}}"#, One115QrStatus.confirmed),
        (#"{"state":true,"data":{"status":-1}}"#, One115QrStatus.expired),
        (#"{"state":true,"data":{"status":-2}}"#, One115QrStatus.expired),
        (#"{"state":false,"data":{"status":0}}"#, One115QrStatus.expired),
      ] {
        MockURLProtocol.reset { captured in
          MockURLProtocol.jsonResponse(url: captured.request.url!, json: payload)
        }
        #expect(try await client.pollStatus(token: token) == expected)
        let req = try #require(MockURLProtocol.requests().first?.request)
        let comps = try #require(URLComponents(url: req.url!, resolvingAgainstBaseURL: false))
        #expect(comps.queryItems?.first(where: { $0.name == "uid" })?.value == "u-map")
        #expect(comps.queryItems?.first(where: { $0.name == "time" })?.value == "1700000000")
        #expect(comps.queryItems?.first(where: { $0.name == "sign" })?.value == "sig-m")
        #expect(comps.queryItems?.first(where: { $0.name == "_" })?.value != nil)
      }

      // 2. 验证字符串形式 cookie 与数字字典形式 cookie 均可解析出 UID/CID/SEID
      MockURLProtocol.reset { captured in
        MockURLProtocol.jsonResponse(
          url: captured.request.url!,
          json: #"{"state":true,"data":{"cookie":"UID=u_str; CID=c_str; SEID=s_str"}}"#
        )
      }
      let strCookieRes = try await client.exchangeCookie(uid: "u-map", deviceType: .android)
      #expect(strCookieRes.uid == "u_str")
      #expect(strCookieRes.cid == "c_str")
      #expect(strCookieRes.seid == "s_str")

      // 3. scenePhase 回到 .active 时补轮询状态机：waiting -> scanned -> 后台授权后恢复直接确认
      let phaseLock = NSLock()
      nonisolated(unsafe) var statusSeq = [0, 1, 2]
      MockURLProtocol.reset { captured in
        let url = captured.request.url!
        if url.path == "/api/1.0/web/1.0/token" {
          return MockURLProtocol.jsonResponse(
            url: url,
            json: #"{"data":{"uid":"qr-sm-1","time":1700000000,"sign":"sig-1"}}"#
          )
        }
        if url.path.hasPrefix("/get/status") {
          phaseLock.lock()
          let nextStatus = statusSeq.isEmpty ? 2 : statusSeq.removeFirst()
          phaseLock.unlock()
          return MockURLProtocol.jsonResponse(
            url: url,
            json: #"{"state":true,"data":{"status":\#(nextStatus)}}"#
          )
        }
        if url.path.hasSuffix("/login/qrcode") {
          return MockURLProtocol.jsonResponse(
            url: url,
            json: #"{"state":true,"data":{"cookie":{"UID":"u9","CID":"c9","SEID":"s9"}}}"#
          )
        }
        throw URLError(.badURL)
      }

      let stateMachine = One115QrLoginStateMachine(client: client, deviceType: .ios)
      let started = await stateMachine.start()
      guard case .polling(let initialToken, .waiting, 0) = started else {
        Issue.record("预期进入初始轮询 waiting 状态: \(started)")
        return
      }
      #expect(initialToken.uid == "qr-sm-1")

      // 首次轮询仍为 waiting
      let step1 = await stateMachine.pollOnce()
      #expect(step1 == .polling(token: initialToken, status: .waiting, refreshCount: 0))

      // 第二次轮询变为 scanned
      let step2 = await stateMachine.pollOnce()
      #expect(step2 == .polling(token: initialToken, status: .scanned, refreshCount: 0))

      // 用户切去 115 App 授权并切回前台（scenePhase -> .active），补轮询立即确认换取 Cookie
      let resumed = await stateMachine.handleSceneDidBecomeActive()
      #expect(
        resumed
          == .confirmed(
            One115QrLoginResult(
              cookieString: "UID=u9; CID=c9; SEID=s9",
              uid: "u9",
              cid: "c9",
              seid: "s9"
            )
          )
      )

      // 已确认后再触发 scenePhase -> .active 不应发出多余请求
      let requestCountAtConfirm = MockURLProtocol.requests().count
      let redundant = await stateMachine.handleSceneDidBecomeActive()
      #expect(redundant == resumed)
      #expect(MockURLProtocol.requests().count == requestCountAtConfirm)

      // 4. 验证后台超时 > 120s 后切回前台自动刷新令牌，最多 3 次，第 4 次过期转 failed(.maxRefreshExceeded)
      let tokenCounterLock = NSLock()
      nonisolated(unsafe) var issuedCount = 0
      MockURLProtocol.reset { captured in
        let url = captured.request.url!
        if url.path == "/api/1.0/web/1.0/token" {
          tokenCounterLock.lock()
          issuedCount += 1
          let idx = issuedCount
          tokenCounterLock.unlock()
          return MockURLProtocol.jsonResponse(
            url: url,
            json: #"{"data":{"uid":"qr-exp-\#(idx)","time":1700000000,"sign":"sig-\#(idx)"}}"#
          )
        }
        throw URLError(.badURL)
      }

      let expiryMachine = One115QrLoginStateMachine(client: client, deviceType: .web)
      _ = await expiryMachine.start()
      for expectedRefresh in 1...3 {
        clock.advance(by: 120)
        let nextState = await expiryMachine.handleSceneDidBecomeActive()
        guard case .polling(let refreshedToken, .waiting, expectedRefresh) = nextState else {
          Issue.record("预期第 \(expectedRefresh) 次自动刷新后恢复 waiting，实际: \(nextState)")
          return
        }
        #expect(refreshedToken.uid == "qr-exp-\(expectedRefresh + 1)")
      }

      clock.advance(by: 120)
      let finalState = await expiryMachine.handleSceneDidBecomeActive()
      #expect(finalState == .failed(.maxRefreshExceeded))
    }
  }
}
