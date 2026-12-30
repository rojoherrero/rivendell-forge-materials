use std::collections::HashMap;
use std::str::FromStr;

use chrono::{DateTime, Utc};
use sqlx::{Postgres, QueryBuilder};
use uuid::Uuid;

use crate::domain::errors::DomainError;
use crate::domain::model::{
    ListMaterialsFilter, ListReservationsFilter, Material, MaterialCategory, MaterialRarity,
    MaterialUnit, MovementType, Reservation, ReservationItem, ReservationStatus, StockMovement,
};

pub(crate) const PG_UNIQUE_VIOLATION: &str = "23505";

pub(crate) fn is_unique_violation(err: &sqlx::Error) -> bool {
    matches!(
        err,
        sqlx::Error::Database(db_err) if db_err.code().as_deref() == Some(PG_UNIQUE_VIOLATION)
    )
}

#[derive(Debug, Clone, sqlx::FromRow)]
pub(crate) struct MaterialRow {
    pub id: Uuid,
    pub code: String,
    pub name: String,
    pub category: String,
    pub unit: String,
    pub rarity: String,
    pub available_qty: i64,
    pub reserved_qty: i64,
    pub low_stock_threshold: i64,
    pub notes: String,
    pub created_at: DateTime<Utc>,
    pub updated_at: DateTime<Utc>,
}

impl MaterialRow {
    pub(crate) fn into_domain(self) -> Result<Material, DomainError> {
        let category = MaterialCategory::from_str(&self.category).map_err(|_| {
            DomainError::Internal(format!(
                "corrupt material category {:?} in db for {}",
                self.category, self.id
            ))
        })?;
        let unit = MaterialUnit::from_str(&self.unit).map_err(|_| {
            DomainError::Internal(format!(
                "corrupt material unit {:?} in db for {}",
                self.unit, self.id
            ))
        })?;
        let rarity = MaterialRarity::from_str(&self.rarity).map_err(|_| {
            DomainError::Internal(format!(
                "corrupt material rarity {:?} in db for {}",
                self.rarity, self.id
            ))
        })?;

        Ok(Material {
            id: self.id,
            code: self.code,
            name: self.name,
            category,
            unit,
            rarity,
            available_qty: self.available_qty,
            reserved_qty: self.reserved_qty,
            low_stock_threshold: self.low_stock_threshold,
            notes: self.notes,
            created_at: self.created_at,
            updated_at: self.updated_at,
        })
    }
}

#[derive(Debug, Clone, sqlx::FromRow)]
pub(crate) struct StockMovementRow {
    pub id: i64,
    pub material_id: Uuid,
    pub movement_type: String,
    pub delta_available: i64,
    pub delta_reserved: i64,
    pub reservation_id: Option<Uuid>,
    pub actor_id: Option<Uuid>,
    pub reason: String,
    pub created_at: DateTime<Utc>,
}

impl StockMovementRow {
    pub(crate) fn into_domain(self) -> Result<StockMovement, DomainError> {
        let movement_type = MovementType::from_str(&self.movement_type).map_err(|_| {
            DomainError::Internal(format!(
                "corrupt movement_type {:?} in db for movement {}",
                self.movement_type, self.id
            ))
        })?;

        Ok(StockMovement {
            id: self.id,
            material_id: self.material_id,
            movement_type,
            delta_available: self.delta_available,
            delta_reserved: self.delta_reserved,
            reservation_id: self.reservation_id,
            actor_id: self.actor_id,
            reason: self.reason,
            created_at: self.created_at,
        })
    }
}

#[derive(Debug, Clone, sqlx::FromRow)]
pub(crate) struct ReservationRow {
    pub id: Uuid,
    pub reservation_key: String,
    pub commission_id: String,
    pub status: String,
    pub expires_at: Option<DateTime<Utc>>,
    pub reason: String,
    pub created_by: Option<Uuid>,
    pub created_at: DateTime<Utc>,
    pub updated_at: DateTime<Utc>,
    pub resolved_at: Option<DateTime<Utc>>,
}

#[derive(Debug, Clone, sqlx::FromRow)]
pub(crate) struct ReservationItemRow {
    pub reservation_id: Uuid,
    pub material_id: Uuid,
    pub quantity: i64,
}

impl ReservationRow {
    pub(crate) fn into_domain(
        self,
        items: Vec<ReservationItem>,
    ) -> Result<Reservation, DomainError> {
        let status = ReservationStatus::from_str(&self.status).map_err(|_| {
            DomainError::Internal(format!(
                "corrupt reservation status {:?} in db for {}",
                self.status, self.id
            ))
        })?;

        Ok(Reservation {
            id: self.id,
            reservation_key: self.reservation_key,
            commission_id: self.commission_id,
            status,
            items,
            expires_at: self.expires_at,
            reason: self.reason,
            created_by: self.created_by,
            created_at: self.created_at,
            updated_at: self.updated_at,
            resolved_at: self.resolved_at,
        })
    }
}

pub(crate) fn hydrate_reservations(
    rows: Vec<ReservationRow>,
    item_rows: Vec<ReservationItemRow>,
) -> Result<Vec<Reservation>, DomainError> {
    let mut items_by_res: HashMap<Uuid, Vec<ReservationItem>> = HashMap::new();
    for item in item_rows {
        items_by_res
            .entry(item.reservation_id)
            .or_default()
            .push(ReservationItem {
                material_id: item.material_id,
                quantity: item.quantity,
            });
    }

    rows.into_iter()
        .map(|row| {
            let items = items_by_res.remove(&row.id).unwrap_or_default();
            row.into_domain(items)
        })
        .collect()
}

pub(crate) fn push_materials_filters<'a>(
    qb: &mut QueryBuilder<'a, Postgres>,
    filter: &'a ListMaterialsFilter,
) {
    let mut has_where = false;
    let mut sep = |q: &mut QueryBuilder<'a, Postgres>| {
        if has_where {
            q.push(" AND ");
        } else {
            q.push(" WHERE ");
            has_where = true;
        }
    };

    if let Some(category) = filter.category {
        sep(qb);
        qb.push("category = ").push_bind(category.as_str());
    }
    if let Some(rarity) = filter.rarity {
        sep(qb);
        qb.push("rarity = ").push_bind(rarity.as_str());
    }
    if let Some(low_stock) = filter.low_stock_only {
        sep(qb);
        if low_stock {
            qb.push("available_qty <= low_stock_threshold");
        } else {
            qb.push("available_qty > low_stock_threshold");
        }
    }
}

pub(crate) fn push_reservations_filters<'a>(
    qb: &mut QueryBuilder<'a, Postgres>,
    filter: &'a ListReservationsFilter,
) {
    let mut has_where = false;
    let mut sep = |q: &mut QueryBuilder<'a, Postgres>| {
        if has_where {
            q.push(" AND ");
        } else {
            q.push(" WHERE ");
            has_where = true;
        }
    };

    if let Some(status) = filter.status {
        sep(qb);
        qb.push("status = ").push_bind(status.as_str());
    }
    if let Some(ref commission_id) = filter.commission_id {
        if !commission_id.is_empty() {
            sep(qb);
            qb.push("commission_id = ").push_bind(commission_id);
        }
    }
}
