pub mod catalog;
pub mod reservation;
pub mod reservation_queries;
pub mod reservation_resolution;
pub mod seed;
pub mod stock;

#[cfg(test)]
pub(crate) mod test_fakes;
#[cfg(test)]
mod tests;

use std::collections::HashMap;
use std::sync::Arc;

use chrono::{DateTime, Utc};
use uuid::Uuid;

use crate::domain::errors::DomainError;
use crate::domain::events::{EventMeta, OutboundMaterialEvent};
use crate::domain::model::{
    Material, MaterialCategory, MaterialRarity, MaterialUnit, MovementType, Reservation,
    ReservationItem,
};
use crate::domain::ports::{Clock, MaterialsReader, MaterialsTx, SystemClock, UnitOfWork};

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CreateMaterialInput {
    pub code: String,
    pub name: String,
    pub category: MaterialCategory,
    pub unit: MaterialUnit,
    pub rarity: MaterialRarity,
    pub initial_qty: i64,
    pub low_stock_threshold: i64,
    pub notes: String,
}

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct UpdateMaterialInput {
    pub name: Option<String>,
    pub rarity: Option<MaterialRarity>,
    pub low_stock_threshold: Option<i64>,
    pub notes: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AdjustStockInput {
    pub material_id: Uuid,
    pub movement_type: MovementType,
    pub delta: i64,
    pub reason: String,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ReserveMaterialsInput {
    pub reservation_key: String,
    pub commission_id: String,
    pub items: Vec<ReservationItem>,
    pub ttl_seconds: Option<i64>,
    pub reason: String,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ReserveMaterialsOutput {
    pub reservation: Reservation,
    pub already_existed: bool,
}

#[derive(Clone)]
pub struct MaterialsService {
    pub(crate) reader: Arc<dyn MaterialsReader>,
    pub(crate) uow: Arc<dyn UnitOfWork>,
    pub(crate) clock: Arc<dyn Clock>,
    pub(crate) default_reservation_ttl_seconds: i64,
}

impl MaterialsService {
    pub fn new(
        reader: Arc<dyn MaterialsReader>,
        uow: Arc<dyn UnitOfWork>,
        default_reservation_ttl_seconds: i64,
    ) -> Self {
        Self::with_clock(
            reader,
            uow,
            Arc::new(SystemClock),
            default_reservation_ttl_seconds,
        )
    }

    pub fn with_clock(
        reader: Arc<dyn MaterialsReader>,
        uow: Arc<dyn UnitOfWork>,
        clock: Arc<dyn Clock>,
        default_reservation_ttl_seconds: i64,
    ) -> Self {
        Self {
            reader,
            uow,
            clock,
            default_reservation_ttl_seconds: default_reservation_ttl_seconds.max(0),
        }
    }

    pub(crate) fn normalize_pagination(limit: i64, offset: i64) -> Result<(i64, i64), DomainError> {
        let final_limit = if limit == 0 { 50 } else { limit };
        if !(1..=100).contains(&final_limit) {
            return Err(DomainError::Validation(
                "limit must be between 1 and 100".to_string(),
            ));
        }
        if offset < 0 {
            return Err(DomainError::Validation(
                "offset must be greater than or equal to 0".to_string(),
            ));
        }
        Ok((final_limit, offset))
    }

    pub(crate) fn merge_and_validate_items(
        items: &[ReservationItem],
    ) -> Result<Vec<ReservationItem>, DomainError> {
        if items.is_empty() {
            return Err(DomainError::Validation(
                "at least one material item is required".to_string(),
            ));
        }

        let mut totals: HashMap<Uuid, i64> = HashMap::with_capacity(items.len());
        let mut order: Vec<Uuid> = Vec::with_capacity(items.len());

        for item in items {
            if item.quantity <= 0 {
                return Err(DomainError::Validation(format!(
                    "quantity for material {} must be > 0",
                    item.material_id
                )));
            }
            if let Some(existing) = totals.get_mut(&item.material_id) {
                *existing = existing.checked_add(item.quantity).ok_or_else(|| {
                    DomainError::Validation(format!(
                        "quantity overflow for material {}",
                        item.material_id
                    ))
                })?;
            } else {
                order.push(item.material_id);
                totals.insert(item.material_id, item.quantity);
            }
        }

        Ok(order
            .into_iter()
            .map(|material_id| ReservationItem {
                material_id,
                quantity: totals[&material_id],
            })
            .collect())
    }

    pub(crate) async fn lock_materials_by_id(
        tx: &mut dyn MaterialsTx,
        ids: &[Uuid],
    ) -> Result<HashMap<Uuid, Material>, DomainError> {
        let mut sorted: Vec<Uuid> = ids.to_vec();
        sorted.sort();
        sorted.dedup();

        let locked = tx.find_materials_for_update(&sorted).await?;
        Ok(locked.into_iter().map(|m| (m.id, m)).collect())
    }

    pub(crate) async fn enqueue_low_stock_event(
        tx: &mut dyn MaterialsTx,
        material: &Material,
        now: DateTime<Utc>,
        correlation_id: &str,
    ) -> Result<(), DomainError> {
        tx.enqueue_event(OutboundMaterialEvent::LowStockDetected {
            meta: EventMeta::new(now, correlation_id),
            material_id: material.id,
            code: material.code.clone(),
            name: material.name.clone(),
            available_quantity: material.available_qty,
            low_stock_threshold: material.low_stock_threshold,
        })
        .await
    }
}
