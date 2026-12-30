use async_trait::async_trait;
use uuid::Uuid;

use crate::domain::errors::DomainError;
use crate::domain::model::{
    ListMaterialsFilter, ListReservationsFilter, Material, Page, Reservation, StockMovement,
};
use crate::domain::ports::MaterialsReader;

use super::FakeStore;

#[async_trait]
impl MaterialsReader for FakeStore {
    async fn list_materials(
        &self,
        filter: &ListMaterialsFilter,
    ) -> Result<Page<Material>, DomainError> {
        let state = self.state.lock().unwrap();
        let mut items: Vec<Material> = state
            .materials
            .values()
            .filter(|m| filter.category.is_none_or(|c| m.category == c))
            .filter(|m| filter.rarity.is_none_or(|r| m.rarity == r))
            .filter(|m| {
                filter
                    .low_stock_only
                    .is_none_or(|low| !low || m.is_low_stock())
            })
            .cloned()
            .collect();
        items.sort_by(|a, b| a.code.cmp(&b.code));
        let total = items.len() as i64;
        let paged = items
            .into_iter()
            .skip(filter.offset as usize)
            .take(filter.limit as usize)
            .collect();
        Ok(Page {
            items: paged,
            total,
        })
    }

    async fn find_material(&self, id: Uuid) -> Result<Option<Material>, DomainError> {
        Ok(self.state.lock().unwrap().materials.get(&id).cloned())
    }

    async fn find_materials_by_ids(&self, ids: &[Uuid]) -> Result<Vec<Material>, DomainError> {
        let state = self.state.lock().unwrap();
        Ok(ids
            .iter()
            .filter_map(|id| state.materials.get(id).cloned())
            .collect())
    }

    async fn list_movements(
        &self,
        material_id: Uuid,
        limit: i64,
        offset: i64,
    ) -> Result<Page<StockMovement>, DomainError> {
        let state = self.state.lock().unwrap();
        let mut items: Vec<StockMovement> = state
            .movements
            .iter()
            .filter(|m| m.material_id == material_id)
            .cloned()
            .collect();
        items.sort_by_key(|a| std::cmp::Reverse(a.id));
        let total = items.len() as i64;
        let paged = items
            .into_iter()
            .skip(offset as usize)
            .take(limit as usize)
            .collect();
        Ok(Page {
            items: paged,
            total,
        })
    }

    async fn find_reservation_by_id(&self, id: Uuid) -> Result<Option<Reservation>, DomainError> {
        Ok(self.state.lock().unwrap().reservations.get(&id).cloned())
    }

    async fn find_reservation_by_key(&self, key: &str) -> Result<Option<Reservation>, DomainError> {
        Ok(self
            .state
            .lock()
            .unwrap()
            .reservations
            .values()
            .find(|r| r.reservation_key == key)
            .cloned())
    }

    async fn list_reservations(
        &self,
        filter: &ListReservationsFilter,
    ) -> Result<Page<Reservation>, DomainError> {
        let state = self.state.lock().unwrap();
        let mut items: Vec<Reservation> = state
            .reservations
            .values()
            .filter(|r| filter.status.is_none_or(|s| r.status == s))
            .filter(|r| {
                filter
                    .commission_id
                    .as_deref()
                    .is_none_or(|c| r.commission_id == c)
            })
            .cloned()
            .collect();
        items.sort_by_key(|a| std::cmp::Reverse(a.created_at));
        let total = items.len() as i64;
        let paged = items
            .into_iter()
            .skip(filter.offset as usize)
            .take(filter.limit as usize)
            .collect();
        Ok(Page {
            items: paged,
            total,
        })
    }
}
