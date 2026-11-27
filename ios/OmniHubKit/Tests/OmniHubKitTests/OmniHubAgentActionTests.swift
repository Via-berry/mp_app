import Foundation
import Testing

@testable import OmniHubKit

/// 验证 OmniHub Agent 动作契约的编码解码、前向兼容、严格校验及共享标记解析/剥离逻辑。
struct OmniHubAgentActionTests {
  private static let sampleActionJSON = """
    {
      "schema_version": 1,
      "action_id": "ohact_01demo_action_01",
      "state": "proposed",
      "media": {
        "tmdb_id": 100001,
        "media_type": "movie",
        "title": "星际示例电影",
        "year": 2025,
        "season": null
      },
      "candidate": {
        "source": "dian115",
        "candidate_id": "cand_demo_001",
        "display_title": "Synthetic.Horizon.2025.2160p.DV.REMUX",
        "resolution": "4K",
        "video_codec": "HEVC",
        "audio_codec": "TrueHD",
        "hdr": "DV",
        "has_chinese_subtitle": true,
        "size_bytes": 42949672960,
        "use_count": 128,
        "unlock_cost": 15,
        "recommendation": "优选 4K 杜比视界中字版"
      },
      "operation": {
        "kind": "unlock_and_transfer",
        "target": "pan115",
        "directory_kind": "movie"
      },
      "risk": {
        "spends_points": true,
        "writes_remote_files": true
      },
      "expires_at": 1893456000,
      "fallback_reason": "前序节点超时，已切换备用候选",
      "updated_at": 1893452400,
      "future_unknown_field": {
        "hint": "forward_compatible"
      }
    }
    """

  private static let sampleClaimJSON = """
    {
      "schema_version": 1,
      "action_id": "ohact_01demo_action_02",
      "state": "claimed",
      "source": "pansou",
      "claim_token": "ohclm_synthetic_token_001",
      "claim_version": 1,
      "expires_at": 1893456000,
      "media": {
        "tmdb_id": 100002,
        "media_type": "tv",
        "title": "星际示例剧集",
        "year": 2024,
        "season": 2
      },
      "operation": {
        "kind": "unlock_and_transfer",
        "target": "pan115",
        "directory_kind": "tv"
      },
      "risk": {
        "spends_points": false,
        "writes_remote_files": true
      },
      "execution": {
        "share_id": "share_demo_002",
        "resource_id": "res_demo_002",
        "share_kind": "115",
        "file_name": "Synthetic.Series.S02.2160p",
        "season": 2,
        "share_url": "https://share.example.invalid/s/demo002",
        "receive_code": "ab12",
        "offline_urls": [
          "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567&dn=SyntheticSample"
        ],
        "expected_unlock_cost": 0
      },
      "future_metadata": "ignored"
    }
    """

  private static let sampleResultJSON = """
    {
      "schema_version": 1,
      "action_id": "ohact_01demo_action_02",
      "state": "succeeded",
      "stage": "transfer",
      "success": true,
      "error_category": null,
      "message": "已转存 1 个资源到目标目录",
      "added_count": 1,
      "already_exists_count": 0,
      "transferred_directory": "/剧集/星际示例剧集",
      "future_metric": 42
    }
    """

  @Test func decodesValidActionClaimAndResultWithForwardCompatibility() throws {
    let action = try OmniHubAgentAction.decodeAndValidate(
      from: Data(Self.sampleActionJSON.utf8)
    )
    #expect(action.schemaVersion == 1)
    #expect(action.actionId == "ohact_01demo_action_01")
    #expect(action.state == .proposed)
    #expect(action.media.mediaType == .movie)
    #expect(action.candidate.source == .dian115)
    #expect(action.operation.kind == .unlockAndTransfer)
    #expect(action.operation.target == .pan115)
    #expect(!action.isExpired(nowUnixSeconds: 1_893_455_999))
    #expect(action.isExpired(nowUnixSeconds: 1_893_456_000))

    let encodedAction = try JSONEncoder().encode(action)
    let reparsedAction = try OmniHubAgentAction.decodeAndValidate(from: encodedAction)
    #expect(reparsedAction == action)

    let claim = try OmniHubAgentActionClaim.decodeAndValidate(
      from: Data(Self.sampleClaimJSON.utf8)
    )
    #expect(claim.claimVersion == 1)
    #expect(claim.source == .pansou)
    #expect(claim.execution.offlineUrls.count == 1)
    #expect(claim.execution.expectedUnlockCost == 0)

    let result = try OmniHubAgentActionResult.decodeAndValidate(
      from: Data(Self.sampleResultJSON.utf8)
    )
    #expect(result.success)
    #expect(result.addedCount == 1)
    #expect(result.transferredDirectory == "/剧集/星际示例剧集")
  }

