"""OmniHub 网关（癫影115 / PanSou）异步客户端、元数据解析、去重与排序模块。"""

from __future__ import annotations

import hashlib
import re
from dataclasses import dataclass, field
from typing import Any, Awaitable, Callable, Optional
from urllib.parse import parse_qs, unquote, urlparse, urlsplit

from app.sdk.logging import logger
from app.sdk.network import AsyncRequestUtils

DEFAULT_DIAN115_BASE_URL = "https://mp.215736296.xyz/dian115"
DEFAULT_PANSOU_BASE_URL = "https://mp.215736296.xyz/pansou"
LEGACY_DIAN115_BASE_URL = "http://192.168.50.81:8924"
LEGACY_PANSOU_BASE_URL = "http://192.168.50.81:8888"

DEFAULT_USER_AGENT = "OmnihubMobile/1.0"
DEFAULT_TIMEOUT_SECONDS = 15.0
MAX_RESPONSE_BYTES = 2 * 1024 * 1024
MAX_OFFLINE_URLS_COUNT = 200
MAX_SHARE_URL_LEN = 2048
MAX_OFFLINE_URL_LEN = 4096

PAN_SHARE_DOMAINS = (
    "115.com",
    "115cdn.com",
    "anxia.com",
    "quark.cn",
    "alipan.com",
    "aliyundrive.com",
    "baidu.com",
    "xunlei.com",
    "drive.uc.cn",
    "189.cn",
    "123pan.com",
)

PANSOU_EXTRACTION_ORDER = (
    "115",
    "quark",
    "aliyun",
    "baidu",
    "xunlei",
    "uc",
    "tianyi",
    "123pan",
    "magnet",
    "ed2k",
)

_PAN_115_DOMAINS = ("115.com", "115cdn.com", "anxia.com")

_PROTOCOL_LINK_RE = re.compile(r"(?i)(?:magnet:\?|ed2k://)\S+")
_BTIH_HEX_RE = re.compile(r"^[0-9a-fA-F]{40}$")
_BTIH_BASE32_RE = re.compile(r"^[A-Z2-7]{32}$")
_BTMH_HEX_RE = re.compile(r"^[0-9a-fA-F]{8,}$")
_AV1_RE = re.compile(r"(?:^|[^a-z0-9])av1(?:[^a-z0-9]|$)")
_DTS_RE = re.compile(r"(?:^|[^a-z])dts(?:[^a-z]|$)")
_AAC_RE = re.compile(r"(?:^|[^a-z])aac(?:[^a-z]|$)")
_DV_RE = re.compile(r"(?:^|[^a-z0-9])dv(?:[^a-z0-9]|$)")
_SEASON_RE = re.compile(
    r"(?:^|[^a-zA-Z0-9])[sS](0?[1-9]\d?)(?![0-9a-df-zA-DF-Z])|第\s*([一二三四五六七八九十\d]+)\s*季"
)
_SIZE_RE = re.compile(r"(?i)(\d+(?:\.\d+)?)\s*(TB|GB|MB|KB|T|G|M|K)(?![a-zA-Z])")
_URL_TEXT_RE = re.compile(r"(?i)(?:https?://|magnet:\?|ed2k://|ftp://)\S+")
_SECRET_KV_RE = re.compile(
    r"(?i)(?:authorization|bearer|cookie|set-cookie|receive_code|code_pwd|password|pwd|pass|token|提取码|密码)\s*[:=：]\s*\S+"
)
_LOCAL_PATH_RE = re.compile(
    r"(?:(?<!\w)/(?:Users|home|var|tmp|etc|opt|data|mnt|app|Volumes)/[^\s\"'<>]+|[A-Za-z]:\\[^\s\"'<>]+)"
)
_WHITESPACE_RE = re.compile(r"\s+")

_CN_DIGITS = {
    "一": 1,
    "二": 2,
    "三": 3,
    "四": 4,
    "五": 5,
    "六": 6,
    "七": 7,
    "八": 8,
    "九": 9,
    "十": 10,
}

# 注入式异步 HTTP 传输签名：(method, url, params, headers, timeout) -> (status_code, body_bytes, content_length_header)
AsyncHttpTransport = Callable[
    [str, str, Optional[dict[str, Any]], dict[str, str], float],
    Awaitable[tuple[int, bytes, Optional[int]]],
]


class OmniHubClientError(RuntimeError):
    """OmniHub 网关调用或响应校验错误（不包含凭据或原始敏感链接）。"""

    def __init__(self, category: str, message: str) -> None:
        super().__init__(message)
        self.category = category
        self.message = message


def _strip_control_chars(text: str, *, allow_newlines: bool = False) -> str:
    """移除非法控制字符，保留正常文本与可选换行。"""
    cleaned: list[str] = []
    for ch in text:
        code = ord(ch)
        if code < 0x20 or code == 0x7F or (0x80 <= code <= 0x9F):
            if allow_newlines and ch == "\n":
                cleaned.append(ch)
            continue
        cleaned.append(ch)
    return "".join(cleaned)


def sanitize_log_url(raw_url: str) -> str:
    """提取不含查询参数和内嵌凭据的安全日志 URL。"""
    try:
        parts = urlsplit(raw_url)
    except ValueError:
        return "<invalid-url>"
    if not parts.scheme or not parts.hostname:
        return "<invalid-url>"
    host = f"[{parts.hostname}]" if ":" in parts.hostname else parts.hostname
    port = f":{parts.port}" if parts.port is not None else ""
    return f"{parts.scheme}://{host}{port}{parts.path}"


