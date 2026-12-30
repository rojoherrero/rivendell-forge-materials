use std::collections::HashMap;

use chrono::{DateTime, Utc};
use uuid::Uuid;

use crate::domain::errors::DomainError;
use crate::domain::events::{EventMeta, OutboundMaterialEvent};
use crate::domain::model::{
    Claims, Material, MovementType, NewStockMovement, Reservation, ReservationStatus,
};
use crate::domain::ports::MaterialsTx;

use super::MaterialsService;

struct ResolutionSpec<'a> {
    caller_id: Uuid,
    reservation_id: Uuid,
    target_status: ReservationStatus,
    movement_type: MovementType,
    return_to_available: bool,
    default_reason: &'a str,
    reason: &'a str,
    correlation_id: &'a str,
}

struct MaterialResolutionOptions<'a> {
    movement_type: MovementType,
    return_to_available: bool,
    actor_id: Option<Uuid>,
    reason: &'a str,
    allow_missing_material: bool,
    now: DateTime<Utc>,
}

impl MaterialsService {
    pub async fn consume_reservation(
        &self,
        caller: &Claims,
        reservation_id: Uuid,
        reason: &str,
        correlation_id: &str,
    ) -> Result<Reservation, DomainError> {
        if !caller.is_forge_staff() {
            return Err(DomainError::Forbidden(
                "only forge staff can consume reservations".to_string(),
            ));
        }
        self.resolve_reservation(ResolutionSpec {
            caller_id: caller.identity_id,
            reservation_id,
            target_status: ReservationStatus::Consumed,
            movement_type: MovementType::Consume,
            return_to_available: false,
            default_reason: "consumed",
            reason,
            correlation_id,
        })
        .await
    }

    pub async fn release_reservation(
        &self,
        caller: &Claims,
        reservation_id: Uuid,
        reason: &str,
        correlation_id: &str,
    ) -> Result<Reservation, DomainError> {
        if !caller.is_forge_staff() {
            return Err(DomainError::Forbidden(
                "only forge staff can release reservations".to_string(),
            ));
        }
        self.resolve_reservation(ResolutionSpec {
            caller_id: caller.identity_id,
            reservation_id,
            target_status: ReservationStatus::Released,
            movement_type: MovementType::Release,
            return_to_available: true,
            default_reason: "released",
            reason,
            correlation_id,
        })
        .await
    }

    pub async fn expire_overdue_reservations(
        &self,
        batch_limit: i64,
    ) -> Result<usize, DomainError> {
        if batch_limit <= 0 {
            return Err(DomainError::Validation(
                "batch_limit must be > 0".to_string(),
            ));
        }

        let now = self.clock.now();
        let mut tx = self.uow.begin_tx().await?;
        let overdue = tx
            .find_expired_reservations_for_update(now, batch_limit)
            .await?;
        if overdue.is_empty() {
            return Ok(0);
        }

        let all_ids: Vec<Uuid> = overdue
            .iter()
            .flat_map(|r| r.items.iter().map(|i| i.material_id))
            .collect();
        let mut by_id = Self::lock_materials_by_id(tx.as_mut(), &all_ids).await?;

        for res in &overdue {
            apply_resolution_to_materials(
                tx.as_mut(),
                res,
                &mut by_id,
                &MaterialResolutionOptions {
                    movement_type: MovementType::Expire,
                    return_to_available: true,
                    actor_id: None,
                    reason: "reservation_expired",
                    allow_missing_material: true,
                    now,
                },
            )
            .await?;

            tx.update_reservation_status(
                res.id,
                ReservationStatus::Expired,
                "reservation_expired",
                now,
                now,
            )
            .await?;

            tx.enqueue_event(OutboundMaterialEvent::Released {
                meta: EventMeta::new(now, "ttl-sweeper"),
                reservation_id: res.id,
                commission_id: res.commission_id.clone(),
                items: res.items.clone(),
                reason: "reservation_expired".to_string(),
                expired: true,
            })
            .await?;
        }

        let count = overdue.len();
        tx.commit().await?;
        Ok(count)
    }

