use std::future::Future;
use std::sync::Arc;

use async_trait::async_trait;
use opentelemetry::trace::Status as OtelStatus;
use tonic::metadata::MetadataMap;
use tonic::{Request, Response, Status};
use tracing::Instrument;
use tracing_opentelemetry::OpenTelemetrySpanExt;
use uuid::Uuid;

use crate::app::ReserveMaterialsInput;
use crate::domain::errors::DomainError;
use crate::domain::model::Claims;
use crate::domain::ports::TokenVerifier;
use crate::gen::forge::materials::v1 as pb;
use crate::gen::forge::materials::v1::materials_service_server::MaterialsService as GrpcMaterialsService;
use crate::observability::extract_grpc_metadata;

use super::mappers::{
    map_domain_error, parse_items, parse_optional_uuid, parse_required_uuid, to_pb_availability,
    to_pb_reservation,
};
use super::ports::MaterialsGrpcUseCases;

pub const GRPC_SERVICE_NAME: &str = "forge.materials.v1.MaterialsService";

#[derive(Clone)]
pub struct MaterialsGrpcService {
    service: Arc<dyn MaterialsGrpcUseCases>,
    verifier: Arc<dyn TokenVerifier>,
}

impl MaterialsGrpcService {
    pub fn new(service: Arc<dyn MaterialsGrpcUseCases>, verifier: Arc<dyn TokenVerifier>) -> Self {
        Self { service, verifier }
    }

    async fn authenticate(&self, metadata: &MetadataMap) -> Result<Claims, DomainError> {
        let authz = metadata
            .get("authorization")
            .and_then(|v| v.to_str().ok())
            .ok_or_else(|| {
                DomainError::Unauthorized("missing bearer authorization metadata".to_string())
            })?;

        let token = authz
            .strip_prefix("Bearer ")
            .or_else(|| authz.strip_prefix("bearer "))
            .map(str::trim)
            .filter(|t| !t.is_empty())
            .ok_or_else(|| {
                DomainError::Unauthorized("invalid bearer authorization metadata".to_string())
            })?;

        self.verifier.verify(token).await
    }

    #[allow(clippy::result_large_err)]
    async fn run_traced_rpc<T, F, Fut>(
        &self,
        method: &'static str,
        metadata: &MetadataMap,
        handler: F,
    ) -> Result<Response<T>, Status>
    where
        F: FnOnce(Claims, String) -> Fut,
        Fut: Future<Output = Result<T, DomainError>>,
    {
        let request_id = extract_request_id(metadata);
        let parent_cx = extract_grpc_metadata(metadata);
        let span_name = format!("{GRPC_SERVICE_NAME}/{method}");

        let span = tracing::info_span!(
            "grpc.server.request",
            otel.name = %span_name,
            otel.kind = "server",
            rpc.system = "grpc",
            rpc.service = GRPC_SERVICE_NAME,
            rpc.method = method,
            forge.request_id = %request_id,
            rpc.grpc.status_code = tracing::field::Empty,
            otel.status_code = tracing::field::Empty,
        );
        let _ = span.set_parent(parent_cx);

        let span_inner = span.clone();
        async move {
            let result = match self.authenticate(metadata).await {
                Ok(claims) => handler(claims, request_id).await.map_err(map_domain_error),
                Err(err) => Err(map_domain_error(err)),
            };

            match result {
                Ok(body) => {
                    span_inner.record("rpc.grpc.status_code", 0_i64);
                    Ok(Response::new(body))
                }
                Err(status) => {
                    span_inner.record("rpc.grpc.status_code", i64::from(status.code() as i32));
                    span_inner.record("otel.status_code", "ERROR");
                    span_inner.set_status(OtelStatus::error(status.message().to_string()));
                    Err(status)
                }
            }
        }
        .instrument(span)
        .await
    }
}

fn extract_request_id(metadata: &MetadataMap) -> String {
    metadata
        .get("x-request-id")
        .and_then(|v| v.to_str().ok())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(ToOwned::to_owned)
        .unwrap_or_else(|| Uuid::now_v7().to_string())
}

