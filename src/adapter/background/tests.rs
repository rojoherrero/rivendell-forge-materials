use std::collections::{HashSet, VecDeque};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use async_trait::async_trait;
use chrono::{DateTime, Utc};
use opentelemetry::trace::{SpanKind, Status, TracerProvider as _};
use opentelemetry_sdk::trace::{InMemorySpanExporter, SdkTracerProvider};
use sqlx::postgres::PgPoolOptions;
use tokio::sync::{watch, Notify};
use tracing::instrument::WithSubscriber;
use tracing_subscriber::layer::SubscriberExt;
use tracing_subscriber::Registry;
use uuid::Uuid;

use crate::adapter::nats::RawEventPublisher;
use crate::adapter::postgres::{OutboxBatchTx, OutboxRecord, OutboxStore};
use crate::app::test_fakes::{FakeStore as FakeAppStore, FixedClock};
use crate::app::MaterialsService;
use crate::config::OutboxConfig;
use crate::domain::errors::DomainError;
use crate::domain::events::SUBJECT_RELEASED;
use crate::domain::model::{Claims, ReservationItem, Role};
use crate::domain::ports::Clock;
use crate::observability::capture_current_trace_context;

use super::outbox_relay::{backoff_duration, OutboxRelay, OutboxRelayConfig};
use super::reservation_sweeper::{
    OverdueReservationExpirer, ReservationSweeper, ReservationSweeperConfig,
    DEFAULT_SWEEP_BATCH_LIMIT,
};

fn init_propagator() {
    crate::observability::tests::init_test_tracing();
}

#[derive(Clone)]
struct MutableClock(Arc<Mutex<DateTime<Utc>>>);

impl MutableClock {
    fn new(ts: DateTime<Utc>) -> Self {
        Self(Arc::new(Mutex::new(ts)))
    }

    fn set(&self, ts: DateTime<Utc>) {
        *self.0.lock().unwrap() = ts;
    }
}

impl Clock for MutableClock {
    fn now(&self) -> DateTime<Utc> {
        *self.0.lock().unwrap()
    }
}

#[derive(Clone)]
struct FakeRow {
    rec: OutboxRecord,
    published_at: Option<DateTime<Utc>>,
    last_error: Option<String>,
    next_attempt_at: DateTime<Utc>,
}

enum FakeOutboxOutcome {
    Published(DateTime<Utc>),
    Failed(String, DateTime<Utc>),
}

struct FakeStore {
    rows: Arc<Mutex<Vec<FakeRow>>>,
    fail_claim: bool,
}

struct FakeBatchTx {
    rows: Arc<Mutex<Vec<FakeRow>>>,
    records: Vec<OutboxRecord>,
    updates: Vec<(i64, FakeOutboxOutcome)>,
}

#[async_trait]
impl OutboxBatchTx for FakeBatchTx {
    fn records(&self) -> &[OutboxRecord] {
        &self.records
    }

    async fn mark_published(
        &mut self,
        id: i64,
        published_at: DateTime<Utc>,
    ) -> Result<(), DomainError> {
        self.updates
            .push((id, FakeOutboxOutcome::Published(published_at)));
        Ok(())
    }

    async fn mark_failed(
        &mut self,
        id: i64,
        last_error: &str,
        next_attempt_at: DateTime<Utc>,
    ) -> Result<(), DomainError> {
        self.updates.push((
            id,
            FakeOutboxOutcome::Failed(last_error.to_string(), next_attempt_at),
        ));
        Ok(())
    }

    async fn commit(self: Box<Self>) -> Result<(), DomainError> {
        let mut rows = self.rows.lock().unwrap();
        for (id, outcome) in self.updates {
            if let Some(row) = rows.iter_mut().find(|r| r.rec.id == id) {
                match outcome {
                    FakeOutboxOutcome::Published(ts) => {
                        row.published_at = Some(ts);
                        row.last_error = None;
                    }
                    FakeOutboxOutcome::Failed(err, next) => {
                        row.rec.attempts += 1;
                        row.last_error = Some(err);
                        row.next_attempt_at = next;
                    }
                }
            }
        }
        Ok(())
    }
}

