//! The AI gateway (docs/protocol.md "AI Gateway"): one stateless chat completion at the provider the
//! operator chose — OpenRouter or OpenAI, which speak the same `chat/completions` API and differ in
//! base URL, key and model names. The operator also picks the model, so a provider switch never
//! meets a model name only the other one knows. Prompts, texts and answers are never stored or
//! logged, and provider error bodies are never passed on: they can carry either.

use std::collections::HashMap;
use std::sync::Mutex;
use std::time::{Duration, Instant};

use serde::Deserialize;
use serde_json::json;

use crate::protocol::{AiCompleteResponse, AiModel, AiModelsResponse};

const CONNECT_TIMEOUT: Duration = Duration::from_secs(10);
const REQUEST_TIMEOUT: Duration = Duration::from_secs(120);
/// `prompt` and `text` together, in UTF-8 bytes, at most this: more is `413` and never reaches
/// the provider (docs/protocol.md "AI Gateway").
pub const AI_INPUT_MAX_BYTES: usize = 64 * 1024;
/// TAO_AI_MAX_TOKENS when unset: the most one completion may generate, reasoning included.
pub const DEFAULT_MAX_TOKENS: u32 = 4096;
/// The provider's model catalog is asked again only this long after the last answer.
const CATALOG_TTL: Duration = Duration::from_secs(600);

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum AiProvider {
    OpenRouter,
    OpenAi,
}

impl AiProvider {
    pub fn parse(value: &str) -> Result<Self, String> {
        match value.trim().to_ascii_lowercase().as_str() {
            "openrouter" => Ok(Self::OpenRouter),
            "openai" => Ok(Self::OpenAi),
            other => Err(format!(
                "unknown TAO_AI_PROVIDER {other:?}: use openrouter or openai"
            )),
        }
    }

    pub fn name(self) -> &'static str {
        match self {
            Self::OpenRouter => "openrouter",
            Self::OpenAi => "openai",
        }
    }

    fn base_url(self) -> &'static str {
        match self {
            Self::OpenRouter => "https://openrouter.ai/api/v1",
            Self::OpenAi => "https://api.openai.com/v1",
        }
    }

    /// The request field that caps a completion's length: OpenAI deprecated `max_tokens` for
    /// `max_completion_tokens` (its reasoning models refuse the old one); OpenRouter takes
    /// `max_tokens`.
    fn max_tokens_field(self) -> &'static str {
        match self {
            Self::OpenRouter => "max_tokens",
            Self::OpenAi => "max_completion_tokens",
        }
    }

    /// The model when TAO_AI_MODEL is unset: the same small model under each provider's name for it.
    pub fn default_model(self) -> &'static str {
        match self {
            Self::OpenRouter => "openai/gpt-4o-mini",
            Self::OpenAi => "gpt-4o-mini",
        }
    }
}

/// Why a gateway call failed; `http.rs` turns it into the protocol's status and message.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum AiError {
    /// The account used up TAO_AI_DAILY_LIMIT for this UTC day.
    DailyLimit,
    /// `prompt` and `text` are longer than `AI_INPUT_MAX_BYTES` together.
    InputTooLarge,
    /// The provider answered 429.
    RateLimited,
    TimedOut,
    /// The provider answered another error status.
    ProviderFailed,
    /// The provider could not be reached.
    Unavailable,
    /// The provider's answer is not a catalog or a completion with text.
    InvalidResponse,
}

pub struct AiGateway {
    http: reqwest::Client,
    provider: AiProvider,
    api_key: String,
    model: String,
    base_url: String,
    /// Completions per account per UTC day; 0 means no limit.
    daily_limit: u32,
    /// Completions per `outer` account per UTC day, in place of `daily_limit`; 0 means none
    /// (docs/protocol.md "Account circles").
    outer_daily_limit: u32,
    /// TAO_AI_MAX_TOKENS: sent with every completion.
    max_tokens: u32,
    usage: Mutex<DailyUsage>,
    /// The last catalog the provider gave, and when.
    catalog: Mutex<Option<(Instant, AiModelsResponse)>>,
}

/// Completions taken today, per account. In memory only: a restart forgives the day.
#[derive(Default)]
struct DailyUsage {
    day: Option<i64>,
    counts: HashMap<String, u32>,
}

