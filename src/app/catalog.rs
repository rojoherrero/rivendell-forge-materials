use chrono::{DateTime, Utc};
use uuid::Uuid;

use crate::domain::errors::DomainError;
use crate::domain::events::{EventMeta, OutboundMaterialEvent};
use crate::domain::model::{
    Claims, ListMaterialsFilter, Material, MovementType, NewStockMovement, Page,
};

use super::{CreateMaterialInput, MaterialsService, UpdateMaterialInput};

struct ValidatedCreate {
    code: String,
    name: String,
    notes: String,
}

impl MaterialsService {
    pub async fn list_materials(
        &self,
        _caller: &Claims,
        mut filter: ListMaterialsFilter,
    ) -> Result<Page<Material>, DomainError> {
        let (limit, offset) = Self::normalize_pagination(filter.limit, filter.offset)?;
        filter.limit = limit;
        filter.offset = offset;

        self.reader.list_materials(&filter).await
    }

    pub async fn get_material(&self, _caller: &Claims, id: Uuid) -> Result<Material, DomainError> {
        self.reader
            .find_material(id)
            .await?
            .ok_or_else(|| DomainError::NotFound("material not found".to_string()))
    }

    pub async fn create_material(
        &self,
        caller: &Claims,
        input: CreateMaterialInput,
        correlation_id: &str,
    ) -> Result<Material, DomainError> {
        if !caller.can_manage_catalog() {
            return Err(DomainError::Forbidden(
                "only steward or master_smith can create materials".to_string(),
            ));
        }

        let validated = validate_create_input(&input)?;
        let now = self.clock.now();
        let material = Material {
            id: Uuid::now_v7(),
            code: validated.code,
            name: validated.name,
            category: input.category,
            unit: input.unit,
            rarity: input.rarity,
            available_qty: input.initial_qty,
            reserved_qty: 0,
            low_stock_threshold: input.low_stock_threshold,
            notes: validated.notes,
            created_at: now,
            updated_at: now,
        };

        let mut tx = self.uow.begin_tx().await?;
        tx.insert_material(&material).await?;

        if material.available_qty > 0 {
            tx.insert_movement(&NewStockMovement {
                material_id: material.id,
                movement_type: MovementType::Restock,
                delta_available: material.available_qty,
                delta_reserved: 0,
                reservation_id: None,
                actor_id: Some(caller.identity_id),
                reason: "initial_stock".to_string(),
                created_at: now,
            })
            .await?;
        }

        tx.enqueue_event(OutboundMaterialEvent::Created {
            meta: EventMeta::new(now, correlation_id),
            material: material.clone(),
        })
        .await?;

        if material.is_low_stock() {
            Self::enqueue_low_stock_event(tx.as_mut(), &material, now, correlation_id).await?;
        }

        tx.commit().await?;
        Ok(material)
    }

    pub async fn update_material(
        &self,
        caller: &Claims,
        id: Uuid,
        input: UpdateMaterialInput,
    ) -> Result<Material, DomainError> {
        if !caller.can_manage_catalog() {
            return Err(DomainError::Forbidden(
                "only steward or master_smith can update materials".to_string(),
            ));
        }
        validate_update_input(&input)?;

        let now = self.clock.now();
        let mut tx = self.uow.begin_tx().await?;
        let locked = tx.find_materials_for_update(&[id]).await?;
        let mut mat = locked
            .into_iter()
            .next()
            .ok_or_else(|| DomainError::NotFound("material not found".to_string()))?;

        if apply_material_updates(&input, &mut mat, now) {
            tx.update_material(&mat).await?;
            tx.commit().await?;
        }
        Ok(mat)
    }
}

fn validate_create_input(input: &CreateMaterialInput) -> Result<ValidatedCreate, DomainError> {
    let code = input.code.trim().to_ascii_lowercase();
    let code_len = code.len();
    if !(2..=64).contains(&code_len)
        || !code
            .bytes()
            .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'_' || b == b'-')
    {
        return Err(DomainError::Validation(
            "code must be 2..64 lowercase alphanumeric, '_' or '-' characters".to_string(),
        ));
    }

    let name = input.name.trim().to_string();
    let name_len = name.chars().count();
    if name_len == 0 || name_len > 120 {
        return Err(DomainError::Validation(
            "name must be between 1 and 120 characters".to_string(),
        ));
    }
    if input.initial_qty < 0 {
        return Err(DomainError::Validation(
            "initial_qty must be >= 0".to_string(),
        ));
    }
    if input.low_stock_threshold < 0 {
        return Err(DomainError::Validation(
            "low_stock_threshold must be >= 0".to_string(),
        ));
    }

    let notes = input.notes.trim().to_string();
    if notes.chars().count() > 500 {
        return Err(DomainError::Validation(
            "notes must be at most 500 characters".to_string(),
        ));
    }

    Ok(ValidatedCreate { code, name, notes })
}

fn validate_update_input(input: &UpdateMaterialInput) -> Result<(), DomainError> {
    if let Some(ref name) = input.name {
        let len = name.trim().chars().count();
        if len == 0 || len > 120 {
            return Err(DomainError::Validation(
                "name must be between 1 and 120 characters".to_string(),
            ));
        }
    }
    if let Some(threshold) = input.low_stock_threshold {
        if threshold < 0 {
            return Err(DomainError::Validation(
                "low_stock_threshold must be >= 0".to_string(),
            ));
        }
    }
    if let Some(ref notes) = input.notes {
        if notes.trim().chars().count() > 500 {
            return Err(DomainError::Validation(
                "notes must be at most 500 characters".to_string(),
            ));
        }
    }
    Ok(())
}

fn apply_material_updates(
    input: &UpdateMaterialInput,
    mat: &mut Material,
    now: DateTime<Utc>,
) -> bool {
    let mut changed = false;

    if let Some(ref name) = input.name {
        let trimmed = name.trim();
        if mat.name != trimmed {
            mat.name = trimmed.to_string();
            changed = true;
        }
    }
    if let Some(rarity) = input.rarity {
        if mat.rarity != rarity {
            mat.rarity = rarity;
            changed = true;
        }
    }
    if let Some(threshold) = input.low_stock_threshold {
        if mat.low_stock_threshold != threshold {
            mat.low_stock_threshold = threshold;
            changed = true;
        }
    }
    if let Some(ref notes) = input.notes {
        let trimmed = notes.trim();
        if mat.notes != trimmed {
            mat.notes = trimmed.to_string();
            changed = true;
        }
    }

    if changed {
        mat.updated_at = now;
    }
    changed
}