#[async_trait]
impl OutboxStore for FakeStore {
    async fn claim_pending(
        &self,
        now: DateTime<Utc>,
        limit: i64,
    ) -> Result<Option<Box<dyn OutboxBatchTx>>, DomainError> {
        if self.fail_claim {
            return Err(DomainError::Internal("db error".to_string()));
        }
        let rows = self.rows.lock().unwrap();
        let ready: Vec<OutboxRecord> = rows
            .iter()
            .filter(|r| r.published_at.is_none() && r.next_attempt_at <= now)
            .take(limit as usize)
            .map(|r| r.rec.clone())
            .collect();
        if ready.is_empty() {
            return Ok(None);
        }
        Ok(Some(Box::new(FakeBatchTx {
            rows: Arc::clone(&self.rows),
            records: ready,
            updates: Vec::new(),
        })))
    }
}

struct FakePublisher {
    fail_ids: Mutex<HashSet<Uuid>>,
    delay: Duration,
    published: Mutex<Vec<Uuid>>,
}

#[async_trait]
impl RawEventPublisher for FakePublisher {
    async fn publish_raw(
        &self,
        _subject: &str,
        event_id: Uuid,
        _correlation_id: &str,
        _payload: Vec<u8>,
    ) -> Result<(), DomainError> {
        if !self.delay.is_zero() {
            tokio::time::sleep(self.delay).await;
        }
        if self.fail_ids.lock().unwrap().contains(&event_id) {
            return Err(DomainError::Unavailable("nats unreachable".to_string()));
        }
        self.published.lock().unwrap().push(event_id);
        Ok(())
    }
}

fn make_row(id: i64, event_id: Uuid, due: DateTime<Utc>) -> FakeRow {
    FakeRow {
        rec: OutboxRecord {
            id,
            event_id,
            subject: SUBJECT_RELEASED.to_string(),
            correlation_id: format!("corr-{id}"),
            payload: vec![id as u8],
            traceparent: String::new(),
            tracestate: String::new(),
            attempts: 0,
        },
        published_at: None,
        last_error: None,
        next_attempt_at: due,
    }
}

#[test]
fn backoff_is_exponential_and_capped() {
    let base = Duration::from_secs(1);
    let max = Duration::from_secs(30);
    assert_eq!(backoff_duration(-5, base, max), Duration::from_secs(1));
    assert_eq!(backoff_duration(0, base, max), Duration::from_secs(1));
    assert_eq!(backoff_duration(1, base, max), Duration::from_secs(2));
    assert_eq!(backoff_duration(2, base, max), Duration::from_secs(4));
    assert_eq!(backoff_duration(3, base, max), Duration::from_secs(8));
    assert_eq!(backoff_duration(4, base, max), Duration::from_secs(16));
    assert_eq!(backoff_duration(5, base, max), Duration::from_secs(30));
    assert_eq!(backoff_duration(20, base, max), Duration::from_secs(30));
}

#[test]
fn outbox_relay_config_converts_from_app_outbox_config() {
    let cfg = OutboxConfig {
        poll_interval: Duration::from_millis(400),
        batch_size: 25,
        publish_timeout: Duration::from_secs(3),
        base_backoff: Duration::from_secs(2),
        max_backoff: Duration::from_secs(45),
    };
    let relay_cfg = OutboxRelayConfig::from(&cfg);
    assert_eq!(relay_cfg.poll_interval, Duration::from_millis(400));
    assert_eq!(relay_cfg.batch_size, 25);
    assert_eq!(relay_cfg.publish_timeout, Duration::from_secs(3));
    assert_eq!(relay_cfg.base_backoff, Duration::from_secs(2));
    assert_eq!(relay_cfg.max_backoff, Duration::from_secs(45));
}