impl AiGateway {
    /// TAO_AI_PROVIDER (`openrouter` or `openai`) turns the gateway on; it then needs
    /// TAO_AI_API_KEY. TAO_AI_MODEL defaults per provider, TAO_AI_DAILY_LIMIT to no limit (the
    /// compose files set one), TAO_AI_MAX_TOKENS to `DEFAULT_MAX_TOKENS`.
    pub fn from_env() -> Result<Option<Self>, String> {
        let outer_daily_limit = match optional_env("TAO_AI_DAILY_LIMIT_OUTER") {
            None => 0,
            Some(value) => value.parse::<u32>().map_err(|_| {
                format!("TAO_AI_DAILY_LIMIT_OUTER {value:?} must be a whole number (0 = none)")
            })?,
        };
        let max_tokens = max_tokens_from(optional_env("TAO_AI_MAX_TOKENS"))?;
        Ok(Self::from_values(
            optional_env("TAO_AI_PROVIDER"),
            optional_env("TAO_AI_API_KEY"),
            optional_env("TAO_AI_MODEL"),
            optional_env("TAO_AI_DAILY_LIMIT"),
        )?
        .map(|gateway| {
            gateway
                .with_outer_daily_limit(outer_daily_limit)
                .with_max_tokens(max_tokens)
        }))
    }

    /// TAO_AI_MAX_TOKENS: the most one completion may generate.
    pub fn with_max_tokens(mut self, max_tokens: u32) -> Self {
        self.max_tokens = max_tokens;
        self
    }

    pub fn max_tokens(&self) -> u32 {
        self.max_tokens
    }

    /// TAO_AI_DAILY_LIMIT_OUTER: completions a day for an `outer` account; 0 means none.
    pub fn with_outer_daily_limit(mut self, limit: u32) -> Self {
        self.outer_daily_limit = limit;
        self
    }

    pub fn outer_daily_limit(&self) -> u32 {
        self.outer_daily_limit
    }

    fn from_values(
        provider: Option<String>,
        api_key: Option<String>,
        model: Option<String>,
        daily_limit: Option<String>,
    ) -> Result<Option<Self>, String> {
        let Some(provider) = provider else {
            return Ok(None);
        };
        let provider = AiProvider::parse(&provider)?;
        let api_key = api_key.ok_or("TAO_AI_PROVIDER is set but TAO_AI_API_KEY is empty")?;
        let model = model.unwrap_or_else(|| provider.default_model().to_string());
        if model.chars().any(char::is_whitespace) {
            return Err(format!("TAO_AI_MODEL {model:?} must not contain whitespace"));
        }
        let daily_limit = match daily_limit {
            None => 0,
            Some(value) => value.parse::<u32>().map_err(|_| {
                format!("TAO_AI_DAILY_LIMIT {value:?} must be a whole number (0 = no limit)")
            })?,
        };
        Ok(Some(Self::new(provider, api_key, model, daily_limit)))
    }

    pub fn new(provider: AiProvider, api_key: String, model: String, daily_limit: u32) -> Self {
        Self {
            http: reqwest::Client::builder()
                .connect_timeout(CONNECT_TIMEOUT)
                .timeout(REQUEST_TIMEOUT)
                .build()
                .expect("the AI HTTP client builds"),
            provider,
            api_key,
            model,
            base_url: provider.base_url().to_string(),
            daily_limit,
            outer_daily_limit: 0,
            max_tokens: DEFAULT_MAX_TOKENS,
            usage: Mutex::new(DailyUsage::default()),
            catalog: Mutex::new(None),
        }
    }

    pub fn provider(&self) -> AiProvider {
        self.provider
    }

    pub fn model(&self) -> &str {
        &self.model
    }

    pub fn daily_limit(&self) -> u32 {
        self.daily_limit
    }

    /// The provider's model catalog, for picking TAO_AI_MODEL: asked at most once in
    /// `CATALOG_TTL`, however often devices ask (a failure is not kept).
    pub async fn models(&self) -> Result<AiModelsResponse, AiError> {
        if let Some((fetched, catalog)) = &*self.catalog.lock().expect("AI catalog lock")
            && fetched.elapsed() < CATALOG_TTL
        {
            return Ok(catalog.clone());
        }
        let catalog = self.fetch_models().await?;
        *self.catalog.lock().expect("AI catalog lock") = Some((Instant::now(), catalog.clone()));
        Ok(catalog)
    }

