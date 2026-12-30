use std::collections::HashMap;
use std::io;
use std::time::Duration;

use super::{base_env, base_files, load_with, REAL_DEFAULT_YAML};
use crate::config::{load_healthcheck_port_with_options, LoadOptions};

#[test]
fn loads_real_default_yaml_with_password_and_redacts_secrets() {
    let cfg = load_with(base_files(), base_env()).expect("load default config");

    assert_eq!(cfg.server.port, 8083);
    assert_eq!(cfg.server.grpc_port, 9093);
    assert_eq!(cfg.database.host, "localhost");
    assert_eq!(cfg.database.port, 5432);
    assert_eq!(cfg.database.name, "rivendell_forge");
    assert_eq!(cfg.database.user, "materials_user");
    assert_eq!(cfg.database.ssl_mode, "disable");
    assert_eq!(cfg.database.max_connections, 10);
    assert_eq!(
        cfg.database.url,
        "postgres://materials_user:s3cr3t%40p%23ss@localhost:5432/rivendell_forge?sslmode=disable"
    );
    assert_eq!(cfg.nats.url, "nats://localhost:4222");
    assert_eq!(cfg.nats.stream_name, "FORGE_MATERIALS");
    assert_eq!(cfg.outbox.poll_interval, Duration::from_millis(250));
    assert_eq!(cfg.outbox.batch_size, 50);
    assert_eq!(cfg.outbox.publish_timeout, Duration::from_secs(5));
    assert_eq!(cfg.outbox.base_backoff, Duration::from_secs(1));
    assert_eq!(cfg.outbox.max_backoff, Duration::from_secs(30));
    assert_eq!(
        cfg.auth.jwks_url,
        "http://localhost:8081/.well-known/jwks.json"
    );
    assert_eq!(cfg.auth.issuer, "rivendell-forge-identity");
    assert_eq!(cfg.auth.audience, "rivendell-forge");
    assert_eq!(cfg.auth.jwks_cache_ttl, Duration::from_secs(300));
    assert_eq!(cfg.auth.jwks_min_refresh_interval, Duration::from_secs(10));
    assert_eq!(cfg.auth.jwks_http_timeout, Duration::from_secs(5));
    assert_eq!(cfg.auth.jwt_leeway, Duration::from_secs(30));
    assert!(!cfg.materials.seed_default_materials);
    assert_eq!(
        cfg.materials.reservation_sweep_interval,
        Duration::from_secs(5)
    );
    assert_eq!(cfg.materials.reservation_default_ttl, Duration::ZERO);
    assert_eq!(cfg.logging.log_dir(), None);
    assert_eq!(
        cfg.logging.tracing_filter_directive().unwrap(),
        "info,rivendell_forge_materials=info"
    );
    assert_eq!(cfg.observability.service_name, "rivendell-forge-materials");
    assert_eq!(cfg.observability.otlp_endpoint(), None);
    assert_eq!(cfg.observability.sampler, "parentbased_always_on");
    assert_eq!(cfg.observability.sampler_arg, 1.0);

    let debug_out = format!("{cfg:?}");
    let display_out = format!("{cfg}");
    assert!(!debug_out.contains("s3cr3t"));
    assert!(!display_out.contains("s3cr3t"));
    assert!(debug_out.contains("[REDACTED]"));
    assert!(display_out.contains("[REDACTED]"));
    assert!(display_out.contains("endpoint=disabled"));
}