def normalize_base_url(
    raw: Optional[str],
    default: str,
    *,
    legacy: Optional[str] = None,
) -> str:
    """规范化网关基准 URL，自动迁移历史内网默认值并拒绝内嵌凭据。"""
    text = str(raw or "").strip().rstrip("/")
    if not text or (legacy and text.lower() == legacy.lower()):
        return default
    try:
        parsed = urlsplit(text)
    except ValueError as err:
        raise ValueError(f"无效的网关地址：{err}") from err
    if parsed.scheme.lower() not in {"http", "https"} or not parsed.hostname:
        raise ValueError("网关地址必须使用 http 或 https 协议且包含主机名")
    if parsed.username is not None or parsed.password is not None:
        raise ValueError("网关地址禁止包含内嵌账号或密码")
    return text


def sanitize_model_text(
    text: Optional[str],
    *,
    max_len: int = 512,
    allow_newlines: bool = False,
) -> str:
    """清洗返回给大模型或存储的展示文本，剔除 URL、凭据片段、提取码与本地路径。"""
    raw = str(text or "")
    cleaned = _strip_control_chars(raw, allow_newlines=allow_newlines)
    cleaned = _URL_TEXT_RE.sub("", cleaned)
    cleaned = _SECRET_KV_RE.sub("", cleaned)
    cleaned = _LOCAL_PATH_RE.sub("", cleaned)
    if not allow_newlines:
        cleaned = _WHITESPACE_RE.sub(" ", cleaned)
    else:
        lines = [_WHITESPACE_RE.sub(" ", line).strip() for line in cleaned.splitlines()]
        cleaned = "\n".join(line for line in lines if line)
    cleaned = cleaned.strip(" |·,，;；-")
    if len(cleaned) > max_len:
        cleaned = cleaned[:max_len].rstrip()
    return cleaned


def sanitize_user_query(text: Optional[str], *, max_len: int = 200) -> str:
    """清洗模型传入的检索片名或文本参数。"""
    raw = _strip_control_chars(str(text or ""), allow_newlines=False)
    cleaned = _WHITESPACE_RE.sub(" ", raw).strip()
    if len(cleaned) > max_len:
        cleaned = cleaned[:max_len].strip()
    return cleaned


def first_non_empty(*values: Any) -> Optional[str]:
    """返回首个去空白后非空的字符串。"""
    for value in values:
        if value is None:
            continue
        text = str(value).strip()
        if text:
            return text
    return None


def parse_non_negative_int(value: Any, default: int = 0) -> int:
    """把数值或数字字符串宽容解析为非负整数。"""
    if value is None or isinstance(value, bool):
        return default
    try:
        if isinstance(value, (int, float)):
            return max(0, int(value))
        text = str(value).strip()
        if not text:
            return default
        return max(0, int(float(text)))
    except (TypeError, ValueError):
        return default


def parse_bool(value: Any, default: bool = False) -> bool:
    """宽容解析布尔标志。"""
    if value is None:
        return default
    if isinstance(value, bool):
        return value
    if isinstance(value, (int, float)):
        return value != 0
    text = str(value).strip().lower()
    if text in {"true", "1", "yes", "on"}:
        return True
    if text in {"false", "0", "no", "off"}:
        return False
    return default


def validate_share_url(raw_url: Optional[str]) -> Optional[str]:
    """校验 http/https 分享链接，拒绝空白字符与内嵌凭据。"""
    if not raw_url:
        return None
    text = str(raw_url).strip()
    if not text or len(text) > MAX_SHARE_URL_LEN or any(ch.isspace() for ch in text):
        return None
    try:
        parsed = urlsplit(text)
    except ValueError:
        return None
    if parsed.scheme.lower() not in {"http", "https"} or not parsed.hostname:
        return None
    if parsed.username is not None or parsed.password is not None:
        return None
    return text


def is_valid_magnet_link(raw: str) -> bool:
    """校验磁力链接包含合法 40 位 hex / 32 位 base32 btih 或 8+ 位 hex btmh。"""
    trimmed = raw.strip()
    if not trimmed.lower().startswith("magnet:?"):
        return False
    query_part = trimmed[len("magnet:?"):]
    for part in query_part.split("&"):
        if "=" not in part:
            continue
        key, value = part.split("=", 1)
        if key.strip().lower() != "xt":
            continue
        val = value.strip()
        lower_val = val.lower()
        if lower_val.startswith("urn:btih:"):
            digest = val[len("urn:btih:"):]
            if _BTIH_HEX_RE.match(digest) or _BTIH_BASE32_RE.match(digest.upper()):
                return True
        elif lower_val.startswith("urn:btmh:"):
            digest = val[len("urn:btmh:"):]
            if _BTMH_HEX_RE.match(digest):
                return True
    return False


def is_valid_ed2k_link(raw: str) -> bool:
    """校验电驴链接符合 ed2k://|file|... 基本结构。"""
    trimmed = raw.strip()
    lower = trimmed.lower()
    if not lower.startswith("ed2k://"):
        return False
    body = trimmed[len("ed2k://"):]
    return bool(body) and "|file|" in lower


def _matches_domain(host: str, domains: tuple[str, ...]) -> bool:
    """判断主机名是否匹配目标域名及其子域。"""
    clean_host = host.split(":", 1)[0].lower()
    for domain in domains:
        if clean_host == domain or clean_host.endswith(f".{domain}"):
            return True
    return False


