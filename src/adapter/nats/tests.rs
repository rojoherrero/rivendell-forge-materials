use std::sync::Once;

use async_nats::header::NATS_MESSAGE_ID;
use async_nats::jetstream::stream::StorageType;
use chrono::{DateTime, Utc};
use opentelemetry::global;
use opentelemetry::trace::TracerProvider as _;
use opentelemetry_sdk::propagation::TraceContextPropagator;
use opentelemetry_sdk::trace::{InMemorySpanExporter, SdkTracerProvider};
use prost::Message;
use tracing_subscriber::layer::SubscriberExt;
use tracing_subscriber::Registry;
use uuid::Uuid;

use crate::domain::events::{
    EventMeta, OutboundMaterialEvent, EVENT_PRODUCER, SUBJECT_CONSUMED, SUBJECT_CREATED,
    SUBJECT_LOW_STOCK_DETECTED, SUBJECT_RELEASED, SUBJECT_RESERVED, SUBJECT_STOCK_ADJUSTED,
};
use crate::domain::model::{
    Material, MaterialCategory, MaterialRarity, MaterialUnit, MovementType, ReservationItem,
    ReservationStatus,
};
use crate::gen::forge::materials::v1 as pb;
use crate::observability::propagation::{TRACEPARENT_HEADER, TRACESTATE_HEADER};

use super::codec::{
    encode_material_event, to_pb_category, to_pb_rarity, to_pb_reservation_status, to_pb_unit,
};
use super::publisher::{build_publish_headers, materials_stream_config, MATERIALS_SUBJECT_FILTER};

fn init_propagator() {
    static INIT: Once = Once::new();
    INIT.call_once(|| {
        global::set_text_map_propagator(TraceContextPropagator::new());
    });
}

fn fixed_time() -> DateTime<Utc> {
    DateTime::parse_from_rfc3339("2026-12-30T20:15:30.123456Z")
        .unwrap()
        .with_timezone(&Utc)
}

fn sample_meta() -> EventMeta {
    EventMeta {
        event_id: Uuid::now_v7(),
        occurred_at: fixed_time(),
        producer: EVENT_PRODUCER.to_string(),
        correlation_id: "req-123".to_string(),
        causation_id: "cause-456".to_string(),
    }
}

