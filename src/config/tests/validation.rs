use std::collections::HashMap;
use std::time::Duration;

use super::{base_env, base_files, load_with};
use crate::config::parse_duration;

#[test]
fn parse_duration_handles_valid_and_invalid_inputs() {
    assert_eq!(parse_duration("0s").unwrap(), Duration::ZERO);
    assert_eq!(parse_duration("250ms").unwrap(), Duration::from_millis(250));
    assert_eq!(parse_duration("5s").unwrap(), Duration::from_secs(5));
    assert_eq!(parse_duration("5m").unwrap(), Duration::from_secs(300));
    assert_eq!(parse_duration("2h").unwrap(), Duration::from_secs(7200));
    assert_eq!(
        parse_duration(" 1h2m3s4ms ").unwrap(),
        Duration::from_millis(3_723_004)
    );

    for bad in [
        "",
        "   ",
        "-5s",
        "abc",
        "5d",
        "10",
        "999999999999999999999999999999999999999s",
        "18446744073709551615h",
    ] {
        assert!(parse_duration(bad).is_err(), "expected error for {bad:?}");
    }
}

#[test]
fn rejects_missing_default_yaml_and_empty_or_multi_doc_yaml() {
    let err = load_with(HashMap::new(), base_env()).unwrap_err();
    assert!(err.to_string().contains("default config file not found"));

    let empty = HashMap::from([(
        "config/default.yaml".to_string(),
        "# just a comment".to_string(),
    )]);
    assert!(load_with(empty, base_env()).is_err());

    let mut multi = base_files();
    let combined = format!("{}\n---\nserver:\n  port: 9000\n", super::REAL_DEFAULT_YAML);
    multi.insert("config/default.yaml".to_string(), combined);
    let err = load_with(multi, base_env()).unwrap_err();
    assert!(err.to_string().contains("trailing YAML document"));
}

#[test]
fn rejects_unknown_yaml_keys_and_plaintext_secrets_in_overlay() {
    for bad_overlay in [
        "database:\n  password: leaked\n",
        "database:\n  url: postgres://leak@localhost/db\n",
        "unknown_section:\n  foo: bar\n",
        "materials:\n  typo_key: true\n",
    ] {
        let mut files = base_files();
        files.insert("/etc/forge/bad.yaml".to_string(), bad_overlay.to_string());
        let mut env = base_env();
        env.insert("CONFIG_FILE".to_string(), "/etc/forge/bad.yaml".to_string());
        assert!(
            load_with(files, env).is_err(),
            "expected error for {bad_overlay}"
        );
    }
}

#[test]
fn rejects_missing_or_empty_secret_file_and_missing_password() {
    let err = load_with(base_files(), HashMap::new()).unwrap_err();
    assert!(err.to_string().contains("database password is required"));

    let mut env = HashMap::new();
    env.insert(
        "DATABASE_PASSWORD_FILE".to_string(),
        "/run/secrets/missing".to_string(),
    );
    assert!(load_with(base_files(), env).is_err());

    let mut files = base_files();
    files.insert("/run/secrets/empty".to_string(), "  \n\t ".to_string());
    let env = HashMap::from([(
        "DATABASE_PASSWORD_FILE".to_string(),
        "/run/secrets/empty".to_string(),
    )]);
    let err = load_with(files, env).unwrap_err();
    assert!(err.to_string().contains("is empty"));
}

#[test]
fn validates_server_ports_must_be_nonzero_and_distinct() {
    for (k, v) in [("PORT", "0"), ("GRPC_PORT", "0"), ("GRPC_PORT", "8083")] {
        let mut env = base_env();
        env.insert(k.to_string(), v.to_string());
        assert!(
            load_with(base_files(), env).is_err(),
            "expected error for {k}={v}"
        );
    }
}

#[test]
fn validates_database_fields_and_database_url() {
    let cases = [
        ("DATABASE_MAX_CONNECTIONS", "0"),
        ("DATABASE_PORT", "0"),
        ("DATABASE_SSL_MODE", "bogus"),
        ("DATABASE_URL", "http://localhost:5432/db"),
        ("DATABASE_URL", "postgres:///no-host"),
        (
            "DATABASE_URL",
            "postgres://u:p@localhost:5432/db?sslmode=bogus",
        ),
    ];
    for (k, v) in cases {
        let mut env = base_env();
        env.insert(k.to_string(), v.to_string());
        assert!(
            load_with(base_files(), env).is_err(),
            "expected error for {k}={v}"
        );
    }
}

#[test]
fn validates_outbox_auth_materials_logging_and_observability() {
    let env_cases = [
        ("IDENTITY_JWKS_URL", "ftp://identity/jwks"),
        ("JWKS_CACHE_TTL", "0s"),
        ("JWKS_MIN_REFRESH_INTERVAL", "0s"),
        ("JWKS_HTTP_TIMEOUT", "0s"),
        ("JWT_LEEWAY", "0s"),
        ("SEED_DEFAULT_MATERIALS", "maybe"),
        ("RESERVATION_SWEEP_INTERVAL", "0s"),
        ("LOG_LEVEL", "verbose"),
        ("OTEL_EXPORTER_OTLP_ENDPOINT", "nats://bad:4222"),
        ("OTEL_TRACES_SAMPLER", "random"),
        ("OTEL_TRACES_SAMPLER_ARG", "1.5"),
        ("OTEL_TRACES_SAMPLER_ARG", "-0.1"),
        ("OTEL_TRACES_SAMPLER_ARG", "NaN"),
        ("PORT", "not-a-number"),
    ];
    for (k, v) in env_cases {
        let mut env = base_env();
        env.insert(k.to_string(), v.to_string());
        assert!(
            load_with(base_files(), env).is_err(),
            "expected error for {k}={v}"
        );
    }

    let overlay_cases = [
        "outbox:\n  batch_size: 0\n",
        "outbox:\n  poll_interval: 0s\n",
        "outbox:\n  publish_timeout: 0s\n",
        "outbox:\n  base_backoff: 40s\n  max_backoff: 10s\n",
        "nats:\n  url: \"\"\n",
        "nats:\n  stream_name: \"  \"\n",
        "auth:\n  issuer: \"\"\n",
        "auth:\n  audience: \"\"\n",
        "observability:\n  service_name: \"\"\n",
    ];
    for overlay in overlay_cases {
        let mut files = base_files();
        files.insert("/etc/forge/bad.yaml".to_string(), overlay.to_string());
        let mut env = base_env();
        env.insert("CONFIG_FILE".to_string(), "/etc/forge/bad.yaml".to_string());
        assert!(
            load_with(files, env).is_err(),
            "expected error for {overlay}"
        );
    }

    // Boundary: outbox.base_backoff == outbox.max_backoff must be accepted.
    let mut files = base_files();
    files.insert(
        "/etc/forge/eq.yaml".to_string(),
        "outbox:\n  base_backoff: 5s\n  max_backoff: 5s\n".to_string(),
    );
    let mut env = base_env();
    env.insert("CONFIG_FILE".to_string(), "/etc/forge/eq.yaml".to_string());
    let cfg = load_with(files, env).expect("equal base/max backoff should be valid");
    assert_eq!(cfg.outbox.base_backoff, cfg.outbox.max_backoff);

    // Exercise real-disk default LoadOptions via load_healthcheck_port()
    assert_eq!(crate::config::load_healthcheck_port().unwrap(), 8083);
}