def is_pan_share_domain(raw: str) -> bool:
    """判定是否为网盘分享域名，防止网盘分享链接混入离线下载列表。"""
    trimmed = raw.strip()
    lower = trimmed.lower()
    if not lower or lower.startswith("magnet:?") or lower.startswith("ed2k://"):
        return False
    try:
        parsed = urlparse(trimmed)
        if parsed.hostname:
            return _matches_domain(parsed.hostname, PAN_SHARE_DOMAINS)
    except ValueError:
        pass
    host_candidate = lower.split("/", 1)[0]
    return _matches_domain(host_candidate, PAN_SHARE_DOMAINS)


def collect_offline_urls(
    magnet_url: Optional[str] = None,
    magnet_urls: Optional[list[str]] = None,
) -> list[str]:
    """仅采集通过安全与防污染校验的离线链接（magnet/ed2k/非网盘http(s)）。"""
    candidates: list[str] = []
    if magnet_url:
        candidates.append(magnet_url)
    if magnet_urls:
        candidates.extend(magnet_urls)

    valid_urls: list[str] = []
    seen: set[str] = set()
    for raw in candidates:
        trimmed = str(raw or "").strip()
        if not trimmed or len(trimmed) > MAX_OFFLINE_URL_LEN or any(ch.isspace() for ch in trimmed):
            continue
        lower = trimmed.lower()
        accepted = False
        if lower.startswith("magnet:?"):
            accepted = is_valid_magnet_link(trimmed)
        elif lower.startswith("ed2k://"):
            accepted = is_valid_ed2k_link(trimmed)
        elif lower.startswith("http://") or lower.startswith("https://"):
            if not is_pan_share_domain(trimmed) and validate_share_url(trimmed) is not None:
                accepted = True
        if accepted and trimmed not in seen:
            seen.add(trimmed)
            valid_urls.append(trimmed)
            if len(valid_urls) >= MAX_OFFLINE_URLS_COUNT:
                break
    return valid_urls


def extract_receive_code(raw_url: str) -> str:
    """按 password -> pwd -> pass 优先级从分享 URL query 提取提取码。"""
    trimmed = str(raw_url or "").strip()
    if not trimmed or "?" not in trimmed:
        return ""
    try:
        parsed = urlsplit(trimmed)
        query = parsed.query
    except ValueError:
        query = trimmed.split("?", 1)[1].split("#", 1)[0]
    if not query:
        return ""
    params = parse_qs(query, keep_blank_values=False)
    lowered = {k.lower(): v for k, v in params.items()}
    for key in ("password", "pwd", "pass"):
        values = lowered.get(key)
        if values:
            val = unquote(str(values[0])).strip()
            if val:
                return val
    return ""


def extract_115_share_code(share_url: str) -> Optional[tuple[str, str]]:
    """从 115 分享链接中提取 (share_code, receive_code)。"""
    trimmed = str(share_url or "").strip()
    if not trimmed:
        return None
    try:
        parsed = urlsplit(trimmed)
    except ValueError:
        return None
    segments = [seg for seg in parsed.path.split("/") if seg]
    if "s" not in segments:
        return None
    idx = segments.index("s")
    if idx + 1 >= len(segments):
        return None
    code = segments[idx + 1].strip()
    if not code:
        return None
    return code, extract_receive_code(trimmed)


def classify_pansou_type(raw_url: str, fallback_type: Optional[str] = None) -> str:
    """协议优先于域名判定 PanSou 资源渠道类型。"""
    trimmed = str(raw_url or "").strip()
    lower = trimmed.lower()
    if lower.startswith("magnet:?"):
        return "magnet"
    if lower.startswith("ed2k://"):
        return "ed2k"
    try:
        parsed_host = (urlsplit(trimmed).hostname or "").lower()
    except ValueError:
        parsed_host = ""
    if not parsed_host:
        first_seg = lower.split("/", 1)[0]
        parsed_host = first_seg.split(":", 1)[0]

    domain_map = (
        (_PAN_115_DOMAINS, "115"),
        (("quark.cn",), "quark"),
        (("alipan.com", "aliyundrive.com"), "aliyun"),
        (("baidu.com",), "baidu"),
        (("xunlei.com",), "xunlei"),
        (("drive.uc.cn", "uc.cn"), "uc"),
        (("189.cn",), "tianyi"),
        (("123pan.com", "123684.com", "123865.com"), "123pan"),
    )
    for domains, channel in domain_map:
        if _matches_domain(parsed_host, domains):
            return channel

    fallback = str(fallback_type or "").strip()
    return fallback if fallback else "other"


def clean_pansou_title(note: str) -> str:
    """取 note 首行并剥离常见装饰前缀。"""
    first_line = ""
    for line in str(note or "").splitlines():
        stripped = line.strip()
        if stripped:
            first_line = stripped
            break
    if not first_line:
        return ""
    prefixes = ("【标题】：", "【标题】:", "名称:", "名称：", "🎬", "📺", "📢")
    result = first_line
    changed = True
    while changed:
        changed = False
        result = result.strip()
        for prefix in prefixes:
            if result.startswith(prefix):
                result = result[len(prefix):].strip()
                changed = True
    return result


def normalize_resolution(value: Optional[str]) -> Optional[str]:
    """统一分辨率标签为 4K / 1080P / 720P。"""
    if not value:
        return None
    lower = str(value).strip().lower()
    if not lower or lower == "all":
        return None
    if "4k" in lower or "2160" in lower or "uhd" in lower:
        return "4K"
    if "1080" in lower or "fhd" in lower:
        return "1080P"
    if "720" in lower:
        return "720P"
    return None


