use std::borrow::Cow;
use std::error::Error;
use std::fmt;
use std::sync::{Arc, Once};

use chrono::{DateTime, Utc};
use opentelemetry::global;
use opentelemetry::trace::TracerProvider as _;
use opentelemetry_sdk::propagation::TraceContextPropagator;
use opentelemetry_sdk::trace::{InMemorySpanExporter, SdkTracerProvider};
use prost::Message;
use sqlx::error::{DatabaseError, ErrorKind};
use sqlx::postgres::PgPoolOptions;
use sqlx::{Postgres, QueryBuilder};
use tokio::sync::Notify;
use tracing_subscriber::layer::SubscriberExt;
use tracing_subscriber::Registry;
use uuid::Uuid;

use crate::adapter::readiness::PostgresReadinessProbe;
use crate::domain::errors::DomainError;
use crate::domain::events::{EventMeta, OutboundMaterialEvent, SUBJECT_LOW_STOCK_DETECTED};
use crate::domain::model::{
    ListMaterialsFilter, ListReservationsFilter, MaterialCategory, MaterialRarity, MaterialUnit,
    MovementType, ReservationStatus,
};
use crate::gen::forge::materials::v1 as pb;

use super::mapping::{
    hydrate_reservations, is_unique_violation, push_materials_filters, push_reservations_filters,
    MaterialRow, ReservationItemRow, ReservationRow, StockMovementRow, PG_UNIQUE_VIOLATION,
};
use super::outbox_repo::{build_outbox_insert_params, PostgresOutboxStore};
use super::unit_of_work::{PostgresMaterialsReader, PostgresUnitOfWork};

fn init_propagator() {
    static INIT: Once = Once::new();
    INIT.call_once(|| {
        global::set_text_map_propagator(TraceContextPropagator::new());
    });
}

fn fixed_time() -> DateTime<Utc> {
    DateTime::parse_from_rfc3339("2026-12-30T21:00:00Z")
        .unwrap()
        .with_timezone(&Utc)
}

#[derive(Debug)]
struct FakeDbError {
    code: Option<String>,
}

impl fmt::Display for FakeDbError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "fake db error {:?}", self.code)
    }
}

impl Error for FakeDbError {}

impl DatabaseError for FakeDbError {
    fn message(&self) -> &str {
        "fake error"
    }

    fn code(&self) -> Option<Cow<'_, str>> {
        self.code.as_deref().map(Cow::Borrowed)
    }

    fn as_error(&self) -> &(dyn Error + Send + Sync + 'static) {
        self
    }

    fn as_error_mut(&mut self) -> &mut (dyn Error + Send + Sync + 'static) {
        self
    }

    fn into_error(self: Box<Self>) -> Box<dyn Error + Send + Sync + 'static> {
        self
    }

    fn kind(&self) -> ErrorKind {
        ErrorKind::UniqueViolation
    }
}

#[test]
fn unique_violation_classifier_matches_only_sqlstate_23505() {
    let dup = sqlx::Error::Database(Box::new(FakeDbError {
        code: Some(PG_UNIQUE_VIOLATION.to_string()),
    }));
    assert!(is_unique_violation(&dup));

    let fk = sqlx::Error::Database(Box::new(FakeDbError {
        code: Some("23503".to_string()),
    }));
    assert!(!is_unique_violation(&fk));

    let no_code = sqlx::Error::Database(Box::new(FakeDbError { code: None }));
    assert!(!is_unique_violation(&no_code));

    assert!(!is_unique_violation(&sqlx::Error::RowNotFound));
}

#[test]
fn material_row_decodes_valid_and_rejects_corrupt_enums() {
    let ts = fixed_time();
    let id = Uuid::now_v7();
    let valid = MaterialRow {
        id,
        code: "star_iron_bar".to_string(),
        name: "Star-Iron Bar".to_string(),
        category: "metal".to_string(),
        unit: "bar".to_string(),
        rarity: "rare".to_string(),
        available_qty: 30,
        reserved_qty: 4,
        low_stock_threshold: 10,
        notes: "meteoric".to_string(),
        created_at: ts,
        updated_at: ts,
    };

    let mat = valid.clone().into_domain().unwrap();
    assert_eq!(mat.id, id);
    assert_eq!(mat.category, MaterialCategory::Metal);
    assert_eq!(mat.unit, MaterialUnit::Bar);
    assert_eq!(mat.rarity, MaterialRarity::Rare);
    assert_eq!(mat.available_qty, 30);
    assert_eq!(mat.reserved_qty, 4);

    let mut bad_cat = valid.clone();
    bad_cat.category = "mithril_unknown".to_string();
    assert!(matches!(
        bad_cat.into_domain(),
        Err(DomainError::Internal(_))
    ));

    let mut bad_unit = valid.clone();
    bad_unit.unit = "barrel".to_string();
    assert!(matches!(
        bad_unit.into_domain(),
        Err(DomainError::Internal(_))
    ));

    let mut bad_rarity = valid;
    bad_rarity.rarity = "mythic".to_string();
    assert!(matches!(
        bad_rarity.into_domain(),
        Err(DomainError::Internal(_))
    ));
}

