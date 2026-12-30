use uuid::Uuid;

use crate::domain::errors::DomainError;
use crate::domain::events::{EventMeta, OutboundMaterialEvent};
use crate::domain::model::{Claims, Material, MovementType, NewStockMovement, Page, StockMovement};

use super::{AdjustStockInput, MaterialsService};

impl MaterialsService {
    pub async fn adjust_stock(
        &self,
        caller: &Claims,
        input: AdjustStockInput,
        correlation_id: &str,
    ) -> Result<Material, DomainError> {
        if !caller.can_manage_catalog() {
            return Err(DomainError::Forbidden(
                "only steward or master_smith can adjust stock".to_string(),
            ));
        }
        let trimmed_reason =
            validate_adjust_stock_input(input.movement_type, input.delta, &input.reason)?;

        let now = self.clock.now();
        let mut tx = self.uow.begin_tx().await?;
        let locked = tx.find_materials_for_update(&[input.material_id]).await?;
        let mut mat = locked
            .into_iter()
            .next()
            .ok_or_else(|| DomainError::NotFound("material not found".to_string()))?;

        let was_low = mat.is_low_stock();
        let next_available = mat.available_qty.checked_add(input.delta).ok_or_else(|| {
            DomainError::Validation("stock quantity arithmetic overflow".to_string())
        })?;
        if next_available < 0 {
            return Err(DomainError::InsufficientStock {
                material_id: mat.id,
                requested: input.delta.saturating_neg(),
                available: mat.available_qty,
            });
        }

        mat.available_qty = next_available;
        mat.updated_at = now;
        tx.update_material(&mat).await?;
        tx.insert_movement(&NewStockMovement {
            material_id: mat.id,
            movement_type: input.movement_type,
            delta_available: input.delta,
            delta_reserved: 0,
            reservation_id: None,
            actor_id: Some(caller.identity_id),
            reason: trimmed_reason.clone(),
            created_at: now,
        })
        .await?;
        tx.enqueue_event(OutboundMaterialEvent::StockAdjusted {
            meta: EventMeta::new(now, correlation_id),
            material_id: mat.id,
            code: mat.code.clone(),
            movement_type: input.movement_type,
            delta_available: input.delta,
            available_after: mat.available_qty,
            reason: trimmed_reason,
        })
        .await?;

        if !was_low && mat.is_low_stock() {
            Self::enqueue_low_stock_event(tx.as_mut(), &mat, now, correlation_id).await?;
        }

        tx.commit().await?;
        Ok(mat)
    }

    pub async fn list_movements(
        &self,
        caller: &Claims,
        material_id: Uuid,
        limit: i64,
        offset: i64,
    ) -> Result<Page<StockMovement>, DomainError> {
        if !caller.is_forge_staff() {
            return Err(DomainError::Forbidden(
                "only forge staff can view stock movement history".to_string(),
            ));
        }
        let (final_limit, final_offset) = Self::normalize_pagination(limit, offset)?;

        if self.reader.find_material(material_id).await?.is_none() {
            return Err(DomainError::NotFound("material not found".to_string()));
        }
        self.reader
            .list_movements(material_id, final_limit, final_offset)
            .await
    }
}

fn validate_adjust_stock_input(
    movement_type: MovementType,
    delta: i64,
    reason: &str,
) -> Result<String, DomainError> {
    if !matches!(
        movement_type,
        MovementType::Restock | MovementType::Adjustment
    ) {
        return Err(DomainError::Validation(
            "movement_type must be 'restock' or 'adjustment'".to_string(),
        ));
    }
    if delta == 0 {
        return Err(DomainError::Validation("delta must not be 0".to_string()));
    }
    if movement_type == MovementType::Restock && delta < 0 {
        return Err(DomainError::Validation(
            "restock delta must be positive".to_string(),
        ));
    }

    let trimmed = reason.trim().to_string();
    let len = trimmed.chars().count();
    if len == 0 || len > 256 {
        return Err(DomainError::Validation(
            "reason must be between 1 and 256 characters".to_string(),
        ));
    }
    Ok(trimmed)
}