#[test]
fn applies_four_layer_precedence_overlay_env_and_secret_file() {
    let mut files = base_files();
    files.insert(
        "/etc/forge/overlay.yaml".to_string(),
        r#"
server:
  port: 8183
  grpc_port: 9193
database:
  host: postgres
  max_connections: 25
nats:
  url: nats://nats:4222
  stream_name: OVERLAY_STREAM
outbox:
  poll_interval: 500ms
  batch_size: 100
  publish_timeout: 8s
  base_backoff: 2s
  max_backoff: 45s
auth:
  jwks_url: http://identity:8081/.well-known/jwks.json
  issuer: overlay-issuer
  audience: overlay-aud
  jwks_cache_ttl: 10m
  jwks_min_refresh_interval: 20s
  jwks_http_timeout: 7s
  jwt_leeway: 45s
materials:
  seed_default_materials: true
  reservation_sweep_interval: 15s
  reservation_default_ttl: 1h
logging:
  dir: /var/log/forge
  level: warning
observability:
  service_name: overlay-materials
  otlp_endpoint: http://otel:4318
  sampler: parentbased_traceidratio
  sampler_arg: 0.5
"#
        .to_string(),
    );
    files.insert(
        "/run/secrets/db_password".to_string(),
        "  file-vault-secret\n".to_string(),
    );

    let env = HashMap::from([
        (
            "CONFIG_FILE".to_string(),
            "/etc/forge/overlay.yaml".to_string(),
        ),
        ("PORT".to_string(), "8283".to_string()),
        ("GRPC_PORT".to_string(), "9293".to_string()),
        ("DATABASE_HOST".to_string(), "db.internal".to_string()),
        ("DATABASE_PORT".to_string(), "5433".to_string()),
        ("DATABASE_NAME".to_string(), "forge_prod".to_string()),
        ("DATABASE_USER".to_string(), "svc_mat".to_string()),
        ("DATABASE_SSL_MODE".to_string(), "require".to_string()),
        ("DATABASE_MAX_CONNECTIONS".to_string(), "32".to_string()),
        (
            "DATABASE_PASSWORD".to_string(),
            "env-should-lose".to_string(),
        ),
        (
            "DATABASE_PASSWORD_FILE".to_string(),
            "/run/secrets/db_password".to_string(),
        ),
        ("NATS_URL".to_string(), "nats://nats-env:4222".to_string()),
        (
            "MATERIALS_STREAM_NAME".to_string(),
            "ENV_STREAM".to_string(),
        ),
        (
            "IDENTITY_JWKS_URL".to_string(),
            "https://id.local/jwks.json".to_string(),
        ),
        ("JWT_ISSUER".to_string(), "env-issuer".to_string()),
        ("JWT_AUDIENCE".to_string(), "env-aud".to_string()),
        ("JWKS_CACHE_TTL".to_string(), "2m".to_string()),
        ("JWKS_MIN_REFRESH_INTERVAL".to_string(), "5s".to_string()),
        ("JWKS_HTTP_TIMEOUT".to_string(), "3s".to_string()),
        ("JWT_LEEWAY".to_string(), "15s".to_string()),
        ("SEED_DEFAULT_MATERIALS".to_string(), "no".to_string()),
        ("RESERVATION_SWEEP_INTERVAL".to_string(), "12s".to_string()),
        ("RESERVATION_DEFAULT_TTL".to_string(), "30m".to_string()),
        ("LOG_DIR".to_string(), "/tmp/forge-logs".to_string()),
        ("LOG_LEVEL".to_string(), "DEBUG".to_string()),
        ("OTEL_SERVICE_NAME".to_string(), "env-materials".to_string()),
        (
            "OTEL_EXPORTER_OTLP_ENDPOINT".to_string(),
            "https://otel.local:4318".to_string(),
        ),
        (
            "OTEL_TRACES_SAMPLER".to_string(),
            "traceidratio".to_string(),
        ),
        ("OTEL_TRACES_SAMPLER_ARG".to_string(), "0.25".to_string()),
    ]);

    let cfg = load_with(files, env).expect("load layered config");

    assert_eq!(cfg.server.port, 8283);
    assert_eq!(cfg.server.grpc_port, 9293);
    assert_eq!(
        cfg.database.url,
        "postgres://svc_mat:file-vault-secret@db.internal:5433/forge_prod?sslmode=require"
    );
    assert_eq!(cfg.database.max_connections, 32);
    assert_eq!(cfg.nats.url, "nats://nats-env:4222");
    assert_eq!(cfg.nats.stream_name, "ENV_STREAM");
    assert_eq!(cfg.outbox.poll_interval, Duration::from_millis(500));
    assert_eq!(cfg.outbox.batch_size, 100);
    assert_eq!(cfg.outbox.publish_timeout, Duration::from_secs(8));
    assert_eq!(cfg.outbox.base_backoff, Duration::from_secs(2));
    assert_eq!(cfg.outbox.max_backoff, Duration::from_secs(45));
    assert_eq!(cfg.auth.jwks_url, "https://id.local/jwks.json");
    assert_eq!(cfg.auth.issuer, "env-issuer");
    assert_eq!(cfg.auth.audience, "env-aud");
    assert_eq!(cfg.auth.jwks_cache_ttl, Duration::from_secs(120));
    assert_eq!(cfg.auth.jwks_min_refresh_interval, Duration::from_secs(5));
    assert_eq!(cfg.auth.jwks_http_timeout, Duration::from_secs(3));
    assert_eq!(cfg.auth.jwt_leeway, Duration::from_secs(15));
    assert!(!cfg.materials.seed_default_materials);
    assert_eq!(
        cfg.materials.reservation_sweep_interval,
        Duration::from_secs(12)
    );
    assert_eq!(
        cfg.materials.reservation_default_ttl,
        Duration::from_secs(1800)
    );
    assert_eq!(cfg.logging.log_dir(), Some("/tmp/forge-logs"));
    assert_eq!(
        cfg.logging.tracing_filter_directive().unwrap(),
        "debug,rivendell_forge_materials=debug"
    );
    assert_eq!(cfg.observability.service_name, "env-materials");
    assert_eq!(
        cfg.observability.otlp_endpoint(),
        Some("https://otel.local:4318")
    );
    assert_eq!(cfg.observability.sampler, "traceidratio");
    assert_eq!(cfg.observability.sampler_arg, 0.25);

    let display = format!("{cfg}");
    assert!(!display.contains("file-vault-secret"));
    assert!(display.contains("endpoint=https://otel.local:4318"));
}

