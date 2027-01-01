//! HTTP client for the host-side rp-asr speech-to-text service.

use anyhow::{Context, Result, anyhow};
use serde::Deserialize;
use std::path::Path;
use std::time::Duration;

const TRANSCRIBE_TIMEOUT: Duration = Duration::from_secs(180);

#[derive(Clone)]
pub struct AsrClient {
    http: reqwest::Client,
    url: String,
}

#[derive(Deserialize)]
struct TranscribeResponse {
    #[serde(default)]
    text: Option<String>,
    #[serde(default)]
    error: Option<String>,
}

impl AsrClient {
    pub fn new(base_url: &str) -> Result<Self> {
        let http = reqwest::Client::builder().timeout(TRANSCRIBE_TIMEOUT).build()?;
        Ok(Self {
            http,
            url: format!("{}/transcribe", base_url.trim_end_matches('/')),
        })
    }

    pub async fn transcribe_file(&self, path: &Path) -> Result<String> {
        let bytes = std::fs::read(path).with_context(|| format!("read {}", path.display()))?;
        self.transcribe_bytes(&bytes).await
    }

    pub async fn transcribe_bytes(&self, bytes: &[u8]) -> Result<String> {
        let resp = self
            .http
            .post(&self.url)
            .header(reqwest::header::CONTENT_TYPE, "application/octet-stream")
            .body(bytes.to_vec())
            .send()
            .await
            .context("transcription service unreachable")?;
        let status = resp.status();
        let body = resp.text().await.unwrap_or_default();
        let parsed: TranscribeResponse = serde_json::from_str(&body).unwrap_or(TranscribeResponse {
            text: None,
            error: Some(body),
        });
        if !status.is_success() {
            return Err(anyhow!(
                "transcription failed: {}",
                parsed.error.unwrap_or_else(|| status.to_string())
            ));
        }
        parsed
            .text
            .ok_or_else(|| anyhow!("transcription response missing text"))
    }
}
