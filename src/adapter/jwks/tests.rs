use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use axum::http::{HeaderMap, StatusCode};
use axum::routing::get;
use axum::{Json, Router};
use base64::engine::general_purpose::URL_SAFE_NO_PAD;
use base64::Engine;
use jsonwebtoken::{encode, Algorithm, EncodingKey, Header};
use opentelemetry::trace::{SpanKind, TracerProvider as _};
use opentelemetry_sdk::trace::{InMemorySpanExporter, SdkTracerProvider};
use ring::rand::SystemRandom;
use ring::signature::{Ed25519KeyPair, KeyPair};
use serde::Serialize;
use serde_json::{json, Value};
use tokio::net::TcpListener;
use tracing::instrument::WithSubscriber;
use tracing::Instrument;
use tracing_subscriber::layer::SubscriberExt;
use tracing_subscriber::Registry;
use uuid::Uuid;

use crate::config::AuthConfig;
use crate::domain::errors::DomainError;
use crate::domain::model::Role;
use crate::domain::ports::TokenVerifier;

use super::{JwksTokenVerifier, JwksVerifierConfig};

fn init_propagator() {
    crate::observability::tests::init_test_tracing();
}

#[derive(Serialize)]
struct TestClaims {
    sub: String,
    email: String,
    roles: Vec<String>,
    iss: String,
    aud: String,
    exp: usize,
}

struct TestEdKey {
    pkcs8_der: Vec<u8>,
    pub_x_b64url: String,
}

impl TestEdKey {
    fn generate() -> Self {
        let rng = SystemRandom::new();
        let pkcs8 = Ed25519KeyPair::generate_pkcs8(&rng).unwrap();
        let kp = Ed25519KeyPair::from_pkcs8(pkcs8.as_ref()).unwrap();
        let pub_x_b64url = URL_SAFE_NO_PAD.encode(kp.public_key().as_ref());
        Self {
            pkcs8_der: pkcs8.as_ref().to_vec(),
            pub_x_b64url,
        }
    }

    fn sign(&self, kid: Option<&str>, claims: &TestClaims) -> String {
        let mut header = Header::new(Algorithm::EdDSA);
        header.kid = kid.map(ToOwned::to_owned);
        let key = EncodingKey::from_ed_der(&self.pkcs8_der);
        encode(&header, claims, &key).unwrap()
    }
}

fn valid_claims(sub: Uuid, roles: Vec<&str>) -> TestClaims {
    let exp = (chrono::Utc::now() + chrono::Duration::hours(1)).timestamp() as usize;
    TestClaims {
        sub: sub.to_string(),
        email: "elrond@rivendell.forge".to_string(),
        roles: roles.into_iter().map(ToOwned::to_owned).collect(),
        iss: "rivendell-forge-identity".to_string(),
        aud: "rivendell-forge".to_string(),
        exp,
    }
}

#[test]
fn config_conversion_maps_all_auth_fields() {
    let auth = AuthConfig {
        jwks_url: "http://identity:8081/.well-known/jwks.json".to_string(),
        issuer: "iss".to_string(),
        audience: "aud".to_string(),
        jwks_cache_ttl: Duration::from_secs(120),
        jwks_min_refresh_interval: Duration::from_secs(15),
        jwks_http_timeout: Duration::from_secs(4),
        jwt_leeway: Duration::from_secs(20),
    };
    let cfg = JwksVerifierConfig::from(&auth);
    assert_eq!(cfg.jwks_url, auth.jwks_url);
    assert_eq!(cfg.issuer, "iss");
    assert_eq!(cfg.audience, "aud");
    assert_eq!(cfg.cache_ttl, Duration::from_secs(120));
    assert_eq!(cfg.min_refresh_interval, Duration::from_secs(15));
    assert_eq!(cfg.http_timeout, Duration::from_secs(4));
    assert_eq!(cfg.jwt_leeway, Duration::from_secs(20));
}

