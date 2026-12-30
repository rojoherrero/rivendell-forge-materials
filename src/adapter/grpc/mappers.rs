use tonic::Status;
use uuid::Uuid;

use crate::adapter::nats::codec::{to_pb_quantity, to_pb_reservation_status, to_pb_timestamp};
use crate::domain::errors::DomainError;
use crate::domain::model::{MaterialAvailabilityResult, Reservation, ReservationItem};
use crate::gen::forge::materials::v1 as pb;

pub(crate) fn parse_items(
    items: &[pb::MaterialQuantity],
) -> Result<Vec<ReservationItem>, DomainError> {
    items
        .iter()
        .map(|item| {
            let material_id = Uuid::parse_str(item.material_id.trim()).map_err(|_| {
                DomainError::Validation(format!("invalid material_id UUID: {}", item.material_id))
            })?;
            Ok(ReservationItem {
                material_id,
                quantity: item.quantity,
            })
        })
        .collect()
}

pub(crate) fn parse_required_uuid(raw: &str, field: &str) -> Result<Uuid, DomainError> {
    Uuid::parse_str(raw.trim())
        .map_err(|_| DomainError::Validation(format!("invalid {field} UUID")))
}

pub(crate) fn parse_optional_uuid(raw: &str, field: &str) -> Result<Option<Uuid>, DomainError> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Ok(None);
    }
    parse_required_uuid(trimmed, field).map(Some)
}

pub(crate) fn to_pb_availability(
    result: &MaterialAvailabilityResult,
) -> pb::MaterialAvailabilityItem {
    pb::MaterialAvailabilityItem {
        material_id: result.material_id.to_string(),
        requested_quantity: result.requested_quantity,
        available_quantity: result.available_quantity,
        sufficient: result.sufficient,
        found: result.found,
    }
}

pub(crate) fn to_pb_reservation(r: &Reservation) -> pb::Reservation {
    pb::Reservation {
        reservation_id: r.id.to_string(),
        reservation_key: r.reservation_key.clone(),
        commission_id: r.commission_id.clone(),
        status: to_pb_reservation_status(r.status),
        items: r.items.iter().map(to_pb_quantity).collect(),
        expires_at: r.expires_at.map(to_pb_timestamp),
        reason: r.reason.clone(),
        created_at: Some(to_pb_timestamp(r.created_at)),
        updated_at: Some(to_pb_timestamp(r.updated_at)),
        resolved_at: r.resolved_at.map(to_pb_timestamp),
    }
}

pub(crate) fn map_domain_error(err: DomainError) -> Status {
    match err {
        DomainError::Validation(msg) => Status::invalid_argument(msg),
        DomainError::Unauthorized(msg) => Status::unauthenticated(msg),
        DomainError::Forbidden(msg) => Status::permission_denied(msg),
        DomainError::NotFound(msg) => Status::not_found(msg),
        DomainError::Conflict(msg) => Status::already_exists(msg),
        err @ (DomainError::InsufficientStock { .. } | DomainError::InvalidReservationState(_)) => {
            Status::failed_precondition(err.to_string())
        }
        DomainError::Unavailable(msg) => Status::unavailable(msg),
        DomainError::Internal(msg) => {
            tracing::error!(error = %msg, "internal grpc error");
            Status::internal("internal server error")
        }
    }
}