    async fn fetch_models(&self) -> Result<AiModelsResponse, AiError> {
        #[derive(Deserialize)]
        struct Catalog {
            data: Vec<CatalogModel>,
        }
        #[derive(Deserialize)]
        struct CatalogModel {
            id: String,
            #[serde(default)]
            name: Option<String>,
            #[serde(default)]
            context_length: Option<u64>,
        }
        let response = self
            .http
            .get(format!("{}/models", self.base_url))
            .bearer_auth(&self.api_key)
            .send()
            .await;
        let catalog: Catalog = parse(answered(response)?).await?;
        let mut models = Vec::with_capacity(catalog.data.len());
        for model in catalog.data {
            if model.id.trim().is_empty() {
                return Err(AiError::InvalidResponse);
            }
            let name = model
                .name
                .filter(|name| !name.trim().is_empty())
                .unwrap_or_else(|| model.id.clone());
            models.push(AiModel {
                id: model.id,
                name,
                context_length: model.context_length,
            });
        }
        Ok(AiModelsResponse { models })
    }

    /// One completion for a `member` account.
    pub async fn complete(
        &self,
        account_id: &str,
        prompt: &str,
        text: &str,
    ) -> Result<AiCompleteResponse, AiError> {
        self.complete_for(account_id, false, prompt, text).await
    }

    /// One completion: `prompt` as the system message, `text` as the user message, both verbatim.
    /// `outer`: the account is outer, limited by TAO_AI_DAILY_LIMIT_OUTER instead. Over
    /// `AI_INPUT_MAX_BYTES` together they are refused before the day's quota is touched.
    pub async fn complete_for(
        &self,
        account_id: &str,
        outer: bool,
        prompt: &str,
        text: &str,
    ) -> Result<AiCompleteResponse, AiError> {
        #[derive(Deserialize)]
        struct Completion {
            model: String,
            choices: Vec<Choice>,
        }
        #[derive(Deserialize)]
        struct Choice {
            message: ChoiceMessage,
        }
        #[derive(Deserialize)]
        struct ChoiceMessage {
            #[serde(default)]
            content: Option<String>,
        }
        if prompt.len() + text.len() > AI_INPUT_MAX_BYTES {
            return Err(AiError::InputTooLarge);
        }
        self.take_daily_quota(account_id, outer)?;
        let mut request = json!({
            "model": self.model,
            "messages": [
                {"role": "system", "content": prompt},
                {"role": "user", "content": text},
            ],
            "stream": false,
        });
        request[self.provider.max_tokens_field()] = json!(self.max_tokens);
        let response = self
            .http
            .post(format!("{}/chat/completions", self.base_url))
            .bearer_auth(&self.api_key)
            .json(&request)
            .send()
            .await;
        let completion: Completion = parse(answered(response)?).await?;
        let text = completion
            .choices
            .into_iter()
            .next()
            .and_then(|choice| choice.message.content)
            .filter(|content| !content.is_empty())
            .ok_or(AiError::InvalidResponse)?;
        if completion.model.is_empty() {
            return Err(AiError::InvalidResponse);
        }
        Ok(AiCompleteResponse {
            model: completion.model,
            text,
        })
    }

    fn take_daily_quota(&self, account_id: &str, outer: bool) -> Result<(), AiError> {
        let limit = if outer {
            // 0 means none for an outer account, where it means no limit for a member.
            if self.outer_daily_limit == 0 {
                return Err(AiError::DailyLimit);
            }
            self.outer_daily_limit
        } else if self.daily_limit == 0 {
            return Ok(());
        } else {
            self.daily_limit
        };
        let today = crate::clock::utc_day();
        let mut usage = self.usage.lock().expect("AI usage lock");
        if usage.day != Some(today) {
            usage.day = Some(today);
            usage.counts.clear();
        }
        let taken = usage.counts.entry(account_id.to_string()).or_insert(0);
        if *taken >= limit {
            return Err(AiError::DailyLimit);
        }
        *taken += 1;
        Ok(())
    }
}

fn answered(
    response: Result<reqwest::Response, reqwest::Error>,
) -> Result<reqwest::Response, AiError> {
    let response = response.map_err(|error| {
        if error.is_timeout() {
            AiError::TimedOut
        } else {
            AiError::Unavailable
        }
    })?;
    match response.status().as_u16() {
        200..=299 => Ok(response),
        429 => Err(AiError::RateLimited),
        _ => Err(AiError::ProviderFailed),
    }
}

async fn parse<T: serde::de::DeserializeOwned>(response: reqwest::Response) -> Result<T, AiError> {
    let body = response.bytes().await.map_err(|error| {
        if error.is_timeout() {
            AiError::TimedOut
        } else {
            AiError::Unavailable
        }
    })?;
    serde_json::from_slice(&body).map_err(|_| AiError::InvalidResponse)
}

