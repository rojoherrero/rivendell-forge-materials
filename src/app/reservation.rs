use std::collections::HashMap;

use chrono::{DateTime, TimeDelta, Utc};
use uuid::Uuid;

use crate::domain::errors::DomainError;
use crate::domain::events::{EventMeta, OutboundMaterialEvent};
use crate::domain::model::{
    Claims, Material, MovementType, NewStockMovement, Reservation, ReservationItem,
    ReservationStatus,
};
use crate::domain::ports::MaterialsTx;

use super::{MaterialsService, ReserveMaterialsInput, ReserveMaterialsOutput};

impl MaterialsService {
    pub async fn reserve_materials(
        &self,
        caller: &Claims,
        input: ReserveMaterialsInput,
        correlation_id: &str,
    ) -> Result<ReserveMaterialsOutput, DomainError> {
        if !caller.is_forge_staff() {
            return Err(DomainError::Forbidden(
                "only forge staff can reserve materials".to_string(),
            ));
        }

        let key = input.reservation_key.trim().to_string();
        if key.is_empty() || key.chars().count() > 128 {
            return Err(DomainError::Validation(
                "reservation_key must be between 1 and 128 characters".to_string(),
            ));
        }
        let comm_id = input.commission_id.trim().to_string();
        if comm_id.is_empty() || comm_id.chars().count() > 128 {
            return Err(DomainError::Validation(
                "commission_id must be between 1 and 128 characters".to_string(),
            ));
        }
        if let Some(ttl) = input.ttl_seconds {
            if ttl < 0 {
                return Err(DomainError::Validation(
                    "ttl_seconds must be >= 0".to_string(),
                ));
            }
        }

        let merged = Self::merge_and_validate_items(&input.items)?;
        let trimmed_reason = input.reason.trim().to_string();
        let now = self.clock.now();
        let expires_at =
            compute_expires_at(now, input.ttl_seconds, self.default_reservation_ttl_seconds)?;

        let mut tx = self.uow.begin_tx().await?;
        if let Some(existing) = tx.find_reservation_by_key(&key).await? {
            return Ok(ReserveMaterialsOutput {
                reservation: existing,
                already_existed: true,
            });
        }

        let ids: Vec<Uuid> = merged.iter().map(|i| i.material_id).collect();
        let mut by_id = Self::lock_materials_by_id(tx.as_mut(), &ids).await?;
        validate_stock_availability(&merged, &by_id)?;

        let reservation = Reservation {
            id: Uuid::now_v7(),
            reservation_key: key,
            commission_id: comm_id,
            status: ReservationStatus::Reserved,
            items: merged,
            expires_at,
            reason: trimmed_reason,
            created_by: Some(caller.identity_id),
            created_at: now,
            updated_at: now,
            resolved_at: None,
        };
        if let Err(err) = tx.insert_reservation(&reservation).await {
            if matches!(err, DomainError::Conflict(_)) {
                // Drop the aborted transaction before reading the concurrent winner.
                drop(tx);
                if let Some(existing) = self
                    .reader
                    .find_reservation_by_key(&reservation.reservation_key)
                    .await?
                {
                    return Ok(ReserveMaterialsOutput {
                        reservation: existing,
                        already_existed: true,
                    });
                }
            }
            return Err(err);
        }

        let low_stock_alerts = deduct_materials_for_reservation(
            tx.as_mut(),
            &reservation,
            &mut by_id,
            caller.identity_id,
            now,
        )
        .await?;

        tx.enqueue_event(OutboundMaterialEvent::Reserved {
            meta: EventMeta::new(now, correlation_id),
            reservation_id: reservation.id,
            reservation_key: reservation.reservation_key.clone(),
            commission_id: reservation.commission_id.clone(),
            items: reservation.items.clone(),
        })
        .await?;
        for mat in low_stock_alerts {
            Self::enqueue_low_stock_event(tx.as_mut(), &mat, now, correlation_id).await?;
        }

        tx.commit().await?;
        Ok(ReserveMaterialsOutput {
            reservation,
            already_existed: false,
        })
    }
}

fn compute_expires_at(
    now: DateTime<Utc>,
    requested_ttl: Option<i64>,
    default_ttl: i64,
) -> Result<Option<DateTime<Utc>>, DomainError> {
    let effective = match requested_ttl {
        Some(ttl) if ttl > 0 => Some(ttl),
        _ if default_ttl > 0 => Some(default_ttl),
        _ => None,
    };

    match effective {
        Some(secs) if secs > 0 => {
            let delta = TimeDelta::try_seconds(secs).ok_or_else(|| {
                DomainError::Validation("ttl_seconds exceeds supported duration range".to_string())
            })?;
            let exp = now.checked_add_signed(delta).ok_or_else(|| {
                DomainError::Validation("ttl_seconds overflows timestamp range".to_string())
            })?;
            Ok(Some(exp))
        }
        _ => Ok(None),
    }
}

fn validate_stock_availability(
    items: &[ReservationItem],
    locked_by_id: &HashMap<Uuid, Material>,
) -> Result<(), DomainError> {
    for item in items {
        let mat = locked_by_id.get(&item.material_id).ok_or_else(|| {
            DomainError::NotFound(format!("material {} not found", item.material_id))
        })?;
        if mat.available_qty < item.quantity {
            return Err(DomainError::InsufficientStock {
                material_id: mat.id,
                requested: item.quantity,
                available: mat.available_qty,
            });
        }
        if mat.reserved_qty.checked_add(item.quantity).is_none() {
            return Err(DomainError::Validation(format!(
                "reserved quantity overflow for material {}",
                mat.id
            )));
        }
    }
    Ok(())
}

async fn deduct_materials_for_reservation(
    tx: &mut dyn MaterialsTx,
    reservation: &Reservation,
    locked_by_id: &mut HashMap<Uuid, Material>,
    actor_id: Uuid,
    now: DateTime<Utc>,
) -> Result<Vec<Material>, DomainError> {
    let mut low_stock_alerts = Vec::new();
    let movement_reason = if reservation.reason.is_empty() {
        format!("commission:{}", reservation.commission_id)
    } else {
        reservation.reason.clone()
    };

    for item in &reservation.items {
        let mat = locked_by_id.get_mut(&item.material_id).ok_or_else(|| {
            DomainError::Internal(format!("locked material {} missing", item.material_id))
        })?;
        let was_low = mat.is_low_stock();
        mat.available_qty -= item.quantity;
        mat.reserved_qty += item.quantity;
        mat.updated_at = now;

        tx.update_material(mat).await?;
        tx.insert_movement(&NewStockMovement {
            material_id: mat.id,
            movement_type: MovementType::Reserve,
            delta_available: -item.quantity,
            delta_reserved: item.quantity,
            reservation_id: Some(reservation.id),
            actor_id: Some(actor_id),
            reason: movement_reason.clone(),
            created_at: now,
        })
        .await?;

        if !was_low && mat.is_low_stock() {
            low_stock_alerts.push(mat.clone());
        }
    }

    Ok(low_stock_alerts)
}