  @Test func rejectsUnsupportedVersionsEnumsAndMissingRequiredFields() {
    let badVersion = Self.sampleActionJSON.replacingOccurrences(
      of: "\"schema_version\": 1",
      with: "\"schema_version\": 2"
    )
    #expect(throws: OmniHubAgentActionValidationError.unsupportedSchemaVersion(2)) {
      _ = try OmniHubAgentAction.decodeAndValidate(from: Data(badVersion.utf8))
    }

    let missingRiskPayload = Self.sampleActionJSON.replacingOccurrences(
      of: ",\n    \"writes_remote_files\": true",
      with: ""
    )
    #expect(missingRiskPayload != Self.sampleActionJSON)

    let badStatesAndEnums = [
      Self.sampleActionJSON.replacingOccurrences(
        of: "\"state\": \"proposed\"",
        with: "\"state\": \"pending\""
      ),
      Self.sampleActionJSON.replacingOccurrences(
        of: "\"source\": \"dian115\"",
        with: "\"source\": \"unknown_source\""
      ),
      Self.sampleActionJSON.replacingOccurrences(
        of: "\"media_type\": \"movie\"",
        with: "\"media_type\": \"music\""
      ),
      Self.sampleActionJSON.replacingOccurrences(
        of: "\"kind\": \"unlock_and_transfer\"",
        with: "\"kind\": \"delete_all\""
      ),
      Self.sampleActionJSON.replacingOccurrences(
        of: "\"directory_kind\": \"movie\"",
        with: "\"directory_kind\": \"anime\""
      ),
      missingRiskPayload,
    ]
    for payload in badStatesAndEnums {
      #expect(throws: (any Error).self) {
        _ = try OmniHubAgentAction.decodeAndValidate(from: Data(payload.utf8))
      }
    }
  }

  @Test func rejectsNegativeCountsSizesPointsTimestampsAndOversizedStrings() throws {
    let baseAction = try OmniHubAgentAction.decodeAndValidate(
      from: Data(Self.sampleActionJSON.utf8)
    )

    let negativeSize = OmniHubAgentAction(
      actionId: baseAction.actionId,
      state: baseAction.state,
      media: baseAction.media,
      candidate: OmniHubAgentCandidate(
        source: baseAction.candidate.source,
        candidateId: baseAction.candidate.candidateId,
        displayTitle: baseAction.candidate.displayTitle,
        hasChineseSubtitle: true,
        sizeBytes: -1,
        useCount: 0,
        unlockCost: 0,
        recommendation: baseAction.candidate.recommendation
      ),
      operation: baseAction.operation,
      risk: baseAction.risk,
      expiresAt: baseAction.expiresAt
    )
    #expect(
      throws: OmniHubAgentActionValidationError.negativeField(
        field: "candidate.size_bytes",
        value: -1
      )
    ) {
      try negativeSize.validate()
    }

    let blankTitle = OmniHubAgentAction(
      actionId: baseAction.actionId,
      state: baseAction.state,
      media: OmniHubAgentMedia(tmdbId: 100001, mediaType: .movie, title: "   "),
      candidate: baseAction.candidate,
      operation: baseAction.operation,
      risk: baseAction.risk,
      expiresAt: baseAction.expiresAt
    )
    #expect(throws: OmniHubAgentActionValidationError.emptyOrBlankField("media.title")) {
      try blankTitle.validate()
    }

    let oversizedTitle = OmniHubAgentAction(
      actionId: baseAction.actionId,
      state: baseAction.state,
      media: OmniHubAgentMedia(
        tmdbId: 100001,
        mediaType: .movie,
        title: String(repeating: "a", count: 257)
      ),
      candidate: baseAction.candidate,
      operation: baseAction.operation,
      risk: baseAction.risk,
      expiresAt: baseAction.expiresAt
    )
    #expect(
      throws: OmniHubAgentActionValidationError.fieldTooLong(
        field: "media.title",
        max: 256,
        actual: 257
      )
    ) {
      try oversizedTitle.validate()
    }

    let badTimestamp = OmniHubAgentAction(
      actionId: baseAction.actionId,
      state: baseAction.state,
      media: baseAction.media,
      candidate: baseAction.candidate,
      operation: baseAction.operation,
      risk: baseAction.risk,
      expiresAt: 0
    )
    #expect(
      throws: OmniHubAgentActionValidationError.nonPositiveField(
        field: "expires_at",
        value: 0
      )
    ) {
      try badTimestamp.validate()
    }

    let badResult = OmniHubAgentActionResult(
      actionId: "ohact_01demo_action_02",
      state: .succeeded,
      stage: "transfer",
      success: false,
      message: "状态冲突测试",
      addedCount: 0,
      alreadyExistsCount: 0
    )
    #expect(
      throws: OmniHubAgentActionValidationError.invalidStateResultCombination(
        state: .succeeded,
        success: false
      )
    ) {
      try badResult.validate()
    }

    let negativeResult = OmniHubAgentActionResult(
      actionId: "ohact_01demo_action_02",
      state: .failed,
      stage: "transfer",
      success: false,
      errorCategory: "transfer_error",
      message: "负数计数测试",
      addedCount: -1,
      alreadyExistsCount: 0
    )
    #expect(
      throws: OmniHubAgentActionValidationError.negativeField(
        field: "added_count",
        value: -1
      )
    ) {
      try negativeResult.validate()
    }
  }

  @Test func rejectsEmbeddedCredentialsInClaimURLs() throws {
    let badClaimJSON = Self.sampleClaimJSON.replacingOccurrences(
      of: "https://share.example.invalid/s/demo002",
      with: "https://user:secret@share.example.invalid/s/demo002"
    )
    #expect(
      throws: OmniHubAgentActionValidationError.invalidURLField(
        field: "execution.share_url",
        reason: "禁止内嵌账号凭据"
      )
    ) {
      _ = try OmniHubAgentActionClaim.decodeAndValidate(from: Data(badClaimJSON.utf8))
    }
  }

  @Test func markerParsingExtractionAndStrippingAreStrict() throws {
    #expect(
      try OmniHubAgentActionMarker.format("ohact_abc_123") == "[omnihub-action:ohact_abc_123]"
    )
    #expect(
      try OmniHubAgentActionMarker.parse("[omnihub-action:ohact_abc_123]") == "ohact_abc_123"
    )

    let invalidMarkers = [
      " [omnihub-action:ohact_abc_123]",
      "[omnihub-action:ohact_abc_123] ",
      "[omnihub-action: ohact_abc_123]",
      "[omnihub-action:ohact_abc_123 ]",
      "[omnihub-action:ohact_abc_123\u{200B}]",
      "[omnihub-action:ohact_ABC_123]",
      "[omnihub-action:ohact_abc-123]",
      "[omnihub-action:ohact_]",
      "[omnihub-action:other_abc_123]",
      "[other-action:ohact_abc_123]",
      "[omnihub-action:ohact_abc_123 extra]",
      "[omnihub-action:ohact_abc_123]extra",
      "[omnihub-action:ohact_\(String(repeating: "a", count: 59))]",
    ]
    for invalid in invalidMarkers {
      #expect(throws: OmniHubAgentActionValidationError.invalidMarker(invalid)) {
        _ = try OmniHubAgentActionMarker.parse(invalid)
      }
    }

    let prose = """
      已为您检索到合适资源：
      [omnihub-action: ohact_ws_bad]
      [other-action:ohact_other_bad]
      [[omnihub-action:ohact_nested_bad]]
      [omnihub-action:ohact_link_bad](https://example.invalid)
      [omnihub-action:ohact_valid_01]
      请确认是否转存 [omnihub-action:ohact_valid_02] 到 115 网盘。
      """
    #expect(
      OmniHubAgentActionMarker.extractIDs(from: prose) == ["ohact_valid_01", "ohact_valid_02"]
    )
    #expect(OmniHubAgentActionMarker.extractFirstID(from: prose) == "ohact_valid_01")

    let expectedStripped = """
      已为您检索到合适资源：
      [omnihub-action: ohact_ws_bad]
      [other-action:ohact_other_bad]
      [[omnihub-action:ohact_nested_bad]]
      [omnihub-action:ohact_link_bad](https://example.invalid)
      请确认是否转存 到 115 网盘。
      """
    #expect(OmniHubAgentActionMarker.strip(from: prose) == expectedStripped)
    #expect(
      OmniHubAgentActionMarker.strip(
        from: "已准备好转存方案。\n\n[omnihub-action:ohact_end_01]"
      ) == "已准备好转存方案。"
    )
    #expect(OmniHubAgentActionMarker.strip(from: "[omnihub-action:ohact_only_01]") == "")
  }
}
