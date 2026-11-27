//! OmniHub Agent 智能助手交互卡片契约模型、严格校验规则与内联标记解析器。
//!
//! 覆盖三份版本化契约：
//! 1. `OmniHubAgentAction`（卡片状态与候选媒体/操作/风险/过期元数据）
//! 2. `OmniHubAgentActionClaim`（客户端执行器认领响应，仅含执行必需字段，严禁携带凭据或无关用户数据）
//! 3. `OmniHubAgentActionResult`（客户端执行结果回传请求，不含原始分享敏感凭据）
//!
//! 同时提供 `[omnihub-action:ohact_xxx]` 共享标记的严格解析、提取与无损剥离辅助函数。

use serde::{Deserialize, Serialize};
use thiserror::Error;
use url::Url;

/// 当前支持的契约版本号。
pub const OMNIHUB_AGENT_ACTION_SCHEMA_VERSION: i32 = 1;

/// Action ID 固定前缀。
pub const OMNIHUB_AGENT_ACTION_ID_PREFIX: &str = "ohact_";

/// Action ID 最小长度（`ohact_` + 1 个合法字符）。
pub const OMNIHUB_AGENT_ACTION_ID_MIN_LEN: usize = 7;

/// Action ID 最大长度。
pub const OMNIHUB_AGENT_ACTION_ID_MAX_LEN: usize = 64;

/// 共享标记固定前缀。
pub const OMNIHUB_AGENT_ACTION_MARKER_PREFIX: &str = "[omnihub-action:";

/// 共享标记固定后缀。
pub const OMNIHUB_AGENT_ACTION_MARKER_SUFFIX: &str = "]";

const MAX_SHORT_LABEL_LEN: usize = 64;
const MAX_IDENTIFIER_LEN: usize = 128;
const MAX_TITLE_LEN: usize = 256;
const MAX_LONG_TEXT_LEN: usize = 512;
const MAX_SHARE_URL_LEN: usize = 2048;
const MAX_OFFLINE_URL_LEN: usize = 4096;
const MAX_OFFLINE_URLS_COUNT: usize = 200;
const MIN_CLAIM_TOKEN_LEN: usize = 8;
const MAX_CLAIM_TOKEN_LEN: usize = 256;
const MIN_MEDIA_YEAR: i32 = 1800;
const MAX_MEDIA_YEAR: i32 = 2100;
const MAX_MEDIA_SEASON: i32 = 1000;

/// OmniHub Agent 动作契约校验与解析错误。
#[derive(Debug, Error, Clone, PartialEq, Eq)]
pub enum OmniHubAgentActionError {
    #[error("不支持的契约版本: {0}（当前仅支持 v1）")]
    UnsupportedSchemaVersion(i32),

    #[error("无效的 action_id 格式: {0}")]
    InvalidActionId(String),

