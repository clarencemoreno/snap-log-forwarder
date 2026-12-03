//! GCP access-token providers used by the Cloud Logging sink.

use std::{env, fs, path::Path, time::Duration};

use jsonwebtoken::{encode, Algorithm, EncodingKey, Header};
use serde::{Deserialize, Serialize};
use serde_json::json;
use tokio::time::Instant;

type Result<T> = std::result::Result<T, String>;

const TOKEN_URL: &str = "https://oauth2.googleapis.com/token";
const SCOPE: &str = "https://www.googleapis.com/auth/logging.write";
const METADATA_URL: &str = "http://metadata.google.internal/computeMetadata/v1/instance/service-accounts/default/token";

#[derive(Debug)]
struct CachedToken {
    value: String,
    expires_at: Instant,
}

#[derive(Debug, Deserialize)]
struct TokenResponse {
    access_token: String,
    expires_in: u64,
    #[serde(default)]
    token_type: String,
}

#[derive(Debug, Deserialize)]
struct ServiceAccount {
    client_email: String,
    private_key: String,
    #[serde(default)]
    private_key_id: Option<String>,
    #[serde(default = "default_token_uri")]
    token_uri: String,
}

#[derive(Debug, Deserialize)]
struct AuthorizedUser {
    client_id: String,
    client_secret: String,
    refresh_token: String,
    #[serde(default = "default_token_uri")]
    token_uri: String,
}

fn default_token_uri() -> String { TOKEN_URL.to_owned() }

#[derive(Serialize)]
struct JwtClaims<'a> {
    iss: &'a str,
    scope: &'a str,
    aud: &'a str,
    iat: u64,
    exp: u64,
}

enum Provider {
    Static(String),
    TokenUrl(String),
    Metadata(String),
    ServiceAccount(ServiceAccount),
    AuthorizedUser(AuthorizedUser),
}

pub(super) struct TokenSource {
    client: reqwest::Client,
    provider: Provider,
    skew: Duration,
    cached: Option<CachedToken>,
}

impl TokenSource {
    pub(super) fn from_env(client: reqwest::Client, skew: Duration) -> Result<Self> {
        // Explicit precedence keeps deployments predictable when multiple
        // credential mechanisms are present.
        let provider = if let Some(token) = nonempty_env("GCP_ACCESS_TOKEN") {
            Provider::Static(token)
        } else if let Some(credentials) = nonempty_env("SNAP_LOG_FORWARDER_CREDENTIAL")
            .or_else(|| nonempty_env("GOOGLE_APPLICATION_CREDENTIALS"))
        {
            let raw = if credentials.trim_start().starts_with('{') {
                credentials
            } else {
                fs::read_to_string(Path::new(&credentials))
                    .map_err(|_| "cannot read GOOGLE_APPLICATION_CREDENTIALS file".to_owned())?
            };
            let kind = serde_json::from_str::<serde_json::Value>(&raw)
                .map_err(|_| "credential file is not valid JSON".to_owned())?
                .get("type").and_then(|value| value.as_str()).unwrap_or("").to_owned();
            match kind.as_str() {
                "service_account" => {
                    let sa: ServiceAccount = serde_json::from_str(&raw)
                        .map_err(|_| "service-account credential JSON is invalid".to_owned())?;
                    if sa.client_email.is_empty() || sa.private_key.is_empty() || sa.token_uri.is_empty() {
                        return Err("service-account JSON is missing required fields".into());
                    }
                    Provider::ServiceAccount(sa)
                }
                "authorized_user" => {
                    let user: AuthorizedUser = serde_json::from_str(&raw)
                        .map_err(|_| "authorized-user credential JSON is invalid".to_owned())?;
                    if user.client_id.is_empty() || user.client_secret.is_empty() || user.refresh_token.is_empty() {
                        return Err("authorized-user credentials are missing required fields".into());
                    }
                    Provider::AuthorizedUser(user)
                }
                _ => return Err("credential JSON must be a service-account or authorized-user credential".into()),
            }
        } else if let Some(url) = nonempty_env("TOKEN_SOURCE_URL") {
            Provider::TokenUrl(url)
        } else {
            Provider::Metadata(env::var("GCE_METADATA_TOKEN_URL").unwrap_or_else(|_| METADATA_URL.into()))
        };
        Ok(Self { client, provider, skew, cached: None })
    }