#[test]
fn loads_compose_infra_materials_overlay_with_exact_parity() {
    let compose_overlay = r#"
server:
  port: 8083
  grpc_port: 9093
database:
  host: postgres
  port: 5432
  name: rivendell_forge
  user: materials_user
  ssl_mode: disable
nats:
  url: nats://nats:4222
auth:
  jwks_url: http://identity:8081/.well-known/jwks.json
materials:
  seed_default_materials: true
logging:
  dir: /var/log/forge
"#;
    let mut files = base_files();
    files.insert(
        "/etc/forge/config.yaml".to_string(),
        compose_overlay.to_string(),
    );
    let mut env = base_env();
    env.insert(
        "CONFIG_FILE".to_string(),
        "/etc/forge/config.yaml".to_string(),
    );

    let cfg = load_with(files, env).expect("compose overlay loads cleanly");
    assert_eq!(cfg.database.host, "postgres");
    assert_eq!(cfg.nats.url, "nats://nats:4222");
    assert_eq!(
        cfg.auth.jwks_url,
        "http://identity:8081/.well-known/jwks.json"
    );
    assert!(cfg.materials.seed_default_materials);
    assert_eq!(cfg.logging.log_dir(), Some("/var/log/forge"));
}

#[test]
fn seed_default_materials_accepts_all_boolean_aliases() {
    for (raw, expected) in [
        ("true", true),
        ("TRUE", true),
        ("1", true),
        ("yes", true),
        ("false", false),
        ("0", false),
        ("NO", false),
    ] {
        let mut env = base_env();
        env.insert("SEED_DEFAULT_MATERIALS".to_string(), raw.to_string());
        let cfg = load_with(base_files(), env).expect(raw);
        assert_eq!(
            cfg.materials.seed_default_materials, expected,
            "alias {raw}"
        );
    }
}

#[test]
fn blank_comment_only_overlay_is_allowed_and_noop() {
    let mut files = base_files();
    files.insert(
        "/etc/forge/empty.yaml".to_string(),
        "# comment only\n   \n".to_string(),
    );
    let mut env = base_env();
    env.insert(
        "CONFIG_FILE".to_string(),
        "/etc/forge/empty.yaml".to_string(),
    );

    let cfg = load_with(files, env).expect("blank overlay is allowed");
    assert_eq!(cfg.server.port, 8083);
}

#[test]
fn healthcheck_port_resolves_without_secrets() {
    let files = HashMap::from([
        (
            "config/default.yaml".to_string(),
            REAL_DEFAULT_YAML.to_string(),
        ),
        (
            "/etc/forge/overlay.yaml".to_string(),
            "server:\n  port: 8888\n".to_string(),
        ),
    ]);
    let env = HashMap::from([
        (
            "CONFIG_FILE".to_string(),
            "/etc/forge/overlay.yaml".to_string(),
        ),
        ("PORT".to_string(), "8999".to_string()),
    ]);

    let getenv = |k: &str| env.get(k).cloned();
    let read_file = |p: &str| {
        files
            .get(p)
            .cloned()
            .ok_or_else(|| io::Error::new(io::ErrorKind::NotFound, p))
    };

    let port = load_healthcheck_port_with_options(&LoadOptions {
        default_paths: &["/etc/forge/default.yaml", "config/default.yaml"],
        getenv: &getenv,
        read_file: &read_file,
    })
    .expect("healthcheck port without secrets");
    assert_eq!(port, 8999);
}

#[test]
fn explicit_database_url_bypasses_password_requirement() {
    let env = HashMap::from([(
        "DATABASE_URL".to_string(),
        "postgresql://user:pw@127.0.0.1:5433/rivendell_forge?sslmode=disable".to_string(),
    )]);
    let cfg = load_with(base_files(), env).expect("explicit DATABASE_URL succeeds");
    assert_eq!(
        cfg.database.url,
        "postgresql://user:pw@127.0.0.1:5433/rivendell_forge?sslmode=disable"
    );
}
