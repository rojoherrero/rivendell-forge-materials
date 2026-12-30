use std::sync::{Arc, Mutex};

use async_trait::async_trait;
use chrono::{DateTime, Utc};
use uuid::Uuid;

use crate::domain::errors::DomainError;
use crate::domain::events::OutboundMaterialEvent;
use crate::domain::model::{
    Material, NewStockMovement, Reservation, ReservationStatus, StockMovement,
};
use crate::domain::ports::{MaterialsTx, UnitOfWork};

use super::{FakeStore, StoreState};

#[async_trait]
impl UnitOfWork for FakeStore {
    async fn begin_tx(&self) -> Result<Box<dyn MaterialsTx>, DomainError> {
        let staged = self.state.lock().unwrap().clone();
        Ok(Box::new(FakeTx {
            store: Arc::clone(&self.state),
            staged,
        }))
    }
}

struct FakeTx {
    store: Arc<Mutex<StoreState>>,
    staged: StoreState,
}

#[async_trait]
impl MaterialsTx for FakeTx {
    async fn count_materials(&mut self) -> Result<i64, DomainError> {
        Ok(self.staged.materials.len() as i64)
    }

    async fn find_materials_for_update(
        &mut self,
        ids: &[Uuid],
    ) -> Result<Vec<Material>, DomainError> {
        self.store
            .lock()
            .unwrap()
            .locked_id_batches
            .push(ids.to_vec());
        self.staged.locked_id_batches.push(ids.to_vec());
        Ok(ids
            .iter()
            .filter_map(|id| self.staged.materials.get(id).cloned())
            .collect())
    }

    async fn insert_material(&mut self, material: &Material) -> Result<(), DomainError> {
        if self
            .staged
            .materials
            .values()
            .any(|m| m.code == material.code)
        {
            return Err(DomainError::Conflict(format!(
                "material with code '{}' already exists",
                material.code
            )));
        }
        self.staged.materials.insert(material.id, material.clone());
        Ok(())
    }

    async fn update_material(&mut self, material: &Material) -> Result<(), DomainError> {
        if !self.staged.materials.contains_key(&material.id) {
            return Err(DomainError::NotFound("material not found".to_string()));
        }
        self.staged.materials.insert(material.id, material.clone());
        Ok(())
    }

    async fn insert_movement(&mut self, movement: &NewStockMovement) -> Result<(), DomainError> {
        self.staged.next_movement_id += 1;
        self.staged.movements.push(StockMovement {
            id: self.staged.next_movement_id,
            material_id: movement.material_id,
            movement_type: movement.movement_type,
            delta_available: movement.delta_available,
            delta_reserved: movement.delta_reserved,
            reservation_id: movement.reservation_id,
            actor_id: movement.actor_id,
            reason: movement.reason.clone(),
            created_at: movement.created_at,
        });
        Ok(())
    }

    async fn find_reservation_by_key(
        &mut self,
        key: &str,
    ) -> Result<Option<Reservation>, DomainError> {
        Ok(self
            .staged
            .reservations
            .values()
            .find(|r| r.reservation_key == key)
            .cloned())
    }

    async fn find_reservation_for_update(
        &mut self,
        id: Uuid,
    ) -> Result<Option<Reservation>, DomainError> {
        Ok(self.staged.reservations.get(&id).cloned())
    }

    async fn insert_reservation(&mut self, reservation: &Reservation) -> Result<(), DomainError> {
        {
            let mut store = self.store.lock().unwrap();
            if let Some(winner) = store.race_winner_on_insert.take() {
                store.reservations.insert(winner.id, winner);
                return Err(DomainError::Conflict(
                    "duplicate reservation_key".to_string(),
                ));
            }
        }

        if self
            .staged
            .reservations
            .values()
            .any(|r| r.reservation_key == reservation.reservation_key)
        {
            return Err(DomainError::Conflict(
                "duplicate reservation_key".to_string(),
            ));
        }
        self.staged
            .reservations
            .insert(reservation.id, reservation.clone());
        Ok(())
    }

    async fn update_reservation_status(
        &mut self,
        id: Uuid,
        status: ReservationStatus,
        reason: &str,
        updated_at: DateTime<Utc>,
        resolved_at: DateTime<Utc>,
    ) -> Result<(), DomainError> {
        let Some(res) = self.staged.reservations.get_mut(&id) else {
            return Err(DomainError::NotFound("reservation not found".to_string()));
        };
        res.status = status;
        res.reason = reason.to_string();
        res.updated_at = updated_at;
        res.resolved_at = Some(resolved_at);
        Ok(())
    }

    async fn find_expired_reservations_for_update(
        &mut self,
        now: DateTime<Utc>,
        limit: i64,
    ) -> Result<Vec<Reservation>, DomainError> {
        let mut expired: Vec<Reservation> = self
            .staged
            .reservations
            .values()
            .filter(|r| {
                r.status == ReservationStatus::Reserved
                    && r.expires_at.is_some_and(|exp| exp <= now)
            })
            .cloned()
            .collect();
        expired.sort_by_key(|r| r.expires_at);
        expired.truncate(limit as usize);
        Ok(expired)
    }

    async fn enqueue_event(&mut self, event: OutboundMaterialEvent) -> Result<(), DomainError> {
        self.staged.events.push(event);
        Ok(())
    }

    async fn commit(self: Box<Self>) -> Result<(), DomainError> {
        let mut guard = self.store.lock().unwrap();
        let locked_batches = guard.locked_id_batches.clone();
        *guard = self.staged;
        guard.locked_id_batches = locked_batches;
        Ok(())
    }
}
