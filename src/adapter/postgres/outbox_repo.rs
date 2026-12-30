use async_trait::async_trait;
use chrono::{DateTime, Utc};
use sqlx::{PgExecutor, PgPool};
use uuid::Uuid;

use crate::adapter::nats::codec::encode_material_event;
use crate::domain::errors::DomainError;
use crate::domain::events::OutboundMaterialEvent;
use crate::observability::capture_current_trace_context;

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct OutboxInsertParams {
    pub event_id: Uuid,
    pub subject: &'static str,
    pub correlation_id: String,
    pub payload: Vec<u8>,
    pub traceparent: String,
    pub tracestate: String,
    pub occurred_at: DateTime<Utc>,
}

pub(crate) fn build_outbox_insert_params(event: &OutboundMaterialEvent) -> OutboxInsertParams {
    let subject = event.subject();
    let meta = event.meta();
    let payload = encode_material_event(event);
    let trace = capture_current_trace_context();

    OutboxInsertParams {
        event_id: meta.event_id,
        subject,
        correlation_id: meta.correlation_id.clone(),
        payload,
        traceparent: trace.traceparent,
        tracestate: trace.tracestate,
        occurred_at: meta.occurred_at,
    }
}

pub(crate) async fn enqueue_outbox_event<'e, E>(
    executor: E,
    event: &OutboundMaterialEvent,
) -> Result<(), DomainError>
where
    E: PgExecutor<'e>,
{
    let params = build_outbox_insert_params(event);

    sqlx::query(
        "INSERT INTO outbox_events (
            event_id, subject, correlation_id, payload,
            traceparent, tracestate, created_at, next_attempt_at
         ) VALUES ($1, $2, $3, $4, $5, $6, $7, $7)",
    )
    .bind(params.event_id)
    .bind(params.subject)
    .bind(&params.correlation_id)
    .bind(&params.payload)
    .bind(&params.traceparent)
    .bind(&params.tracestate)
    .bind(params.occurred_at)
    .execute(executor)
    .await
    .map_err(|e| DomainError::Internal(format!("enqueue outbox event {}: {e}", params.subject)))?;

    Ok(())
}

#[derive(Debug, Clone, sqlx::FromRow)]
pub struct OutboxRecord {
    pub id: i64,
    pub event_id: Uuid,
    pub subject: String,
    pub correlation_id: String,
    pub payload: Vec<u8>,
    pub traceparent: String,
    pub tracestate: String,
    pub attempts: i32,
}

#[async_trait]
pub trait OutboxBatchTx: Send {
    fn records(&self) -> &[OutboxRecord];
    async fn mark_published(
        &mut self,
        id: i64,
        published_at: DateTime<Utc>,
    ) -> Result<(), DomainError>;
    async fn mark_failed(
        &mut self,
        id: i64,
        last_error: &str,
        next_attempt_at: DateTime<Utc>,
    ) -> Result<(), DomainError>;
    async fn commit(self: Box<Self>) -> Result<(), DomainError>;
}

#[async_trait]
pub trait OutboxStore: Send + Sync {
    async fn claim_pending(
        &self,
        now: DateTime<Utc>,
        limit: i64,
    ) -> Result<Option<Box<dyn OutboxBatchTx>>, DomainError>;
}

pub struct PostgresOutboxStore {
    pool: PgPool,
}

impl PostgresOutboxStore {
    pub fn new(pool: PgPool) -> Self {
        Self { pool }
    }
}

struct PostgresOutboxBatchTx {
    tx: sqlx::Transaction<'static, sqlx::Postgres>,
    records: Vec<OutboxRecord>,
}

#[async_trait]
impl OutboxBatchTx for PostgresOutboxBatchTx {
    fn records(&self) -> &[OutboxRecord] {
        &self.records
    }

    async fn mark_published(
        &mut self,
        id: i64,
        published_at: DateTime<Utc>,
    ) -> Result<(), DomainError> {
        sqlx::query(
            "UPDATE outbox_events
             SET published_at = $2,
                 last_error = NULL
             WHERE id = $1",
        )
        .bind(id)
        .bind(published_at)
        .execute(&mut *self.tx)
        .await
        .map_err(|e| DomainError::Internal(format!("mark outbox {id} published: {e}")))?;
        Ok(())
    }

    async fn mark_failed(
        &mut self,
        id: i64,
        last_error: &str,
        next_attempt_at: DateTime<Utc>,
    ) -> Result<(), DomainError> {
        sqlx::query(
            "UPDATE outbox_events
             SET attempts = attempts + 1,
                 last_error = $2,
                 next_attempt_at = $3
             WHERE id = $1",
        )
        .bind(id)
        .bind(last_error)
        .bind(next_attempt_at)
        .execute(&mut *self.tx)
        .await
        .map_err(|e| DomainError::Internal(format!("mark outbox {id} failed: {e}")))?;
        Ok(())
    }

    async fn commit(self: Box<Self>) -> Result<(), DomainError> {
        self.tx
            .commit()
            .await
            .map_err(|e| DomainError::Internal(format!("commit outbox relay tx: {e}")))
    }
}

#[async_trait]
impl OutboxStore for PostgresOutboxStore {
    async fn claim_pending(
        &self,
        now: DateTime<Utc>,
        limit: i64,
    ) -> Result<Option<Box<dyn OutboxBatchTx>>, DomainError> {
        let mut tx = self
            .pool
            .begin()
            .await
            .map_err(|e| DomainError::Internal(format!("begin outbox relay tx: {e}")))?;

        let records: Vec<OutboxRecord> = sqlx::query_as(
            "SELECT id, event_id, subject, correlation_id, payload, traceparent, tracestate, attempts
             FROM outbox_events
             WHERE published_at IS NULL
               AND next_attempt_at <= $1
             ORDER BY id ASC
             LIMIT $2
             FOR UPDATE SKIP LOCKED",
        )
        .bind(now)
        .bind(limit)
        .fetch_all(&mut *tx)
        .await
        .map_err(|e| DomainError::Internal(format!("claim pending outbox events: {e}")))?;

        if records.is_empty() {
            return Ok(None);
        }

        Ok(Some(Box::new(PostgresOutboxBatchTx { tx, records })))
    }
}