def parse_video_codec(text: str) -> Optional[str]:
    """从文本中提取视频编码标签。"""
    lower = text.lower()
    if any(tok in lower for tok in ("hevc", "h.265", "h265", "x265")):
        return "HEVC"
    if any(tok in lower for tok in ("avc", "h.264", "h264", "x264")):
        return "H.264"
    if _AV1_RE.search(lower):
        return "AV1"
    return None


def parse_audio_codec(text: str) -> Optional[str]:
    """从文本中提取音频编码标签。"""
    lower = text.lower()
    if "atmos" in lower or "全景声" in lower:
        return "Atmos"
    if "dts-hd" in lower or "dtshd" in lower:
        return "DTS-HD"
    if _DTS_RE.search(lower):
        return "DTS"
    if "truehd" in lower:
        return "TrueHD"
    if _AAC_RE.search(lower):
        return "AAC"
    if any(tok in lower for tok in ("ac3", "eac3", "ddp")):
        return "DDP"
    return None


def parse_hdr(text: str) -> Optional[str]:
    """从文本中提取 HDR 规格标签。"""
    lower = text.lower()
    if _DV_RE.search(lower) or "dovi" in lower or "dolby vision" in lower or "杜比视界" in lower:
        return "DV"
    if "hdr10+" in lower:
        return "HDR10+"
    if "hdr" in lower:
        return "HDR"
    return None


def parse_chinese_subtitle(text: str) -> bool:
    """检测中文字幕或国配关键词。"""
    return any(kw in text for kw in ("中字", "官中", "内封中字", "中文字幕", "国语", "国配", "简繁"))


def _parse_cn_or_arabic(token: str) -> Optional[int]:
    """解析阿拉伯数字或中文季数（1..99）。"""
    if token.isdigit():
        return int(token)
    if len(token) == 1 and token in _CN_DIGITS:
        return _CN_DIGITS[token]
    if token.startswith("十"):
        rest = token[1:]
        if not rest:
            return 10
        if len(rest) == 1 and rest in _CN_DIGITS:
            return 10 + _CN_DIGITS[rest]
    if token.endswith("十") and len(token) == 2 and token[0] in _CN_DIGITS:
        return _CN_DIGITS[token[0]] * 10
    if len(token) == 3 and token[1] == "十" and token[0] in _CN_DIGITS and token[2] in _CN_DIGITS:
        return _CN_DIGITS[token[0]] * 10 + _CN_DIGITS[token[2]]
    return None


def parse_season(text: str) -> Optional[int]:
    """从标题或备注中提取季号。"""
    match = _SEASON_RE.search(text)
    if not match:
        return None
    if match.group(1):
        return int(match.group(1))
    if match.group(2):
        return _parse_cn_or_arabic(match.group(2))
    return None


def parse_size_bytes(text: Optional[str]) -> int:
    """解析人类可读文件大小文本为字节数。"""
    if not text:
        return 0
    match = _SIZE_RE.search(str(text))
    if not match:
        return 0
    try:
        value = float(match.group(1))
    except ValueError:
        return 0
    unit = match.group(2).upper()
    if len(unit) == 1:
        unit += "B"
    multipliers = {
        "KB": 1024,
        "MB": 1024 ** 2,
        "GB": 1024 ** 3,
        "TB": 1024 ** 4,
    }
    return max(0, int(value * multipliers.get(unit, 1)))


def format_byte_size(num_bytes: int) -> str:
    """格式化字节数为可读文本。"""
    if num_bytes <= 0:
        return "未知大小"
    units = ("B", "KB", "MB", "GB", "TB")
    val = float(num_bytes)
    idx = 0
    while val >= 1024.0 and idx < len(units) - 1:
        val /= 1024.0
        idx += 1
    if idx == 0:
        return f"{int(val)} B"
    return f"{val:.2f} {units[idx]}"


@dataclass
class NormalizedCandidate:
    """内部标准化候选资源（包含仅执行期使用的敏感执行参数，绝不直接暴露给模型）。"""

    source: str
    candidate_id: str
    display_title: str
    resolution: Optional[str]
    video_codec: Optional[str]
    audio_codec: Optional[str]
    hdr: Optional[str]
    has_chinese_subtitle: bool
    size_bytes: int
    use_count: int
    unlock_cost: int
    share_id: str
    resource_id: Optional[str]
    share_kind: str
    file_name: Optional[str]
    season: Optional[int]
    share_url: Optional[str]
    receive_code: Optional[str]
    offline_urls: list[str] = field(default_factory=list)
    recommendation: str = ""
    score: float = 0.0

    def dedupe_key(self) -> tuple[str, str]:
        """构造跨渠道去重键（相同 115 share_code 或相同磁力/电驴指纹自动合并）。"""
        if self.share_url:
            parsed = extract_115_share_code(self.share_url)
            if parsed:
                return ("115_code", parsed[0].lower())
            base_url = self.share_url.split("?", 1)[0].rstrip("/").lower()
            return ("share_url", base_url)
        if self.offline_urls:
            primary = self.offline_urls[0]
            lower = primary.lower()
            if lower.startswith("magnet:?"):
                for part in primary[len("magnet:?"):].split("&"):
                    if part.lower().startswith("xt="):
                        return ("magnet_xt", part[3:].strip().lower())
            return ("offline_url", lower)
        return ("dian115_share", f"{self.source}:{self.share_id}")

    def to_safe_summary(self) -> dict[str, Any]:
        """投影为仅含安全展示元数据与不透明 candidate_id 的模型可见字典。"""
        return {
            "source": self.source,
            "candidate_id": self.candidate_id,
            "display_title": self.display_title,
            "resolution": self.resolution,
            "video_codec": self.video_codec,
            "audio_codec": self.audio_codec,
            "hdr": self.hdr,
            "has_chinese_subtitle": self.has_chinese_subtitle,
            "size_bytes": self.size_bytes,
            "size_human": format_byte_size(self.size_bytes),
            "use_count": self.use_count,
            "unlock_cost": self.unlock_cost,
            "recommendation": self.recommendation,
        }

    def to_contract_candidate(self) -> dict[str, Any]:
        """投影为符合 omnihub-agent-action.schema.json 的 candidate 对象。"""
        return {
            "source": self.source,
            "candidate_id": self.candidate_id,
            "display_title": self.display_title,
            "resolution": self.resolution,
            "video_codec": self.video_codec,
            "audio_codec": self.audio_codec,
            "hdr": self.hdr,
            "has_chinese_subtitle": self.has_chinese_subtitle,
            "size_bytes": self.size_bytes,
            "use_count": self.use_count,
            "unlock_cost": self.unlock_cost,
            "recommendation": self.recommendation,
        }

    def to_execution_payload(self) -> dict[str, Any]:
        """投影为仅在 claim 接口下发给原生端消费的执行参数。"""
        return {
            "share_id": self.share_id,
            "resource_id": self.resource_id,
            "share_kind": self.share_kind,
            "file_name": self.file_name,
            "season": self.season,
            "share_url": self.share_url,
            "receive_code": self.receive_code,
            "offline_urls": list(self.offline_urls),
            "expected_unlock_cost": self.unlock_cost,
        }