#[test]
fn codec_encodes_all_six_material_events_faithfully() {
    let ts = fixed_time();
    let mat_id = Uuid::now_v7();
    let res_id = Uuid::now_v7();
    let meta = sample_meta();

    // 1. MaterialCreated
    let material = Material {
        id: mat_id,
        code: "mithril_ingot".to_string(),
        name: "Mithril Ingot".to_string(),
        category: MaterialCategory::Metal,
        unit: MaterialUnit::Ingot,
        rarity: MaterialRarity::Legendary,
        available_qty: 12,
        reserved_qty: 0,
        low_stock_threshold: 5,
        notes: "Khazad-dum".to_string(),
        created_at: ts,
        updated_at: ts,
    };
    let bytes = encode_material_event(&OutboundMaterialEvent::Created {
        meta: meta.clone(),
        material,
    });
    let created = pb::MaterialCreated::decode(bytes.as_slice()).unwrap();
    let pb_meta = created.metadata.unwrap();
    assert_eq!(pb_meta.event_id, meta.event_id.to_string());
    assert_eq!(pb_meta.event_type, SUBJECT_CREATED);
    assert_eq!(pb_meta.producer, EVENT_PRODUCER);
    assert_eq!(pb_meta.correlation_id, "req-123");
    assert_eq!(pb_meta.causation_id, "cause-456");
    assert_eq!(pb_meta.occurred_at.unwrap().seconds, ts.timestamp());
    assert_eq!(created.material_id, mat_id.to_string());
    assert_eq!(created.code, "mithril_ingot");
    assert_eq!(created.name, "Mithril Ingot");
    assert_eq!(created.category, pb::MaterialCategory::Metal as i32);
    assert_eq!(created.unit, pb::MaterialUnit::Ingot as i32);
    assert_eq!(created.rarity, pb::MaterialRarity::Legendary as i32);
    assert_eq!(created.initial_quantity, 12);
    assert_eq!(created.low_stock_threshold, 5);

    // 2. MaterialStockAdjusted
    let bytes = encode_material_event(&OutboundMaterialEvent::StockAdjusted {
        meta: meta.clone(),
        material_id: mat_id,
        code: "mithril_ingot".to_string(),
        movement_type: MovementType::Restock,
        delta_available: 10,
        available_after: 22,
        reason: "caravan delivery".to_string(),
    });
    let adjusted = pb::MaterialStockAdjusted::decode(bytes.as_slice()).unwrap();
    assert_eq!(
        adjusted.metadata.unwrap().event_type,
        SUBJECT_STOCK_ADJUSTED
    );
    assert_eq!(adjusted.material_id, mat_id.to_string());
    assert_eq!(adjusted.movement_type, "restock");
    assert_eq!(adjusted.delta_available, 10);
    assert_eq!(adjusted.available_after, 22);
    assert_eq!(adjusted.reason, "caravan delivery");

    // 3. MaterialsReserved
    let items = vec![ReservationItem {
        material_id: mat_id,
        quantity: 3,
    }];
    let bytes = encode_material_event(&OutboundMaterialEvent::Reserved {
        meta: meta.clone(),
        reservation_id: res_id,
        reservation_key: "commission:42".to_string(),
        commission_id: "comm-42".to_string(),
        items: items.clone(),
    });
    let reserved = pb::MaterialsReserved::decode(bytes.as_slice()).unwrap();
    assert_eq!(reserved.metadata.unwrap().event_type, SUBJECT_RESERVED);
    assert_eq!(reserved.reservation_id, res_id.to_string());
    assert_eq!(reserved.reservation_key, "commission:42");
    assert_eq!(reserved.commission_id, "comm-42");
    assert_eq!(reserved.items.len(), 1);
    assert_eq!(reserved.items[0].material_id, mat_id.to_string());
    assert_eq!(reserved.items[0].quantity, 3);

    // 4. MaterialsReleased (expired = true)
    let bytes = encode_material_event(&OutboundMaterialEvent::Released {
        meta: meta.clone(),
        reservation_id: res_id,
        commission_id: "comm-42".to_string(),
        items: items.clone(),
        reason: "reservation_expired".to_string(),
        expired: true,
    });
    let released = pb::MaterialsReleased::decode(bytes.as_slice()).unwrap();
    assert_eq!(released.metadata.unwrap().event_type, SUBJECT_RELEASED);
    assert_eq!(released.reservation_id, res_id.to_string());
    assert_eq!(released.commission_id, "comm-42");
    assert_eq!(released.reason, "reservation_expired");
    assert!(released.expired);
    assert_eq!(released.items.len(), 1);

    // 5. MaterialsConsumed
    let bytes = encode_material_event(&OutboundMaterialEvent::Consumed {
        meta: meta.clone(),
        reservation_id: res_id,
        commission_id: "comm-42".to_string(),
        items,
        reason: "forged".to_string(),
    });
    let consumed = pb::MaterialsConsumed::decode(bytes.as_slice()).unwrap();
    assert_eq!(consumed.metadata.unwrap().event_type, SUBJECT_CONSUMED);
    assert_eq!(consumed.reservation_id, res_id.to_string());
    assert_eq!(consumed.reason, "forged");
    assert_eq!(consumed.items.len(), 1);

    // 6. LowStockDetected
    let bytes = encode_material_event(&OutboundMaterialEvent::LowStockDetected {
        meta,
        material_id: mat_id,
        code: "noldorin_moonstone".to_string(),
        name: "Noldorin Moonstone".to_string(),
        available_quantity: 4,
        low_stock_threshold: 8,
    });
    let low = pb::LowStockDetected::decode(bytes.as_slice()).unwrap();
    assert_eq!(low.metadata.unwrap().event_type, SUBJECT_LOW_STOCK_DETECTED);
    assert_eq!(low.material_id, mat_id.to_string());
    assert_eq!(low.code, "noldorin_moonstone");
    assert_eq!(low.name, "Noldorin Moonstone");
    assert_eq!(low.available_quantity, 4);
    assert_eq!(low.low_stock_threshold, 8);
}