#[tokio::test]
async fn relay_publishes_and_retries_failed_events_after_backoff() {
    let base_time = DateTime::parse_from_rfc3339("2026-12-30T18:00:00Z")
        .unwrap()
        .with_timezone(&Utc);
    let clock = MutableClock::new(base_time);
    let ev1 = Uuid::now_v7();
    let ev2 = Uuid::now_v7();

    let rows = Arc::new(Mutex::new(vec![
        make_row(1, ev1, base_time),
        make_row(2, ev2, base_time),
    ]));
    let store = Arc::new(FakeStore {
        rows: Arc::clone(&rows),
        fail_claim: false,
    });
    let publisher = Arc::new(FakePublisher {
        fail_ids: Mutex::new(HashSet::from([ev2])),
        delay: Duration::ZERO,
        published: Mutex::new(Vec::new()),
    });

    let relay = OutboxRelay::with_store(
        store,
        publisher.clone(),
        Arc::new(Notify::new()),
        OutboxRelayConfig::default(),
    )
    .with_clock(Arc::new(clock.clone()));

    assert_eq!(relay.process_batch().await.unwrap(), 2);
    {
        let guard = rows.lock().unwrap();
        assert!(guard[0].published_at.is_some());
        assert!(guard[1].published_at.is_none());
        assert_eq!(guard[1].rec.attempts, 1);
        assert_eq!(
            guard[1].next_attempt_at,
            base_time + chrono::Duration::seconds(1)
        );
    }

    assert_eq!(relay.process_batch().await.unwrap(), 0);

    clock.set(base_time + chrono::Duration::seconds(2));
    publisher.fail_ids.lock().unwrap().remove(&ev2);
    assert_eq!(relay.process_batch().await.unwrap(), 1);
    assert!(rows.lock().unwrap()[1].published_at.is_some());
    assert_eq!(publisher.published.lock().unwrap().as_slice(), &[ev1, ev2]);
}

#[tokio::test]
async fn relay_short_circuits_remaining_batch_on_error_and_timeout() {
    let now = Utc::now();
    let (ev1, ev2, ev3) = (Uuid::now_v7(), Uuid::now_v7(), Uuid::now_v7());
    let rows = Arc::new(Mutex::new(vec![
        make_row(1, ev1, now - chrono::Duration::seconds(1)),
        make_row(2, ev2, now - chrono::Duration::seconds(1)),
        make_row(3, ev3, now - chrono::Duration::seconds(1)),
    ]));

    let publisher = Arc::new(FakePublisher {
        fail_ids: Mutex::new(HashSet::from([ev1])),
        delay: Duration::ZERO,
        published: Mutex::new(Vec::new()),
    });
    let relay = OutboxRelay::with_store(
        Arc::new(FakeStore {
            rows: Arc::clone(&rows),
            fail_claim: false,
        }),
        publisher.clone(),
        Arc::new(Notify::new()),
        OutboxRelayConfig::default(),
    );

    assert_eq!(relay.process_batch().await.unwrap(), 1);
    assert!(publisher.published.lock().unwrap().is_empty());
    {
        let guard = rows.lock().unwrap();
        assert_eq!(guard[0].rec.attempts, 1);
        assert!(guard[0].last_error.is_some());
        assert_eq!(guard[1].rec.attempts, 0);
        assert_eq!(guard[2].rec.attempts, 0);
    }

    // Timeout on the next attempt short-circuits ev3 as well
    let slow_publisher = Arc::new(FakePublisher {
        fail_ids: Mutex::new(HashSet::new()),
        delay: Duration::from_millis(80),
        published: Mutex::new(Vec::new()),
    });
    let timeout_relay = OutboxRelay::with_store(
        Arc::new(FakeStore {
            rows: Arc::clone(&rows),
            fail_claim: false,
        }),
        slow_publisher,
        Arc::new(Notify::new()),
        OutboxRelayConfig {
            publish_timeout: Duration::from_millis(15),
            ..OutboxRelayConfig::default()
        },
    );

    assert_eq!(timeout_relay.process_batch().await.unwrap(), 1);
    let guard = rows.lock().unwrap();
    assert_eq!(guard[1].rec.attempts, 1);
    assert!(guard[1]
        .last_error
        .as_deref()
        .unwrap()
        .contains("publish timeout"));
    assert_eq!(guard[2].rec.attempts, 0);
}