    #[error("字段 {0} 不能为空或纯空白")]
    EmptyOrBlankField(&'static str),

    #[error("字段 {field} 长度超出上限（最大 {max}，实际 {actual}）")]
    FieldTooLong {
        field: &'static str,
        max: usize,
        actual: usize,
    },

    #[error("字段 {field} 长度不足（最小 {min}，实际 {actual}）")]
    FieldTooShort {
        field: &'static str,
        min: usize,
        actual: usize,
    },

    #[error("字段 {0} 包含非法控制字符")]
    InvalidControlCharacter(&'static str),

    #[error("字段 {0} 不允许包含空白字符")]
    UnexpectedWhitespace(&'static str),

    #[error("字段 {field} 必须为正数，实际为 {value}")]
    NonPositiveField { field: &'static str, value: i64 },

    #[error("字段 {field} 不能为负数，实际为 {value}")]
    NegativeField { field: &'static str, value: i64 },

    #[error("字段 {field} 超出合法范围 [{min}, {max}]，实际为 {actual}")]
    OutOfRangeField {
        field: &'static str,
        min: i64,
        max: i64,
        actual: i64,
    },

    #[error("字段 {field} 数量超出上限（最大 {max}，实际 {actual}）")]
    TooManyItems {
        field: &'static str,
        max: usize,
        actual: usize,
    },

    #[error("结果状态 {state:?} 与 success={success} 语义冲突")]
    InvalidStateResultCombination {
        state: OmniHubAgentActionState,
        success: bool,
    },

    #[error("字段 {field} URL 不合法: {reason}")]
    InvalidUrlField { field: &'static str, reason: String },

    #[error("无效的 OmniHub Action 标记: {0}")]
    InvalidMarker(String),

    #[error("JSON 解析或序列化失败: {0}")]
    JsonError(String),
}

/// 动作生命周期状态枚举。
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum OmniHubAgentActionState {
    Proposed,
    Claimed,
    Executing,
    Succeeded,
    Failed,
    Expired,
    Cancelled,
}

/// 媒体类型（同时约束媒体信息与目标目录类型）。
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum OmniHubAgentMediaType {
    Movie,
    Tv,
}

/// 候选资源来源。
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum OmniHubAgentCandidateSource {
    Dian115,
    Pansou,
}

/// 动作操作类型（v1 仅支持 `unlock_and_transfer`）。
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum OmniHubAgentOperationKind {
    UnlockAndTransfer,
}

/// 动作目标网盘（v1 仅支持 `pan115`）。
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum OmniHubAgentOperationTarget {
    Pan115,
}

/// 动作关联的 TMDB 媒体信息。
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct OmniHubAgentMedia {
    pub tmdb_id: i64,
    pub media_type: OmniHubAgentMediaType,
    pub title: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub year: Option<i32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub season: Option<i32>,
}

impl OmniHubAgentMedia {
    /// 校验媒体元数据的合法性与边界约束。
    pub fn validate(&self) -> Result<(), OmniHubAgentActionError> {
        if self.tmdb_id <= 0 {
            return Err(OmniHubAgentActionError::NonPositiveField {
                field: "media.tmdb_id",
                value: self.tmdb_id,
            });
        }
        validate_text_field("media.title", &self.title, MAX_TITLE_LEN, false)?;
        if let Some(year) = self.year
            && !(MIN_MEDIA_YEAR..=MAX_MEDIA_YEAR).contains(&year)
        {
            return Err(OmniHubAgentActionError::OutOfRangeField {
                field: "media.year",
                min: MIN_MEDIA_YEAR as i64,
                max: MAX_MEDIA_YEAR as i64,
                actual: year as i64,
            });
        }
        if let Some(season) = self.season
            && !(0..=MAX_MEDIA_SEASON).contains(&season)
        {
            return Err(OmniHubAgentActionError::OutOfRangeField {
                field: "media.season",
                min: 0,
                max: MAX_MEDIA_SEASON as i64,
                actual: season as i64,
            });
        }
        Ok(())
    }
}

/// 助手推荐的候选资源摘要。
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct OmniHubAgentCandidate {
    pub source: OmniHubAgentCandidateSource,
    pub candidate_id: String,
    pub display_title: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub resolution: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub video_codec: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub audio_codec: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub hdr: Option<String>,
    pub has_chinese_subtitle: bool,
    pub size_bytes: i64,
    pub use_count: i32,
    pub unlock_cost: i32,
    pub recommendation: String,
}

impl OmniHubAgentCandidate {
    /// 校验候选资源的字段长度、格式与非负数值约束。
    pub fn validate(&self) -> Result<(), OmniHubAgentActionError> {
        validate_text_field(
            "candidate.candidate_id",
            &self.candidate_id,
            MAX_IDENTIFIER_LEN,
            false,
        )?;
        validate_text_field(
            "candidate.display_title",
            &self.display_title,
            MAX_LONG_TEXT_LEN,
            false,
        )?;
        if let Some(resolution) = self.resolution.as_deref() {
            validate_text_field(
                "candidate.resolution",
                resolution,
                MAX_SHORT_LABEL_LEN,
                false,
            )?;
        }
        if let Some(video_codec) = self.video_codec.as_deref() {
            validate_text_field(
                "candidate.video_codec",
                video_codec,
                MAX_SHORT_LABEL_LEN,
                false,
            )?;
        }
        if let Some(audio_codec) = self.audio_codec.as_deref() {
            validate_text_field(
                "candidate.audio_codec",
                audio_codec,
                MAX_SHORT_LABEL_LEN,
                false,
            )?;
        }
        if let Some(hdr) = self.hdr.as_deref() {
            validate_text_field("candidate.hdr", hdr, MAX_SHORT_LABEL_LEN, false)?;
        }
        if self.size_bytes < 0 {
            return Err(OmniHubAgentActionError::NegativeField {
                field: "candidate.size_bytes",
                value: self.size_bytes,
            });
        }
        if self.use_count < 0 {
            return Err(OmniHubAgentActionError::NegativeField {
                field: "candidate.use_count",
                value: self.use_count as i64,
            });
        }
        if self.unlock_cost < 0 {
            return Err(OmniHubAgentActionError::NegativeField {
                field: "candidate.unlock_cost",
                value: self.unlock_cost as i64,
            });
        }
        validate_text_field(
            "candidate.recommendation",
            &self.recommendation,
            MAX_TITLE_LEN,
            false,
        )?;
        Ok(())
    }
}

/// 动作执行操作定义。
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct OmniHubAgentOperation {
    pub kind: OmniHubAgentOperationKind,
    pub target: OmniHubAgentOperationTarget,
    pub directory_kind: OmniHubAgentMediaType,
}

/// 动作风险提示标记。
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct OmniHubAgentRisk {
    pub spends_points: bool,
    pub writes_remote_files: bool,
}

/// 智能助手交互卡片主契约（v1）。
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct OmniHubAgentAction {
    pub schema_version: i32,
    pub action_id: String,
    pub state: OmniHubAgentActionState,
    pub media: OmniHubAgentMedia,
    pub candidate: OmniHubAgentCandidate,
    pub operation: OmniHubAgentOperation,
    pub risk: OmniHubAgentRisk,
    pub expires_at: i64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub fallback_reason: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub updated_at: Option<i64>,
}

impl OmniHubAgentAction {
    /// 校验卡片主契约的全部版本、标识、字符串及时间约束。
    pub fn validate(&self) -> Result<(), OmniHubAgentActionError> {
        validate_schema_version(self.schema_version)?;
        validate_action_id(&self.action_id)?;
        self.media.validate()?;
        self.candidate.validate()?;
        if self.expires_at <= 0 {
            return Err(OmniHubAgentActionError::NonPositiveField {
                field: "expires_at",
                value: self.expires_at,
            });
        }
        if let Some(reason) = self.fallback_reason.as_deref() {
            validate_text_field("fallback_reason", reason, MAX_LONG_TEXT_LEN, true)?;
        }
        if let Some(updated_at) = self.updated_at
            && updated_at <= 0
        {
            return Err(OmniHubAgentActionError::NonPositiveField {
                field: "updated_at",
                value: updated_at,
            });
        }
        Ok(())
    }

    /// 判断动作在指定 Unix 秒级时间戳是否已过期。
    pub fn is_expired(&self, now_unix_seconds: i64) -> bool {
        now_unix_seconds >= self.expires_at
    }

    /// 从 JSON 文本解码并执行完整校验（对未知可选字段保持前向兼容）。
    pub fn from_json_str(json: &str) -> Result<Self, OmniHubAgentActionError> {
        let parsed: Self = serde_json::from_str(json)
            .map_err(|err| OmniHubAgentActionError::JsonError(err.to_string()))?;
        parsed.validate()?;
        Ok(parsed)
    }

    /// 先校验再序列化为 JSON 字符串。
    pub fn to_json_string(&self) -> Result<String, OmniHubAgentActionError> {
        self.validate()?;
        serde_json::to_string(self)
            .map_err(|err| OmniHubAgentActionError::JsonError(err.to_string()))
    }
}

/// 认领响应中供原生执行器消费的资源执行信息（不含 Cookie、Bearer 或 JWT）。
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct OmniHubAgentActionExecution {
    pub share_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub resource_id: Option<String>,
    pub share_kind: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub file_name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub season: Option<i32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub share_url: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub receive_code: Option<String>,
    #[serde(default, deserialize_with = "deserialize_null_default_vec")]
    pub offline_urls: Vec<String>,
    pub expected_unlock_cost: i32,
}

impl OmniHubAgentActionExecution {
    /// 校验执行参数与分享/离线链接边界。
    pub fn validate(&self) -> Result<(), OmniHubAgentActionError> {
        validate_text_field(
            "execution.share_id",
            &self.share_id,
            MAX_IDENTIFIER_LEN,
            false,
        )?;
        if let Some(resource_id) = self.resource_id.as_deref() {
            validate_text_field(
                "execution.resource_id",
                resource_id,
                MAX_IDENTIFIER_LEN,
                false,
            )?;
        }
        validate_token_field("execution.share_kind", &self.share_kind, 1, 32)?;
        if let Some(file_name) = self.file_name.as_deref() {
            validate_text_field("execution.file_name", file_name, MAX_LONG_TEXT_LEN, false)?;
        }
        if let Some(season) = self.season
            && !(0..=MAX_MEDIA_SEASON).contains(&season)
        {
            return Err(OmniHubAgentActionError::OutOfRangeField {
                field: "execution.season",
                min: 0,
                max: MAX_MEDIA_SEASON as i64,
                actual: season as i64,
            });
        }
        if let Some(share_url) = self.share_url.as_deref() {
            validate_share_url("execution.share_url", share_url)?;
        }
        if let Some(receive_code) = self.receive_code.as_deref() {
            validate_text_field(
                "execution.receive_code",
                receive_code,
                MAX_SHORT_LABEL_LEN,
                false,
            )?;
        }
        if self.offline_urls.len() > MAX_OFFLINE_URLS_COUNT {
            return Err(OmniHubAgentActionError::TooManyItems {
                field: "execution.offline_urls",
                max: MAX_OFFLINE_URLS_COUNT,
                actual: self.offline_urls.len(),
            });
        }
        for entry in &self.offline_urls {
            validate_offline_url("execution.offline_urls", entry)?;
        }
        if self.expected_unlock_cost < 0 {
            return Err(OmniHubAgentActionError::NegativeField {
                field: "execution.expected_unlock_cost",
                value: self.expected_unlock_cost as i64,
            });
        }
        Ok(())
    }
}

/// 原生端认领动作后的响应契约（v1）。
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct OmniHubAgentActionClaim {
    pub schema_version: i32,
    pub action_id: String,
    pub state: OmniHubAgentActionState,
    pub source: OmniHubAgentCandidateSource,
    pub claim_token: String,
    pub claim_version: i32,
    pub expires_at: i64,
    pub media: OmniHubAgentMedia,
    pub operation: OmniHubAgentOperation,
    pub risk: OmniHubAgentRisk,
    pub execution: OmniHubAgentActionExecution,
}

impl OmniHubAgentActionClaim {
    /// 校验认领响应的完整性与执行边界约束。
    pub fn validate(&self) -> Result<(), OmniHubAgentActionError> {
        validate_schema_version(self.schema_version)?;
        validate_action_id(&self.action_id)?;
        validate_token_field(
            "claim_token",
            &self.claim_token,
            MIN_CLAIM_TOKEN_LEN,
            MAX_CLAIM_TOKEN_LEN,
        )?;
        if self.claim_version <= 0 {
            return Err(OmniHubAgentActionError::NonPositiveField {
                field: "claim_version",
                value: self.claim_version as i64,
            });
        }
        if self.expires_at <= 0 {
            return Err(OmniHubAgentActionError::NonPositiveField {
                field: "expires_at",
                value: self.expires_at,
            });
        }
        self.media.validate()?;
        self.execution.validate()?;
        Ok(())
    }

    /// 判断认领凭证在指定 Unix 秒级时间戳是否已过期。
    pub fn is_expired(&self, now_unix_seconds: i64) -> bool {
        now_unix_seconds >= self.expires_at
    }

    /// 从 JSON 文本解码并执行完整校验（对未知可选字段保持前向兼容）。
    pub fn from_json_str(json: &str) -> Result<Self, OmniHubAgentActionError> {
        let parsed: Self = serde_json::from_str(json)
            .map_err(|err| OmniHubAgentActionError::JsonError(err.to_string()))?;
        parsed.validate()?;
        Ok(parsed)
    }

    /// 先校验再序列化为 JSON 字符串。
    pub fn to_json_string(&self) -> Result<String, OmniHubAgentActionError> {
        self.validate()?;
        serde_json::to_string(self)
            .map_err(|err| OmniHubAgentActionError::JsonError(err.to_string()))
    }
}

/// 原生端执行完成或失败后回传给服务端的精简结果契约（v1）。
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct OmniHubAgentActionResult {
    pub schema_version: i32,
    pub action_id: String,
    pub state: OmniHubAgentActionState,
    pub stage: String,
    pub success: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error_category: Option<String>,
    pub message: String,
    pub added_count: i32,
    pub already_exists_count: i32,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub transferred_directory: Option<String>,
}

impl OmniHubAgentActionResult {
    /// 校验结果回传契约的状态一致性、非负计数与安全消息边界。
    pub fn validate(&self) -> Result<(), OmniHubAgentActionError> {
        validate_schema_version(self.schema_version)?;
        validate_action_id(&self.action_id)?;
        validate_token_field("stage", &self.stage, 1, MAX_SHORT_LABEL_LEN)?;
        if let Some(error_category) = self.error_category.as_deref() {
            validate_token_field("error_category", error_category, 1, MAX_SHORT_LABEL_LEN)?;
        }
        validate_text_field("message", &self.message, MAX_LONG_TEXT_LEN, true)?;
        if self.added_count < 0 {
            return Err(OmniHubAgentActionError::NegativeField {
                field: "added_count",
                value: self.added_count as i64,
            });
        }
        if self.already_exists_count < 0 {
            return Err(OmniHubAgentActionError::NegativeField {
                field: "already_exists_count",
                value: self.already_exists_count as i64,
            });
        }
        if let Some(transferred_directory) = self.transferred_directory.as_deref() {
            validate_text_field(
                "transferred_directory",
                transferred_directory,
                MAX_TITLE_LEN,
                false,
            )?;
        }
        match (self.state, self.success) {
            (OmniHubAgentActionState::Succeeded, false)
            | (
                OmniHubAgentActionState::Failed
                | OmniHubAgentActionState::Expired
                | OmniHubAgentActionState::Cancelled,
                true,
            ) => {
                return Err(OmniHubAgentActionError::InvalidStateResultCombination {
                    state: self.state,
                    success: self.success,
                });
            }
            _ => {}
        }
        Ok(())
    }

    /// 从 JSON 文本解码并执行完整校验（对未知可选字段保持前向兼容）。
    pub fn from_json_str(json: &str) -> Result<Self, OmniHubAgentActionError> {
        let parsed: Self = serde_json::from_str(json)
            .map_err(|err| OmniHubAgentActionError::JsonError(err.to_string()))?;
        parsed.validate()?;
        Ok(parsed)
    }

    /// 先校验再序列化为 JSON 字符串。
    pub fn to_json_string(&self) -> Result<String, OmniHubAgentActionError> {
        self.validate()?;
        serde_json::to_string(self)
            .map_err(|err| OmniHubAgentActionError::JsonError(err.to_string()))
    }
}

/// 校验并判断 `action_id` 是否符合 `ohact_[a-z0-9_]{1,58}` 规范。
pub fn is_valid_action_id(action_id: &str) -> bool {
    let bytes = action_id.as_bytes();
    if bytes.len() < OMNIHUB_AGENT_ACTION_ID_MIN_LEN
        || bytes.len() > OMNIHUB_AGENT_ACTION_ID_MAX_LEN
    {
        return false;
    }
    let Some(suffix) = action_id.strip_prefix(OMNIHUB_AGENT_ACTION_ID_PREFIX) else {
        return false;
    };
    !suffix.is_empty()
        && suffix
            .bytes()
            .all(|byte| matches!(byte, b'a'..=b'z' | b'0'..=b'9' | b'_'))
}

/// 严格校验 `action_id`，不合法时返回 `InvalidActionId`。
pub fn validate_action_id(action_id: &str) -> Result<(), OmniHubAgentActionError> {
    if is_valid_action_id(action_id) {
        Ok(())
    } else {
        Err(OmniHubAgentActionError::InvalidActionId(
            action_id.to_string(),
        ))
    }
}

/// 构造标准 `[omnihub-action:ohact_xxx]` 共享标记。
pub fn format_action_marker(action_id: &str) -> Result<String, OmniHubAgentActionError> {
    validate_action_id(action_id)?;
    Ok(format!(
        "{OMNIHUB_AGENT_ACTION_MARKER_PREFIX}{action_id}{OMNIHUB_AGENT_ACTION_MARKER_SUFFIX}"
    ))
}

/// 严格解析完整独立的 `[omnihub-action:ohact_xxx]` 标记；拒绝首尾空白、额外字符及非法 ID。
pub fn parse_action_marker(raw_marker: &str) -> Result<String, OmniHubAgentActionError> {
    let Some(rest) = raw_marker.strip_prefix(OMNIHUB_AGENT_ACTION_MARKER_PREFIX) else {
        return Err(OmniHubAgentActionError::InvalidMarker(
            raw_marker.to_string(),
        ));
    };
    let Some(action_id) = rest.strip_suffix(OMNIHUB_AGENT_ACTION_MARKER_SUFFIX) else {
        return Err(OmniHubAgentActionError::InvalidMarker(
            raw_marker.to_string(),
        ));
    };
    if !is_valid_action_id(action_id) {
        return Err(OmniHubAgentActionError::InvalidMarker(
            raw_marker.to_string(),
        ));
    }
    Ok(action_id.to_string())
}

/// 从自然语言文本中严格提取所有合法的 `[omnihub-action:ohact_xxx]` 动作 ID（按出现顺序）。
///
/// 会拒绝畸形 ID、嵌套括号、Markdown 链接伪装、空白字符混淆及非 omnihub 标记。
pub fn extract_action_markers(text: &str) -> Vec<String> {
    find_valid_marker_spans(text)
        .into_iter()
        .map(|(_, _, action_id)| action_id)
        .collect()
}

/// 从自然语言文本中提取首个合法的 `[omnihub-action:ohact_xxx]` 动作 ID。
pub fn extract_first_action_marker(text: &str) -> Option<String> {
    find_valid_marker_spans(text)
        .into_iter()
        .next()
        .map(|(_, _, action_id)| action_id)
}

/// 从文本中剥离所有合法的 `[omnihub-action:ohact_xxx]` 标记，同时完整保留周围人类可读文本与结构。
pub fn strip_action_markers(text: &str) -> String {
    let spans = find_valid_marker_spans(text);
    if spans.is_empty() {
        return text.to_string();
    }

    let mut buffer = text.to_string();
    for (start, end, _) in spans.into_iter().rev() {
        remove_marker_span(&mut buffer, start, end);
    }
    buffer
}

fn find_valid_marker_spans(text: &str) -> Vec<(usize, usize, String)> {
    let bytes = text.as_bytes();
    let prefix = OMNIHUB_AGENT_ACTION_MARKER_PREFIX.as_bytes();
    let total_len = bytes.len();
    let mut spans = Vec::new();
    let mut index = 0;

    while index < total_len {
        if bytes[index..].starts_with(prefix) {
            if index > 0 && bytes[index - 1] == b'[' {
                index += 1;
                continue;
            }
            let id_start = index + prefix.len();
            let search_limit = total_len.min(id_start + OMNIHUB_AGENT_ACTION_ID_MAX_LEN + 1);
            let mut cursor = id_start;
            let mut closed_at = None;

            while cursor < search_limit {
                if bytes[cursor] == b'[' {
                    break;
                }
                if bytes[cursor] == b']' {
                    closed_at = Some(cursor);
                    break;
                }
                cursor += 1;
            }

            if let Some(id_end) = closed_at {
                let next_byte = bytes.get(id_end + 1).copied();
                if matches!(next_byte, Some(b']' | b'(')) {
                    index += 1;
                    continue;
                }
                let candidate_id = &text[id_start..id_end];
                if is_valid_action_id(candidate_id) {
                    spans.push((index, id_end + 1, candidate_id.to_string()));
                    index = id_end + 1;
                    continue;
                }
            }
        }
        index += 1;
    }

    spans
}

fn remove_marker_span(buffer: &mut String, start: usize, end: usize) {
    let bytes = buffer.as_bytes();
    let total_len = bytes.len();
    let line_start = bytes[..start]
        .iter()
        .rposition(|&b| b == b'\n')
        .map_or(0, |pos| pos + 1);
    let line_end = bytes[end..]
        .iter()
        .position(|&b| b == b'\n')
        .map_or(total_len, |rel| end + rel);

    let only_hws_before = bytes[line_start..start]
        .iter()
        .all(|&b| matches!(b, b' ' | b'\t'));
    let mut after_slice = &bytes[end..line_end];
    if after_slice.last() == Some(&b'\r') {
        after_slice = &after_slice[..after_slice.len() - 1];
    }
    let only_hws_after = after_slice.iter().all(|&b| matches!(b, b' ' | b'\t'));

    if only_hws_before && only_hws_after {
        if line_end < total_len {
            let mut remove_end = line_end + 1;
            if line_start == 0 {
                while let Some(next_len) = leading_newline_len(&buffer.as_bytes()[remove_end..]) {
                    remove_end += next_len;
                }
            } else if ends_with_blank_line(&buffer.as_bytes()[..line_start])
                && let Some(next_len) = leading_newline_len(&buffer.as_bytes()[remove_end..])
            {
                remove_end += next_len;
            }
            buffer.replace_range(line_start..remove_end, "");
        } else {
            let mut remove_start = line_start;
            while remove_start > 0 {
                if let Some(prev_len) = trailing_newline_len(&buffer.as_bytes()[..remove_start]) {
                    remove_start -= prev_len;
                } else if is_last_line_only_hws(&buffer.as_bytes()[..remove_start]) {
                    let prev_nl = buffer.as_bytes()[..remove_start]
                        .iter()
                        .rposition(|&b| b == b'\n')
                        .map_or(0, |pos| pos + 1);
                    remove_start = prev_nl;
                } else {
                    break;
                }
            }
            buffer.replace_range(remove_start..total_len, "");
        }
        return;
    }

    let has_content_before = !only_hws_before;
    let has_content_after = !only_hws_after;
    let mut remove_start = start;
    let mut remove_end = end;

    if has_content_before && has_content_after {
        let has_ws_before = start > line_start && matches!(bytes[start - 1], b' ' | b'\t');
        let has_ws_after = end < line_end && matches!(bytes[end], b' ' | b'\t');
        if has_ws_before && has_ws_after {
            while remove_end < line_end && matches!(bytes[remove_end], b' ' | b'\t') {
                remove_end += 1;
            }
        }
    } else if has_content_before {
        while remove_start > line_start && matches!(bytes[remove_start - 1], b' ' | b'\t') {
            remove_start -= 1;
        }
        while remove_end < line_end && matches!(bytes[remove_end], b' ' | b'\t') {
            remove_end += 1;
        }
    } else if has_content_after {
        while remove_start > line_start && matches!(bytes[remove_start - 1], b' ' | b'\t') {
            remove_start -= 1;
        }
        while remove_end < line_end && matches!(bytes[remove_end], b' ' | b'\t') {
            remove_end += 1;
        }
    }

    buffer.replace_range(remove_start..remove_end, "");
}

fn leading_newline_len(bytes: &[u8]) -> Option<usize> {
    if bytes.starts_with(b"\r\n") {
        Some(2)
    } else if bytes.starts_with(b"\n") {
        Some(1)
    } else {
        None
    }
}

fn trailing_newline_len(bytes: &[u8]) -> Option<usize> {
    if bytes.ends_with(b"\r\n") {
        Some(2)
    } else if bytes.ends_with(b"\n") {
        Some(1)
    } else {
        None
    }
}

fn ends_with_blank_line(bytes: &[u8]) -> bool {
    if let Some(len1) = trailing_newline_len(bytes) {
        trailing_newline_len(&bytes[..bytes.len() - len1]).is_some()
    } else {
        false
    }
}

fn is_last_line_only_hws(bytes: &[u8]) -> bool {
    if bytes.is_empty() {
        return false;
    }
    let last_nl = bytes.iter().rposition(|&b| b == b'\n').map_or(0, |p| p + 1);
    let tail = &bytes[last_nl..];
    !tail.is_empty() && tail.iter().all(|&b| matches!(b, b' ' | b'\t' | b'\r'))
}

fn validate_schema_version(version: i32) -> Result<(), OmniHubAgentActionError> {
    if version != OMNIHUB_AGENT_ACTION_SCHEMA_VERSION {
        return Err(OmniHubAgentActionError::UnsupportedSchemaVersion(version));
    }
    Ok(())
}

fn validate_text_field(
    field: &'static str,
    value: &str,
    max_len: usize,
    allow_newlines: bool,
) -> Result<(), OmniHubAgentActionError> {
    if value.trim().is_empty() {
        return Err(OmniHubAgentActionError::EmptyOrBlankField(field));
    }
    let actual_len = value.chars().count();
    if actual_len > max_len {
        return Err(OmniHubAgentActionError::FieldTooLong {
            field,
            max: max_len,
            actual: actual_len,
        });
    }
    for ch in value.chars() {
        if ch.is_control() && !(allow_newlines && ch == '\n') {
            return Err(OmniHubAgentActionError::InvalidControlCharacter(field));
        }
    }
    Ok(())
}

fn validate_token_field(
    field: &'static str,
    value: &str,
    min_len: usize,
    max_len: usize,
) -> Result<(), OmniHubAgentActionError> {
    if value.trim().is_empty() {
        return Err(OmniHubAgentActionError::EmptyOrBlankField(field));
    }
    if value.chars().any(char::is_whitespace) {
        return Err(OmniHubAgentActionError::UnexpectedWhitespace(field));
    }
    if value.chars().any(char::is_control) {
        return Err(OmniHubAgentActionError::InvalidControlCharacter(field));
    }
    let actual_len = value.chars().count();
    if actual_len < min_len {
        return Err(OmniHubAgentActionError::FieldTooShort {
            field,
            min: min_len,
            actual: actual_len,
        });
    }
    if actual_len > max_len {
        return Err(OmniHubAgentActionError::FieldTooLong {
            field,
            max: max_len,
            actual: actual_len,
        });
    }
    Ok(())
}

fn validate_share_url(field: &'static str, raw_url: &str) -> Result<(), OmniHubAgentActionError> {
    validate_token_field(field, raw_url, 1, MAX_SHARE_URL_LEN)?;
    let parsed = Url::parse(raw_url).map_err(|err| OmniHubAgentActionError::InvalidUrlField {
        field,
        reason: err.to_string(),
    })?;
    if !matches!(parsed.scheme(), "http" | "https") {
        return Err(OmniHubAgentActionError::InvalidUrlField {
            field,
            reason: "仅支持 http 或 https 分享链接".to_string(),
        });
    }
    if parsed.host_str().unwrap_or_default().is_empty() {
        return Err(OmniHubAgentActionError::InvalidUrlField {
            field,
            reason: "缺少主机名".to_string(),
        });
    }
    if !parsed.username().is_empty() || parsed.password().is_some() {
        return Err(OmniHubAgentActionError::InvalidUrlField {
            field,
            reason: "禁止内嵌账号凭据".to_string(),
        });
    }
    Ok(())
}

fn validate_offline_url(field: &'static str, raw_url: &str) -> Result<(), OmniHubAgentActionError> {
    validate_token_field(field, raw_url, 1, MAX_OFFLINE_URL_LEN)?;
    let lower = raw_url.to_ascii_lowercase();
    if lower.starts_with("magnet:?") || lower.starts_with("ed2k://") {
        return Ok(());
    }
    if lower.starts_with("http://") || lower.starts_with("https://") {
        let parsed =
            Url::parse(raw_url).map_err(|err| OmniHubAgentActionError::InvalidUrlField {
                field,
                reason: err.to_string(),
            })?;
        if parsed.host_str().unwrap_or_default().is_empty() {
            return Err(OmniHubAgentActionError::InvalidUrlField {
                field,
                reason: "缺少主机名".to_string(),
            });
        }
        if !parsed.username().is_empty() || parsed.password().is_some() {
            return Err(OmniHubAgentActionError::InvalidUrlField {
                field,
                reason: "禁止内嵌账号凭据".to_string(),
            });
        }
        return Ok(());
    }
    Err(OmniHubAgentActionError::InvalidUrlField {
        field,
        reason: "离线链接仅支持 magnet:?、ed2k:// 或 http(s)://".to_string(),
    })
}

fn deserialize_null_default_vec<'de, D>(deserializer: D) -> Result<Vec<String>, D::Error>
where
    D: serde::Deserializer<'de>,
{
    let opt = Option::<Vec<String>>::deserialize(deserializer)?;
    Ok(opt.unwrap_or_default())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sample_action_json() -> &'static str {
        r#"{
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
        }"#
    }

    fn sample_claim_json() -> &'static str {
        r#"{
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
        }"#
    }

    fn sample_result_json() -> &'static str {
        r#"{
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
        }"#
    }