def compute_candidate_score(candidate: NormalizedCandidate) -> float:
    """按分辨率、中字、HDR、编码、体积、使用次数与解锁成本计算综合排序分。"""
    score = 0.0
    res_weights = {"4K": 400.0, "1080P": 250.0, "720P": 100.0}
    score += res_weights.get(candidate.resolution or "", 0.0)
    if candidate.has_chinese_subtitle:
        score += 180.0
    hdr_weights = {"DV": 90.0, "HDR10+": 75.0, "HDR": 60.0}
    score += hdr_weights.get(candidate.hdr or "", 0.0)
    vcodec_weights = {"HEVC": 50.0, "AV1": 45.0, "H.264": 25.0}
    score += vcodec_weights.get(candidate.video_codec or "", 0.0)
    acodec_weights = {"TrueHD": 20.0, "Atmos": 20.0, "DTS-HD": 12.0, "DTS": 10.0, "DDP": 6.0, "AAC": 4.0}
    score += acodec_weights.get(candidate.audio_codec or "", 0.0)

    if candidate.size_bytes > 0:
        size_gb = candidate.size_bytes / float(1024 ** 3)
        score += 20.0 + min(size_gb, 120.0) * 1.5

    score += min(candidate.use_count, 500) * 0.2
    if candidate.unlock_cost == 0:
        score += 30.0
    else:
        score -= min(candidate.unlock_cost, 100) * 2.0
    return round(score, 3)


def build_recommendation(candidate: NormalizedCandidate) -> str:
    """生成安全、简明的中文推荐说明（满足契约长度与单行约束）。"""
    parts: list[str] = []
    quality = " ".join(
        tok for tok in (candidate.resolution, candidate.hdr, candidate.video_codec) if tok
    )
    if quality:
        parts.append(quality)
    if candidate.has_chinese_subtitle:
        parts.append("含中字")
    if candidate.size_bytes > 0:
        parts.append(format_byte_size(candidate.size_bytes))
    if candidate.use_count > 0:
        parts.append(f"使用{candidate.use_count}次")
    if candidate.unlock_cost == 0:
        parts.append("免积分")
    else:
        parts.append(f"消耗{candidate.unlock_cost}积分")
    text = " · ".join(parts) if parts else f"{candidate.source} 候选资源"
    sanitized = sanitize_model_text(text, max_len=256, allow_newlines=False)
    return sanitized or "推荐候选资源"


def _make_opaque_candidate_id(seed: str) -> str:
    """生成符合契约长度的不透明候选 ID。"""
    digest = hashlib.sha256(seed.encode("utf-8")).hexdigest()[:20]
    return f"ohcand_{digest}"


def _extract_protocol_links(text: str) -> list[str]:
    """从 tag_raw 文本中提取 magnet/ed2k 链接。"""
    return [m.group(0).strip() for m in _PROTOCOL_LINK_RE.finditer(text or "")]


