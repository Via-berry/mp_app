import Foundation
import Testing

@testable import OmniHubKit

/// 验证 `Dian115AutoTransferPlan` 对癫影解锁结果的规范化映射与可转存性判定。
struct Dian115AutoTransferPlanTests {
  @Test func shareUrlAndReceiveCodeTakePrecedenceOverOfflineLinks() {
    let item = Dian115ShareItem(
      id: "share-1",
      shareKind: "115",
      fileName: "  沙丘2.2024.2160p.mkv  ",
      magnetUrl: "magnet:?xt=urn:btih:ITEMFALLBACK",
      urls: ["ed2k://|file|fallback.mkv|100|ABC|/"]
    )
    let unlock = Dian115UnlockResult(
      code: "ok",
      shareUrl: "  https://115.com/s/sw3abc123  ",
      receiveCode: "  q9w8  ",
      magnetUrl: "magnet:?xt=urn:btih:UNLOCKMAGNET",
      urls: ["magnet:?xt=urn:btih:UNLOCKLIST"]
    )

    let plan = Dian115AutoTransferPlan.make(
      item: item,
      unlock: unlock,
      fallbackTitle: "沙丘2",
      mediaType: " movie "
    )

    #expect(plan.title == "沙丘2.2024.2160p.mkv")
    #expect(plan.mediaType == "movie")
    #expect(plan.shareItem == item)
    #expect(plan.shareUrl == "https://115.com/s/sw3abc123")
    #expect(plan.receiveCode == "q9w8")
    #expect(plan.magnetUrl == nil)
    #expect(plan.magnetUrls.isEmpty)
    #expect(plan.isTransferable)
  }

  @Test func fallsBackToItemResolvedOfflineUrlsWhenUnlockUrlListsAreEmpty() {
    let item = Dian115ShareItem(
      id: "share-2",
      shareKind: "offline",
      fileName: "奥本海默.2023.mkv",
      magnetUrl: "  magnet:?xt=urn:btih:PRIMARYMAGNET  ",
      urls: [
        "  ed2k://|file|ep1.mkv|1024|HASH1|/  ",
        "ed2k://|file|ep1.mkv|1024|HASH1|/",
      ]
    )
    let unlock = Dian115UnlockResult(
      code: "ok",
      shareUrl: "   ",
      receiveCode: "",
      magnetUrl: "  ",
      urls: ["", " \n "]
    )

    let plan = Dian115AutoTransferPlan.make(
      item: item,
      unlock: unlock,
      fallbackTitle: "奥本海默",
      mediaType: "movie"
    )

    #expect(plan.shareUrl == nil)
    #expect(plan.receiveCode == nil)
    #expect(plan.magnetUrl == "ed2k://|file|ep1.mkv|1024|HASH1|/")
    #expect(
      plan.magnetUrls == [
        "ed2k://|file|ep1.mkv|1024|HASH1|/",
        "magnet:?xt=urn:btih:PRIMARYMAGNET",
      ]
    )
    #expect(plan.isTransferable)
  }

  @Test func mixedUnlockUrlsTrimAndDeduplicateWhilePreservingOrder() {
    let item = Dian115ShareItem(
      id: "share-3",
      shareKind: "offline",
      fileName: "三体.S01",
      magnetUrl: "magnet:?xt=urn:btih:IGNOREDITEM",
      urls: ["ed2k://|file|ignored.mkv|100|XYZ|/"]
    )
    let unlock = Dian115UnlockResult(
      code: "ok",
      shareUrl: "",
      receiveCode: "  ",
      magnetUrl: "  magnet:?xt=urn:btih:THREE  ",
      urls: [
        "  ",
        " magnet:?xt=urn:btih:ONE ",
        "ed2k://|file|two.mkv|2048|HASH2|/",
        "magnet:?xt=urn:btih:ONE",
        "",
        "  magnet:?xt=urn:btih:THREE\n",
      ]
    )

    let plan = Dian115AutoTransferPlan.make(
      item: item,
      unlock: unlock,
      fallbackTitle: "三体",
      mediaType: "tv"
    )

    #expect(plan.shareUrl == nil)
    #expect(plan.receiveCode == nil)
    #expect(plan.magnetUrl == "magnet:?xt=urn:btih:ONE")
    #expect(
      plan.magnetUrls == [
        "magnet:?xt=urn:btih:ONE",
        "ed2k://|file|two.mkv|2048|HASH2|/",
        "magnet:?xt=urn:btih:THREE",
      ]
    )
    #expect(plan.isTransferable)
  }

  @Test func emptyUnlockWithoutItemFallbackIsNotTransferable() {
    let item = Dian115ShareItem(
      id: "share-4",
      shareKind: "offline",
      fileName: nil
    )
    let unlock = Dian115UnlockResult(
      code: "ok",
      shareUrl: "  ",
      receiveCode: "  ",
      magnetUrl: "",
      urls: []
    )

    let plan = Dian115AutoTransferPlan.make(
      item: item,
      unlock: unlock,
      fallbackTitle: "未知资源",
      mediaType: "movie"
    )

    #expect(plan.title == "未知资源")
    #expect(plan.shareUrl == nil)
    #expect(plan.receiveCode == nil)
    #expect(plan.magnetUrl == nil)
    #expect(plan.magnetUrls.isEmpty)
    #expect(!plan.isTransferable)
  }

  @Test func titleFallsBackWhenItemFileNameIsNilOrWhitespace() {
    let nilNameItem = Dian115ShareItem(id: "share-5", fileName: nil)
    let blankNameItem = Dian115ShareItem(id: "share-6", fileName: "  \n\t ")
    let namedItem = Dian115ShareItem(id: "share-7", fileName: "  繁花.S01E01.mkv  ")
    let unlock = Dian115UnlockResult(code: "ok", shareUrl: "https://115.com/s/sw3xyz")

    let nilNamePlan = Dian115AutoTransferPlan.make(
      item: nilNameItem,
      unlock: unlock,
      fallbackTitle: "  默认片名  ",
      mediaType: "tv"
    )
    let blankNamePlan = Dian115AutoTransferPlan.make(
      item: blankNameItem,
      unlock: unlock,
      fallbackTitle: "默认片名",
      mediaType: "tv"
    )
    let namedPlan = Dian115AutoTransferPlan.make(
      item: namedItem,
      unlock: unlock,
      fallbackTitle: "默认片名",
      mediaType: "tv"
    )

    #expect(nilNamePlan.title == "默认片名")
    #expect(blankNamePlan.title == "默认片名")
    #expect(namedPlan.title == "繁花.S01E01.mkv")
  }
}