#[test]
fn stock_movement_row_decodes_valid_and_rejects_corrupt_type() {
    let ts = fixed_time();
    let mat_id = Uuid::now_v7();
    let res_id = Uuid::now_v7();
    let actor_id = Uuid::now_v7();

    let valid = StockMovementRow {
        id: 42,
        material_id: mat_id,
        movement_type: "expire".to_string(),
        delta_available: 5,
        delta_reserved: -5,
        reservation_id: Some(res_id),
        actor_id: Some(actor_id),
        reason: "reservation_expired".to_string(),
        created_at: ts,
    };

    let mv = valid.clone().into_domain().unwrap();
    assert_eq!(mv.id, 42);
    assert_eq!(mv.movement_type, MovementType::Expire);
    assert_eq!(mv.delta_available, 5);
    assert_eq!(mv.delta_reserved, -5);
    assert_eq!(mv.reservation_id, Some(res_id));
    assert_eq!(mv.actor_id, Some(actor_id));

    let mut bad = valid;
    bad.movement_type = "teleport".to_string();
    assert!(matches!(bad.into_domain(), Err(DomainError::Internal(_))));
}

#[test]
fn hydrate_reservations_groups_items_and_rejects_corrupt_status() {
    let ts = fixed_time();
    let r1 = Uuid::now_v7();
    let r2 = Uuid::now_v7();
    let m1 = Uuid::now_v7();
    let m2 = Uuid::now_v7();

    let rows = vec![
        ReservationRow {
            id: r1,
            reservation_key: "k1".to_string(),
            commission_id: "c1".to_string(),
            status: "reserved".to_string(),
            expires_at: Some(ts),
            reason: "blade".to_string(),
            created_by: None,
            created_at: ts,
            updated_at: ts,
            resolved_at: None,
        },
        ReservationRow {
            id: r2,
            reservation_key: "k2".to_string(),
            commission_id: "c2".to_string(),
            status: "expired".to_string(),
            expires_at: None,
            reason: "reservation_expired".to_string(),
            created_by: None,
            created_at: ts,
            updated_at: ts,
            resolved_at: Some(ts),
        },
    ];

    let items = vec![
        ReservationItemRow {
            reservation_id: r1,
            material_id: m1,
            quantity: 2,
        },
        ReservationItemRow {
            reservation_id: r1,
            material_id: m2,
            quantity: 7,
        },
    ];

    let hydrated = hydrate_reservations(rows, items).unwrap();
    assert_eq!(hydrated.len(), 2);
    assert_eq!(hydrated[0].status, ReservationStatus::Reserved);
    assert_eq!(hydrated[0].items.len(), 2);
    assert_eq!(hydrated[0].items[0].material_id, m1);
    assert_eq!(hydrated[0].items[1].quantity, 7);
    assert_eq!(hydrated[1].status, ReservationStatus::Expired);
    assert!(hydrated[1].items.is_empty());

    let corrupt = ReservationRow {
        id: r1,
        reservation_key: "k-bad".to_string(),
        commission_id: "c-bad".to_string(),
        status: "unknown_status".to_string(),
        expires_at: None,
        reason: String::new(),
        created_by: None,
        created_at: ts,
        updated_at: ts,
        resolved_at: None,
    };
    assert!(matches!(
        hydrate_reservations(vec![corrupt], vec![]),
        Err(DomainError::Internal(_))
    ));
}