struct ShutdownTriggerPublisher {
    shutdown_tx: watch::Sender<bool>,
    published: Mutex<Vec<Uuid>>,
}

#[async_trait]
impl RawEventPublisher for ShutdownTriggerPublisher {
    async fn publish_raw(
        &self,
        _subject: &str,
        event_id: Uuid,
        _correlation_id: &str,
        _payload: Vec<u8>,
    ) -> Result<(), DomainError> {
        self.published.lock().unwrap().push(event_id);
        let _ = self.shutdown_tx.send(true);
        Ok(())
    }
}

#[tokio::test]
async fn relay_stops_mid_batch_on_shutdown_and_commits_processed_records() {
    let now = Utc::now();
    let (ev1, ev2, ev3) = (Uuid::now_v7(), Uuid::now_v7(), Uuid::now_v7());
    let rows = Arc::new(Mutex::new(vec![
        make_row(1, ev1, now - chrono::Duration::seconds(1)),
        make_row(2, ev2, now - chrono::Duration::seconds(1)),
        make_row(3, ev3, now - chrono::Duration::seconds(1)),
    ]));

    let (shutdown_tx, shutdown_rx) = watch::channel(false);
    let publisher = Arc::new(ShutdownTriggerPublisher {
        shutdown_tx,
        published: Mutex::new(Vec::new()),
    });
    let relay = OutboxRelay::with_store(
        Arc::new(FakeStore {
            rows: Arc::clone(&rows),
            fail_claim: false,
        }),
        publisher.clone(),
        Arc::new(Notify::new()),
        OutboxRelayConfig::default(),
    );

    let processed = relay
        .process_batch_with_shutdown(&shutdown_rx)
        .await
        .unwrap();
    assert_eq!(processed, 1);
    assert_eq!(publisher.published.lock().unwrap().as_slice(), &[ev1]);

    let guard = rows.lock().unwrap();
    assert!(guard[0].published_at.is_some());
    assert!(guard[1].published_at.is_none());
    assert_eq!(guard[1].rec.attempts, 0);
    assert!(guard[2].published_at.is_none());
    assert_eq!(guard[2].rec.attempts, 0);
}