/// TAO_AI_MAX_TOKENS: a whole number from 1; unset is `DEFAULT_MAX_TOKENS`.
fn max_tokens_from(value: Option<String>) -> Result<u32, String> {
    match value {
        None => Ok(DEFAULT_MAX_TOKENS),
        Some(value) => value
            .parse::<u32>()
            .ok()
            .filter(|tokens| *tokens > 0)
            .ok_or_else(|| format!("TAO_AI_MAX_TOKENS {value:?} must be a whole number from 1")),
    }
}

fn optional_env(name: &str) -> Option<String> {
    std::env::var(name)
        .ok()
        .map(|value| value.trim().to_string())
        .filter(|value| !value.is_empty())
}

#[cfg(test)]
pub(crate) mod fake {
    //! A provider double on a local port: records what it was asked and answers as told.

    use std::sync::{Arc, Mutex};

    use axum::Router;
    use axum::body::Bytes;
    use axum::extract::State;
    use axum::http::{HeaderMap, Method, StatusCode, Uri};
    use axum::response::IntoResponse;
    use serde_json::{Value, json};

    use super::{AiGateway, AiProvider};

    /// One request the provider saw: method, path, `Authorization` header, JSON body.
    pub(crate) type Recorded = (String, String, Option<String>, Value);

    pub(crate) struct FakeProvider {
        pub(crate) answer: Mutex<(u16, String)>,
        pub(crate) requests: Mutex<Vec<Recorded>>,
    }

    impl FakeProvider {
        pub(crate) fn answer_with(&self, status: u16, body: Value) {
            *self.answer.lock().unwrap() = (status, body.to_string());
        }

        pub(crate) fn answer_raw(&self, status: u16, body: &str) {
            *self.answer.lock().unwrap() = (status, body.to_string());
        }

        pub(crate) fn requests(&self) -> Vec<Recorded> {
            self.requests.lock().unwrap().clone()
        }
    }

    async fn answer(
        State(provider): State<Arc<FakeProvider>>,
        method: Method,
        uri: Uri,
        headers: HeaderMap,
        body: Bytes,
    ) -> impl IntoResponse {
        let authorization = headers
            .get("authorization")
            .and_then(|value| value.to_str().ok())
            .map(str::to_string);
        let body = serde_json::from_slice(&body).unwrap_or(Value::Null);
        provider.requests.lock().unwrap().push((
            method.to_string(),
            uri.path().to_string(),
            authorization,
            body,
        ));
        let (status, body) = provider.answer.lock().unwrap().clone();
        (StatusCode::from_u16(status).unwrap(), body)
    }

    pub(crate) async fn start(
        provider: AiProvider,
        model: &str,
        daily_limit: u32,
    ) -> (Arc<FakeProvider>, AiGateway) {
        let fake = Arc::new(FakeProvider {
            answer: Mutex::new((
                200,
                json!({"model": model, "choices": [{"message": {"content": "Hello, world!"}}]})
                    .to_string(),
            )),
            requests: Mutex::new(Vec::new()),
        });
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0")
            .await
            .expect("bind");
        let base = format!("http://{}/v1", listener.local_addr().expect("address"));
        let app = Router::new().fallback(answer).with_state(fake.clone());
        tokio::spawn(async move { axum::serve(listener, app).await.expect("serve") });
        let mut gateway =
            AiGateway::new(provider, "provider-key".to_string(), model.to_string(), daily_limit);
        gateway.base_url = base;
        (fake, gateway)
    }
}

#[cfg(test)]
mod tests {
    use serde_json::json;

    use super::fake::start;
    use super::{AiError, AiGateway, AiProvider};

    fn configured(
        provider: Option<&str>,
        key: Option<&str>,
        model: Option<&str>,
        limit: Option<&str>,
    ) -> Result<Option<AiGateway>, String> {
        AiGateway::from_values(
            provider.map(str::to_string),
            key.map(str::to_string),
            model.map(str::to_string),
            limit.map(str::to_string),
        )
    }

