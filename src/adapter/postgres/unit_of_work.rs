use std::sync::Arc;

use async_trait::async_trait;
use chrono::{DateTime, Utc};
use sqlx::{PgPool, Postgres, Transaction};
use tokio::sync::Notify;
use uuid::Uuid;

use crate::domain::errors::DomainError;
use crate::domain::events::OutboundMaterialEvent;
use crate::domain::model::{
    ListMaterialsFilter, ListReservationsFilter, Material, NewStockMovement, Page, Reservation,
    ReservationStatus, StockMovement,
};
use crate::domain::ports::{MaterialsReader, MaterialsTx, UnitOfWork};

use super::{materials_repo, movements_repo, outbox_repo, reservations_repo};

/// Pool-backed read-only adapter implementing [`MaterialsReader`] without
/// `BEGIN`/`ROLLBACK` transaction overhead.
#[derive(Clone)]
pub struct PostgresMaterialsReader {
    pool: PgPool,
}

impl PostgresMaterialsReader {
    pub fn new(pool: PgPool) -> Self {
        Self { pool }
    }
}

#[async_trait]
impl MaterialsReader for PostgresMaterialsReader {
    async fn list_materials(
        &self,
        filter: &ListMaterialsFilter,
    ) -> Result<Page<Material>, DomainError> {
        let mut conn = self
            .pool
            .acquire()
            .await
            .map_err(|e| DomainError::Internal(format!("acquire postgres conn: {e}")))?;
        materials_repo::list_materials(&mut conn, filter).await
    }

    async fn find_material(&self, id: Uuid) -> Result<Option<Material>, DomainError> {
        materials_repo::find_material(&self.pool, id).await
    }

    async fn find_materials_by_ids(&self, ids: &[Uuid]) -> Result<Vec<Material>, DomainError> {
        materials_repo::find_materials_by_ids(&self.pool, ids).await
    }

    async fn list_movements(
        &self,
        material_id: Uuid,
        limit: i64,
        offset: i64,
    ) -> Result<Page<StockMovement>, DomainError> {
        let mut conn = self
            .pool
            .acquire()
            .await
            .map_err(|e| DomainError::Internal(format!("acquire postgres conn: {e}")))?;
        movements_repo::list_movements(&mut conn, material_id, limit, offset).await
    }

    async fn find_reservation_by_id(&self, id: Uuid) -> Result<Option<Reservation>, DomainError> {
        let mut conn = self
            .pool
            .acquire()
            .await
            .map_err(|e| DomainError::Internal(format!("acquire postgres conn: {e}")))?;
        reservations_repo::find_reservation_by_id(&mut conn, id).await
    }

    async fn find_reservation_by_key(&self, key: &str) -> Result<Option<Reservation>, DomainError> {
        let mut conn = self
            .pool
            .acquire()
            .await
            .map_err(|e| DomainError::Internal(format!("acquire postgres conn: {e}")))?;
        reservations_repo::find_reservation_by_key(&mut conn, key).await
    }

    async fn list_reservations(
        &self,
        filter: &ListReservationsFilter,
    ) -> Result<Page<Reservation>, DomainError> {
        let mut conn = self
            .pool
            .acquire()
            .await
            .map_err(|e| DomainError::Internal(format!("acquire postgres conn: {e}")))?;
        reservations_repo::list_reservations(&mut conn, filter).await
    }
}

/// Transactional Unit of Work creating [`MaterialsTx`] handles and notifying
/// `OutboxRelay` immediately after a commit that enqueued at least one event.
#[derive(Clone)]
pub struct PostgresUnitOfWork {
    pool: PgPool,
    outbox_notify: Option<Arc<Notify>>,
}

impl PostgresUnitOfWork {
    pub fn new(pool: PgPool) -> Self {
        Self {
            pool,
            outbox_notify: None,
        }
    }

    pub fn with_outbox_notify(pool: PgPool, outbox_notify: Arc<Notify>) -> Self {
        Self {
            pool,
            outbox_notify: Some(outbox_notify),
        }
    }
}

#[async_trait]
impl UnitOfWork for PostgresUnitOfWork {
    async fn begin_tx(&self) -> Result<Box<dyn MaterialsTx>, DomainError> {
        let tx = self
            .pool
            .begin()
            .await
            .map_err(|e| DomainError::Internal(format!("begin postgres tx: {e}")))?;

        Ok(Box::new(PostgresMaterialsTx {
            tx,
            outbox_notify: self.outbox_notify.clone(),
            enqueued: false,
        }))
    }
}

struct PostgresMaterialsTx {
    tx: Transaction<'static, Postgres>,
    outbox_notify: Option<Arc<Notify>>,
    enqueued: bool,
}

#[async_trait]
impl MaterialsTx for PostgresMaterialsTx {
    async fn count_materials(&mut self) -> Result<i64, DomainError> {
        materials_repo::count_materials(&mut *self.tx).await
    }

    async fn find_materials_for_update(
        &mut self,
        ids: &[Uuid],
    ) -> Result<Vec<Material>, DomainError> {
        materials_repo::find_materials_for_update(&mut *self.tx, ids).await
    }

    async fn insert_material(&mut self, material: &Material) -> Result<(), DomainError> {
        materials_repo::insert_material(&mut *self.tx, material).await
    }

    async fn update_material(&mut self, material: &Material) -> Result<(), DomainError> {
        materials_repo::update_material(&mut *self.tx, material).await
    }

    async fn insert_movement(&mut self, movement: &NewStockMovement) -> Result<(), DomainError> {
        movements_repo::insert_movement(&mut *self.tx, movement).await
    }

    async fn find_reservation_by_key(
        &mut self,
        key: &str,
    ) -> Result<Option<Reservation>, DomainError> {
        reservations_repo::find_reservation_by_key(&mut self.tx, key).await
    }

    async fn find_reservation_for_update(
        &mut self,
        id: Uuid,
    ) -> Result<Option<Reservation>, DomainError> {
        reservations_repo::find_reservation_for_update(&mut self.tx, id).await
    }

    async fn insert_reservation(&mut self, reservation: &Reservation) -> Result<(), DomainError> {
        reservations_repo::insert_reservation(&mut self.tx, reservation).await
    }

    async fn update_reservation_status(
        &mut self,
        id: Uuid,
        status: ReservationStatus,
        reason: &str,
        updated_at: DateTime<Utc>,
        resolved_at: DateTime<Utc>,
    ) -> Result<(), DomainError> {
        reservations_repo::update_reservation_status(
            &mut *self.tx,
            id,
            status,
            reason,
            updated_at,
            resolved_at,
        )
        .await
    }

    async fn find_expired_reservations_for_update(
        &mut self,
        now: DateTime<Utc>,
        limit: i64,
    ) -> Result<Vec<Reservation>, DomainError> {
        reservations_repo::find_expired_reservations_for_update(&mut self.tx, now, limit).await
    }

    async fn enqueue_event(&mut self, event: OutboundMaterialEvent) -> Result<(), DomainError> {
        outbox_repo::enqueue_outbox_event(&mut *self.tx, &event).await?;
        self.enqueued = true;
        Ok(())
    }

    async fn commit(self: Box<Self>) -> Result<(), DomainError> {
        self.tx
            .commit()
            .await
            .map_err(|e| DomainError::Internal(format!("commit postgres tx: {e}")))?;

        if self.enqueued {
            if let Some(notify) = self.outbox_notify {
                notify.notify_one();
            }
        }
        Ok(())
    }
}