def normalize_dian115_shares(
    shares: list[dict[str, Any]],
    *,
    fallback_title: str,
) -> list[NormalizedCandidate]:
    """将癫影 /api/media/shares 原始条目规范化为内部候选列表。"""
    normalized: list[NormalizedCandidate] = []
    for idx, raw in enumerate(shares):
        if not isinstance(raw, dict):
            continue
        share_id = first_non_empty(raw.get("id"), raw.get("resource_id"))
        if not share_id:
            continue
        share_id = share_id[:128]
        resource_id = first_non_empty(raw.get("resource_id"))
        if resource_id:
            resource_id = resource_id[:128]

        raw_kind = str(raw.get("share_kind") or "").strip()
        kind_label = str(raw.get("share_kind_label") or "").strip()
        is_115 = raw_kind == "115" or ("115" in kind_label)
        is_magnet = raw_kind in {"offline", "magnet"} or ("磁力" in kind_label)

        share_url = validate_share_url(first_non_empty(raw.get("share_url"), raw.get("url_115")))
        receive_code = first_non_empty(
            raw.get("receive_code"),
            raw.get("code_pwd"),
            raw.get("password"),
        )
        if not receive_code and share_url:
            receive_code = extract_receive_code(share_url) or None
        if receive_code:
            receive_code = _strip_control_chars(receive_code, allow_newlines=False).strip()[:64] or None

        raw_offline: list[str] = []
        primary_list = raw.get("urls") or raw.get("magnet_urls") or []
        if isinstance(primary_list, list):
            raw_offline.extend(str(item) for item in primary_list if item)
        for field_name in ("url", "magnet_url", "magnet"):
            val = first_non_empty(raw.get(field_name))
            if val:
                raw_offline.append(val)
        tag_raw = str(raw.get("tag_raw") or "").strip()
        if "ed2k://" in tag_raw.lower() or "magnet:?" in tag_raw.lower():
            raw_offline.extend(_extract_protocol_links(tag_raw))
        offline_urls = collect_offline_urls(magnet_urls=raw_offline)

        if is_115:
            share_kind = "115"
        elif is_magnet:
            share_kind = "magnet" if raw_kind == "magnet" else "offline"
        elif raw_kind and not any(ch.isspace() for ch in raw_kind):
            share_kind = raw_kind[:32]
        else:
            share_kind = "115" if share_url else "offline"

        raw_file_name = first_non_empty(raw.get("file_name"))
        safe_file_name = (
            sanitize_model_text(raw_file_name, max_len=512, allow_newlines=False)
            if raw_file_name
            else None
        )
        display_title = (
            safe_file_name
            or sanitize_model_text(tag_raw, max_len=512, allow_newlines=False)
            or sanitize_model_text(fallback_title, max_len=512, allow_newlines=False)
            or "未知资源"
        )

        combined_meta = f"{raw_file_name or ''} {tag_raw} {raw.get('resolution') or ''}"
        resolution = normalize_resolution(first_non_empty(raw.get("resolution"))) or normalize_resolution(combined_meta)
        video_codec = first_non_empty(raw.get("video_codec")) or parse_video_codec(combined_meta)
        audio_codec = first_non_empty(raw.get("audio_codec")) or parse_audio_codec(combined_meta)
        hdr = first_non_empty(raw.get("hdr")) or parse_hdr(combined_meta)
        has_cn_sub = parse_bool(raw.get("has_chinese_subtitle")) or parse_chinese_subtitle(combined_meta)

        size_bytes = parse_non_negative_int(raw.get("total_size_bytes"))
        if size_bytes == 0:
            size_bytes = parse_size_bytes(first_non_empty(raw.get("total_size_human"), raw_file_name, tag_raw))

        use_count = parse_non_negative_int(raw.get("use_count"))
        unlock_cost = parse_non_negative_int(raw.get("unlock_cost"))

        season_val: Optional[int] = None
        if raw.get("season") is not None and not isinstance(raw.get("season"), bool):
            try:
                parsed_season = int(raw["season"])
                if 0 <= parsed_season <= 1000:
                    season_val = parsed_season
            except (TypeError, ValueError):
                season_val = None
        if season_val is None:
            season_val = parse_season(combined_meta)

        candidate = NormalizedCandidate(
            source="dian115",
            candidate_id=_make_opaque_candidate_id(f"dian115:{share_id}:{resource_id or ''}:{idx}"),
            display_title=display_title[:512],
            resolution=resolution[:64] if resolution else None,
            video_codec=video_codec[:64] if video_codec else None,
            audio_codec=audio_codec[:64] if audio_codec else None,
            hdr=hdr[:64] if hdr else None,
            has_chinese_subtitle=has_cn_sub,
            size_bytes=size_bytes,
            use_count=use_count,
            unlock_cost=unlock_cost,
            share_id=share_id,
            resource_id=resource_id,
            share_kind=share_kind,
            file_name=safe_file_name or display_title[:512],
            season=season_val,
            share_url=share_url,
            receive_code=receive_code,
            offline_urls=offline_urls,
        )
        candidate.score = compute_candidate_score(candidate)
        candidate.recommendation = build_recommendation(candidate)
        normalized.append(candidate)
    return normalized