    #[test]
    fn the_operator_turns_it_on_with_a_provider_and_a_key() {
        assert!(configured(None, Some("key"), None, None).unwrap().is_none());

        let openrouter = configured(Some(" OpenRouter "), Some("key"), None, None)
            .unwrap()
            .unwrap();
        assert_eq!(openrouter.provider(), AiProvider::OpenRouter);
        assert_eq!(openrouter.model(), "openai/gpt-4o-mini");
        assert_eq!(openrouter.base_url, "https://openrouter.ai/api/v1");
        assert_eq!(openrouter.daily_limit(), 0);

        let openai = configured(Some("openai"), Some("key"), Some("gpt-4.1-mini"), Some("25"))
            .unwrap()
            .unwrap();
        assert_eq!(openai.provider(), AiProvider::OpenAi);
        assert_eq!(openai.model(), "gpt-4.1-mini");
        assert_eq!(openai.base_url, "https://api.openai.com/v1");
        assert_eq!(openai.daily_limit(), 25);
        assert_eq!(
            configured(Some("openai"), Some("key"), None, None)
                .unwrap()
                .unwrap()
                .model(),
            "gpt-4o-mini"
        );
    }

    #[test]
    fn a_broken_configuration_is_refused_with_the_reason() {
        let error = |result: Result<Option<AiGateway>, String>| result.err().unwrap();
        assert!(error(configured(Some("anthropic"), Some("key"), None, None)).contains("openrouter or openai"));
        assert!(error(configured(Some("openai"), None, None, None)).contains("TAO_AI_API_KEY"));
        assert!(error(configured(Some("openai"), Some("key"), Some("gpt 4"), None)).contains("whitespace"));
        assert!(error(configured(Some("openai"), Some("key"), None, Some("-1"))).contains("TAO_AI_DAILY_LIMIT"));
    }

    #[tokio::test]
    async fn a_completion_goes_to_the_operators_model_verbatim() {
        let (fake, gateway) = start(AiProvider::OpenAi, "gpt-4o-mini", 0).await;
        let answer = gateway
            .complete("alice", "Translate into English.", "Привет, мир!")
            .await
            .unwrap();
        assert_eq!(answer.model, "gpt-4o-mini");
        assert_eq!(answer.text, "Hello, world!");
        let requests = fake.requests();
        assert_eq!(requests.len(), 1);
        let (method, path, authorization, body) = &requests[0];
        assert_eq!(method, "POST");
        assert_eq!(path, "/v1/chat/completions");
        assert_eq!(authorization.as_deref(), Some("Bearer provider-key"));
        assert_eq!(
            body,
            &json!({
                "model": "gpt-4o-mini",
                "messages": [
                    {"role": "system", "content": "Translate into English."},
                    {"role": "user", "content": "Привет, мир!"},
                ],
                "stream": false,
                "max_completion_tokens": 4096,
            })
        );
    }

    #[tokio::test]
    async fn every_completion_is_capped_in_the_providers_own_field() {
        let (fake, gateway) = start(AiProvider::OpenRouter, "openai/gpt-4o-mini", 0).await;
        let gateway = gateway.with_max_tokens(300);
        gateway.complete("alice", "p", "t").await.unwrap();
        let body = &fake.requests()[0].3;
        assert_eq!(body["max_tokens"], json!(300));
        assert!(body.get("max_completion_tokens").is_none());
        assert_eq!(super::max_tokens_from(None), Ok(4096));
        assert_eq!(super::max_tokens_from(Some("512".into())), Ok(512));
        assert!(super::max_tokens_from(Some("0".into())).is_err());
        assert!(super::max_tokens_from(Some("many".into())).is_err());
    }

    #[tokio::test]
    async fn input_over_the_cap_never_reaches_the_provider_nor_the_quota() {
        let (fake, gateway) = start(AiProvider::OpenAi, "gpt-4o-mini", 1).await;
        let prompt = "p".repeat(super::AI_INPUT_MAX_BYTES / 2);
        let text = "t".repeat(super::AI_INPUT_MAX_BYTES / 2 + 1);
        assert_eq!(
            gateway.complete("alice", &prompt, &text).await,
            Err(AiError::InputTooLarge)
        );
        assert!(fake.requests().is_empty());
        // The one completion of the day is still there.
        assert!(gateway.complete("alice", "p", "t").await.is_ok());
    }

    #[tokio::test]
    async fn the_catalog_is_asked_once_in_ten_minutes() {
        let (fake, gateway) = start(AiProvider::OpenAi, "gpt-4o-mini", 0).await;
        fake.answer_with(500, json!({"error": "boom"}));
        assert_eq!(gateway.models().await, Err(AiError::ProviderFailed));
        fake.answer_with(200, json!({"data": [{"id": "gpt-4o-mini"}]}));
        let first = gateway.models().await.unwrap();
        fake.answer_with(200, json!({"data": [{"id": "other"}]}));
        assert_eq!(gateway.models().await.unwrap(), first);
        assert_eq!(fake.requests().len(), 2, "a failure is not kept, an answer is");
        // Once it is old, the provider is asked again.
        gateway.catalog.lock().unwrap().as_mut().unwrap().0 -= super::CATALOG_TTL;
        assert_eq!(gateway.models().await.unwrap().models[0].id, "other");
    }