    async fn resolve_reservation(
        &self,
        spec: ResolutionSpec<'_>,
    ) -> Result<Reservation, DomainError> {
        let trimmed_reason = spec.reason.trim();
        let now = self.clock.now();
        let mut tx = self.uow.begin_tx().await?;

        let mut res = tx
            .find_reservation_for_update(spec.reservation_id)
            .await?
            .ok_or_else(|| DomainError::NotFound("reservation not found".to_string()))?;

        if res.status == spec.target_status {
            return Ok(res);
        }
        if res.status != ReservationStatus::Reserved {
            let verb = if spec.target_status == ReservationStatus::Consumed {
                "consume"
            } else {
                "release"
            };
            return Err(DomainError::InvalidReservationState(format!(
                "cannot {verb} reservation in status '{}'",
                res.status
            )));
        }

        let ids: Vec<Uuid> = res.items.iter().map(|i| i.material_id).collect();
        let mut by_id = Self::lock_materials_by_id(tx.as_mut(), &ids).await?;
        let movement_reason = if trimmed_reason.is_empty() {
            spec.default_reason
        } else {
            trimmed_reason
        };

        apply_resolution_to_materials(
            tx.as_mut(),
            &res,
            &mut by_id,
            &MaterialResolutionOptions {
                movement_type: spec.movement_type,
                return_to_available: spec.return_to_available,
                actor_id: Some(spec.caller_id),
                reason: movement_reason,
                allow_missing_material: false,
                now,
            },
        )
        .await?;

        let final_reason = if trimmed_reason.is_empty() {
            res.reason.clone()
        } else {
            trimmed_reason.to_string()
        };
        tx.update_reservation_status(res.id, spec.target_status, &final_reason, now, now)
            .await?;
        res.status = spec.target_status;
        res.reason = final_reason.clone();
        res.updated_at = now;
        res.resolved_at = Some(now);

        let meta = EventMeta::new(now, spec.correlation_id);
        let event = if spec.target_status == ReservationStatus::Consumed {
            OutboundMaterialEvent::Consumed {
                meta,
                reservation_id: res.id,
                commission_id: res.commission_id.clone(),
                items: res.items.clone(),
                reason: final_reason,
            }
        } else {
            OutboundMaterialEvent::Released {
                meta,
                reservation_id: res.id,
                commission_id: res.commission_id.clone(),
                items: res.items.clone(),
                reason: final_reason,
                expired: false,
            }
        };
        tx.enqueue_event(event).await?;

        tx.commit().await?;
        Ok(res)
    }
}

async fn apply_resolution_to_materials(
    tx: &mut dyn MaterialsTx,
    reservation: &Reservation,
    locked_by_id: &mut HashMap<Uuid, Material>,
    opts: &MaterialResolutionOptions<'_>,
) -> Result<(), DomainError> {
    for item in &reservation.items {
        let Some(mat) = locked_by_id.get_mut(&item.material_id) else {
            if opts.allow_missing_material {
                continue;
            }
            return Err(DomainError::Internal(format!(
                "reserved material {} missing",
                item.material_id
            )));
        };

        mat.reserved_qty = mat.reserved_qty.saturating_sub(item.quantity);
        if opts.return_to_available {
            mat.available_qty = mat
                .available_qty
                .checked_add(item.quantity)
                .ok_or_else(|| {
                    DomainError::Internal(format!(
                        "available quantity overflow for material {}",
                        mat.id
                    ))
                })?;
        }
        mat.updated_at = opts.now;

        tx.update_material(mat).await?;
        tx.insert_movement(&NewStockMovement {
            material_id: mat.id,
            movement_type: opts.movement_type,
            delta_available: if opts.return_to_available {
                item.quantity
            } else {
                0
            },
            delta_reserved: -item.quantity,
            reservation_id: Some(reservation.id),
            actor_id: opts.actor_id,
            reason: opts.reason.to_string(),
            created_at: opts.now,
        })
        .await?;
    }
    Ok(())
}