def normalize_pansou_results(
    envelope: dict[str, Any],
    *,
    fallback_title: str,
) -> list[NormalizedCandidate]:
    """将 PanSou merged_by_type 结果规范化为仅面向 115 转存的候选列表。"""
    data = envelope.get("data")
    if not isinstance(data, dict):
        return []
    merged = data.get("merged_by_type")
    if not isinstance(merged, dict):
        return []

    channel_keys: list[str] = []
    seen_keys: set[str] = set()
    for key in PANSOU_EXTRACTION_ORDER:
        if key in merged and key not in seen_keys:
            seen_keys.add(key)
            channel_keys.append(key)
    for key in sorted(merged):
        if key not in seen_keys:
            seen_keys.add(key)
            channel_keys.append(key)

    normalized: list[NormalizedCandidate] = []
    global_idx = 0
    for channel_key in channel_keys:
        raw_list = merged.get(channel_key)
        if not isinstance(raw_list, list):
            continue
        for raw in raw_list:
            if not isinstance(raw, dict):
                continue
            global_idx += 1
            raw_url = str(raw.get("url") or "").strip()
            if not raw_url:
                continue
            resolved_type = classify_pansou_type(raw_url, fallback_type=channel_key)
            if resolved_type not in {"115", "magnet", "ed2k"}:
                continue

            note = str(raw.get("note") or "")
            combined = f"{note}\n{raw_url}"
            clean_title = clean_pansou_title(note)
            safe_title = (
                sanitize_model_text(clean_title, max_len=512, allow_newlines=False)
                or sanitize_model_text(fallback_title, max_len=512, allow_newlines=False)
                or "网盘资源"
            )

            share_url: Optional[str] = None
            receive_code: Optional[str] = None
            offline_urls: list[str] = []
            if resolved_type == "115":
                share_url = validate_share_url(raw_url)
                if not share_url:
                    continue
                explicit_pwd = first_non_empty(raw.get("password"))
                receive_code = explicit_pwd or extract_receive_code(share_url) or None
                if receive_code:
                    receive_code = _strip_control_chars(receive_code, allow_newlines=False).strip()[:64] or None
                parsed_115 = extract_115_share_code(share_url)
                share_id = parsed_115[0] if parsed_115 else f"ps115_{hashlib.sha256(share_url.encode('utf-8')).hexdigest()[:16]}"
                share_kind = "115"
            else:
                # 严格隔离：离线链接只取主 url，绝不从 raw.urls 采集
                offline_urls = collect_offline_urls(magnet_url=raw_url)
                if not offline_urls:
                    continue
                share_id = f"psoff_{hashlib.sha256(offline_urls[0].encode('utf-8')).hexdigest()[:16]}"
                share_kind = "offline"

            resolution = normalize_resolution(combined)
            video_codec = parse_video_codec(combined)
            audio_codec = parse_audio_codec(combined)
            hdr = parse_hdr(combined)
            has_cn_sub = parse_chinese_subtitle(combined)
            season_val = parse_season(combined)
            size_bytes = parse_size_bytes(combined)

            candidate = NormalizedCandidate(
                source="pansou",
                candidate_id=_make_opaque_candidate_id(f"pansou:{resolved_type}:{share_id}:{global_idx}"),
                display_title=safe_title[:512],
                resolution=resolution[:64] if resolution else None,
                video_codec=video_codec[:64] if video_codec else None,
                audio_codec=audio_codec[:64] if audio_codec else None,
                hdr=hdr[:64] if hdr else None,
                has_chinese_subtitle=has_cn_sub,
                size_bytes=size_bytes,
                use_count=0,
                unlock_cost=0,
                share_id=share_id[:128],
                resource_id=None,
                share_kind=share_kind,
                file_name=safe_title[:512],
                season=season_val,
                share_url=share_url,
                receive_code=receive_code,
                offline_urls=offline_urls,
            )
            candidate.score = compute_candidate_score(candidate)
            candidate.recommendation = build_recommendation(candidate)
            normalized.append(candidate)
    return normalized


def _merge_duplicate(primary: NormalizedCandidate, secondary: NormalizedCandidate) -> NormalizedCandidate:
    """合并同一资源的元信息：优先保留零成本或已带链接的一方，并补齐缺失字段。"""
    # 若一方免积分或已带链接而另一方付费，优先免积分/可直接转存的一方
    primary_rank = (
        1 if (primary.share_url or primary.offline_urls) else 0,
        -primary.unlock_cost,
        primary.score,
    )
    secondary_rank = (
        1 if (secondary.share_url or secondary.offline_urls) else 0,
        -secondary.unlock_cost,
        secondary.score,
    )
    winner, loser = (primary, secondary) if primary_rank >= secondary_rank else (secondary, primary)
    merged = NormalizedCandidate(
        source=winner.source,
        candidate_id=winner.candidate_id,
        display_title=winner.display_title if len(winner.display_title) >= len(loser.display_title) else loser.display_title,
        resolution=winner.resolution or loser.resolution,
        video_codec=winner.video_codec or loser.video_codec,
        audio_codec=winner.audio_codec or loser.audio_codec,
        hdr=winner.hdr or loser.hdr,
        has_chinese_subtitle=winner.has_chinese_subtitle or loser.has_chinese_subtitle,
        size_bytes=max(winner.size_bytes, loser.size_bytes),
        use_count=max(winner.use_count, loser.use_count),
        unlock_cost=min(winner.unlock_cost, loser.unlock_cost),
        share_id=winner.share_id,
        resource_id=winner.resource_id or loser.resource_id,
        share_kind=winner.share_kind,
        file_name=winner.file_name or loser.file_name,
        season=winner.season if winner.season is not None else loser.season,
        share_url=winner.share_url or loser.share_url,
        receive_code=winner.receive_code or loser.receive_code,
        offline_urls=winner.offline_urls or loser.offline_urls,
    )
    merged.score = compute_candidate_score(merged)
    merged.recommendation = build_recommendation(merged)
    return merged


def deduplicate_and_rank_candidates(
    candidates: list[NormalizedCandidate],
    *,
    season: Optional[int] = None,
    resolution: Optional[str] = None,
    chinese_subtitle_only: bool = False,
    min_size_bytes: Optional[int] = None,
    max_size_bytes: Optional[int] = None,
    limit: int = 8,
) -> list[NormalizedCandidate]:
    """过滤、去重并按综合质量与成本对候选排序。"""
    deduped: dict[tuple[str, str], NormalizedCandidate] = {}
    for item in candidates:
        key = item.dedupe_key()
        existing = deduped.get(key)
        if existing is None:
            deduped[key] = item
        else:
            deduped[key] = _merge_duplicate(existing, item)

    target_res = normalize_resolution(resolution)
    filtered: list[NormalizedCandidate] = []
    for item in deduped.values():
        if season is not None and item.season is not None and item.season != season:
            continue
        if target_res is not None and item.resolution != target_res:
            continue
        if chinese_subtitle_only and not item.has_chinese_subtitle:
            continue
        if min_size_bytes is not None and item.size_bytes < min_size_bytes:
            continue
        if max_size_bytes is not None and item.size_bytes > max_size_bytes:
            continue
        filtered.append(item)

    filtered.sort(
        key=lambda c: (
            c.score,
            1 if c.has_chinese_subtitle else 0,
            c.size_bytes,
            c.use_count,
            -c.unlock_cost,
            c.display_title,
        ),
        reverse=True,
    )
    return filtered[:max(1, limit)]