#[tokio::test]
async fn static_verifier_validates_claims_and_rejects_invalid_tokens() {
    let key = TestEdKey::generate();
    let verifier = JwksTokenVerifier::from_static_keys(
        "rivendell-forge-identity".to_string(),
        "rivendell-forge".to_string(),
        vec![("k1".to_string(), key.pub_x_b64url.clone())],
    )
    .unwrap();
    assert!(verifier.refresh().await.is_ok());

    let sub = Uuid::now_v7();
    let token = key.sign(
        Some("k1"),
        &valid_claims(
            sub,
            vec!["steward", "master_smith", "smith", "patron", "unknown"],
        ),
    );
    let claims = verifier.verify(&token).await.unwrap();
    assert_eq!(claims.identity_id, sub);
    assert_eq!(claims.email, "elrond@rivendell.forge");
    assert_eq!(
        claims.roles,
        vec![Role::Steward, Role::MasterSmith, Role::Smith, Role::Patron]
    );

    // Malformed token
    assert!(matches!(
        verifier.verify("not-a-jwt").await,
        Err(DomainError::Unauthorized(_))
    ));

    // Unsupported algorithm (HS256)
    let hs_token = encode(
        &Header::new(Algorithm::HS256),
        &valid_claims(sub, vec!["steward"]),
        &EncodingKey::from_secret(b"secret"),
    )
    .unwrap();
    assert!(matches!(
        verifier.verify(&hs_token).await,
        Err(DomainError::Unauthorized(_))
    ));

    // Missing kid
    let no_kid = key.sign(None, &valid_claims(sub, vec!["steward"]));
    assert!(matches!(
        verifier.verify(&no_kid).await,
        Err(DomainError::Unauthorized(_))
    ));

    // Unknown kid
    let unknown_kid = key.sign(Some("k-missing"), &valid_claims(sub, vec!["steward"]));
    assert!(matches!(
        verifier.verify(&unknown_kid).await,
        Err(DomainError::Unauthorized(_))
    ));

    // Expired token
    let mut exp_claims = valid_claims(sub, vec!["steward"]);
    exp_claims.exp = 100;
    let expired = key.sign(Some("k1"), &exp_claims);
    assert!(matches!(
        verifier.verify(&expired).await,
        Err(DomainError::Unauthorized(_))
    ));

    // Invalid UUID subject
    let mut bad_sub = valid_claims(sub, vec!["steward"]);
    bad_sub.sub = "not-a-uuid".to_string();
    let bad_sub_tok = key.sign(Some("k1"), &bad_sub);
    assert!(matches!(
        verifier.verify(&bad_sub_tok).await,
        Err(DomainError::Unauthorized(_))
    ));

    // No recognized roles
    let no_roles = key.sign(Some("k1"), &valid_claims(sub, vec!["orc"]));
    assert!(matches!(
        verifier.verify(&no_roles).await,
        Err(DomainError::Unauthorized(_))
    ));

    // Invalid static key bytes
    let bad_static = JwksTokenVerifier::from_static_keys(
        "iss".to_string(),
        "aud".to_string(),
        vec![("k1".to_string(), "%%%".to_string())],
    );
    assert!(matches!(bad_static, Err(DomainError::Internal(_))));
}

struct MockJwksState {
    status: Mutex<StatusCode>,
    body: Mutex<Value>,
    requests: AtomicUsize,
    last_traceparent: Mutex<Option<String>>,
}

async fn spawn_mock_jwks(state: Arc<MockJwksState>) -> String {
    let app = Router::new().route(
        "/.well-known/jwks.json",
        get(move |headers: HeaderMap| {
            let st = Arc::clone(&state);
            async move {
                st.requests.fetch_add(1, Ordering::SeqCst);
                if let Some(tp) = headers.get("traceparent").and_then(|v| v.to_str().ok()) {
                    *st.last_traceparent.lock().unwrap() = Some(tp.to_string());
                }
                let status = *st.status.lock().unwrap();
                let body = st.body.lock().unwrap().clone();
                (status, Json(body))
            }
        }),
    );

    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    tokio::spawn(async move {
        let _ = axum::serve(listener, app).await;
    });
    format!("http://{addr}/.well-known/jwks.json")
}