    #[test]
    fn decodes_valid_action_claim_and_result_with_forward_compatibility() {
        let action = OmniHubAgentAction::from_json_str(sample_action_json()).unwrap();
        assert_eq!(action.schema_version, 1);
        assert_eq!(action.action_id, "ohact_01demo_action_01");
        assert_eq!(action.state, OmniHubAgentActionState::Proposed);
        assert_eq!(action.media.media_type, OmniHubAgentMediaType::Movie);
        assert_eq!(action.candidate.source, OmniHubAgentCandidateSource::Dian115);
        assert_eq!(
            action.operation.kind,
            OmniHubAgentOperationKind::UnlockAndTransfer
        );
        assert_eq!(action.operation.target, OmniHubAgentOperationTarget::Pan115);
        assert!(!action.is_expired(1_893_455_999));
        assert!(action.is_expired(1_893_456_000));

        let round_trip = action.to_json_string().unwrap();
        let reparsed = OmniHubAgentAction::from_json_str(&round_trip).unwrap();
        assert_eq!(reparsed, action);

        let claim = OmniHubAgentActionClaim::from_json_str(sample_claim_json()).unwrap();
        assert_eq!(claim.claim_version, 1);
        assert_eq!(claim.source, OmniHubAgentCandidateSource::Pansou);
        assert_eq!(claim.execution.offline_urls.len(), 1);
        assert_eq!(claim.execution.expected_unlock_cost, 0);

        let result = OmniHubAgentActionResult::from_json_str(sample_result_json()).unwrap();
        assert!(result.success);
        assert_eq!(result.added_count, 1);
        assert_eq!(
            result.transferred_directory.as_deref(),
            Some("/剧集/星际示例剧集")
        );
    }

