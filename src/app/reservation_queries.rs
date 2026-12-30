use std::collections::HashMap;

use uuid::Uuid;

use crate::domain::errors::DomainError;
use crate::domain::model::{
    Claims, ListReservationsFilter, Material, MaterialAvailabilityResult, Page, Reservation,
    ReservationItem,
};

use super::MaterialsService;

impl MaterialsService {
    pub async fn list_reservations(
        &self,
        caller: &Claims,
        mut filter: ListReservationsFilter,
    ) -> Result<Page<Reservation>, DomainError> {
        if !caller.is_forge_staff() {
            return Err(DomainError::Forbidden(
                "only forge staff can view reservations".to_string(),
            ));
        }
        let (limit, offset) = Self::normalize_pagination(filter.limit, filter.offset)?;
        filter.limit = limit;
        filter.offset = offset;

        self.reader.list_reservations(&filter).await
    }

    pub async fn get_reservation(
        &self,
        caller: &Claims,
        id: Option<Uuid>,
        key: Option<&str>,
    ) -> Result<Reservation, DomainError> {
        if !caller.is_forge_staff() {
            return Err(DomainError::Forbidden(
                "only forge staff can view reservations".to_string(),
            ));
        }

        if let Some(reservation_id) = id {
            return self
                .reader
                .find_reservation_by_id(reservation_id)
                .await?
                .ok_or_else(|| DomainError::NotFound("reservation not found".to_string()));
        }

        let trimmed_key = key.map(str::trim).unwrap_or_default();
        if trimmed_key.is_empty() {
            return Err(DomainError::Validation(
                "either reservation_id or reservation_key is required".to_string(),
            ));
        }
        self.reader
            .find_reservation_by_key(trimmed_key)
            .await?
            .ok_or_else(|| DomainError::NotFound("reservation not found".to_string()))
    }

    pub async fn check_availability(
        &self,
        caller: &Claims,
        items: &[ReservationItem],
    ) -> Result<Vec<MaterialAvailabilityResult>, DomainError> {
        if !caller.is_forge_staff() {
            return Err(DomainError::Forbidden(
                "only forge staff can check internal stock availability".to_string(),
            ));
        }
        let merged = Self::merge_and_validate_items(items)?;

        let ids: Vec<Uuid> = merged.iter().map(|i| i.material_id).collect();
        let fetched = self.reader.find_materials_by_ids(&ids).await?;
        let by_id: HashMap<Uuid, Material> = fetched.into_iter().map(|m| (m.id, m)).collect();

        let mut results = Vec::with_capacity(merged.len());
        for item in merged {
            let mat = by_id.get(&item.material_id);
            let available = mat.map(|m| m.available_qty).unwrap_or(0);
            let found = mat.is_some();
            results.push(MaterialAvailabilityResult {
                material_id: item.material_id,
                requested_quantity: item.quantity,
                available_quantity: available,
                sufficient: found && available >= item.quantity,
                found,
            });
        }
        Ok(results)
    }
}
