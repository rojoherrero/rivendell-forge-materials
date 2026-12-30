use std::collections::HashMap;
use std::str::FromStr;

use axum::extract::{Path, Query, State};
use axum::http::{HeaderMap, StatusCode};
use axum::Json;
use uuid::Uuid;

use crate::adapter::http::auth::AuthUser;
use crate::adapter::http::dto::{
    AdjustStockRequestDto, CreateMaterialRequestDto, HealthResponse, MaterialDto,
    MaterialListResponse, ReservationDto, ReservationListResponse, StockMovementDto,
    StockMovementListResponse, UpdateMaterialRequestDto,
};
use crate::adapter::http::error::{ApiError, ApiJson};
use crate::adapter::http::router::AppState;
use crate::app::{AdjustStockInput, CreateMaterialInput, UpdateMaterialInput};
use crate::domain::errors::DomainError;
use crate::domain::model::{
    ListMaterialsFilter, ListReservationsFilter, MaterialCategory, MaterialRarity,
    ReservationStatus,
};

pub async fn healthz() -> Json<HealthResponse> {
    Json(HealthResponse { status: "ok" })
}

pub async fn readyz(
    State(state): State<AppState>,
    headers: HeaderMap,
) -> Result<Json<HealthResponse>, ApiError> {
    let request_id = headers
        .get("x-request-id")
        .and_then(|v| v.to_str().ok())
        .map(ToOwned::to_owned);

    match state.readiness.check_ready().await {
        Ok(()) => Ok(Json(HealthResponse { status: "ok" })),
        Err(err) => {
            tracing::warn!(error = %err, request_id = ?request_id, "readiness check failed");
            Err(ApiError::new(
                DomainError::Unavailable("dependencies are not ready".to_string()),
                request_id,
            ))
        }
    }
}

pub async fn list_materials(
    State(state): State<AppState>,
    auth: AuthUser,
    Query(params): Query<HashMap<String, String>>,
) -> Result<Json<MaterialListResponse>, ApiError> {
    let filter = parse_materials_filter(&params)
        .map_err(|err| ApiError::new(err, some_non_empty(&auth.request_id)))?;

    let page = state
        .materials_service
        .list_materials(&auth.claims, filter)
        .await
        .map_err(|err| ApiError::new(err, some_non_empty(&auth.request_id)))?;

    Ok(Json(MaterialListResponse {
        items: page.items.into_iter().map(MaterialDto::from).collect(),
        total: page.total,
    }))
}

pub async fn create_material(
    State(state): State<AppState>,
    auth: AuthUser,
    ApiJson(body): ApiJson<CreateMaterialRequestDto>,
) -> Result<(StatusCode, Json<MaterialDto>), ApiError> {
    let created = state
        .materials_service
        .create_material(
            &auth.claims,
            CreateMaterialInput {
                code: body.code,
                name: body.name,
                category: body.category,
                unit: body.unit,
                rarity: body.rarity,
                initial_qty: body.initial_qty.unwrap_or(0),
                low_stock_threshold: body.low_stock_threshold.unwrap_or(5),
                notes: body.notes.unwrap_or_default(),
            },
            &auth.request_id,
        )
        .await
        .map_err(|err| ApiError::new(err, some_non_empty(&auth.request_id)))?;

    Ok((StatusCode::CREATED, Json(MaterialDto::from(created))))
}

pub async fn list_reservations(
    State(state): State<AppState>,
    auth: AuthUser,
    Query(params): Query<HashMap<String, String>>,
) -> Result<Json<ReservationListResponse>, ApiError> {
    let filter = parse_reservations_filter(&params)
        .map_err(|err| ApiError::new(err, some_non_empty(&auth.request_id)))?;

    let page = state
        .materials_service
        .list_reservations(&auth.claims, filter)
        .await
        .map_err(|err| ApiError::new(err, some_non_empty(&auth.request_id)))?;

    Ok(Json(ReservationListResponse {
        items: page.items.into_iter().map(ReservationDto::from).collect(),
        total: page.total,
    }))
}

pub async fn get_material(
    State(state): State<AppState>,
    auth: AuthUser,
    Path(raw_id): Path<String>,
) -> Result<Json<MaterialDto>, ApiError> {
    let id = parse_material_id(&raw_id, &auth.request_id)?;

    let mat = state
        .materials_service
        .get_material(&auth.claims, id)
        .await
        .map_err(|err| ApiError::new(err, some_non_empty(&auth.request_id)))?;

    Ok(Json(MaterialDto::from(mat)))
}

