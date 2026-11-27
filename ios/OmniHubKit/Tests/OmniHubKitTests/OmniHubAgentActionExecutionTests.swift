import Foundation
import Testing

@testable import OmniHubKit

/// 验证 OmniHub Agent 动作执行的回调解析、积分守卫、认领校验、分享/离线选择、状态机流转及脱敏结果格式化。
struct OmniHubAgentActionExecutionTests {
  private static let sampleAction = OmniHubAgentAction(
    actionId: "ohact_exec_001",
    state: .proposed,
    media: OmniHubAgentMedia(
      tmdbId: 603,
      mediaType: .movie,
      title: "合成测试电影",
      year: 1999,
      season: nil
    ),
    candidate: OmniHubAgentCandidate(
      source: .dian115,
      candidateId: "ohcand_exec_001",
      displayTitle: "Synthetic.Test.Movie.2160p",
      resolution: "4K",
      hasChineseSubtitle: true,
      sizeBytes: 42_949_672_960,
      useCount: 80,
      unlockCost: 15,
      recommendation: "4K 中字"
    ),
    operation: OmniHubAgentOperation(
      kind: .unlockAndTransfer,
      target: .pan115,
      directoryKind: .movie
    ),
    risk: OmniHubAgentRisk(spendsPoints: true, writesRemoteFiles: true),
    expiresAt: 1_900_000_000
  )

  private static func makeClaim(
    actionId: String = "ohact_exec_001",
    state: OmniHubAgentActionState = .claimed,
    source: OmniHubAgentCandidateSource = .dian115,
    expiresAt: Int64 = 1_900_000_000,
    mediaType: OmniHubAgentMediaType = .movie,
    directoryKind: OmniHubAgentMediaType = .movie,
    shareId: String = "share_exec_001",
    resourceId: String? = "res_exec_001",
    shareKind: String = "115",
    season: Int? = nil,
    shareUrl: String? = nil,
    receiveCode: String? = nil,
    offlineUrls: [String] = [],
    expectedUnlockCost: Int = 15
  ) -> OmniHubAgentActionClaim {
    OmniHubAgentActionClaim(
      actionId: actionId,
      state: state,
      source: source,
      claimToken: "ohclm_synthetic_claim_token_001",
      claimVersion: 1,
      expiresAt: expiresAt,
      media: OmniHubAgentMedia(
        tmdbId: 603,
        mediaType: mediaType,
        title: mediaType == .tv ? "合成测试剧集" : "合成测试电影",
        year: 2024,
        season: season
      ),
      operation: OmniHubAgentOperation(
        kind: .unlockAndTransfer,
        target: .pan115,
        directoryKind: directoryKind
      ),
      risk: OmniHubAgentRisk(
        spendsPoints: expectedUnlockCost > 0,
        writesRemoteFiles: true
      ),
      execution: OmniHubAgentActionExecution(
        shareId: shareId,
        resourceId: resourceId,
        shareKind: shareKind,
        fileName: "Synthetic.Sample.2160p",
        season: season,
        shareUrl: shareUrl,
        receiveCode: receiveCode,
        offlineUrls: offlineUrls,
        expectedUnlockCost: expectedUnlockCost
      )
    )
  }

  @Test func callbackParserAcceptsOnlyExactMatchingConfirmAndCancelValues() throws {
    let confirm = try OmniHubAgentCallbackParser.parse(
      selectedValue: "confirm:ohact_exec_001",
      expectedActionID: "ohact_exec_001"
    )
    #expect(confirm == .confirm(actionID: "ohact_exec_001"))

    let cancel = try OmniHubAgentCallbackParser.parse(
      selectedValue: "cancel:ohact_exec_001",
      expectedActionID: "ohact_exec_001"
    )
    #expect(cancel == .cancel(actionID: "ohact_exec_001"))

    let resolved = try OmniHubAgentCallbackParser.resolveAndParse(
      message: "confirm:ohact_exec_001",
      feedbackSelectedValue: "confirm:ohact_exec_001",
      choiceSelectionSelectedValue: "confirm:ohact_exec_001",
      expectedActionID: "ohact_exec_001"
    )
    #expect(resolved == .confirm(actionID: "ohact_exec_001"))

    #expect(
      throws: OmniHubAgentCallbackParseError.actionIDMismatch(
        expected: "ohact_exec_001",
        actual: "ohact_other_002"
      )
    ) {
      _ = try OmniHubAgentCallbackParser.parse(
        selectedValue: "confirm:ohact_other_002",
        expectedActionID: "ohact_exec_001"
      )
    }

