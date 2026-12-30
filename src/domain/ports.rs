use async_trait::async_trait;
use chrono::{DateTime, Utc};
use uuid::Uuid;

use super::errors::DomainError;
use super::events::OutboundMaterialEvent;
use super::model::{
    Claims, ListMaterialsFilter, ListReservationsFilter, Material, NewStockMovement, Page,
    Reservation, ReservationStatus, StockMovement,
};

/// Read-only query port (SOLID ISP) backed directly by the connection pool
/// so read operations execute with zero `BEGIN`/`ROLLBACK` transaction overhead.
#[async_trait]
pub trait MaterialsReader: Send + Sync {
    async fn list_materials(
        &self,
        filter: &ListMaterialsFilter,
    ) -> Result<Page<Material>, DomainError>;
    async fn find_material(&self, id: Uuid) -> Result<Option<Material>, DomainError>;
    async fn find_materials_by_ids(&self, ids: &[Uuid]) -> Result<Vec<Material>, DomainError>;
    async fn list_movements(
        &self,
        material_id: Uuid,
        limit: i64,
        offset: i64,
    ) -> Result<Page<StockMovement>, DomainError>;
    async fn find_reservation_by_id(&self, id: Uuid) -> Result<Option<Reservation>, DomainError>;
    async fn find_reservation_by_key(&self, key: &str) -> Result<Option<Reservation>, DomainError>;
    async fn list_reservations(
        &self,
        filter: &ListReservationsFilter,
    ) -> Result<Page<Reservation>, DomainError>;
}

/// Scoped database transaction handle (`TxScope` per ADR 0005) reserved for
/// atomic mutations and `SELECT ... FOR UPDATE` locking.
/// Dropping a `MaterialsTx` without calling `.commit().await` rolls back automatically.
#[async_trait]
pub trait MaterialsTx: Send {
    async fn count_materials(&mut self) -> Result<i64, DomainError>;
    async fn find_materials_for_update(
        &mut self,
        ids: &[Uuid],
    ) -> Result<Vec<Material>, DomainError>;
    async fn insert_material(&mut self, material: &Material) -> Result<(), DomainError>;
    async fn update_material(&mut self, material: &Material) -> Result<(), DomainError>;

    async fn insert_movement(&mut self, movement: &NewStockMovement) -> Result<(), DomainError>;

    async fn find_reservation_by_key(
        &mut self,
        key: &str,
    ) -> Result<Option<Reservation>, DomainError>;
    async fn find_reservation_for_update(
        &mut self,
        id: Uuid,
    ) -> Result<Option<Reservation>, DomainError>;
    async fn insert_reservation(&mut self, reservation: &Reservation) -> Result<(), DomainError>;
    async fn update_reservation_status(
        &mut self,
        id: Uuid,
        status: ReservationStatus,
        reason: &str,
        updated_at: DateTime<Utc>,
        resolved_at: DateTime<Utc>,
    ) -> Result<(), DomainError>;
    async fn find_expired_reservations_for_update(
        &mut self,
        now: DateTime<Utc>,
        limit: i64,
    ) -> Result<Vec<Reservation>, DomainError>;

    /// Atomically enqueues an outbound domain event in `outbox_events` inside
    /// the current database transaction.
    async fn enqueue_event(&mut self, event: OutboundMaterialEvent) -> Result<(), DomainError>;

    async fn commit(self: Box<Self>) -> Result<(), DomainError>;
}

/// Outbound UnitOfWork port creating scoped transactional handles.
#[async_trait]
pub trait UnitOfWork: Send + Sync {
    async fn begin_tx(&self) -> Result<Box<dyn MaterialsTx>, DomainError>;
}

/// Outbound stateless token verifier port (implemented via cached Ed25519 JWKS).
#[async_trait]
pub trait TokenVerifier: Send + Sync {
    async fn verify(&self, token: &str) -> Result<Claims, DomainError>;
}

/// Outbound dependency readiness checker for `/readyz`.
#[async_trait]
pub trait ReadinessChecker: Send + Sync {
    async fn check_ready(&self) -> Result<(), DomainError>;
}

/// Injectable UTC clock for deterministic application tests (DIP).
pub trait Clock: Send + Sync {
    fn now(&self) -> DateTime<Utc>;
}

#[derive(Debug, Default, Clone, Copy)]
pub struct SystemClock;

impl Clock for SystemClock {
    fn now(&self) -> DateTime<Utc> {
        Utc::now()
    }
}
