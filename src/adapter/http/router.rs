use std::sync::Arc;

use async_trait::async_trait;
use axum::http::HeaderName;
use axum::middleware;
use axum::routing::{get, post};
use axum::Router;
use tower_http::request_id::{MakeRequestUuid, PropagateRequestIdLayer, SetRequestIdLayer};
use uuid::Uuid;

use crate::adapter::http::handlers;
use crate::adapter::http::tracing_middleware::trace_http_request;
use crate::app::{AdjustStockInput, CreateMaterialInput, MaterialsService, UpdateMaterialInput};
use crate::domain::errors::DomainError;
use crate::domain::model::{
    Claims, ListMaterialsFilter, ListReservationsFilter, Material, Page, Reservation, StockMovement,
};
use crate::domain::ports::{ReadinessChecker, TokenVerifier};

/// Narrow DIP port consumed by the HTTP adapter.
#[async_trait]
pub trait MaterialsHttpUseCases: Send + Sync {
    async fn list_materials(
        &self,
        caller: &Claims,
        filter: ListMaterialsFilter,
    ) -> Result<Page<Material>, DomainError>;

    async fn get_material(&self, caller: &Claims, id: Uuid) -> Result<Material, DomainError>;

    async fn create_material(
        &self,
        caller: &Claims,
        input: CreateMaterialInput,
        correlation_id: &str,
    ) -> Result<Material, DomainError>;

    async fn update_material(
        &self,
        caller: &Claims,
        id: Uuid,
        input: UpdateMaterialInput,
    ) -> Result<Material, DomainError>;

    async fn adjust_stock(
        &self,
        caller: &Claims,
        input: AdjustStockInput,
        correlation_id: &str,
    ) -> Result<Material, DomainError>;

    async fn list_movements(
        &self,
        caller: &Claims,
        material_id: Uuid,
        limit: i64,
        offset: i64,
    ) -> Result<Page<StockMovement>, DomainError>;

    async fn list_reservations(
        &self,
        caller: &Claims,
        filter: ListReservationsFilter,
    ) -> Result<Page<Reservation>, DomainError>;
}

#[async_trait]
impl MaterialsHttpUseCases for MaterialsService {
    async fn list_materials(
        &self,
        caller: &Claims,
        filter: ListMaterialsFilter,
    ) -> Result<Page<Material>, DomainError> {
        MaterialsService::list_materials(self, caller, filter).await
    }

    async fn get_material(&self, caller: &Claims, id: Uuid) -> Result<Material, DomainError> {
        MaterialsService::get_material(self, caller, id).await
    }

    async fn create_material(
        &self,
        caller: &Claims,
        input: CreateMaterialInput,
        correlation_id: &str,
    ) -> Result<Material, DomainError> {
        MaterialsService::create_material(self, caller, input, correlation_id).await
    }

    async fn update_material(
        &self,
        caller: &Claims,
        id: Uuid,
        input: UpdateMaterialInput,
    ) -> Result<Material, DomainError> {
        MaterialsService::update_material(self, caller, id, input).await
    }

    async fn adjust_stock(
        &self,
        caller: &Claims,
        input: AdjustStockInput,
        correlation_id: &str,
    ) -> Result<Material, DomainError> {
        MaterialsService::adjust_stock(self, caller, input, correlation_id).await
    }

    async fn list_movements(
        &self,
        caller: &Claims,
        material_id: Uuid,
        limit: i64,
        offset: i64,
    ) -> Result<Page<StockMovement>, DomainError> {
        MaterialsService::list_movements(self, caller, material_id, limit, offset).await
    }

    async fn list_reservations(
        &self,
        caller: &Claims,
        filter: ListReservationsFilter,
    ) -> Result<Page<Reservation>, DomainError> {
        MaterialsService::list_reservations(self, caller, filter).await
    }
}

#[derive(Clone)]
pub struct AppState {
    pub materials_service: Arc<dyn MaterialsHttpUseCases>,
    pub token_verifier: Arc<dyn TokenVerifier>,
    pub readiness: Arc<dyn ReadinessChecker>,
}

pub fn build_router(state: AppState) -> Router {
    let x_request_id = HeaderName::from_static("x-request-id");

    Router::new()
        .route("/healthz", get(handlers::healthz))
        .route("/readyz", get(handlers::readyz))
        .route(
            "/v1/materials",
            get(handlers::list_materials).post(handlers::create_material),
        )
        .route(
            "/v1/materials/reservations",
            get(handlers::list_reservations),
        )
        .route(
            "/v1/materials/{material_id}",
            get(handlers::get_material).patch(handlers::update_material),
        )
        .route(
            "/v1/materials/{material_id}/adjustments",
            post(handlers::adjust_stock),
        )
        .route(
            "/v1/materials/{material_id}/movements",
            get(handlers::list_movements),
        )
        .with_state(state)
        .route_layer(middleware::from_fn(trace_http_request))
        .layer(PropagateRequestIdLayer::new(x_request_id.clone()))
        .layer(SetRequestIdLayer::new(x_request_id, MakeRequestUuid))
}
