use chrono::{DateTime, Utc};
use uuid::Uuid;

use super::model::{Material, MovementType, ReservationItem};

pub const EVENT_PRODUCER: &str = "rivendell-forge-materials";

pub const SUBJECT_CREATED: &str = "forge.materials.v1.created";
pub const SUBJECT_STOCK_ADJUSTED: &str = "forge.materials.v1.stock_adjusted";
pub const SUBJECT_RESERVED: &str = "forge.materials.v1.reserved";
pub const SUBJECT_RELEASED: &str = "forge.materials.v1.released";
pub const SUBJECT_CONSUMED: &str = "forge.materials.v1.consumed";
pub const SUBJECT_LOW_STOCK_DETECTED: &str = "forge.materials.v1.low_stock_detected";

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct EventMeta {
    pub event_id: Uuid,
    pub occurred_at: DateTime<Utc>,
    pub producer: String,
    pub correlation_id: String,
    pub causation_id: String,
}

impl EventMeta {
    pub fn new(occurred_at: DateTime<Utc>, correlation_id: impl Into<String>) -> Self {
        Self {
            event_id: Uuid::now_v7(),
            occurred_at,
            producer: EVENT_PRODUCER.to_string(),
            correlation_id: correlation_id.into(),
            causation_id: String::new(),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum OutboundMaterialEvent {
    Created {
        meta: EventMeta,
        material: Material,
    },
    StockAdjusted {
        meta: EventMeta,
        material_id: Uuid,
        code: String,
        movement_type: MovementType,
        delta_available: i64,
        available_after: i64,
        reason: String,
    },
    Reserved {
        meta: EventMeta,
        reservation_id: Uuid,
        reservation_key: String,
        commission_id: String,
        items: Vec<ReservationItem>,
    },
    Released {
        meta: EventMeta,
        reservation_id: Uuid,
        commission_id: String,
        items: Vec<ReservationItem>,
        reason: String,
        expired: bool,
    },
    Consumed {
        meta: EventMeta,
        reservation_id: Uuid,
        commission_id: String,
        items: Vec<ReservationItem>,
        reason: String,
    },
    LowStockDetected {
        meta: EventMeta,
        material_id: Uuid,
        code: String,
        name: String,
        available_quantity: i64,
        low_stock_threshold: i64,
    },
}

impl OutboundMaterialEvent {
    pub const fn subject(&self) -> &'static str {
        match self {
            Self::Created { .. } => SUBJECT_CREATED,
            Self::StockAdjusted { .. } => SUBJECT_STOCK_ADJUSTED,
            Self::Reserved { .. } => SUBJECT_RESERVED,
            Self::Released { .. } => SUBJECT_RELEASED,
            Self::Consumed { .. } => SUBJECT_CONSUMED,
            Self::LowStockDetected { .. } => SUBJECT_LOW_STOCK_DETECTED,
        }
    }

    pub const fn meta(&self) -> &EventMeta {
        match self {
            Self::Created { meta, .. }
            | Self::StockAdjusted { meta, .. }
            | Self::Reserved { meta, .. }
            | Self::Released { meta, .. }
            | Self::Consumed { meta, .. }
            | Self::LowStockDetected { meta, .. } => meta,
        }
    }
}