#[tokio::test]
async fn relay_run_handles_notify_drain_poll_errors_and_shutdown() {
    let now = Utc::now();
    let rows = Arc::new(Mutex::new(Vec::new()));
    let publisher = Arc::new(FakePublisher {
        fail_ids: Mutex::new(HashSet::new()),
        delay: Duration::ZERO,
        published: Mutex::new(Vec::new()),
    });
    let notify = Arc::new(Notify::new());
    let relay = OutboxRelay::with_store(
        Arc::new(FakeStore {
            rows: Arc::clone(&rows),
            fail_claim: false,
        }),
        publisher.clone(),
        notify.clone(),
        OutboxRelayConfig {
            poll_interval: Duration::from_millis(25),
            batch_size: 1,
            ..OutboxRelayConfig::default()
        },
    );

    let (shutdown_tx, shutdown_rx) = watch::channel(false);
    let handle = tokio::spawn(relay.run(shutdown_rx));

    // Enqueue 2 rows so drain loops across batch_size == 1 after notify wakeup
    let ev1 = Uuid::now_v7();
    let ev2 = Uuid::now_v7();
    {
        let mut guard = rows.lock().unwrap();
        guard.push(make_row(1, ev1, now - chrono::Duration::seconds(1)));
        guard.push(make_row(2, ev2, now - chrono::Duration::seconds(1)));
    }
    notify.notify_one();

    tokio::time::sleep(Duration::from_millis(60)).await;
    assert_eq!(publisher.published.lock().unwrap().as_slice(), &[ev1, ev2]);

    shutdown_tx.send(true).unwrap();
    handle.await.unwrap();

    // Pre-signaled shutdown exits immediately without polling
    let (_tx_pre, rx_pre) = watch::channel(true);
    let pre_relay = OutboxRelay::with_store(
        Arc::new(FakeStore {
            rows: Arc::new(Mutex::new(Vec::new())),
            fail_claim: true,
        }),
        publisher.clone(),
        Arc::new(Notify::new()),
        OutboxRelayConfig::default(),
    );
    pre_relay.run(rx_pre).await;

    // Store claim error is logged and does not panic the loop
    let err_relay = OutboxRelay::with_store(
        Arc::new(FakeStore {
            rows: Arc::new(Mutex::new(Vec::new())),
            fail_claim: true,
        }),
        publisher,
        Arc::new(Notify::new()),
        OutboxRelayConfig {
            poll_interval: Duration::from_millis(15),
            ..OutboxRelayConfig::default()
        },
    );
    let (tx2, rx2) = watch::channel(false);
    let handle2 = tokio::spawn(err_relay.run(rx2));
    tokio::time::sleep(Duration::from_millis(35)).await;
    tx2.send(true).unwrap();
    handle2.await.unwrap();
}

struct TraceCapturingPublisher {
    captured_traceparent: Mutex<Option<String>>,
    captured_tracestate: Mutex<Option<String>>,
}

#[async_trait]
impl RawEventPublisher for TraceCapturingPublisher {
    async fn publish_raw(
        &self,
        _subject: &str,
        _event_id: Uuid,
        _correlation_id: &str,
        _payload: Vec<u8>,
    ) -> Result<(), DomainError> {
        let carrier = capture_current_trace_context();
        *self.captured_traceparent.lock().unwrap() = Some(carrier.traceparent);
        *self.captured_tracestate.lock().unwrap() = Some(carrier.tracestate);
        Ok(())
    }
}

