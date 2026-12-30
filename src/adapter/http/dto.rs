use chrono::{DateTime, Utc};
use serde::{Deserialize, Serialize};
use uuid::Uuid;

use crate::domain::model::{
    Material, MaterialCategory, MaterialRarity, MaterialUnit, MovementType, Reservation,
    ReservationItem, ReservationStatus, StockMovement,
};

#[derive(Debug, Serialize)]
pub struct HealthResponse {
    pub status: &'static str,
}

#[derive(Debug, Serialize)]
pub struct MaterialDto {
    pub id: Uuid,
    pub code: String,
    pub name: String,
    pub category: MaterialCategory,
    pub unit: MaterialUnit,
    pub rarity: MaterialRarity,
    pub available_qty: i64,
    pub reserved_qty: i64,
    pub low_stock_threshold: i64,
    pub low_stock: bool,
    pub notes: String,
    pub created_at: DateTime<Utc>,
    pub updated_at: DateTime<Utc>,
}

impl From<Material> for MaterialDto {
    fn from(m: Material) -> Self {
        let low_stock = m.is_low_stock();
        Self {
            id: m.id,
            code: m.code,
            name: m.name,
            category: m.category,
            unit: m.unit,
            rarity: m.rarity,
            available_qty: m.available_qty,
            reserved_qty: m.reserved_qty,
            low_stock_threshold: m.low_stock_threshold,
            low_stock,
            notes: m.notes,
            created_at: m.created_at,
            updated_at: m.updated_at,
        }
    }
}

#[derive(Debug, Serialize)]
pub struct MaterialListResponse {
    pub items: Vec<MaterialDto>,
    pub total: i64,
}

#[derive(Debug, Deserialize)]
pub struct CreateMaterialRequestDto {
    pub code: String,
    pub name: String,
    pub category: MaterialCategory,
    pub unit: MaterialUnit,
    pub rarity: MaterialRarity,
    pub initial_qty: Option<i64>,
    pub low_stock_threshold: Option<i64>,
    pub notes: Option<String>,
}

#[derive(Debug, Deserialize)]
pub struct UpdateMaterialRequestDto {
    pub name: Option<String>,
    pub rarity: Option<MaterialRarity>,
    pub low_stock_threshold: Option<i64>,
    pub notes: Option<String>,
}

impl UpdateMaterialRequestDto {
    pub fn has_any_field(&self) -> bool {
        self.name.is_some()
            || self.rarity.is_some()
            || self.low_stock_threshold.is_some()
            || self.notes.is_some()
    }
}

#[derive(Debug, Deserialize)]
pub struct AdjustStockRequestDto {
    pub movement_type: MovementType,
    pub delta: i64,
    pub reason: String,
}

#[derive(Debug, Serialize)]
pub struct StockMovementDto {
    pub id: i64,
    pub material_id: Uuid,
    pub movement_type: MovementType,
    pub delta_available: i64,
    pub delta_reserved: i64,
    pub reservation_id: Option<Uuid>,
    pub actor_id: Option<Uuid>,
    pub reason: String,
    pub created_at: DateTime<Utc>,
}

impl From<StockMovement> for StockMovementDto {
    fn from(m: StockMovement) -> Self {
        Self {
            id: m.id,
            material_id: m.material_id,
            movement_type: m.movement_type,
            delta_available: m.delta_available,
            delta_reserved: m.delta_reserved,
            reservation_id: m.reservation_id,
            actor_id: m.actor_id,
            reason: m.reason,
            created_at: m.created_at,
        }
    }
}

#[derive(Debug, Serialize)]
pub struct StockMovementListResponse {
    pub items: Vec<StockMovementDto>,
    pub total: i64,
}

#[derive(Debug, Serialize)]
pub struct ReservationItemDto {
    pub material_id: Uuid,
    pub quantity: i64,
}

impl From<ReservationItem> for ReservationItemDto {
    fn from(item: ReservationItem) -> Self {
        Self {
            material_id: item.material_id,
            quantity: item.quantity,
        }
    }
}

#[derive(Debug, Serialize)]
pub struct ReservationDto {
    pub id: Uuid,
    pub reservation_key: String,
    pub commission_id: String,
    pub status: ReservationStatus,
    pub items: Vec<ReservationItemDto>,
    pub expires_at: Option<DateTime<Utc>>,
    pub reason: String,
    pub created_by: Option<Uuid>,
    pub created_at: DateTime<Utc>,
    pub updated_at: DateTime<Utc>,
    pub resolved_at: Option<DateTime<Utc>>,
}

impl From<Reservation> for ReservationDto {
    fn from(r: Reservation) -> Self {
        Self {
            id: r.id,
            reservation_key: r.reservation_key,
            commission_id: r.commission_id,
            status: r.status,
            items: r.items.into_iter().map(ReservationItemDto::from).collect(),
            expires_at: r.expires_at,
            reason: r.reason,
            created_by: r.created_by,
            created_at: r.created_at,
            updated_at: r.updated_at,
            resolved_at: r.resolved_at,
        }
    }
}

#[derive(Debug, Serialize)]
pub struct ReservationListResponse {
    pub items: Vec<ReservationDto>,
    pub total: i64,
}