    #[tokio::test]
    async fn the_catalog_names_a_model_by_its_id_when_the_provider_does_not() {
        let (fake, gateway) = start(AiProvider::OpenAi, "gpt-4o-mini", 0).await;
        fake.answer_with(
            200,
            json!({"object": "list", "data": [
                {"id": "gpt-4o-mini", "object": "model", "owned_by": "openai"},
                {"id": "openai/gpt-4o", "name": "GPT-4o", "context_length": 128000},
            ]}),
        );
        let catalog = gateway.models().await.unwrap();
        assert_eq!(
            serde_json::to_value(catalog).unwrap(),
            json!({"models": [
                {"id": "gpt-4o-mini", "name": "gpt-4o-mini", "context_length": null},
                {"id": "openai/gpt-4o", "name": "GPT-4o", "context_length": 128000},
            ]})
        );
        assert_eq!(fake.requests()[0].1, "/v1/models");
    }

    #[tokio::test]
    async fn provider_failures_become_gateway_errors_without_their_bodies() {
        let (fake, gateway) = start(AiProvider::OpenRouter, "openai/gpt-4o-mini", 0).await;
        let complete = || gateway.complete("alice", "prompt", "text");

        fake.answer_with(429, json!({"error": {"message": "slow down, key sk-secret"}}));
        assert_eq!(complete().await, Err(AiError::RateLimited));
        fake.answer_with(500, json!({"error": "boom"}));
        assert_eq!(complete().await, Err(AiError::ProviderFailed));
        fake.answer_raw(200, "not json");
        assert_eq!(complete().await, Err(AiError::InvalidResponse));
        fake.answer_with(200, json!({"model": "m", "choices": []}));
        assert_eq!(complete().await, Err(AiError::InvalidResponse));
        fake.answer_with(200, json!({"model": "m", "choices": [{"message": {"content": null}}]}));
        assert_eq!(complete().await, Err(AiError::InvalidResponse));
        fake.answer_with(200, json!({"data": [{"id": " "}]}));
        assert_eq!(gateway.models().await, Err(AiError::InvalidResponse));
    }

    #[tokio::test]
    async fn an_unreachable_provider_is_unavailable() {
        let mut gateway = AiGateway::new(AiProvider::OpenAi, "key".into(), "gpt-4o-mini".into(), 0);
        gateway.base_url = "http://127.0.0.1:9".to_string();
        assert_eq!(
            gateway.complete("alice", "prompt", "text").await,
            Err(AiError::Unavailable)
        );
    }

    #[tokio::test]
    async fn the_daily_limit_counts_each_account_apart() {
        let (fake, gateway) = start(AiProvider::OpenAi, "gpt-4o-mini", 2).await;
        assert!(gateway.complete("alice", "p", "t").await.is_ok());
        assert!(gateway.complete("alice", "p", "t").await.is_ok());
        assert_eq!(
            gateway.complete("alice", "p", "t").await,
            Err(AiError::DailyLimit)
        );
        assert!(gateway.complete("bob", "p", "t").await.is_ok());
        assert_eq!(fake.requests().len(), 3, "a refused completion never reaches the provider");
    }

    #[tokio::test]
    async fn outer_accounts_get_their_own_limit_where_zero_means_none() {
        // No member limit, and the default outer limit, 0: an outer account gets nothing.
        let (fake, gateway) = start(AiProvider::OpenAi, "gpt-4o-mini", 0).await;
        assert_eq!(gateway.outer_daily_limit(), 0);
        assert_eq!(
            gateway.complete_for("guest", true, "p", "t").await,
            Err(AiError::DailyLimit)
        );
        assert!(gateway.complete_for("member", false, "p", "t").await.is_ok());
        assert_eq!(fake.requests().len(), 1);

        let gateway = gateway.with_outer_daily_limit(1);
        assert!(gateway.complete_for("guest", true, "p", "t").await.is_ok());
        assert_eq!(
            gateway.complete_for("guest", true, "p", "t").await,
            Err(AiError::DailyLimit)
        );
        for _ in 0..3 {
            assert!(gateway.complete_for("member", false, "p", "t").await.is_ok());
        }
    }
}