    #[test]
    fn rejects_unsupported_versions_enums_and_missing_required_fields() {
        let bad_version =
            sample_action_json().replacen("\"schema_version\": 1", "\"schema_version\": 2", 1);
        assert_eq!(
            OmniHubAgentAction::from_json_str(&bad_version),
            Err(OmniHubAgentActionError::UnsupportedSchemaVersion(2))
        );

        let bad_state =
            sample_action_json().replacen("\"state\": \"proposed\"", "\"state\": \"pending\"", 1);
        assert!(matches!(
            OmniHubAgentAction::from_json_str(&bad_state),
            Err(OmniHubAgentActionError::JsonError(_))
        ));

        let bad_source = sample_action_json().replacen(
            "\"source\": \"dian115\"",
            "\"source\": \"unknown_source\"",
            1,
        );
        assert!(matches!(
            OmniHubAgentAction::from_json_str(&bad_source),
            Err(OmniHubAgentActionError::JsonError(_))
        ));

        let bad_op = sample_action_json().replacen(
            "\"kind\": \"unlock_and_transfer\"",
            "\"kind\": \"delete_all\"",
            1,
        );
        assert!(matches!(
            OmniHubAgentAction::from_json_str(&bad_op),
            Err(OmniHubAgentActionError::JsonError(_))
        ));

        let bad_dir = sample_action_json().replacen(
            "\"directory_kind\": \"movie\"",
            "\"directory_kind\": \"anime\"",
            1,
        );
        assert!(matches!(
            OmniHubAgentAction::from_json_str(&bad_dir),
            Err(OmniHubAgentActionError::JsonError(_))
        ));

        let missing_risk = sample_action_json().replacen(
            ",\n                \"writes_remote_files\": true",
            "",
            1,
        );
        assert!(matches!(
            OmniHubAgentAction::from_json_str(&missing_risk),
            Err(OmniHubAgentActionError::JsonError(_))
        ));
    }