#[tokio::test]
async fn relay_reconstructs_parent_context_and_emits_producer_span() {
    init_propagator();
    let exporter = InMemorySpanExporter::default();
    let provider = SdkTracerProvider::builder()
        .with_simple_exporter(exporter.clone())
        .build();
    let subscriber = Registry::default()
        .with(tracing_opentelemetry::layer().with_tracer(provider.tracer("outbox-relay-test")))
        .with(tracing_subscriber::fmt::layer().with_writer(std::io::sink));

    let trace_hex = "0af7651916cd43dd8448eb211c80319c";
    let parent_span_hex = "b7ad6b7169203331";
    let ev = Uuid::now_v7();
    let rows = Arc::new(Mutex::new(vec![FakeRow {
        rec: OutboxRecord {
            id: 42,
            event_id: ev,
            subject: SUBJECT_RELEASED.to_string(),
            correlation_id: "corr-outbox-42".to_string(),
            payload: vec![1, 2, 3],
            traceparent: format!("00-{trace_hex}-{parent_span_hex}-01"),
            tracestate: "forge=materials".to_string(),
            attempts: 0,
        },
        published_at: None,
        last_error: None,
        next_attempt_at: Utc::now() - chrono::Duration::seconds(1),
    }]));

    let publisher = Arc::new(TraceCapturingPublisher {
        captured_traceparent: Mutex::new(None),
        captured_tracestate: Mutex::new(None),
    });

    let relay = OutboxRelay::with_store(
        Arc::new(FakeStore {
            rows,
            fail_claim: false,
        }),
        publisher.clone(),
        Arc::new(Notify::new()),
        OutboxRelayConfig::default(),
    );

    let count = relay
        .process_batch()
        .with_subscriber(subscriber)
        .await
        .unwrap();
    assert_eq!(count, 1);

    let spans = exporter.get_finished_spans().unwrap();
    assert_eq!(spans.len(), 1);
    let span = &spans[0];
    assert_eq!(span.name.as_ref(), "forge.materials.v1.released publish");
    assert_eq!(span.span_kind, SpanKind::Producer);
    assert_eq!(span.span_context.trace_id().to_string(), trace_hex);
    assert_eq!(span.parent_span_id.to_string(), parent_span_hex);

    let has_attr = |key: &str, expected: &str| {
        span.attributes
            .iter()
            .any(|kv| kv.key.as_str() == key && kv.value.as_str() == expected)
    };
    assert!(has_attr("messaging.system", "nats"));
    assert!(has_attr("messaging.destination.name", SUBJECT_RELEASED));
    assert!(has_attr("messaging.message.id", &ev.to_string()));
    assert!(has_attr("forge.correlation_id", "corr-outbox-42"));

    let pub_tp = publisher
        .captured_traceparent
        .lock()
        .unwrap()
        .clone()
        .expect("producer traceparent");
    assert_eq!(
        pub_tp,
        format!("00-{trace_hex}-{}-01", span.span_context.span_id())
    );
    assert_eq!(
        publisher.captured_tracestate.lock().unwrap().as_deref(),
        Some("forge=materials")
    );

    // Verify publish error marks PRODUCER span with Error status
    let err_exporter = InMemorySpanExporter::default();
    let err_provider = SdkTracerProvider::builder()
        .with_simple_exporter(err_exporter.clone())
        .build();
    let err_sub = Registry::default()
        .with(tracing_opentelemetry::layer().with_tracer(err_provider.tracer("outbox-err-test")))
        .with(tracing_subscriber::fmt::layer().with_writer(std::io::sink));

    let ev_fail = Uuid::now_v7();
    let ev_timeout = Uuid::now_v7();
    let err_rows = Arc::new(Mutex::new(vec![
        make_row(50, ev_fail, Utc::now() - chrono::Duration::seconds(1)),
        make_row(51, ev_timeout, Utc::now() - chrono::Duration::seconds(1)),
    ]));
    let err_relay = OutboxRelay::with_store(
        Arc::new(FakeStore {
            rows: Arc::clone(&err_rows),
            fail_claim: false,
        }),
        Arc::new(FakePublisher {
            fail_ids: Mutex::new(HashSet::from([ev_fail])),
            delay: Duration::ZERO,
            published: Mutex::new(Vec::new()),
        }),
        Arc::new(Notify::new()),
        OutboxRelayConfig::default(),
    );
    let timeout_relay = OutboxRelay::with_store(
        Arc::new(FakeStore {
            rows: err_rows,
            fail_claim: false,
        }),
        Arc::new(FakePublisher {
            fail_ids: Mutex::new(HashSet::new()),
            delay: Duration::from_millis(50),
            published: Mutex::new(Vec::new()),
        }),
        Arc::new(Notify::new()),
        OutboxRelayConfig {
            publish_timeout: Duration::from_millis(15),
            ..OutboxRelayConfig::default()
        },
    );
    let (err_count, timeout_count) = async {
        let e = err_relay.process_batch().await.unwrap();
        let t = timeout_relay.process_batch().await.unwrap();
        (e, t)
    }
    .with_subscriber(err_sub)
    .await;
    assert_eq!(err_count, 1);
    assert_eq!(timeout_count, 1);
    let err_spans = err_exporter.get_finished_spans().unwrap();
    assert_eq!(err_spans.len(), 2);
    assert!(matches!(err_spans[0].status, Status::Error { .. }));
    assert!(matches!(err_spans[1].status, Status::Error { .. }));

    // Exercise OutboxRelay::new lazy-pool constructor wiring
    let lazy_pool = PgPoolOptions::new()
        .connect_lazy("postgres://materials_user:pw@127.0.0.1:5432/rivendell_forge")
        .expect("lazy pool");
    let _relay_from_pool = OutboxRelay::new(
        lazy_pool,
        publisher,
        Arc::new(Notify::new()),
        OutboxRelayConfig::default(),
    );

    let _ = err_provider.shutdown();
    let _ = provider.shutdown();
}