#[tokio::test]
async fn remote_verifier_handles_rotation_ttl_rate_limit_and_otel_trace_injection() {
    init_propagator();
    let key1 = TestEdKey::generate();
    let key2 = TestEdKey::generate();

    let state = Arc::new(MockJwksState {
        status: Mutex::new(StatusCode::OK),
        body: Mutex::new(json!({
            "keys": [
                { "kty": "RSA", "crv": "Ed25519", "kid": "skip-rsa", "x": key1.pub_x_b64url },
                { "kty": "OKP", "crv": "Ed25519", "kid": "skip-alg", "alg": "RS256", "x": key1.pub_x_b64url },
                { "kty": "OKP", "crv": "Ed25519", "kid": "skip-bad", "alg": "EdDSA", "x": "%%%" },
                { "kty": "OKP", "crv": "Ed25519", "kid": "k1", "alg": "EdDSA", "x": key1.pub_x_b64url }
            ]
        })),
        requests: AtomicUsize::new(0),
        last_traceparent: Mutex::new(None),
    });
    let url = spawn_mock_jwks(Arc::clone(&state)).await;

    let verifier = JwksTokenVerifier::from_config(JwksVerifierConfig {
        jwks_url: url,
        issuer: "rivendell-forge-identity".to_string(),
        audience: "rivendell-forge".to_string(),
        cache_ttl: Duration::from_millis(30),
        min_refresh_interval: Duration::from_millis(20),
        http_timeout: Duration::from_secs(2),
        jwt_leeway: Duration::from_secs(30),
    })
    .unwrap();

    // 1. Initial fetch under an active OTel span injects traceparent and records CLIENT span
    let exporter = InMemorySpanExporter::default();
    let provider = SdkTracerProvider::builder()
        .with_simple_exporter(exporter.clone())
        .build();
    let subscriber = Registry::default()
        .with(tracing_opentelemetry::layer().with_tracer(provider.tracer("jwks-test")))
        .with(tracing_subscriber::fmt::layer().with_writer(std::io::sink));

    let parent = tracing::info_span!("incoming_request");
    verifier
        .refresh()
        .instrument(parent)
        .with_subscriber(subscriber)
        .await
        .unwrap();

    assert_eq!(state.requests.load(Ordering::SeqCst), 1);
    assert!(state
        .last_traceparent
        .lock()
        .unwrap()
        .as_deref()
        .is_some_and(|tp| tp.starts_with("00-")));
    let spans = exporter.get_finished_spans().unwrap();
    assert!(spans.iter().any(
        |s| s.name.as_ref() == "GET /.well-known/jwks.json" && s.span_kind == SpanKind::Client
    ));

    // 2. Verify with key1 (cache hit)
    let sub = Uuid::now_v7();
    let tok1 = key1.sign(Some("k1"), &valid_claims(sub, vec!["smith"]));
    assert_eq!(verifier.verify(&tok1).await.unwrap().identity_id, sub);
    assert_eq!(state.requests.load(Ordering::SeqCst), 1);

    // 3. Rotate key under SAME kid ("k1" -> key2) after min_refresh_interval
    *state.body.lock().unwrap() = json!({
        "keys": [
            { "kty": "OKP", "crv": "Ed25519", "kid": "k1", "alg": "EdDSA", "x": key2.pub_x_b64url },
            { "kty": "OKP", "crv": "Ed25519", "kid": "k2", "alg": "EdDSA", "x": key2.pub_x_b64url }
        ]
    });
    tokio::time::sleep(Duration::from_millis(25)).await;
    let tok_rotated_same_kid = key2.sign(Some("k1"), &valid_claims(sub, vec!["steward"]));
    assert_eq!(
        verifier
            .verify(&tok_rotated_same_kid)
            .await
            .unwrap()
            .identity_id,
        sub
    );
    assert_eq!(state.requests.load(Ordering::SeqCst), 2);

    // 4. Rate limit prevents immediate second refresh on forged signature -> returns 401
    let tok_forged = key1.sign(Some("k1"), &valid_claims(sub, vec!["steward"]));
    assert!(matches!(
        verifier.verify(&tok_forged).await,
        Err(DomainError::Unauthorized(_))
    ));
    assert_eq!(state.requests.load(Ordering::SeqCst), 2);

    // 5. Outage during TTL-expired refresh falls back to cached key gracefully
    *state.status.lock().unwrap() = StatusCode::INTERNAL_SERVER_ERROR;
    tokio::time::sleep(Duration::from_millis(35)).await;
    assert_eq!(
        verifier
            .verify(&tok_rotated_same_kid)
            .await
            .unwrap()
            .identity_id,
        sub
    );
    assert_eq!(state.requests.load(Ordering::SeqCst), 3);

    // 6. Outage during signature-mismatch refresh returns Unauthorized (not Unavailable)
    tokio::time::sleep(Duration::from_millis(25)).await;
    assert!(matches!(
        verifier.verify(&tok_forged).await,
        Err(DomainError::Unauthorized(_))
    ));

    // 7. Recovery after outage: TTL-expired refresh succeeds and updates cache
    *state.status.lock().unwrap() = StatusCode::OK;
    tokio::time::sleep(Duration::from_millis(35)).await;
    assert_eq!(
        verifier
            .verify(&tok_rotated_same_kid)
            .await
            .unwrap()
            .identity_id,
        sub
    );

    // 8. Malformed JSON from JWKS endpoint fails refresh cleanly
    *state.body.lock().unwrap() = json!("not-an-object");
    assert!(matches!(
        verifier.refresh().await,
        Err(DomainError::Unavailable(_))
    ));

    let _ = provider.shutdown();
}