    #[test]
    fn rejects_invalid_bounds_negative_numbers_and_bad_strings() {
        let mut action = OmniHubAgentAction::from_json_str(sample_action_json()).unwrap();
        action.candidate.size_bytes = -1;
        assert_eq!(
            action.validate(),
            Err(OmniHubAgentActionError::NegativeField {
                field: "candidate.size_bytes",
                value: -1
            })
        );

        let mut action = OmniHubAgentAction::from_json_str(sample_action_json()).unwrap();
        action.candidate.unlock_cost = -5;
        assert_eq!(
            action.validate(),
            Err(OmniHubAgentActionError::NegativeField {
                field: "candidate.unlock_cost",
                value: -5
            })
        );

        let mut action = OmniHubAgentAction::from_json_str(sample_action_json()).unwrap();
        action.expires_at = 0;
        assert_eq!(
            action.validate(),
            Err(OmniHubAgentActionError::NonPositiveField {
                field: "expires_at",
                value: 0
            })
        );

        let mut action = OmniHubAgentAction::from_json_str(sample_action_json()).unwrap();
        action.media.title = "   ".to_string();
        assert_eq!(
            action.validate(),
            Err(OmniHubAgentActionError::EmptyOrBlankField("media.title"))
        );

        let mut action = OmniHubAgentAction::from_json_str(sample_action_json()).unwrap();
        action.media.title = "a".repeat(257);
        assert_eq!(
            action.validate(),
            Err(OmniHubAgentActionError::FieldTooLong {
                field: "media.title",
                max: 256,
                actual: 257
            })
        );

        let mut result = OmniHubAgentActionResult::from_json_str(sample_result_json()).unwrap();
        result.added_count = -1;
        assert_eq!(
            result.validate(),
            Err(OmniHubAgentActionError::NegativeField {
                field: "added_count",
                value: -1
            })
        );

        let mut result = OmniHubAgentActionResult::from_json_str(sample_result_json()).unwrap();
        result.success = false;
        assert_eq!(
            result.validate(),
            Err(OmniHubAgentActionError::InvalidStateResultCombination {
                state: OmniHubAgentActionState::Succeeded,
                success: false
            })
        );
    }