struct FakeExpirer {
    results: Mutex<VecDeque<Result<usize, DomainError>>>,
    seen_limits: Mutex<Vec<i64>>,
    calls: AtomicUsize,
    shutdown_on_call: Option<(usize, watch::Sender<bool>)>,
}

#[async_trait]
impl OverdueReservationExpirer for FakeExpirer {
    async fn expire_overdue(&self, batch_limit: i64) -> Result<usize, DomainError> {
        let call_num = self.calls.fetch_add(1, Ordering::SeqCst) + 1;
        self.seen_limits.lock().unwrap().push(batch_limit);
        if let Some((trigger, ref tx)) = self.shutdown_on_call {
            if call_num == trigger {
                let _ = tx.send(true);
            }
        }
        self.results.lock().unwrap().pop_front().unwrap_or(Ok(0))
    }
}

#[tokio::test]
async fn sweeper_drains_multiple_batches_and_stops_on_partial_batch() {
    let expirer = Arc::new(FakeExpirer {
        results: Mutex::new(VecDeque::from([Ok(2), Ok(2), Ok(1), Ok(99)])),
        seen_limits: Mutex::new(Vec::new()),
        calls: AtomicUsize::new(0),
        shutdown_on_call: None,
    });
    let sweeper = ReservationSweeper::new(
        expirer.clone(),
        ReservationSweeperConfig {
            interval: Duration::from_secs(5),
            batch_limit: 2,
        },
    );

    let (_tx, rx) = watch::channel(false);
    let total = sweeper.sweep_once(&rx).await;
    assert_eq!(total, 5);
    assert_eq!(expirer.calls.load(Ordering::SeqCst), 3);
    assert_eq!(expirer.seen_limits.lock().unwrap().as_slice(), &[2, 2, 2]);
}

#[tokio::test]
async fn sweeper_stops_draining_mid_loop_when_shutdown_signaled() {
    let (tx, rx) = watch::channel(false);
    let expirer = Arc::new(FakeExpirer {
        results: Mutex::new(VecDeque::from([Ok(2), Ok(2), Ok(2)])),
        seen_limits: Mutex::new(Vec::new()),
        calls: AtomicUsize::new(0),
        shutdown_on_call: Some((1, tx)),
    });
    let sweeper = ReservationSweeper::new(
        expirer.clone(),
        ReservationSweeperConfig {
            interval: Duration::from_secs(5),
            batch_limit: 2,
        },
    );

    let total = sweeper.sweep_once(&rx).await;
    assert_eq!(total, 2);
    assert_eq!(expirer.calls.load(Ordering::SeqCst), 1);
}

#[tokio::test]
async fn sweeper_handles_errors_and_clamps_non_positive_batch_limit() {
    let expirer = Arc::new(FakeExpirer {
        results: Mutex::new(VecDeque::from([Err(DomainError::Internal(
            "db timeout".to_string(),
        ))])),
        seen_limits: Mutex::new(Vec::new()),
        calls: AtomicUsize::new(0),
        shutdown_on_call: None,
    });
    let sweeper = ReservationSweeper::new(
        expirer.clone(),
        ReservationSweeperConfig {
            interval: Duration::from_millis(20),
            batch_limit: 0,
        },
    );

    let (_tx, rx) = watch::channel(false);
    assert_eq!(sweeper.sweep_once(&rx).await, 0);
    assert_eq!(expirer.seen_limits.lock().unwrap().as_slice(), &[1]);
}