    let malformedInputs = [
      "",
      "confirm:ohact_exec_001 ",
      " confirm:ohact_exec_001",
      "confirm:ohact_exec_001\n",
      "approve:ohact_exec_001",
      "https://example.invalid/s/demo",
      "confirm:bad_id",
      "ohact_exec_001",
    ]
    for input in malformedInputs {
      #expect(throws: OmniHubAgentCallbackParseError.malformedSelection) {
        _ = try OmniHubAgentCallbackParser.parse(
          selectedValue: input,
          expectedActionID: "ohact_exec_001"
        )
      }
    }

    #expect(throws: OmniHubAgentCallbackParseError.conflictingOrEmptySelection) {
      _ = try OmniHubAgentCallbackParser.resolveAndParse(
        message: "confirm:ohact_exec_001",
        feedbackSelectedValue: "cancel:ohact_exec_001",
        choiceSelectionSelectedValue: nil,
        expectedActionID: "ohact_exec_001"
      )
    }
  }

  @Test func pointsGuardEnforcesAuthAndBalanceOnlyWhenCostIsPositive() throws {
    let offlineStatus = Dian115StatusResponse.offlineFallback
    let zeroResult = try OmniHubAgentPointsGuard.evaluate(
      requiredPoints: 0,
      status: offlineStatus,
      statusCheckSucceeded: false
    ).get()
    #expect(zeroResult.isSatisfied)
    #expect(zeroResult.requiredPoints == 0)

    #expect(
      OmniHubAgentPointsGuard.evaluate(
        requiredPoints: 10,
        status: offlineStatus,
        statusCheckSucceeded: false
      ) == .failure(.dian115StatusUnavailable(requiredPoints: 10))
    )

    #expect(
      OmniHubAgentPointsGuard.evaluate(
        requiredPoints: 10,
        status: Dian115StatusResponse(isAuthenticated: false, points: 100, isVip: false),
        statusCheckSucceeded: true
      ) == .failure(.dian115NotAuthenticated(requiredPoints: 10))
    )

    #expect(
      OmniHubAgentPointsGuard.evaluate(
        requiredPoints: 15,
        status: Dian115StatusResponse(isAuthenticated: true, points: 14, isVip: false),
        statusCheckSucceeded: true
      ) == .failure(.insufficientPoints(available: 14, required: 15))
    )

    let okResult = try OmniHubAgentPointsGuard.evaluate(
      requiredPoints: 15,
      status: Dian115StatusResponse(isAuthenticated: true, points: 15, isVip: false),
      statusCheckSucceeded: true
    ).get()
    #expect(okResult.isSatisfied)
    #expect(okResult.availablePoints == 15)
  }

  @Test func executionPlanMapsClaimFieldsValidatesOwnerPathAndTargetCID() throws {
    let lockedDianClaim = Self.makeClaim(
      actionId: "ohact_exec_001",
      source: .dian115,
      mediaType: .movie,
      directoryKind: .movie,
      shareId: "share_exec_001",
      resourceId: "res_exec_001",
      shareKind: "115",
      season: nil,
      shareUrl: nil,
      receiveCode: nil,
      offlineUrls: [],
      expectedUnlockCost: 15
    )

    let plan = try OmniHubAgentExecutionPlan.make(
      from: lockedDianClaim,
      expectedActionID: "ohact_exec_001",
      expectedDetail: Self.sampleAction,
      movieCid: "900111222",
      tvCid: "900333444",
      dian115Status: Dian115StatusResponse(isAuthenticated: true, points: 25, isVip: false),
      statusCheckSucceeded: true,
      nowUnixSeconds: 1_899_999_000
    )

    #expect(plan.requiresUnlock)
    #expect(plan.targetDirectoryKind == .movie)
    #expect(plan.targetCid == "900111222")
    #expect(plan.targetDirectoryName == "/电影/合成测试电影")
    #expect(plan.unlockParameters?.shareId == "share_exec_001")
    #expect(plan.unlockParameters?.resourceId == "res_exec_001")
    #expect(plan.unlockParameters?.tmdbId == 603)
    #expect(plan.unlockParameters?.mediaType == "movie")
    #expect(plan.unlockParameters?.expectedUnlockCost == 15)
    #expect(plan.initialTransferParameters == nil)

    // TV 剧集且自定义 CID 为空时应安全回退至 Pan115Defaults.tvCid。
    let tvPansouClaim = Self.makeClaim(
      actionId: "ohact_tv_002",
      source: .pansou,
      mediaType: .tv,
      directoryKind: .tv,
      shareId: "ps115_abc",
      resourceId: nil,
      shareKind: "115",
      season: 3,
      shareUrl: "https://share.example.invalid/s/demo_tv?password=z9x8",
      receiveCode: nil,
      offlineUrls: [],
      expectedUnlockCost: 0
    )
    let tvPlan = try OmniHubAgentExecutionPlan.make(
      from: tvPansouClaim,
      expectedActionID: "ohact_tv_002",
      expectedDetail: nil,
      movieCid: "900111222",
      tvCid: "   ",
      dian115Status: .offlineFallback,
      statusCheckSucceeded: false,
      nowUnixSeconds: 1_899_999_000
    )
    #expect(!tvPlan.requiresUnlock)
    #expect(tvPlan.season == 3)
    #expect(tvPlan.targetDirectoryKind == .tv)
    #expect(tvPlan.targetCid == Pan115Defaults.tvCid)
    #expect(tvPlan.targetDirectoryName == "/剧集/合成测试剧集")
    #expect(
      tvPlan.initialTransferParameters?.shareUrl
        == "https://share.example.invalid/s/demo_tv?password=z9x8"
    )
    #expect(tvPlan.initialTransferParameters?.receiveCode == "z9x8")
  }

  @Test func executionPlanRejectsMismatchedActionIDStateExpiryDirectoryKindAndHigherCost() {
    let wrongID = Self.makeClaim(actionId: "ohact_other_999")
    #expect(
      throws: OmniHubAgentClaimVerificationError.actionIDMismatch(
        expected: "ohact_exec_001",
        actual: "ohact_other_999"
      )
    ) {
      _ = try OmniHubAgentExecutionPlan.make(
        from: wrongID,
        expectedActionID: "ohact_exec_001",
        movieCid: "1",
        tvCid: "2",
        dian115Status: Dian115StatusResponse(isAuthenticated: true, points: 50, isVip: false),
        statusCheckSucceeded: true,
        nowUnixSeconds: 1_899_999_000
      )
    }

    let wrongState = Self.makeClaim(state: .succeeded)
    #expect(throws: OmniHubAgentClaimVerificationError.invalidClaimState(.succeeded)) {
      _ = try OmniHubAgentExecutionPlan.make(
        from: wrongState,
        expectedActionID: "ohact_exec_001",
        movieCid: "1",
        tvCid: "2",
        dian115Status: Dian115StatusResponse(isAuthenticated: true, points: 50, isVip: false),
        statusCheckSucceeded: true,
        nowUnixSeconds: 1_899_999_000
      )
    }

    let expiredClaim = Self.makeClaim(expiresAt: 1_900_000_000)
    #expect(
      throws: OmniHubAgentClaimVerificationError.claimExpired(
        expiresAt: 1_900_000_000,
        nowUnixSeconds: 1_900_000_000
      )
    ) {
      _ = try OmniHubAgentExecutionPlan.make(
        from: expiredClaim,
        expectedActionID: "ohact_exec_001",
        movieCid: "1",
        tvCid: "2",
        dian115Status: Dian115StatusResponse(isAuthenticated: true, points: 50, isVip: false),
        statusCheckSucceeded: true,
        nowUnixSeconds: 1_900_000_000
      )
    }

    let dirMismatch = Self.makeClaim(mediaType: .movie, directoryKind: .tv)
    #expect(
      throws: OmniHubAgentClaimVerificationError.directoryKindMismatch(
        mediaType: .movie,
        directoryKind: .tv
      )
    ) {
      _ = try OmniHubAgentExecutionPlan.make(
        from: dirMismatch,
        expectedActionID: "ohact_exec_001",
        movieCid: "1",
        tvCid: "2",
        dian115Status: Dian115StatusResponse(isAuthenticated: true, points: 50, isVip: false),
        statusCheckSucceeded: true,
        nowUnixSeconds: 1_899_999_000
      )
    }

    let inflatedCost = Self.makeClaim(expectedUnlockCost: 30)
    #expect(
      throws: OmniHubAgentClaimVerificationError.expectedCostMismatch(expected: 15, actual: 30)
    ) {
      _ = try OmniHubAgentExecutionPlan.make(
        from: inflatedCost,
        expectedActionID: "ohact_exec_001",
        expectedDetail: Self.sampleAction,
        movieCid: "1",
        tvCid: "2",
        dian115Status: Dian115StatusResponse(isAuthenticated: true, points: 50, isVip: false),
        statusCheckSucceeded: true,
        nowUnixSeconds: 1_899_999_000
      )
    }
  }

  @Test func transferSelectionPrefersShareOverOfflineAndSanitizesOfflineCandidates() throws {
    let claimWithBoth = Self.makeClaim(
      source: .dian115,
      shareUrl: nil,
      receiveCode: nil,
      offlineUrls: [
        "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567&dn=FallbackMagnet"
      ],
      expectedUnlockCost: 10
    )
    let shareUnlock = Dian115UnlockResult(
      code: "ok",
      shareUrl: "https://share.example.invalid/s/unlocked01",
      receiveCode: "k9m2",
      magnetUrl: "magnet:?xt=urn:btih:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa&dn=Ignored",
      urls: ["ed2k://|file|ignored.mkv|100|ABC|/"]
    )

    let shareParams = try OmniHubAgentExecutionPlan.resolveTransferParameters(
      from: claimWithBoth,
      unlockResult: shareUnlock,
      movieCid: "12345",
      tvCid: "67890"
    )
    #expect(
      shareParams.mode
        == .share(
          shareUrl: "https://share.example.invalid/s/unlocked01",
          receiveCode: "k9m2"
        )
    )
    #expect(shareParams.shareUrl == "https://share.example.invalid/s/unlocked01")
    #expect(shareParams.receiveCode == "k9m2")
    #expect(shareParams.magnetUrl == nil)
    #expect(shareParams.magnetUrls.isEmpty)

    // 离线分支：需剔除误混入的网盘分享链接及残缺磁力。
    let offlineClaim = Self.makeClaim(
      source: .pansou,
      shareKind: "offline",
      shareUrl: nil,
      receiveCode: nil,
      offlineUrls: [
        "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567&dn=ValidOne",
        "ed2k://|file|ValidTwo.mkv|1024|HASH2|/",
      ],
      expectedUnlockCost: 0
    )
    let offlineUnlock = Dian115UnlockResult(
      code: "ok",
      shareUrl: "",
      receiveCode: "",
      magnetUrl: "magnet:?xt=urn:btih:short",
      urls: [
        "https://115.com/s/not_offline",
        "magnet:?xt=urn:btih:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb&dn=UnlockValid",
      ]
    )
    let offlineParams = try OmniHubAgentExecutionPlan.resolveTransferParameters(
      from: offlineClaim,
      unlockResult: offlineUnlock,
      movieCid: "12345",
      tvCid: "67890"
    )
    #expect(
      offlineParams.mode
        == .offline(
          magnetUrl: "magnet:?xt=urn:btih:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb&dn=UnlockValid",
          magnetUrls: [
            "magnet:?xt=urn:btih:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb&dn=UnlockValid"
          ]
        )
    )
    #expect(offlineParams.droppedOfflineCount == 2)
    #expect(offlineParams.shareUrl == nil)

    // 无任何有效链接时报错拦截。
    let emptyClaim = Self.makeClaim(
      source: .dian115,
      shareUrl: nil,
      receiveCode: nil,
      offlineUrls: [],
      expectedUnlockCost: 5
    )
    #expect(
      throws: OmniHubAgentClaimVerificationError.missingTransferTarget(droppedOfflineCount: 0)
    ) {
      _ = try OmniHubAgentExecutionPlan.resolveTransferParameters(
        from: emptyClaim,
        unlockResult: nil,
        movieCid: "12345",
        tvCid: "67890"
      )
    }
  }

  @Test func stateMachinePreventsReClaimAndNormalizesCrashedPhasesAfterRestart() throws {
    #expect(OmniHubAgentExecutionPhase.idle.allowsNewClaim)
    #expect(OmniHubAgentExecutionPhase.awaitingPan115Login.allowsNewClaim)
    #expect(OmniHubAgentExecutionPhase.preconditionBlocked.allowsNewClaim)
    #expect(!OmniHubAgentExecutionPhase.claiming.allowsNewClaim)
    #expect(!OmniHubAgentExecutionPhase.claimed.allowsNewClaim)
    #expect(!OmniHubAgentExecutionPhase.unlocking.allowsNewClaim)
    #expect(!OmniHubAgentExecutionPhase.unlocked.allowsNewClaim)
    #expect(!OmniHubAgentExecutionPhase.transferring.allowsNewClaim)
    #expect(!OmniHubAgentExecutionPhase.pendingResultRetry.allowsNewClaim)
    #expect(!OmniHubAgentExecutionPhase.succeeded.allowsNewClaim)
    #expect(!OmniHubAgentExecutionPhase.failed.allowsNewClaim)
    #expect(!OmniHubAgentExecutionPhase.ambiguous.allowsNewClaim)

    // 禁止从 pendingResultRetry 回退到 claim / unlock / transfer，只允许重试结果提交。
    #expect(
      throws: OmniHubAgentExecutionTransitionError.invalidTransition(
        from: .pendingResultRetry,
        event: .beginClaim
      )
    ) {
      _ = try OmniHubAgentExecutionStateMachine.transition(
        from: .pendingResultRetry,
        event: .beginClaim
      )
    }
    #expect(
      throws: OmniHubAgentExecutionTransitionError.invalidTransition(
        from: .pendingResultRetry,
        event: .beginTransfer
      )
    ) {
      _ = try OmniHubAgentExecutionStateMachine.transition(
        from: .pendingResultRetry,
        event: .beginTransfer
      )
    }
    let nextSubmit = try OmniHubAgentExecutionStateMachine.transition(
      from: .pendingResultRetry,
      event: .beginResultSubmission
    )
    #expect(nextSubmit == .submittingResult)

    // 重启归一化验证：中断中的危险步骤变为 .ambiguous；提交结果中断变为 .pendingResultRetry。
    #expect(OmniHubAgentExecutionPhase.claiming.normalizedAfterAppRestart == .ambiguous)
    #expect(OmniHubAgentExecutionPhase.unlocking.normalizedAfterAppRestart == .ambiguous)
    #expect(OmniHubAgentExecutionPhase.awaitingTurnstile.normalizedAfterAppRestart == .ambiguous)
    #expect(OmniHubAgentExecutionPhase.unlocked.normalizedAfterAppRestart == .ambiguous)
    #expect(OmniHubAgentExecutionPhase.transferring.normalizedAfterAppRestart == .ambiguous)
    #expect(
      OmniHubAgentExecutionPhase.submittingResult.normalizedAfterAppRestart == .pendingResultRetry
    )
    #expect(
      OmniHubAgentExecutionPhase.checkingPreconditions.normalizedAfterAppRestart
        == .preconditionBlocked
    )
    #expect(OmniHubAgentExecutionPhase.succeeded.normalizedAfterAppRestart == .succeeded)
  }

  @Test func resultAndHiddenAgentFormattingNeverLeakSecretsOrRawLinks() throws {
    let secretShareUrl = "https://share.example.invalid/s/secret123?password=z9x8"
    let secretCode = "z9x8"
    let secretClaimToken = "ohclm_very_secret_claim_token_999"
    let secretCookie = "UID=123456; CID=abcdef; SEID=99887766"
    let secretMagnet =
      "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567&dn=Secret"

    let leakedErrorText =
      "转存异常 \(secretShareUrl) 提取码:\(secretCode) token=\(secretClaimToken) "
      + "Cookie: \(secretCookie) \(secretMagnet) /Users/sample/private.mkv"
    let sensitiveLiterals = [
      secretShareUrl,
      secretCode,
      secretClaimToken,
      secretCookie,
      secretMagnet,
    ]

    let partialFailResult = try OmniHubAgentActionResultFormatter.makeFailureResult(
      actionID: "ohact_exec_001",
      stage: "transfer",
      errorCategory: "unlock_succeeded_transfer_failed",
      detailMessage: leakedErrorText,
      unlockSucceeded: true,
      sensitiveLiterals: sensitiveLiterals
    )
    try partialFailResult.validate()
    #expect(partialFailResult.state == .failed)
    #expect(!partialFailResult.success)
    #expect(partialFailResult.stage == "transfer")
    #expect(partialFailResult.errorCategory == "unlock_succeeded_transfer_failed")
    #expect(partialFailResult.message.contains("资源已解锁"))

    let hiddenAgentMessage = OmniHubAgentActionResultFormatter.formatHiddenAgentMessage(
      result: partialFailResult,
      media: Self.sampleAction.media,
      unlockSucceeded: true,
      sensitiveLiterals: sensitiveLiterals
    )
    #expect(hiddenAgentMessage.contains("action_id: ohact_exec_001"))
    #expect(hiddenAgentMessage.contains("unlock_succeeded: true"))
    #expect(hiddenAgentMessage.contains("state: failed"))

    let forbiddenSubstrings = [
      "share.example.invalid",
      "secret123",
      "z9x8",
      "ohclm_",
      "UID=",
      "CID=",
      "SEID=",
      "magnet:?xt=",
      "/Users/sample/",
      "[omnihub-action:",
    ]
    for forbidden in forbiddenSubstrings {
      #expect(!partialFailResult.message.contains(forbidden))
      #expect(!hiddenAgentMessage.contains(forbidden))
    }

    let successResult = try OmniHubAgentActionResultFormatter.makeSuccessResult(
      actionID: "ohact_exec_001",
      media: Self.sampleAction.media,
      targetDirectoryName: "/电影/合成测试电影",
      addedCount: 2,
      alreadyExistsCount: 1,
      detailMessage: "已转存 2 个资源",
      sensitiveLiterals: sensitiveLiterals
    )
    try successResult.validate()
    #expect(successResult.state == .succeeded)
    #expect(successResult.success)
    #expect(successResult.addedCount == 2)
    #expect(successResult.alreadyExistsCount == 1)
    #expect(successResult.transferredDirectory == "/电影/合成测试电影")

    let successAgentMessage = OmniHubAgentActionResultFormatter.formatHiddenAgentMessage(
      result: successResult,
      media: Self.sampleAction.media,
      unlockSucceeded: false,
      sensitiveLiterals: sensitiveLiterals
    )
    #expect(successAgentMessage.contains("state: succeeded"))
    #expect(successAgentMessage.contains("target_directory: /电影/合成测试电影"))
    #expect(!successAgentMessage.contains("unlock_succeeded:"))
  }
}