    #[test]
    fn marker_parsing_extraction_and_stripping_are_strict() {
        assert_eq!(
            format_action_marker("ohact_abc_123").unwrap(),
            "[omnihub-action:ohact_abc_123]"
        );
        assert_eq!(
            parse_action_marker("[omnihub-action:ohact_abc_123]").unwrap(),
            "ohact_abc_123"
        );

        for invalid in [
            " [omnihub-action:ohact_abc_123]",
            "[omnihub-action:ohact_abc_123] ",
            "[omnihub-action: ohact_abc_123]",
            "[omnihub-action:ohact_abc_123 ]",
            "[omnihub-action:ohact_ABC_123]",
            "[omnihub-action:ohact_abc-123]",
            "[omnihub-action:ohact_]",
            "[omnihub-action:other_abc_123]",
            "[other-action:ohact_abc_123]",
            "[omnihub-action:ohact_abc_123 extra]",
            "[omnihub-action:ohact_abc_123]extra",
        ] {
            assert!(
                parse_action_marker(invalid).is_err(),
                "expected invalid marker to fail: {invalid}"
            );
        }

        let oversized = format!("[omnihub-action:ohact_{}]", "a".repeat(59));
        assert!(parse_action_marker(&oversized).is_err());

        let prose = concat!(
            "已为您检索到合适资源：\n",
            "[omnihub-action: ohact_ws_bad]\n",
            "[other-action:ohact_other_bad]\n",
            "[[omnihub-action:ohact_nested_bad]]\n",
            "[omnihub-action:ohact_link_bad](https://example.invalid)\n",
            "[omnihub-action:ohact_valid_01]\n",
            "请确认是否转存 [omnihub-action:ohact_valid_02] 到 115 网盘。"
        );
        assert_eq!(
            extract_action_markers(prose),
            vec!["ohact_valid_01".to_string(), "ohact_valid_02".to_string()]
        );
        assert_eq!(
            extract_first_action_marker(prose),
            Some("ohact_valid_01".to_string())
        );

        let stripped = strip_action_markers(prose);
        assert_eq!(
            stripped,
            concat!(
                "已为您检索到合适资源：\n",
                "[omnihub-action: ohact_ws_bad]\n",
                "[other-action:ohact_other_bad]\n",
                "[[omnihub-action:ohact_nested_bad]]\n",
                "[omnihub-action:ohact_link_bad](https://example.invalid)\n",
                "请确认是否转存 到 115 网盘。"
            )
        );

        assert_eq!(
            strip_action_markers("已准备好转存方案。\n\n[omnihub-action:ohact_end_01]"),
            "已准备好转存方案。"
        );
        assert_eq!(
            strip_action_markers("[omnihub-action:ohact_only_01]"),
            ""
        );
    }
}
