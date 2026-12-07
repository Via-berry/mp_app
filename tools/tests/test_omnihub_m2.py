import pathlib
import re
import subprocess
import sys
import unittest


REPO_ROOT = pathlib.Path(__file__).resolve().parents[2]
OMNIHUB_UI_ROOT = REPO_ROOT / "ios" / "MoviePilot" / "OmniHub"
PROJECT_YML = REPO_ROOT / "ios" / "project.yml"
VERIFY_IPA = REPO_ROOT / "tools" / "ios" / "verify-ipa.py"
M2_DIFF_RANGE = "e9ad665..64d59ea"


class OmniHubM2ArchitectureTests(unittest.TestCase):
    def _all_omnihub_swift_files(self) -> list[pathlib.Path]:
        return sorted(OMNIHUB_UI_ROOT.rglob("*.swift"))

    @staticmethod
    def _strip_comments(text: str) -> str:
        text = re.sub(r"/\*.*?\*/", "", text, flags=re.DOTALL)
        text = re.sub(r"//.*", "", text)
        return text

    def test_required_m2_files_exist(self) -> None:
        required = [
            "Integration/OmniHubDesignBridge.swift",
            "Integration/OmniHubEntryBridge.swift",
            "State/OmniHubStore.swift",
            "Pages/OmniCloudResourceSearchPage.swift",
            "Views/Dian115ShareCard.swift",
            "Views/Dian115ShareView.swift",
            "Views/PansouShareCard.swift",
            "Views/PansouShareView.swift",
            "Sheets/SearchSourceSelectorSheet.swift",
            "Sheets/One115QrLoginSheet.swift",
            "Sheets/Pan115CookieManageSheet.swift",
            "Sheets/Pan115TransferConfirmSheet.swift",
            "Sheets/Dian115WebKitSupport.swift",
            "Sheets/Dian115AuthWebSheet.swift",
            "Sheets/Dian115TurnstileVerifySheet.swift",
            "Settings/OmniHubSettingsPage.swift",
        ]
        for rel in required:
            self.assertTrue((OMNIHUB_UI_ROOT / rel).is_file(), f"Missing M2 file: {rel}")

    def test_design_system_only_referenced_in_design_bridge(self) -> None:
        forbidden_tokens = [
            "NativeDesignSystem",
            "CinematicBackground",
            "CinematicPanel",
            "CinematicPrimaryAction",
            "CinematicStyle",
            "CinematicFormRow",
            "CinematicFormDivider",
            "CinematicFormSection",
            "NativeTheme",
            "NativeAdaptiveBadge",
            "NativeAdaptivePill",
            "NativeAppearanceStore",
            "GeneratedDesignTokens",
            "NativeSoftTopScrollEdge",
            "NativeDeviceLayout",
            "nativeGlassSheet",
            "nativeTopNavigationBar",
            "nativeAdaptiveSheetSizing",
            "nativeAppearanceRoot",
        ]
        for path in self._all_omnihub_swift_files():
            if path.name == "OmniHubDesignBridge.swift":
                continue
            text = self._strip_comments(path.read_text(encoding="utf-8"))
            for token in forbidden_tokens:
                self.assertNotIn(
                    token,
                    text,
                    f"{path.relative_to(REPO_ROOT)} must not reference {token} directly; use OmniHubDesignBridge",
                )

    def test_credential_and_network_isolation(self) -> None:
        for path in self._all_omnihub_swift_files():
            text = self._strip_comments(path.read_text(encoding="utf-8"))
            self.assertNotIn("TokenStore", text, f"{path.name} must not access MoviePilot TokenStore")
            self.assertNotIn("URLSession.shared", text, f"{path.name} must not use URLSession.shared")
            self.assertNotIn(
                "WKWebsiteDataStore.default()",
                text,
                f"{path.name} must not use WKWebsiteDataStore.default()",
            )
            self.assertNotIn(
                "UserDefaults.standard",
                text,
                f"{path.name} should use OmniHubSettingsStore / UnlockCache instead of UserDefaults.standard",
            )

        webkit_support = (OMNIHUB_UI_ROOT / "Sheets" / "Dian115WebKitSupport.swift").read_text(
            encoding="utf-8"
        )
        self.assertIn("WKWebsiteDataStore.nonPersistent()", webkit_support)

    def test_no_remote_config_in_settings_page(self) -> None:
        settings_text = self._strip_comments(
            (OMNIHUB_UI_ROOT / "Settings" / "OmniHubSettingsPage.swift").read_text(
                encoding="utf-8"
            )
        )
        self.assertNotIn("Raw JSON", settings_text)
        self.assertNotIn("remoteConfig", settings_text)
        self.assertIn("dian115Host", settings_text)
        self.assertIn("pansouHost", settings_text)

    def test_cloud_search_allowed_without_pt_permission(self) -> None:
        selector_text = (OMNIHUB_UI_ROOT / "Sheets" / "SearchSourceSelectorSheet.swift").read_text(
            encoding="utf-8"
        )
        self.assertIn("channel == .pt && !allowPTSearch", selector_text)
        self.assertNotIn("!allowPTSearch && channel !=", selector_text)

    def test_pansou_transfer_never_feeds_urls_to_offline(self) -> None:
        pansou_view = self._strip_comments(
            (OMNIHUB_UI_ROOT / "Views" / "PansouShareView.swift").read_text(
                encoding="utf-8"
            )
        )
        self.assertNotIn("item.urls", pansou_view)
        self.assertIn("item.magnetUrl", pansou_view)

    def test_project_yml_mounts_omnihubkit_and_keeps_bundle_id(self) -> None:
        yml = PROJECT_YML.read_text(encoding="utf-8")
        self.assertIn("OmniHubKit:\n    path: OmniHubKit", yml)
        self.assertIn("- package: OmniHubKit", yml)
        self.assertIn("PRODUCT_BUNDLE_IDENTIFIER: com.moviepilot.app", yml)

    def _has_m2_diff_range(self) -> bool:
        start, end = M2_DIFF_RANGE.split("..", 1)
        for rev in (start, end):
            res = subprocess.run(
                ["git", "rev-parse", "--verify", "--quiet", f"{rev}^{{commit}}"],
                cwd=REPO_ROOT,
                capture_output=True,
                text=True,
            )
            if res.returncode != 0:
                return False
        return True

    def _diff_name_only(self, *paths: str) -> list[str]:
        output = subprocess.check_output(
            ["git", "diff", "--name-only", M2_DIFF_RANGE, "--", *paths],
            cwd=REPO_ROOT,
            text=True,
        )
        return [line.strip() for line in output.splitlines() if line.strip()]

    def test_no_upstream_swift_files_modified_in_m2(self) -> None:
        if not self._has_m2_diff_range():
            self.skipTest(f"Historical M2 diff range {M2_DIFF_RANGE} not present in repo history")
        moviepilot_changed = self._diff_name_only("ios/MoviePilot")
        unexpected = [
            p for p in moviepilot_changed if not p.startswith("ios/MoviePilot/OmniHub/")
        ]
        self.assertEqual(
            unexpected,
            [],
            f"Unexpected ios/MoviePilot changes outside OmniHub in {M2_DIFF_RANGE}: {unexpected}",
        )

        native_v2_changed = self._diff_name_only("ios/MoviePilot/NativeV2")
        self.assertEqual(
            native_v2_changed,
            [],
            f"ios/MoviePilot/NativeV2/** must have zero changes in {M2_DIFF_RANGE}: {native_v2_changed}",
        )

    def test_verify_ipa_unchanged(self) -> None:
        text = VERIFY_IPA.read_text(encoding="utf-8")
        self.assertIn("com.moviepilot.app", text)
        if not self._has_m2_diff_range():
            self.skipTest(f"Historical M2 diff range {M2_DIFF_RANGE} not present in repo history")
        protected_paths = [
            "tools/ios/verify-ipa.py",
            "ios/Package.swift",
            "ios/MoviePilot/NativeV2",
        ]
        changed = self._diff_name_only(*protected_paths)
        self.assertEqual(
            changed,
            [],
            f"Protected paths must be unchanged in {M2_DIFF_RANGE}: {changed}",
        )

    @unittest.skipUnless(
        sys.platform == "darwin",
        "xcrun swift-format ships with the Apple XCToolchain; macOS CI job `ios` enforces it",
    )
    def test_swift_format_strict(self) -> None:
        result = subprocess.run(
            ["xcrun", "swift-format", "lint", "--strict", "-r", str(OMNIHUB_UI_ROOT)],
            cwd=REPO_ROOT,
            capture_output=True,
            text=True,
        )
        self.assertEqual(
            result.returncode,
            0,
            f"swift-format lint --strict failed:\n{result.stdout}\n{result.stderr}",
        )


if __name__ == "__main__":
    unittest.main()