#[test]
fn codec_enum_mappers_cover_every_variant() {
    assert_eq!(
        to_pb_category(MaterialCategory::Metal),
        pb::MaterialCategory::Metal as i32
    );
    assert_eq!(
        to_pb_category(MaterialCategory::Wood),
        pb::MaterialCategory::Wood as i32
    );
    assert_eq!(
        to_pb_category(MaterialCategory::Gem),
        pb::MaterialCategory::Gem as i32
    );
    assert_eq!(
        to_pb_category(MaterialCategory::Reagent),
        pb::MaterialCategory::Reagent as i32
    );

    assert_eq!(
        to_pb_unit(MaterialUnit::Ingot),
        pb::MaterialUnit::Ingot as i32
    );
    assert_eq!(to_pb_unit(MaterialUnit::Bar), pb::MaterialUnit::Bar as i32);
    assert_eq!(
        to_pb_unit(MaterialUnit::Plank),
        pb::MaterialUnit::Plank as i32
    );
    assert_eq!(
        to_pb_unit(MaterialUnit::Gram),
        pb::MaterialUnit::Gram as i32
    );
    assert_eq!(
        to_pb_unit(MaterialUnit::Shard),
        pb::MaterialUnit::Shard as i32
    );

    assert_eq!(
        to_pb_rarity(MaterialRarity::Common),
        pb::MaterialRarity::Common as i32
    );
    assert_eq!(
        to_pb_rarity(MaterialRarity::Rare),
        pb::MaterialRarity::Rare as i32
    );
    assert_eq!(
        to_pb_rarity(MaterialRarity::Legendary),
        pb::MaterialRarity::Legendary as i32
    );

    assert_eq!(
        to_pb_reservation_status(ReservationStatus::Reserved),
        pb::ReservationStatus::Reserved as i32
    );
    assert_eq!(
        to_pb_reservation_status(ReservationStatus::Consumed),
        pb::ReservationStatus::Consumed as i32
    );
    assert_eq!(
        to_pb_reservation_status(ReservationStatus::Released),
        pb::ReservationStatus::Released as i32
    );
    assert_eq!(
        to_pb_reservation_status(ReservationStatus::Expired),
        pb::ReservationStatus::Expired as i32
    );
}

#[test]
fn stream_config_matches_forge_materials_contract() {
    let cfg = materials_stream_config("FORGE_MATERIALS");
    assert_eq!(cfg.name, "FORGE_MATERIALS");
    assert_eq!(cfg.subjects, vec![MATERIALS_SUBJECT_FILTER.to_string()]);
    assert_eq!(cfg.storage, StorageType::File);
}

#[test]
fn build_publish_headers_sets_required_and_optional_fields() {
    init_propagator();
    let event_id = Uuid::now_v7();

    let headers = build_publish_headers(SUBJECT_RESERVED, event_id, "corr-abc");
    assert_eq!(
        headers.get(NATS_MESSAGE_ID).map(|v| v.as_str()),
        Some(event_id.to_string().as_str())
    );
    assert_eq!(
        headers.get("X-Event-Type").map(|v| v.as_str()),
        Some(SUBJECT_RESERVED)
    );
    assert_eq!(
        headers.get("X-Correlation-Id").map(|v| v.as_str()),
        Some("corr-abc")
    );
    assert!(headers.get(TRACEPARENT_HEADER).is_none());
    assert!(headers.get(TRACESTATE_HEADER).is_none());

    let no_corr = build_publish_headers(SUBJECT_CREATED, event_id, "");
    assert!(no_corr.get("X-Correlation-Id").is_none());
}

#[test]
fn build_publish_headers_injects_lowercase_w3c_traceparent_when_span_active() {
    init_propagator();
    let exporter = InMemorySpanExporter::default();
    let provider = SdkTracerProvider::builder()
        .with_simple_exporter(exporter)
        .build();
    let subscriber = Registry::default()
        .with(tracing_opentelemetry::layer().with_tracer(provider.tracer("nats-headers-test")));

    let event_id = Uuid::now_v7();
    let headers = tracing::subscriber::with_default(subscriber, || {
        let span = tracing::info_span!("test_publish");
        let _guard = span.enter();
        build_publish_headers(SUBJECT_CONSUMED, event_id, "corr-trace")
    });

    let tp = headers
        .get(TRACEPARENT_HEADER)
        .expect("traceparent header should be injected")
        .as_str();
    assert!(tp.starts_with("00-"));
    assert_eq!(tp.split('-').count(), 4);

    let _ = provider.shutdown();
}
