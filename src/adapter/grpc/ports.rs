use async_trait::async_trait;
use uuid::Uuid;

use crate::app::{MaterialsService, ReserveMaterialsInput, ReserveMaterialsOutput};
use crate::domain::errors::DomainError;
use crate::domain::model::{Claims, MaterialAvailabilityResult, Reservation, ReservationItem};

/// Narrow DIP port consumed by the Tonic gRPC adapter.
#[async_trait]
pub trait MaterialsGrpcUseCases: Send + Sync {
    async fn check_availability(
        &self,
        caller: &Claims,
        items: &[ReservationItem],
    ) -> Result<Vec<MaterialAvailabilityResult>, DomainError>;

    async fn reserve_materials(
        &self,
        caller: &Claims,
        input: ReserveMaterialsInput,
        correlation_id: &str,
    ) -> Result<ReserveMaterialsOutput, DomainError>;

    async fn consume_reservation(
        &self,
        caller: &Claims,
        reservation_id: Uuid,
        reason: &str,
        correlation_id: &str,
    ) -> Result<Reservation, DomainError>;

    async fn release_reservation(
        &self,
        caller: &Claims,
        reservation_id: Uuid,
        reason: &str,
        correlation_id: &str,
    ) -> Result<Reservation, DomainError>;

    async fn get_reservation(
        &self,
        caller: &Claims,
        id: Option<Uuid>,
        key: Option<&str>,
    ) -> Result<Reservation, DomainError>;
}

#[async_trait]
impl MaterialsGrpcUseCases for MaterialsService {
    async fn check_availability(
        &self,
        caller: &Claims,
        items: &[ReservationItem],
    ) -> Result<Vec<MaterialAvailabilityResult>, DomainError> {
        MaterialsService::check_availability(self, caller, items).await
    }

    async fn reserve_materials(
        &self,
        caller: &Claims,
        input: ReserveMaterialsInput,
        correlation_id: &str,
    ) -> Result<ReserveMaterialsOutput, DomainError> {
        MaterialsService::reserve_materials(self, caller, input, correlation_id).await
    }

    async fn consume_reservation(
        &self,
        caller: &Claims,
        reservation_id: Uuid,
        reason: &str,
        correlation_id: &str,
    ) -> Result<Reservation, DomainError> {
        MaterialsService::consume_reservation(self, caller, reservation_id, reason, correlation_id)
            .await
    }

    async fn release_reservation(
        &self,
        caller: &Claims,
        reservation_id: Uuid,
        reason: &str,
        correlation_id: &str,
    ) -> Result<Reservation, DomainError> {
        MaterialsService::release_reservation(self, caller, reservation_id, reason, correlation_id)
            .await
    }

    async fn get_reservation(
        &self,
        caller: &Claims,
        id: Option<Uuid>,
        key: Option<&str>,
    ) -> Result<Reservation, DomainError> {
        MaterialsService::get_reservation(self, caller, id, key).await
    }
}