    pub(super) async fn get(&mut self, force: bool) -> Result<String> {
        if !force {
            if let Some(token) = &self.cached {
                if Instant::now() < token.expires_at { return Ok(token.value.clone()); }
            }
        }
        let (url, form, metadata) = match &self.provider {
            Provider::Static(token) => return Ok(token.clone()),
            Provider::TokenUrl(url) => (url.clone(), None, false),
            Provider::Metadata(url) => (url.clone(), None, true),
            Provider::ServiceAccount(sa) => {
                let now = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH)
                    .map_err(|_| "system clock is before the Unix epoch".to_owned())?.as_secs();
                let claims = JwtClaims { iss: &sa.client_email, scope: SCOPE, aud: &sa.token_uri, iat: now, exp: now + 3600 };
                let mut header = Header::new(Algorithm::RS256);
                header.kid = sa.private_key_id.clone();
                let key = EncodingKey::from_rsa_pem(sa.private_key.as_bytes())
                    .map_err(|_| "service-account private key is invalid".to_owned())?;
                let assertion = encode(&header, &claims, &key)
                    .map_err(|_| "could not sign service-account assertion".to_owned())?;
                let body = json!({"grant_type":"urn:ietf:params:oauth:grant-type:jwt-bearer", "assertion":assertion});
                (sa.token_uri.clone(), Some(body), false)
            }
            Provider::AuthorizedUser(user) => {
                let body = json!({
                    "grant_type":"refresh_token",
                    "refresh_token":user.refresh_token,
                    "client_id":user.client_id,
                    "client_secret":user.client_secret,
                });
                (user.token_uri.clone(), Some(body), false)
            }
        };
        let mut request = if metadata {
            self.client.get(url)
        } else {
            self.client.post(url)
        };
        if metadata {
            request = request.header("Metadata-Flavor", "Google");
        }
        if let Some(form) = form {
            request = request.form(&form);
        } else if !metadata && matches!(&self.provider, Provider::TokenUrl(_)) {
            request = request.json(&json!({}));
        }
        let response = request.send().await.map_err(|_| "token provider request failed".to_owned())?;
        if !response.status().is_success() {
            return Err(format!("token provider returned {}", response.status()));
        }
        let body: TokenResponse = response.json().await.map_err(|_| "token provider returned an invalid response".to_owned())?;
        if body.access_token.is_empty() || (!body.token_type.is_empty() && !body.token_type.eq_ignore_ascii_case("bearer")) {
            return Err("token provider returned unusable credentials".into());
        }
        if body.expires_in <= self.skew.as_secs() { return Err("token lifetime must exceed TOKEN_TTL_SKEW_SECS".into()); }
        let expires_at = Instant::now() + Duration::from_secs(body.expires_in - self.skew.as_secs());
        self.cached = Some(CachedToken { value: body.access_token.clone(), expires_at });
        Ok(body.access_token)
    }

    pub(super) fn invalidate(&mut self) { self.cached = None; }

    pub(super) fn can_refresh(&self) -> bool { !matches!(self.provider, Provider::Static(_)) }
}

fn nonempty_env(key: &str) -> Option<String> {
    env::var(key).ok().filter(|value| !value.is_empty())
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    use wiremock::{matchers, Mock, MockServer, ResponseTemplate};

    fn metadata_source(server: &MockServer) -> TokenSource {
        TokenSource {
            client: reqwest::Client::new(),
            provider: Provider::Metadata(format!("{}/metadata/token", server.uri())),
            skew: Duration::from_secs(1),
            cached: None,
        }
    }

    #[tokio::test]
    async fn gce_metadata_token_request_is_bodyless_get_with_required_header() {
        let server = MockServer::start().await;
        Mock::given(matchers::method("GET"))
            .and(matchers::path("/metadata/token"))
            .and(matchers::header("Metadata-Flavor", "Google"))
            .respond_with(ResponseTemplate::new(200).set_body_json(json!({
                "access_token": "test-metadata-token",
                "expires_in": 3600,
                "token_type": "Bearer"
            })))
            .expect(1)
            .mount(&server)
            .await;

        let mut source = metadata_source(&server);
        assert_eq!(source.get(false).await.unwrap(), "test-metadata-token");
        server.verify().await;
        let request = server.received_requests().await.unwrap().remove(0);
        assert!(request.body.is_empty());
    }

    #[tokio::test]
    async fn gce_metadata_error_does_not_expose_response_body() {
        let server = MockServer::start().await;
        Mock::given(matchers::method("GET"))
            .and(matchers::path("/metadata/token"))
            .and(matchers::header("Metadata-Flavor", "Google"))
            .respond_with(ResponseTemplate::new(411).set_body_string("metadata-secret-sentinel"))
            .expect(1)
            .mount(&server)
            .await;

        let mut source = metadata_source(&server);
        let error = source.get(false).await.unwrap_err();
        assert!(error.contains("411"));
        assert!(!error.contains("metadata-secret-sentinel"));
        server.verify().await;
    }
}
