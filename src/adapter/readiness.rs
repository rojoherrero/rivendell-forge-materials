use std::sync::Arc;

use async_trait::async_trait;
use sqlx::PgPool;

use crate::adapter::nats::NatsEventPublisher;
use crate::domain::errors::DomainError;
use crate::domain::ports::ReadinessChecker;

/// Single-dependency readiness probe composed by [`CompositeReadinessChecker`].
#[async_trait]
pub trait ReadinessProbe: Send + Sync {
    fn name(&self) -> &'static str;
    async fn check(&self) -> Result<(), DomainError>;
}

pub struct PostgresReadinessProbe {
    pool: PgPool,
}

impl PostgresReadinessProbe {
    pub fn new(pool: PgPool) -> Self {
        Self { pool }
    }
}

#[async_trait]
impl ReadinessProbe for PostgresReadinessProbe {
    fn name(&self) -> &'static str {
        "postgres"
    }

    async fn check(&self) -> Result<(), DomainError> {
        sqlx::query_scalar::<_, i32>("SELECT 1")
            .fetch_one(&self.pool)
            .await
            .map(|_| ())
            .map_err(|e| DomainError::Unavailable(format!("postgres unavailable: {e}")))
    }
}

pub struct NatsReadinessProbe {
    publisher: NatsEventPublisher,
}

impl NatsReadinessProbe {
    pub fn new(publisher: NatsEventPublisher) -> Self {
        Self { publisher }
    }
}

#[async_trait]
impl ReadinessProbe for NatsReadinessProbe {
    fn name(&self) -> &'static str {
        "nats"
    }

    async fn check(&self) -> Result<(), DomainError> {
        if self.publisher.is_connected() {
            Ok(())
        } else {
            Err(DomainError::Unavailable(
                "nats connection not ready".to_string(),
            ))
        }
    }
}

/// Evaluates an ordered list of dependency readiness probes for `/readyz`.
#[derive(Clone)]
pub struct CompositeReadinessChecker {
    probes: Vec<Arc<dyn ReadinessProbe>>,
}

impl CompositeReadinessChecker {
    pub fn new(probes: Vec<Arc<dyn ReadinessProbe>>) -> Self {
        Self { probes }
    }

    pub fn postgres_and_nats(pool: PgPool, publisher: NatsEventPublisher) -> Self {
        Self::new(vec![
            Arc::new(PostgresReadinessProbe::new(pool)),
            Arc::new(NatsReadinessProbe::new(publisher)),
        ])
    }
}

#[async_trait]
impl ReadinessChecker for CompositeReadinessChecker {
    async fn check_ready(&self) -> Result<(), DomainError> {
        for probe in &self.probes {
            probe.check().await.map_err(|err| match err {
                DomainError::Unavailable(_) => err,
                other => DomainError::Unavailable(format!("{} unavailable: {other}", probe.name())),
            })?;
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use std::sync::atomic::{AtomicUsize, Ordering};

    use super::*;

    struct FakeProbe {
        name: &'static str,
        result: Result<(), DomainError>,
        calls: Arc<AtomicUsize>,
    }

    #[async_trait]
    impl ReadinessProbe for FakeProbe {
        fn name(&self) -> &'static str {
            self.name
        }

        async fn check(&self) -> Result<(), DomainError> {
            self.calls.fetch_add(1, Ordering::SeqCst);
            self.result.clone()
        }
    }

    #[tokio::test]
    async fn composite_checker_succeeds_when_all_probes_pass() {
        let calls_a = Arc::new(AtomicUsize::new(0));
        let calls_b = Arc::new(AtomicUsize::new(0));
        let checker = CompositeReadinessChecker::new(vec![
            Arc::new(FakeProbe {
                name: "postgres",
                result: Ok(()),
                calls: Arc::clone(&calls_a),
            }),
            Arc::new(FakeProbe {
                name: "nats",
                result: Ok(()),
                calls: Arc::clone(&calls_b),
            }),
        ]);

        assert!(checker.check_ready().await.is_ok());
        assert_eq!(calls_a.load(Ordering::SeqCst), 1);
        assert_eq!(calls_b.load(Ordering::SeqCst), 1);
    }

    #[tokio::test]
    async fn composite_checker_short_circuits_and_wraps_non_unavailable_errors() {
        let calls_second = Arc::new(AtomicUsize::new(0));
        let checker = CompositeReadinessChecker::new(vec![
            Arc::new(FakeProbe {
                name: "postgres",
                result: Err(DomainError::Unavailable("pg down".to_string())),
                calls: Arc::new(AtomicUsize::new(0)),
            }),
            Arc::new(FakeProbe {
                name: "nats",
                result: Ok(()),
                calls: Arc::clone(&calls_second),
            }),
        ]);

        let err = checker.check_ready().await.unwrap_err();
        assert_eq!(err, DomainError::Unavailable("pg down".to_string()));
        assert_eq!(calls_second.load(Ordering::SeqCst), 0);

        let wrapped = CompositeReadinessChecker::new(vec![Arc::new(FakeProbe {
            name: "nats",
            result: Err(DomainError::Internal("socket closed".to_string())),
            calls: Arc::new(AtomicUsize::new(0)),
        })]);
        let err = wrapped.check_ready().await.unwrap_err();
        assert_eq!(
            err,
            DomainError::Unavailable("nats unavailable: socket closed".to_string())
        );

        let pool = sqlx::postgres::PgPoolOptions::new()
            .acquire_timeout(std::time::Duration::from_millis(50))
            .connect_lazy("postgres://materials_user:pw@127.0.0.1:1/rivendell_forge")
            .expect("lazy pool");
        let pg_probe = PostgresReadinessProbe::new(pool);
        assert_eq!(pg_probe.name(), "postgres");
        assert!(matches!(
            pg_probe.check().await,
            Err(DomainError::Unavailable(_))
        ));
    }
}
