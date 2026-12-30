use std::time::Duration;

use serde::Deserialize;

use super::duration::deserialize_opt_duration;
use super::schema::Config;

/// Sparse YAML overlay decoded from `CONFIG_FILE` and merged onto `Config`.
/// Uses `deny_unknown_fields` so misspelled keys or plaintext secrets fail fast.
#[derive(Default, Deserialize)]
#[serde(default, deny_unknown_fields)]
pub(crate) struct PartialConfig {
    pub server: Option<PartialServerConfig>,
    pub database: Option<PartialDatabaseConfig>,
    pub nats: Option<PartialNatsConfig>,
    pub outbox: Option<PartialOutboxConfig>,
    pub auth: Option<PartialAuthConfig>,
    pub materials: Option<PartialMaterialsConfig>,
    pub logging: Option<PartialLoggingConfig>,
    pub observability: Option<PartialObservabilityConfig>,
}

#[derive(Default, Deserialize)]
#[serde(default, deny_unknown_fields)]
pub(crate) struct PartialServerConfig {
    pub port: Option<u16>,
    pub grpc_port: Option<u16>,
}

#[derive(Default, Deserialize)]
#[serde(default, deny_unknown_fields)]
pub(crate) struct PartialDatabaseConfig {
    pub host: Option<String>,
    pub port: Option<u16>,
    pub name: Option<String>,
    pub user: Option<String>,
    pub ssl_mode: Option<String>,
    pub max_connections: Option<u32>,
}

#[derive(Default, Deserialize)]
#[serde(default, deny_unknown_fields)]
pub(crate) struct PartialNatsConfig {
    pub url: Option<String>,
    pub stream_name: Option<String>,
}

#[derive(Default, Deserialize)]
#[serde(default, deny_unknown_fields)]
pub(crate) struct PartialOutboxConfig {
    #[serde(deserialize_with = "deserialize_opt_duration")]
    pub poll_interval: Option<Duration>,
    pub batch_size: Option<i64>,
    #[serde(deserialize_with = "deserialize_opt_duration")]
    pub publish_timeout: Option<Duration>,
    #[serde(deserialize_with = "deserialize_opt_duration")]
    pub base_backoff: Option<Duration>,
    #[serde(deserialize_with = "deserialize_opt_duration")]
    pub max_backoff: Option<Duration>,
}

#[derive(Default, Deserialize)]
#[serde(default, deny_unknown_fields)]
pub(crate) struct PartialAuthConfig {
    pub jwks_url: Option<String>,
    pub issuer: Option<String>,
    pub audience: Option<String>,
    #[serde(deserialize_with = "deserialize_opt_duration")]
    pub jwks_cache_ttl: Option<Duration>,
    #[serde(deserialize_with = "deserialize_opt_duration")]
    pub jwks_min_refresh_interval: Option<Duration>,
    #[serde(deserialize_with = "deserialize_opt_duration")]
    pub jwks_http_timeout: Option<Duration>,
    #[serde(deserialize_with = "deserialize_opt_duration")]
    pub jwt_leeway: Option<Duration>,
}

#[derive(Default, Deserialize)]
#[serde(default, deny_unknown_fields)]
pub(crate) struct PartialMaterialsConfig {
    pub seed_default_materials: Option<bool>,
    #[serde(deserialize_with = "deserialize_opt_duration")]
    pub reservation_sweep_interval: Option<Duration>,
    #[serde(deserialize_with = "deserialize_opt_duration")]
    pub reservation_default_ttl: Option<Duration>,
}

#[derive(Default, Deserialize)]
#[serde(default, deny_unknown_fields)]
pub(crate) struct PartialLoggingConfig {
    pub dir: Option<String>,
    pub level: Option<String>,
}

#[derive(Default, Deserialize)]
#[serde(default, deny_unknown_fields)]
pub(crate) struct PartialObservabilityConfig {
    pub service_name: Option<String>,
    pub otlp_endpoint: Option<String>,
    pub sampler: Option<String>,
    pub sampler_arg: Option<f64>,
}

fn apply_opt<T>(dst: &mut T, src: Option<T>) {
    if let Some(value) = src {
        *dst = value;
    }
}

impl PartialConfig {
    pub(crate) fn apply_to(self, cfg: &mut Config) {
        if let Some(s) = self.server {
            apply_opt(&mut cfg.server.port, s.port);
            apply_opt(&mut cfg.server.grpc_port, s.grpc_port);
        }
        if let Some(d) = self.database {
            apply_opt(&mut cfg.database.host, d.host);
            apply_opt(&mut cfg.database.port, d.port);
            apply_opt(&mut cfg.database.name, d.name);
            apply_opt(&mut cfg.database.user, d.user);
            apply_opt(&mut cfg.database.ssl_mode, d.ssl_mode);
            apply_opt(&mut cfg.database.max_connections, d.max_connections);
        }
        if let Some(n) = self.nats {
            apply_opt(&mut cfg.nats.url, n.url);
            apply_opt(&mut cfg.nats.stream_name, n.stream_name);
        }
        if let Some(o) = self.outbox {
            apply_opt(&mut cfg.outbox.poll_interval, o.poll_interval);
            apply_opt(&mut cfg.outbox.batch_size, o.batch_size);
            apply_opt(&mut cfg.outbox.publish_timeout, o.publish_timeout);
            apply_opt(&mut cfg.outbox.base_backoff, o.base_backoff);
            apply_opt(&mut cfg.outbox.max_backoff, o.max_backoff);
        }
        if let Some(a) = self.auth {
            apply_opt(&mut cfg.auth.jwks_url, a.jwks_url);
            apply_opt(&mut cfg.auth.issuer, a.issuer);
            apply_opt(&mut cfg.auth.audience, a.audience);
            apply_opt(&mut cfg.auth.jwks_cache_ttl, a.jwks_cache_ttl);
            apply_opt(
                &mut cfg.auth.jwks_min_refresh_interval,
                a.jwks_min_refresh_interval,
            );
            apply_opt(&mut cfg.auth.jwks_http_timeout, a.jwks_http_timeout);
            apply_opt(&mut cfg.auth.jwt_leeway, a.jwt_leeway);
        }
        if let Some(m) = self.materials {
            apply_opt(
                &mut cfg.materials.seed_default_materials,
                m.seed_default_materials,
            );
            apply_opt(
                &mut cfg.materials.reservation_sweep_interval,
                m.reservation_sweep_interval,
            );
            apply_opt(
                &mut cfg.materials.reservation_default_ttl,
                m.reservation_default_ttl,
            );
        }
        if let Some(l) = self.logging {
            apply_opt(&mut cfg.logging.dir, l.dir);
            apply_opt(&mut cfg.logging.level, l.level);
        }
        if let Some(obs) = self.observability {
            apply_opt(&mut cfg.observability.service_name, obs.service_name);
            apply_opt(&mut cfg.observability.otlp_endpoint, obs.otlp_endpoint);
            apply_opt(&mut cfg.observability.sampler, obs.sampler);
            apply_opt(&mut cfg.observability.sampler_arg, obs.sampler_arg);
        }
    }
}