class OmniHubGatewayClient:
    """癫影115 与 PanSou 网关异步客户端，严格控制超时与响应体积并隔离敏感凭据日志。"""

    def __init__(
        self,
        *,
        dian115_base_url: str = DEFAULT_DIAN115_BASE_URL,
        pansou_base_url: str = DEFAULT_PANSOU_BASE_URL,
        pansou_bearer_token: str = "",
        timeout_seconds: float = DEFAULT_TIMEOUT_SECONDS,
        max_response_bytes: int = MAX_RESPONSE_BYTES,
        transport: Optional[AsyncHttpTransport] = None,
    ) -> None:
        self.dian115_base_url = normalize_base_url(
            dian115_base_url, DEFAULT_DIAN115_BASE_URL, legacy=LEGACY_DIAN115_BASE_URL
        )
        self.pansou_base_url = normalize_base_url(
            pansou_base_url, DEFAULT_PANSOU_BASE_URL, legacy=LEGACY_PANSOU_BASE_URL
        )
        self._pansou_bearer_token = str(pansou_bearer_token or "").strip()
        self.timeout_seconds = max(1.0, min(30.0, float(timeout_seconds)))
        self.max_response_bytes = max(4096, int(max_response_bytes))
        self._transport = transport

    async def _request_json(
        self,
        method: str,
        url: str,
        *,
        params: Optional[dict[str, Any]] = None,
        extra_headers: Optional[dict[str, str]] = None,
    ) -> Any:
        """执行有界 JSON 请求；绝不记录 Authorization、Cookie 或原始敏感查询参数。"""
        import json

        headers = {
            "Accept": "application/json",
            "User-Agent": DEFAULT_USER_AGENT,
        }
        if extra_headers:
            headers.update(extra_headers)

        safe_url = sanitize_log_url(url)
        try:
            if self._transport is not None:
                status_code, body, content_length = await self._transport(
                    method, url, params, headers, self.timeout_seconds
                )
            else:
                client = AsyncRequestUtils(
                    headers=headers,
                    timeout=self.timeout_seconds,
                    content_type="application/json",
                    accept_type="application/json",
                )
                response = await client.request(
                    method=method,
                    url=url,
                    params=params,
                    raise_exception=True,
                )
                if response is None:
                    raise OmniHubClientError("network_error", f"请求无响应：{safe_url}")
                status_code = int(response.status_code)
                raw_len = response.headers.get("content-length") if hasattr(response, "headers") else None
                content_length = int(raw_len) if raw_len and str(raw_len).isdigit() else None
                body = bytes(response.content or b"")
        except OmniHubClientError:
            raise
        except Exception as err:
            logger.warning(f"OmniHub 网关请求失败（{type(err).__name__}）：{safe_url}")
            raise OmniHubClientError("network_error", f"网关连接失败：{type(err).__name__}") from err

        if content_length is not None and content_length > self.max_response_bytes:
            raise OmniHubClientError("response_too_large", "网关响应体积超出安全上限")
        if len(body) > self.max_response_bytes:
            raise OmniHubClientError("response_too_large", "网关响应体积超出安全上限")
        if not (200 <= status_code < 300):
            logger.warning(f"OmniHub 网关返回异常状态码 {status_code}：{safe_url}")
            raise OmniHubClientError("http_error", f"网关返回 HTTP {status_code}")

        try:
            return json.loads(body.decode("utf-8"))
        except (UnicodeDecodeError, ValueError) as err:
            logger.warning(f"OmniHub 网关响应 JSON 解析失败：{safe_url}")
            raise OmniHubClientError("invalid_json", "网关返回了无效 JSON 数据") from err

    async def search_dian115_media(self, query: str, page: int = 1) -> list[dict[str, Any]]:
        """调用癫影 `/api/search` 按名称检索媒体与 TMDB ID。"""
        url = f"{self.dian115_base_url}/api/search"
        payload = await self._request_json(
            "GET",
            url,
            params={"q": query, "page": max(1, int(page))},
        )
        if not isinstance(payload, dict):
            return []
        results = payload.get("results")
        return results if isinstance(results, list) else []

    async def fetch_dian115_shares(
        self,
        *,
        tmdb_id: int,
        media_type: str,
        season: Optional[int] = None,
    ) -> dict[str, Any]:
        """调用癫影 `/api/media/shares` 获取候选分享列表。"""
        url = f"{self.dian115_base_url}/api/media/shares"
        params: dict[str, Any] = {
            "tmdb_id": int(tmdb_id),
            "media_type": media_type,
        }
        if season is not None:
            params["season"] = int(season)
        payload = await self._request_json("GET", url, params=params)
        return payload if isinstance(payload, dict) else {"shares": []}

    async def search_pansou(self, keyword: str, *, refresh: bool = False) -> dict[str, Any]:
        """调用 PanSou `/api/search?kw=...&res=merge` 获取聚合网盘结果。"""
        url = f"{self.pansou_base_url}/api/search"
        params: dict[str, Any] = {
            "kw": keyword,
            "res": "merge",
        }
        if refresh:
            params["refresh"] = "true"
        headers: dict[str, str] = {}
        if self._pansou_bearer_token:
            headers["Authorization"] = f"Bearer {self._pansou_bearer_token}"
        payload = await self._request_json("GET", url, params=params, extra_headers=headers)
        return payload if isinstance(payload, dict) else {}