#[tokio::test]
async fn remote_verifier_handles_unknown_kid_ttl_cache_curve_filter_and_network_error() {
    init_propagator();
    let key1 = TestEdKey::generate();
    let key2 = TestEdKey::generate();
    let sub = Uuid::now_v7();

    let state = Arc::new(MockJwksState {
        status: Mutex::new(StatusCode::OK),
        body: Mutex::new(json!({
            "keys": [
                { "kty": "OKP", "crv": "P-256", "kid": "wrong-curve", "alg": "EdDSA", "x": key1.pub_x_b64url },
                { "kty": "OKP", "crv": "Ed25519", "kid": "k1", "alg": "EdDSA", "x": key1.pub_x_b64url }
            ]
        })),
        requests: AtomicUsize::new(0),
        last_traceparent: Mutex::new(None),
    });
    let url = spawn_mock_jwks(Arc::clone(&state)).await;

    let verifier = JwksTokenVerifier::from_config(JwksVerifierConfig {
        jwks_url: url,
        issuer: "rivendell-forge-identity".to_string(),
        audience: "rivendell-forge".to_string(),
        cache_ttl: Duration::from_secs(60),
        min_refresh_interval: Duration::from_millis(25),
        http_timeout: Duration::from_secs(2),
        jwt_leeway: Duration::from_secs(30),
    })
    .unwrap();

    verifier.refresh().await.unwrap();
    assert_eq!(state.requests.load(Ordering::SeqCst), 1);

    // Non-Ed25519 OKP entry ("wrong-curve") was ignored
    let wrong_curve_tok = key1.sign(Some("wrong-curve"), &valid_claims(sub, vec!["smith"]));
    assert!(matches!(
        verifier.verify(&wrong_curve_tok).await,
        Err(DomainError::Unauthorized(_))
    ));
    // Rate limited right after initial fetch -> still 1 request
    assert_eq!(state.requests.load(Ordering::SeqCst), 1);

    // Wait past min_refresh_interval (while cache_ttl 60s is NOT expired):
    // verifying known "k1" must NOT re-fetch!
    tokio::time::sleep(Duration::from_millis(30)).await;
    let tok1 = key1.sign(Some("k1"), &valid_claims(sub, vec!["smith"]));
    assert_eq!(verifier.verify(&tok1).await.unwrap().identity_id, sub);
    assert_eq!(state.requests.load(Ordering::SeqCst), 1);

    // Publish new kid "k2" -> unknown kid triggers on-demand refresh and succeeds!
    *state.body.lock().unwrap() = json!({
        "keys": [
            { "kty": "OKP", "crv": "Ed25519", "kid": "k1", "alg": "EdDSA", "x": key1.pub_x_b64url },
            { "kty": "OKP", "crv": "Ed25519", "kid": "k2", "alg": "EdDSA", "x": key2.pub_x_b64url }
        ]
    });
    let tok2 = key2.sign(Some("k2"), &valid_claims(sub, vec!["steward"]));
    assert_eq!(verifier.verify(&tok2).await.unwrap().identity_id, sub);
    assert_eq!(state.requests.load(Ordering::SeqCst), 2);

    // Immediately requesting another unknown kid "k3" is rate-limited (no 3rd request)
    let tok3 = key2.sign(Some("k3"), &valid_claims(sub, vec!["steward"]));
    assert!(matches!(
        verifier.verify(&tok3).await,
        Err(DomainError::Unauthorized(_))
    ));
    assert_eq!(state.requests.load(Ordering::SeqCst), 2);

    // Network error on unreachable port returns Unavailable
    let dead_verifier = JwksTokenVerifier::from_config(JwksVerifierConfig {
        jwks_url: "http://127.0.0.1:1/.well-known/jwks.json".to_string(),
        issuer: "rivendell-forge-identity".to_string(),
        audience: "rivendell-forge".to_string(),
        cache_ttl: Duration::from_secs(60),
        min_refresh_interval: Duration::from_secs(10),
        http_timeout: Duration::from_millis(200),
        jwt_leeway: Duration::from_secs(30),
    })
    .unwrap();
    assert!(matches!(
        dead_verifier.refresh().await,
        Err(DomainError::Unavailable(_))
    ));
}