#[async_trait]
impl GrpcMaterialsService for MaterialsGrpcService {
    async fn check_availability(
        &self,
        request: Request<pb::CheckAvailabilityRequest>,
    ) -> Result<Response<pb::CheckAvailabilityResponse>, Status> {
        let (metadata, _ext, msg) = request.into_parts();
        let svc = Arc::clone(&self.service);
        self.run_traced_rpc(
            "CheckAvailability",
            &metadata,
            |claims, req_id| async move {
                let items = parse_items(&msg.items)?;
                let results = svc.check_availability(&claims, &items).await?;
                let all_sufficient = results.iter().all(|r| r.sufficient);
                let pb_items = results.iter().map(to_pb_availability).collect();
                tracing::info!(
                    all_sufficient,
                    request_id = %req_id,
                    "grpc CheckAvailability"
                );
                Ok(pb::CheckAvailabilityResponse {
                    all_sufficient,
                    items: pb_items,
                })
            },
        )
        .await
    }

    async fn reserve_materials(
        &self,
        request: Request<pb::ReserveMaterialsRequest>,
    ) -> Result<Response<pb::ReserveMaterialsResponse>, Status> {
        let (metadata, _ext, msg) = request.into_parts();
        let svc = Arc::clone(&self.service);
        self.run_traced_rpc("ReserveMaterials", &metadata, |claims, req_id| async move {
            let items = parse_items(&msg.items)?;
            let ttl_seconds = (msg.ttl_seconds != 0).then_some(msg.ttl_seconds);
            let output = svc
                .reserve_materials(
                    &claims,
                    ReserveMaterialsInput {
                        reservation_key: msg.reservation_key,
                        commission_id: msg.commission_id,
                        items,
                        ttl_seconds,
                        reason: msg.reason,
                    },
                    &req_id,
                )
                .await?;
            tracing::info!(
                reservation_id = %output.reservation.id,
                already_existed = output.already_existed,
                request_id = %req_id,
                "grpc ReserveMaterials"
            );
            Ok(pb::ReserveMaterialsResponse {
                reservation: Some(to_pb_reservation(&output.reservation)),
                already_existed: output.already_existed,
            })
        })
        .await
    }

    async fn consume_reservation(
        &self,
        request: Request<pb::ConsumeReservationRequest>,
    ) -> Result<Response<pb::ConsumeReservationResponse>, Status> {
        let (metadata, _ext, msg) = request.into_parts();
        let svc = Arc::clone(&self.service);
        self.run_traced_rpc(
            "ConsumeReservation",
            &metadata,
            |claims, req_id| async move {
                let id = parse_required_uuid(&msg.reservation_id, "reservation_id")?;
                let updated = svc
                    .consume_reservation(&claims, id, &msg.reason, &req_id)
                    .await?;
                tracing::info!(
                    reservation_id = %updated.id,
                    request_id = %req_id,
                    "grpc ConsumeReservation"
                );
                Ok(pb::ConsumeReservationResponse {
                    reservation: Some(to_pb_reservation(&updated)),
                })
            },
        )
        .await
    }

    async fn release_reservation(
        &self,
        request: Request<pb::ReleaseReservationRequest>,
    ) -> Result<Response<pb::ReleaseReservationResponse>, Status> {
        let (metadata, _ext, msg) = request.into_parts();
        let svc = Arc::clone(&self.service);
        self.run_traced_rpc(
            "ReleaseReservation",
            &metadata,
            |claims, req_id| async move {
                let id = parse_required_uuid(&msg.reservation_id, "reservation_id")?;
                let updated = svc
                    .release_reservation(&claims, id, &msg.reason, &req_id)
                    .await?;
                tracing::info!(
                    reservation_id = %updated.id,
                    request_id = %req_id,
                    "grpc ReleaseReservation"
                );
                Ok(pb::ReleaseReservationResponse {
                    reservation: Some(to_pb_reservation(&updated)),
                })
            },
        )
        .await
    }

    async fn get_reservation(
        &self,
        request: Request<pb::GetReservationRequest>,
    ) -> Result<Response<pb::GetReservationResponse>, Status> {
        let (metadata, _ext, msg) = request.into_parts();
        let svc = Arc::clone(&self.service);
        self.run_traced_rpc("GetReservation", &metadata, |claims, _req_id| async move {
            let id = parse_optional_uuid(&msg.reservation_id, "reservation_id")?;
            let key =
                (!msg.reservation_key.trim().is_empty()).then_some(msg.reservation_key.as_str());
            let found = svc.get_reservation(&claims, id, key).await?;
            Ok(pb::GetReservationResponse {
                reservation: Some(to_pb_reservation(&found)),
            })
        })
        .await
    }
}