pub async fn update_material(
    State(state): State<AppState>,
    auth: AuthUser,
    Path(raw_id): Path<String>,
    ApiJson(body): ApiJson<UpdateMaterialRequestDto>,
) -> Result<Json<MaterialDto>, ApiError> {
    let id = parse_material_id(&raw_id, &auth.request_id)?;
    if !body.has_any_field() {
        return Err(ApiError::new(
            DomainError::Validation("at least one updatable field must be provided".to_string()),
            some_non_empty(&auth.request_id),
        ));
    }

    let updated = state
        .materials_service
        .update_material(
            &auth.claims,
            id,
            UpdateMaterialInput {
                name: body.name,
                rarity: body.rarity,
                low_stock_threshold: body.low_stock_threshold,
                notes: body.notes,
            },
        )
        .await
        .map_err(|err| ApiError::new(err, some_non_empty(&auth.request_id)))?;

    Ok(Json(MaterialDto::from(updated)))
}

pub async fn adjust_stock(
    State(state): State<AppState>,
    auth: AuthUser,
    Path(raw_id): Path<String>,
    ApiJson(body): ApiJson<AdjustStockRequestDto>,
) -> Result<Json<MaterialDto>, ApiError> {
    let id = parse_material_id(&raw_id, &auth.request_id)?;

    let updated = state
        .materials_service
        .adjust_stock(
            &auth.claims,
            AdjustStockInput {
                material_id: id,
                movement_type: body.movement_type,
                delta: body.delta,
                reason: body.reason,
            },
            &auth.request_id,
        )
        .await
        .map_err(|err| ApiError::new(err, some_non_empty(&auth.request_id)))?;

    Ok(Json(MaterialDto::from(updated)))
}

pub async fn list_movements(
    State(state): State<AppState>,
    auth: AuthUser,
    Path(raw_id): Path<String>,
    Query(params): Query<HashMap<String, String>>,
) -> Result<Json<StockMovementListResponse>, ApiError> {
    let id = parse_material_id(&raw_id, &auth.request_id)?;
    let (limit, offset) = parse_pagination(&params)
        .map_err(|err| ApiError::new(err, some_non_empty(&auth.request_id)))?;

    let page = state
        .materials_service
        .list_movements(&auth.claims, id, limit, offset)
        .await
        .map_err(|err| ApiError::new(err, some_non_empty(&auth.request_id)))?;

    Ok(Json(StockMovementListResponse {
        items: page.items.into_iter().map(StockMovementDto::from).collect(),
        total: page.total,
    }))
}

fn some_non_empty(s: &str) -> Option<String> {
    (!s.is_empty()).then(|| s.to_string())
}

fn parse_material_id(raw: &str, request_id: &str) -> Result<Uuid, ApiError> {
    Uuid::parse_str(raw).map_err(|_| {
        ApiError::new(
            DomainError::Validation("invalid material_id UUID".to_string()),
            some_non_empty(request_id),
        )
    })
}

fn parse_i64_param(
    params: &HashMap<String, String>,
    name: &str,
    default: i64,
) -> Result<i64, DomainError> {
    match params.get(name).map(|s| s.trim()) {
        None | Some("") => Ok(default),
        Some(raw) => raw
            .parse::<i64>()
            .map_err(|_| DomainError::Validation(format!("{name} must be an integer"))),
    }
}

fn parse_pagination(params: &HashMap<String, String>) -> Result<(i64, i64), DomainError> {
    let limit = parse_i64_param(params, "limit", 50)?;
    let offset = parse_i64_param(params, "offset", 0)?;
    Ok((limit, offset))
}

fn parse_materials_filter(
    params: &HashMap<String, String>,
) -> Result<ListMaterialsFilter, DomainError> {
    let category = match params.get("category").map(|s| s.trim()) {
        None | Some("") => None,
        Some(raw) => Some(MaterialCategory::from_str(raw)?),
    };
    let rarity = match params.get("rarity").map(|s| s.trim()) {
        None | Some("") => None,
        Some(raw) => Some(MaterialRarity::from_str(raw)?),
    };
    let low_stock_only = match params.get("low_stock").map(|s| s.trim()) {
        None | Some("") => None,
        Some(raw) => match raw.to_ascii_lowercase().as_str() {
            "true" | "1" => Some(true),
            "false" | "0" => Some(false),
            _ => {
                return Err(DomainError::Validation(format!(
                    "invalid low_stock boolean: {raw}"
                )));
            }
        },
    };
    let (limit, offset) = parse_pagination(params)?;

    Ok(ListMaterialsFilter {
        category,
        rarity,
        low_stock_only,
        limit,
        offset,
    })
}

fn parse_reservations_filter(
    params: &HashMap<String, String>,
) -> Result<ListReservationsFilter, DomainError> {
    let status = match params.get("status").map(|s| s.trim()) {
        None | Some("") => None,
        Some(raw) => Some(ReservationStatus::from_str(raw)?),
    };
    let commission_id = params
        .get("commission_id")
        .map(|s| s.trim())
        .filter(|s| !s.is_empty())
        .map(ToOwned::to_owned);
    let (limit, offset) = parse_pagination(params)?;

    Ok(ListReservationsFilter {
        status,
        commission_id,
        limit,
        offset,
    })
}
