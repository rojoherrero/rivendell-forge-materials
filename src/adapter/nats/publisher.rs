use async_nats::connection::State as ConnectionState;
use async_nats::header::{HeaderMap, NATS_MESSAGE_ID};
use async_nats::jetstream::{self, stream};
use async_trait::async_trait;
use tracing_opentelemetry::OpenTelemetrySpanExt;
use uuid::Uuid;

use crate::domain::errors::DomainError;
use crate::observability::inject_nats_headers;

pub const MATERIALS_SUBJECT_FILTER: &str = "forge.materials.v1.>";

pub(crate) fn materials_stream_config(stream_name: &str) -> stream::Config {
    stream::Config {
        name: stream_name.to_string(),
        subjects: vec![MATERIALS_SUBJECT_FILTER.to_string()],
        storage: stream::StorageType::File,
        ..Default::default()
    }
}

pub async fn ensure_materials_stream(
    jetstream: &jetstream::Context,
    stream_name: &str,
) -> Result<(), anyhow::Error> {
    jetstream
        .get_or_create_stream(materials_stream_config(stream_name))
        .await?;
    Ok(())
}

pub(crate) fn build_publish_headers(
    subject: &str,
    event_id: Uuid,
    correlation_id: &str,
) -> HeaderMap {
    let mut headers = HeaderMap::new();
    headers.insert(NATS_MESSAGE_ID, event_id.to_string().as_str());
    headers.insert("X-Event-Type", subject);
    if !correlation_id.is_empty() {
        headers.insert("X-Correlation-Id", correlation_id);
    }
    let cx = tracing::Span::current().context();
    inject_nats_headers(&cx, &mut headers);
    headers
}

/// Low-level publisher used by the Transactional Outbox relay to emit
/// pre-encoded Protobuf payloads to NATS JetStream with `Nats-Msg-Id` dedup.
#[async_trait]
pub trait RawEventPublisher: Send + Sync {
    async fn publish_raw(
        &self,
        subject: &str,
        event_id: Uuid,
        correlation_id: &str,
        payload: Vec<u8>,
    ) -> Result<(), DomainError>;
}

#[derive(Clone)]
pub struct NatsEventPublisher {
    client: async_nats::Client,
    jetstream: jetstream::Context,
}

impl NatsEventPublisher {
    pub fn new(client: async_nats::Client) -> Self {
        let jetstream = jetstream::new(client.clone());
        Self { client, jetstream }
    }

    pub async fn connect(url: &str, stream_name: &str) -> Result<Self, anyhow::Error> {
        let client = async_nats::connect(url).await?;
        let publisher = Self::new(client);
        ensure_materials_stream(&publisher.jetstream, stream_name).await?;
        Ok(publisher)
    }

    pub fn jetstream(&self) -> &jetstream::Context {
        &self.jetstream
    }

    pub fn is_connected(&self) -> bool {
        self.client.connection_state() == ConnectionState::Connected
    }
}

#[async_trait]
impl RawEventPublisher for NatsEventPublisher {
    async fn publish_raw(
        &self,
        subject: &str,
        event_id: Uuid,
        correlation_id: &str,
        payload: Vec<u8>,
    ) -> Result<(), DomainError> {
        let headers = build_publish_headers(subject, event_id, correlation_id);

        let ack_future = self
            .jetstream
            .publish_with_headers(subject.to_string(), headers, payload.into())
            .await
            .map_err(|e| DomainError::Unavailable(format!("nats jetstream publish: {e}")))?;

        ack_future
            .await
            .map_err(|e| DomainError::Unavailable(format!("nats jetstream publish ack: {e}")))?;

        Ok(())
    }
}