#[test]
fn push_materials_filters_generates_expected_sql() {
    let mut empty_qb: QueryBuilder<'_, Postgres> = QueryBuilder::new("SELECT * FROM materials");
    let empty_filter = ListMaterialsFilter::default();
    push_materials_filters(&mut empty_qb, &empty_filter);
    assert_eq!(empty_qb.sql(), "SELECT * FROM materials");

    let mut full_qb: QueryBuilder<'_, Postgres> = QueryBuilder::new("SELECT * FROM materials");
    let full_filter = ListMaterialsFilter {
        category: Some(MaterialCategory::Gem),
        rarity: Some(MaterialRarity::Legendary),
        low_stock_only: Some(true),
        limit: 20,
        offset: 0,
    };
    push_materials_filters(&mut full_qb, &full_filter);
    assert_eq!(
        full_qb.sql(),
        "SELECT * FROM materials WHERE category = $1 AND rarity = $2 AND available_qty <= low_stock_threshold"
    );

    let mut healthy_qb: QueryBuilder<'_, Postgres> = QueryBuilder::new("SELECT * FROM materials");
    let healthy_filter = ListMaterialsFilter {
        low_stock_only: Some(false),
        ..ListMaterialsFilter::default()
    };
    push_materials_filters(&mut healthy_qb, &healthy_filter);
    assert_eq!(
        healthy_qb.sql(),
        "SELECT * FROM materials WHERE available_qty > low_stock_threshold"
    );
}

#[test]
fn push_reservations_filters_generates_expected_sql() {
    let mut empty_qb: QueryBuilder<'_, Postgres> = QueryBuilder::new("SELECT * FROM reservations");
    let empty_filter = ListReservationsFilter {
        status: None,
        commission_id: Some(String::new()),
        limit: 50,
        offset: 0,
    };
    push_reservations_filters(&mut empty_qb, &empty_filter);
    assert_eq!(empty_qb.sql(), "SELECT * FROM reservations");

    let mut full_qb: QueryBuilder<'_, Postgres> = QueryBuilder::new("SELECT * FROM reservations");
    let full_filter = ListReservationsFilter {
        status: Some(ReservationStatus::Reserved),
        commission_id: Some("comm-99".to_string()),
        limit: 25,
        offset: 5,
    };
    push_reservations_filters(&mut full_qb, &full_filter);
    assert_eq!(
        full_qb.sql(),
        "SELECT * FROM reservations WHERE status = $1 AND commission_id = $2"
    );
}

#[test]
fn build_outbox_insert_params_encodes_event_and_captures_trace_context() {
    init_propagator();
    let exporter = InMemorySpanExporter::default();
    let provider = SdkTracerProvider::builder()
        .with_simple_exporter(exporter)
        .build();
    let subscriber = Registry::default()
        .with(tracing_opentelemetry::layer().with_tracer(provider.tracer("outbox-insert-test")));

    let mat_id = Uuid::now_v7();
    let ts = fixed_time();
    let event = OutboundMaterialEvent::LowStockDetected {
        meta: EventMeta::new(ts, "corr-low"),
        material_id: mat_id,
        code: "mithril_ingot".to_string(),
        name: "Mithril Ingot".to_string(),
        available_quantity: 2,
        low_stock_threshold: 5,
    };

    let params = tracing::subscriber::with_default(subscriber, || {
        let span = tracing::info_span!("reserve_materials");
        let _guard = span.enter();
        build_outbox_insert_params(&event)
    });

    assert_eq!(params.event_id, event.meta().event_id);
    assert_eq!(params.subject, SUBJECT_LOW_STOCK_DETECTED);
    assert_eq!(params.correlation_id, "corr-low");
    assert_eq!(params.occurred_at, ts);
    assert!(params.traceparent.starts_with("00-"));

    let decoded = pb::LowStockDetected::decode(params.payload.as_slice()).unwrap();
    assert_eq!(decoded.material_id, mat_id.to_string());
    assert_eq!(decoded.available_quantity, 2);

    let _ = provider.shutdown();
}

#[tokio::test]
async fn lazy_pool_constructors_wire_without_live_database() {
    let pool = PgPoolOptions::new()
        .connect_lazy("postgres://materials_user:pw@127.0.0.1:5432/rivendell_forge")
        .expect("lazy pool");

    let _reader = PostgresMaterialsReader::new(pool.clone());
    let _uow = PostgresUnitOfWork::new(pool.clone());
    let _uow_notify = PostgresUnitOfWork::with_outbox_notify(pool.clone(), Arc::new(Notify::new()));
    let _outbox_store = PostgresOutboxStore::new(pool.clone());
    let _readiness = PostgresReadinessProbe::new(pool);
}
