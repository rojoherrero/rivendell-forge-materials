use axum::extract::{FromRequest, Request};
use axum::http::StatusCode;
use axum::response::{IntoResponse, Response};
use axum::Json;
use serde::de::DeserializeOwned;
use serde::Serialize;

use crate::domain::errors::DomainError;

#[derive(Debug, Serialize)]
pub struct ErrorResponse {
    pub code: &'static str,
    pub message: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub request_id: Option<String>,
}

pub struct ApiError {
    pub error: DomainError,
    pub request_id: Option<String>,
}

impl ApiError {
    pub fn new(error: DomainError, request_id: Option<String>) -> Self {
        Self { error, request_id }
    }
}

impl IntoResponse for ApiError {
    fn into_response(self) -> Response {
        let (status, code, message) = match self.error {
            DomainError::Validation(msg) => (StatusCode::BAD_REQUEST, "bad_request", msg),
            DomainError::Unauthorized(msg) => (StatusCode::UNAUTHORIZED, "unauthorized", msg),
            DomainError::Forbidden(msg) => (StatusCode::FORBIDDEN, "forbidden", msg),
            DomainError::NotFound(msg) => (StatusCode::NOT_FOUND, "not_found", msg),
            DomainError::Conflict(msg) | DomainError::InvalidReservationState(msg) => {
                (StatusCode::CONFLICT, "conflict", msg)
            }
            err @ DomainError::InsufficientStock { .. } => {
                (StatusCode::CONFLICT, "conflict", err.to_string())
            }
            DomainError::Unavailable(msg) => {
                (StatusCode::SERVICE_UNAVAILABLE, "service_unavailable", msg)
            }
            DomainError::Internal(msg) => {
                tracing::error!(error = %msg, request_id = ?self.request_id, "internal server error");
                (
                    StatusCode::INTERNAL_SERVER_ERROR,
                    "internal_error",
                    "internal server error".to_string(),
                )
            }
        };

        (
            status,
            Json(ErrorResponse {
                code,
                message,
                request_id: self.request_id,
            }),
        )
            .into_response()
    }
}

/// JSON body extractor that converts Axum `JsonRejection` errors into uniform
/// `400 Bad Request` [`ErrorResponse`] payloads with `request_id`.
pub struct ApiJson<T>(pub T);

impl<S, T> FromRequest<S> for ApiJson<T>
where
    T: DeserializeOwned,
    S: Send + Sync,
{
    type Rejection = ApiError;

    async fn from_request(req: Request, state: &S) -> Result<Self, Self::Rejection> {
        let request_id = req
            .headers()
            .get("x-request-id")
            .and_then(|v| v.to_str().ok())
            .map(ToOwned::to_owned);

        match Json::<T>::from_request(req, state).await {
            Ok(Json(value)) => Ok(Self(value)),
            Err(rejection) => Err(ApiError::new(
                DomainError::Validation(format!("invalid JSON request body: {rejection}")),
                request_id,
            )),
        }
    }
}
