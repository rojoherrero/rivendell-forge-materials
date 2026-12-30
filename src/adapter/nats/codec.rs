use chrono::{DateTime, Utc};
use prost::Message;
use prost_types::Timestamp;

use crate::domain::events::{EventMeta, OutboundMaterialEvent};
use crate::domain::model::{
    MaterialCategory, MaterialRarity, MaterialUnit, ReservationItem, ReservationStatus,
};
use crate::gen::forge::common::v1::EventMetadata;
use crate::gen::forge::materials::v1 as pb;

pub fn to_pb_timestamp(dt: DateTime<Utc>) -> Timestamp {
    Timestamp {
        seconds: dt.timestamp(),
        nanos: dt.timestamp_subsec_nanos() as i32,
    }
}

pub fn to_pb_metadata(meta: &EventMeta, event_type: &str) -> EventMetadata {
    EventMetadata {
        event_id: meta.event_id.to_string(),
        event_type: event_type.to_string(),
        occurred_at: Some(to_pb_timestamp(meta.occurred_at)),
        producer: meta.producer.clone(),
        correlation_id: meta.correlation_id.clone(),
        causation_id: meta.causation_id.clone(),
    }
}

pub fn to_pb_quantity(item: &ReservationItem) -> pb::MaterialQuantity {
    pb::MaterialQuantity {
        material_id: item.material_id.to_string(),
        quantity: item.quantity,
    }
}

pub fn to_pb_category(category: MaterialCategory) -> i32 {
    match category {
        MaterialCategory::Metal => pb::MaterialCategory::Metal as i32,
        MaterialCategory::Wood => pb::MaterialCategory::Wood as i32,
        MaterialCategory::Gem => pb::MaterialCategory::Gem as i32,
        MaterialCategory::Reagent => pb::MaterialCategory::Reagent as i32,
    }
}

pub fn to_pb_unit(unit: MaterialUnit) -> i32 {
    match unit {
        MaterialUnit::Ingot => pb::MaterialUnit::Ingot as i32,
        MaterialUnit::Bar => pb::MaterialUnit::Bar as i32,
        MaterialUnit::Plank => pb::MaterialUnit::Plank as i32,
        MaterialUnit::Gram => pb::MaterialUnit::Gram as i32,
        MaterialUnit::Shard => pb::MaterialUnit::Shard as i32,
    }
}

pub fn to_pb_rarity(rarity: MaterialRarity) -> i32 {
    match rarity {
        MaterialRarity::Common => pb::MaterialRarity::Common as i32,
        MaterialRarity::Rare => pb::MaterialRarity::Rare as i32,
        MaterialRarity::Legendary => pb::MaterialRarity::Legendary as i32,
    }
}

pub fn to_pb_reservation_status(status: ReservationStatus) -> i32 {
    match status {
        ReservationStatus::Reserved => pb::ReservationStatus::Reserved as i32,
        ReservationStatus::Consumed => pb::ReservationStatus::Consumed as i32,
        ReservationStatus::Released => pb::ReservationStatus::Released as i32,
        ReservationStatus::Expired => pb::ReservationStatus::Expired as i32,
    }
}

/// Encodes an outbound domain event into its canonical Protobuf wire payload.
pub fn encode_material_event(event: &OutboundMaterialEvent) -> Vec<u8> {
    let subject = event.subject();
    match event {
        OutboundMaterialEvent::Created { meta, material } => pb::MaterialCreated {
            metadata: Some(to_pb_metadata(meta, subject)),
            material_id: material.id.to_string(),
            code: material.code.clone(),
            name: material.name.clone(),
            category: to_pb_category(material.category),
            unit: to_pb_unit(material.unit),
            rarity: to_pb_rarity(material.rarity),
            initial_quantity: material.available_qty,
            low_stock_threshold: material.low_stock_threshold,
        }
        .encode_to_vec(),

        OutboundMaterialEvent::StockAdjusted {
            meta,
            material_id,
            code,
            movement_type,
            delta_available,
            available_after,
            reason,
        } => pb::MaterialStockAdjusted {
            metadata: Some(to_pb_metadata(meta, subject)),
            material_id: material_id.to_string(),
            code: code.clone(),
            movement_type: movement_type.as_str().to_string(),
            delta_available: *delta_available,
            available_after: *available_after,
            reason: reason.clone(),
        }
        .encode_to_vec(),

        OutboundMaterialEvent::Reserved {
            meta,
            reservation_id,
            reservation_key,
            commission_id,
            items,
        } => pb::MaterialsReserved {
            metadata: Some(to_pb_metadata(meta, subject)),
            reservation_id: reservation_id.to_string(),
            reservation_key: reservation_key.clone(),
            commission_id: commission_id.clone(),
            items: items.iter().map(to_pb_quantity).collect(),
        }
        .encode_to_vec(),

        OutboundMaterialEvent::Released {
            meta,
            reservation_id,
            commission_id,
            items,
            reason,
            expired,
        } => pb::MaterialsReleased {
            metadata: Some(to_pb_metadata(meta, subject)),
            reservation_id: reservation_id.to_string(),
            commission_id: commission_id.clone(),
            items: items.iter().map(to_pb_quantity).collect(),
            reason: reason.clone(),
            expired: *expired,
        }
        .encode_to_vec(),

        OutboundMaterialEvent::Consumed {
            meta,
            reservation_id,
            commission_id,
            items,
            reason,
        } => pb::MaterialsConsumed {
            metadata: Some(to_pb_metadata(meta, subject)),
            reservation_id: reservation_id.to_string(),
            commission_id: commission_id.clone(),
            items: items.iter().map(to_pb_quantity).collect(),
            reason: reason.clone(),
        }
        .encode_to_vec(),

        OutboundMaterialEvent::LowStockDetected {
            meta,
            material_id,
            code,
            name,
            available_quantity,
            low_stock_threshold,
        } => pb::LowStockDetected {
            metadata: Some(to_pb_metadata(meta, subject)),
            material_id: material_id.to_string(),
            code: code.clone(),
            name: name.clone(),
            available_quantity: *available_quantity,
            low_stock_threshold: *low_stock_threshold,
        }
        .encode_to_vec(),
    }
}