#[tokio::test]
async fn sweeper_run_ticks_and_shuts_down_gracefully() {
    assert_eq!(
        ReservationSweeperConfig::default().batch_limit,
        DEFAULT_SWEEP_BATCH_LIMIT
    );

    let expirer = Arc::new(FakeExpirer {
        results: Mutex::new(VecDeque::from([Ok(1), Ok(0), Ok(0)])),
        seen_limits: Mutex::new(Vec::new()),
        calls: AtomicUsize::new(0),
        shutdown_on_call: None,
    });
    let sweeper = ReservationSweeper::new(
        expirer.clone(),
        ReservationSweeperConfig {
            interval: Duration::from_millis(15),
            batch_limit: 10,
        },
    );

    let (tx, rx) = watch::channel(false);
    let handle = tokio::spawn(sweeper.run(rx));
    tokio::time::sleep(Duration::from_millis(45)).await;
    tx.send(true).unwrap();
    handle.await.unwrap();
    assert!(expirer.calls.load(Ordering::SeqCst) >= 2);

    // Pre-signaled shutdown exits immediately without calling expirer
    let pre_expirer = Arc::new(FakeExpirer {
        results: Mutex::new(VecDeque::new()),
        seen_limits: Mutex::new(Vec::new()),
        calls: AtomicUsize::new(0),
        shutdown_on_call: None,
    });
    let pre_sweeper =
        ReservationSweeper::new(pre_expirer.clone(), ReservationSweeperConfig::default());
    let (_tx_pre, rx_pre) = watch::channel(true);
    pre_sweeper.run(rx_pre).await;
    assert_eq!(pre_expirer.calls.load(Ordering::SeqCst), 0);
}

#[tokio::test]
async fn materials_service_implements_overdue_reservation_expirer() {
    let store = FakeAppStore::new();
    let clock = FixedClock::new(
        DateTime::parse_from_rfc3339("2026-12-30T20:00:00Z")
            .unwrap()
            .with_timezone(&Utc),
    );
    let service = MaterialsService::with_clock(
        Arc::new(store.clone()),
        Arc::new(store),
        Arc::new(clock.clone()),
        0,
    );
    let steward = Claims {
        identity_id: Uuid::now_v7(),
        email: "elrond@rivendell.forge".to_string(),
        roles: vec![Role::Steward],
    };

    let mat = service
        .create_material(
            &steward,
            crate::app::CreateMaterialInput {
                code: "mithril_ingot".to_string(),
                name: "Mithril Ingot".to_string(),
                category: crate::domain::model::MaterialCategory::Metal,
                unit: crate::domain::model::MaterialUnit::Ingot,
                rarity: crate::domain::model::MaterialRarity::Legendary,
                initial_qty: 10,
                low_stock_threshold: 2,
                notes: String::new(),
            },
            "corr-create",
        )
        .await
        .unwrap();

    service
        .reserve_materials(
            &steward,
            crate::app::ReserveMaterialsInput {
                reservation_key: "commission:exp-1".to_string(),
                commission_id: "comm-exp-1".to_string(),
                items: vec![ReservationItem {
                    material_id: mat.id,
                    quantity: 4,
                }],
                ttl_seconds: Some(10),
                reason: "ttl test".to_string(),
            },
            "corr-res",
        )
        .await
        .unwrap();

    clock.advance_secs(15);

    let expirer: Arc<dyn OverdueReservationExpirer> = Arc::new(service.clone());
    let expired = expirer.expire_overdue(50).await.unwrap();
    assert_eq!(expired, 1);

    let refreshed = service.get_material(&steward, mat.id).await.unwrap();
    assert_eq!(refreshed.available_qty, 10);
    assert_eq!(refreshed.reserved_qty, 0);
}
