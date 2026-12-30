use std::sync::{Arc, Mutex};

use async_trait::async_trait;
use axum::body::Body;
use axum::http::{Request, StatusCode};
use chrono::{DateTime, Utc};
use http_body_util::BodyExt;
use opentelemetry::trace::{SpanKind, Status as OtelStatus, TracerProvider as _};
use opentelemetry_sdk::trace::{InMemorySpanExporter, SdkTracerProvider};
use serde_json::{json, Value};
use tower::ServiceExt;
use tracing::instrument::WithSubscriber;
use tracing_subscriber::layer::SubscriberExt;
use tracing_subscriber::Registry;
use uuid::Uuid;

use crate::app::test_fakes::{FakeStore as FakeAppStore, FixedClock};
use crate::app::{AdjustStockInput, CreateMaterialInput, MaterialsService, UpdateMaterialInput};
use crate::domain::errors::DomainError;
use crate::domain::model::{
    Claims, ListMaterialsFilter, ListReservationsFilter, Material, MaterialCategory,
    MaterialRarity, MaterialUnit, MovementType, Page, Reservation, ReservationItem,
    ReservationStatus, Role, StockMovement,
};
use crate::domain::ports::{ReadinessChecker, TokenVerifier};

use super::router::{build_router, AppState, MaterialsHttpUseCases};

fn init_propagator() {
    crate::observability::tests::init_test_tracing();
}

fn fixed_time() -> DateTime<Utc> {
    DateTime::parse_from_rfc3339("2026-12-30T21:00:00Z")
        .unwrap()
        .with_timezone(&Utc)
}

fn sample_material(id: Uuid) -> Material {
    let ts = fixed_time();
    Material {
        id,
        code: "mithril_ingot".to_string(),
        name: "Mithril Ingot".to_string(),
        category: MaterialCategory::Metal,
        unit: MaterialUnit::Ingot,
        rarity: MaterialRarity::Legendary,
        available_qty: 4,
        reserved_qty: 2,
        low_stock_threshold: 5,
        notes: "Khazad-dum".to_string(),
        created_at: ts,
        updated_at: ts,
    }
}

struct FakeVerifier {
    result: Mutex<Result<Claims, DomainError>>,
}

#[async_trait]
impl TokenVerifier for FakeVerifier {
    async fn verify(&self, _token: &str) -> Result<Claims, DomainError> {
        self.result.lock().unwrap().clone()
    }
}

struct FakeReadiness {
    ready: bool,
}

#[async_trait]
impl ReadinessChecker for FakeReadiness {
    async fn check_ready(&self) -> Result<(), DomainError> {
        if self.ready {
            Ok(())
        } else {
            Err(DomainError::Unavailable("postgres down".to_string()))
        }
    }
}

#[derive(Default)]
struct FakeHttpService {
    last_materials_filter: Mutex<Option<ListMaterialsFilter>>,
    last_reservations_filter: Mutex<Option<ListReservationsFilter>>,
    last_create_input: Mutex<Option<CreateMaterialInput>>,
    last_correlation_id: Mutex<Option<String>>,
    next_error: Mutex<Option<DomainError>>,
}

impl FakeHttpService {
    fn take_err(&self) -> Option<DomainError> {
        self.next_error.lock().unwrap().take()
    }
}

#[async_trait]
impl MaterialsHttpUseCases for FakeHttpService {
    async fn list_materials(
        &self,
        _caller: &Claims,
        filter: ListMaterialsFilter,
    ) -> Result<Page<Material>, DomainError> {
        *self.last_materials_filter.lock().unwrap() = Some(filter);
        if let Some(err) = self.take_err() {
            return Err(err);
        }
        Ok(Page {
            items: vec![sample_material(Uuid::now_v7())],
            total: 1,
        })
    }

    async fn get_material(&self, _caller: &Claims, id: Uuid) -> Result<Material, DomainError> {
        if let Some(err) = self.take_err() {
            return Err(err);
        }
        Ok(sample_material(id))
    }

    async fn create_material(
        &self,
        _caller: &Claims,
        input: CreateMaterialInput,
        correlation_id: &str,
    ) -> Result<Material, DomainError> {
        *self.last_create_input.lock().unwrap() = Some(input.clone());
        *self.last_correlation_id.lock().unwrap() = Some(correlation_id.to_string());
        if let Some(err) = self.take_err() {
            return Err(err);
        }
        let mut m = sample_material(Uuid::now_v7());
        m.code = input.code;
        m.name = input.name;
        m.available_qty = input.initial_qty;
        m.low_stock_threshold = input.low_stock_threshold;
        m.notes = input.notes;
        Ok(m)
    }

    async fn update_material(
        &self,
        _caller: &Claims,
        id: Uuid,
        input: UpdateMaterialInput,
    ) -> Result<Material, DomainError> {
        if let Some(err) = self.take_err() {
            return Err(err);
        }
        let mut m = sample_material(id);
        if let Some(name) = input.name {
            m.name = name;
        }
        Ok(m)
    }

    async fn adjust_stock(
        &self,
        _caller: &Claims,
        input: AdjustStockInput,
        correlation_id: &str,
    ) -> Result<Material, DomainError> {
        *self.last_correlation_id.lock().unwrap() = Some(correlation_id.to_string());
        if let Some(err) = self.take_err() {
            return Err(err);
        }
        let mut m = sample_material(input.material_id);
        m.available_qty += input.delta;
        Ok(m)
    }

    async fn list_movements(
        &self,
        _caller: &Claims,
        material_id: Uuid,
        _limit: i64,
        _offset: i64,
    ) -> Result<Page<StockMovement>, DomainError> {
        if let Some(err) = self.take_err() {
            return Err(err);
        }
        Ok(Page {
            items: vec![StockMovement {
                id: 7,
                material_id,
                movement_type: MovementType::Restock,
                delta_available: 10,
                delta_reserved: 0,
                reservation_id: None,
                actor_id: None,
                reason: "caravan".to_string(),
                created_at: fixed_time(),
            }],
            total: 1,
        })
    }

    async fn list_reservations(
        &self,
        _caller: &Claims,
        filter: ListReservationsFilter,
    ) -> Result<Page<Reservation>, DomainError> {
        *self.last_reservations_filter.lock().unwrap() = Some(filter);
        if let Some(err) = self.take_err() {
            return Err(err);
        }
        let ts = fixed_time();
        Ok(Page {
            items: vec![Reservation {
                id: Uuid::now_v7(),
                reservation_key: "commission:1".to_string(),
                commission_id: "comm-1".to_string(),
                status: ReservationStatus::Reserved,
                items: vec![ReservationItem {
                    material_id: Uuid::now_v7(),
                    quantity: 3,
                }],
                expires_at: Some(ts),
                reason: "sword".to_string(),
                created_by: None,
                created_at: ts,
                updated_at: ts,
                resolved_at: None,
            }],
            total: 1,
        })
    }
}

fn steward_claims() -> Claims {
    Claims {
        identity_id: Uuid::now_v7(),
        email: "elrond@rivendell.forge".to_string(),
        roles: vec![Role::Steward],
    }
}

async fn read_json(resp: axum::response::Response) -> (StatusCode, Value, Option<String>) {
    let status = resp.status();
    let req_id = resp
        .headers()
        .get("x-request-id")
        .and_then(|v| v.to_str().ok())
        .map(ToOwned::to_owned);
    let bytes = resp.into_body().collect().await.unwrap().to_bytes();
    let json: Value = serde_json::from_slice(&bytes).unwrap();
    (status, json, req_id)
}

fn make_app(
    svc: Arc<dyn MaterialsHttpUseCases>,
    verifier: Arc<dyn TokenVerifier>,
    ready: bool,
) -> axum::Router {
    build_router(AppState {
        materials_service: svc,
        token_verifier: verifier,
        readiness: Arc::new(FakeReadiness { ready }),
    })
}

#[tokio::test]
async fn healthz_and_readyz_report_status_correctly() {
    let svc = Arc::new(FakeHttpService::default());
    let verifier = Arc::new(FakeVerifier {
        result: Mutex::new(Ok(steward_claims())),
    });

    let app_ok = make_app(svc.clone(), verifier.clone(), true);
    let (st, body, req_id) = read_json(
        app_ok
            .clone()
            .oneshot(Request::get("/healthz").body(Body::empty()).unwrap())
            .await
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(body["status"], "ok");
    assert!(req_id.is_some());

    let (st, body, _) = read_json(
        app_ok
            .oneshot(Request::get("/readyz").body(Body::empty()).unwrap())
            .await
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(body["status"], "ok");

    let app_down = make_app(svc, verifier, false);
    let (st, body, _) = read_json(
        app_down
            .oneshot(
                Request::get("/readyz")
                    .header("x-request-id", "req-ready-fail")
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::SERVICE_UNAVAILABLE);
    assert_eq!(body["code"], "service_unavailable");
    assert_eq!(body["request_id"], "req-ready-fail");
}

#[tokio::test]
async fn auth_extractor_validates_bearer_header_and_propagates_request_id() {
    let svc = Arc::new(FakeHttpService::default());
    let verifier = Arc::new(FakeVerifier {
        result: Mutex::new(Ok(steward_claims())),
    });
    let app = make_app(svc, verifier.clone(), true);

    // Missing header
    let (st, body, _) = read_json(
        app.clone()
            .oneshot(
                Request::get("/v1/materials")
                    .header("x-request-id", "r-missing")
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::UNAUTHORIZED);
    assert_eq!(body["code"], "unauthorized");
    assert_eq!(body["request_id"], "r-missing");

    // Bad scheme / empty bearer
    for bad in ["Basic abc", "Bearer   "] {
        let (st, _, _) = read_json(
            app.clone()
                .oneshot(
                    Request::get("/v1/materials")
                        .header("authorization", bad)
                        .body(Body::empty())
                        .unwrap(),
                )
                .await
                .unwrap(),
        )
        .await;
        assert_eq!(st, StatusCode::UNAUTHORIZED);
    }

    // Case-insensitive "bearer " works
    let (st, _, req_id) = read_json(
        app.clone()
            .oneshot(
                Request::get("/v1/materials")
                    .header("authorization", "bearer good-tok")
                    .header("x-request-id", "req-keep")
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(req_id.as_deref(), Some("req-keep"));

    // Verifier error propagates
    *verifier.result.lock().unwrap() = Err(DomainError::Unauthorized(
        "invalid or expired jwt".to_string(),
    ));
    let (st, body, _) = read_json(
        app.oneshot(
            Request::get("/v1/materials")
                .header("authorization", "Bearer bad-tok")
                .body(Body::empty())
                .unwrap(),
        )
        .await
        .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::UNAUTHORIZED);
    assert_eq!(body["message"], "invalid or expired jwt");
}

#[tokio::test]
async fn material_and_reservation_routes_handle_happy_paths_filters_and_errors() {
    let svc = Arc::new(FakeHttpService::default());
    let verifier = Arc::new(FakeVerifier {
        result: Mutex::new(Ok(steward_claims())),
    });
    let app = make_app(svc.clone(), verifier, true);
    let mat_id = Uuid::now_v7();

    // 1. GET /v1/materials with filters (true and false)
    let (st, _, _) = read_json(
        app.clone()
            .oneshot(
                Request::get("/v1/materials?low_stock=false")
                    .header("authorization", "Bearer tok")
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(
        svc.last_materials_filter
            .lock()
            .unwrap()
            .as_ref()
            .unwrap()
            .low_stock_only,
        Some(false)
    );

    let (st, body, _) = read_json(
        app.clone()
            .oneshot(
                Request::get("/v1/materials?category=metal&rarity=legendary&low_stock=true&limit=10&offset=5")
                    .header("authorization", "Bearer tok")
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(body["total"], 1);
    assert_eq!(body["items"][0]["low_stock"], true);
    let filter = svc.last_materials_filter.lock().unwrap().clone().unwrap();
    assert_eq!(filter.category, Some(MaterialCategory::Metal));
    assert_eq!(filter.rarity, Some(MaterialRarity::Legendary));
    assert_eq!(filter.low_stock_only, Some(true));
    assert_eq!(filter.limit, 10);
    assert_eq!(filter.offset, 5);

    // Invalid query params -> 400
    for uri in [
        "/v1/materials?category=invalid",
        "/v1/materials?rarity=bogus",
        "/v1/materials?low_stock=maybe",
        "/v1/materials?limit=abc",
        "/v1/materials/reservations?status=bogus",
    ] {
        let (st, body, _) = read_json(
            app.clone()
                .oneshot(
                    Request::get(uri)
                        .header("authorization", "Bearer tok")
                        .body(Body::empty())
                        .unwrap(),
                )
                .await
                .unwrap(),
        )
        .await;
        assert_eq!(st, StatusCode::BAD_REQUEST, "uri={uri}");
        assert_eq!(body["code"], "bad_request");
    }

    // 2. POST /v1/materials with defaults
    let (st, body, _) = read_json(
        app.clone()
            .oneshot(
                Request::post("/v1/materials")
                    .header("authorization", "Bearer tok")
                    .header("content-type", "application/json")
                    .header("x-request-id", "corr-post")
                    .body(Body::from(
                        json!({
                            "code": "elven_silver",
                            "name": "Elven Silver",
                            "category": "metal",
                            "unit": "ingot",
                            "rarity": "rare"
                        })
                        .to_string(),
                    ))
                    .unwrap(),
            )
            .await
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::CREATED);
    assert_eq!(body["code"], "elven_silver");
    let create_in = svc.last_create_input.lock().unwrap().clone().unwrap();
    assert_eq!(create_in.initial_qty, 0);
    assert_eq!(create_in.low_stock_threshold, 5);
    assert_eq!(create_in.notes, "");
    assert_eq!(
        svc.last_correlation_id.lock().unwrap().as_deref(),
        Some("corr-post")
    );

    // Malformed JSON -> uniform 400 ErrorResponse
    let (st, body, _) = read_json(
        app.clone()
            .oneshot(
                Request::post("/v1/materials")
                    .header("authorization", "Bearer tok")
                    .header("content-type", "application/json")
                    .header("x-request-id", "corr-badjson")
                    .body(Body::from("{invalid"))
                    .unwrap(),
            )
            .await
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::BAD_REQUEST);
    assert_eq!(body["code"], "bad_request");
    assert_eq!(body["request_id"], "corr-badjson");

    // 3. GET /v1/materials/{id} + invalid UUID
    let (st, body, _) = read_json(
        app.clone()
            .oneshot(
                Request::get(format!("/v1/materials/{mat_id}"))
                    .header("authorization", "Bearer tok")
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(body["id"], mat_id.to_string());

    let (st, _, _) = read_json(
        app.clone()
            .oneshot(
                Request::get("/v1/materials/not-a-uuid")
                    .header("authorization", "Bearer tok")
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::BAD_REQUEST);

    // 4. PATCH /v1/materials/{id}: empty object rejected (minProperties: 1), valid succeeds
    let (st, body, _) = read_json(
        app.clone()
            .oneshot(
                Request::patch(format!("/v1/materials/{mat_id}"))
                    .header("authorization", "Bearer tok")
                    .header("content-type", "application/json")
                    .body(Body::from("{}"))
                    .unwrap(),
            )
            .await
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::BAD_REQUEST);
    assert_eq!(body["code"], "bad_request");

    let (st, body, _) = read_json(
        app.clone()
            .oneshot(
                Request::patch(format!("/v1/materials/{mat_id}"))
                    .header("authorization", "Bearer tok")
                    .header("content-type", "application/json")
                    .body(Body::from(json!({ "name": "True Mithril" }).to_string()))
                    .unwrap(),
            )
            .await
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(body["name"], "True Mithril");

    // 5. POST /v1/materials/{id}/adjustments
    let (st, body, _) = read_json(
        app.clone()
            .oneshot(
                Request::post(format!("/v1/materials/{mat_id}/adjustments"))
                    .header("authorization", "Bearer tok")
                    .header("content-type", "application/json")
                    .body(Body::from(
                        json!({
                            "movement_type": "restock",
                            "delta": 6,
                            "reason": "caravan"
                        })
                        .to_string(),
                    ))
                    .unwrap(),
            )
            .await
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(body["available_qty"], 10);

    // 6. GET /v1/materials/{id}/movements
    let (st, body, _) = read_json(
        app.clone()
            .oneshot(
                Request::get(format!(
                    "/v1/materials/{mat_id}/movements?limit=20&offset=0"
                ))
                .header("authorization", "Bearer tok")
                .body(Body::empty())
                .unwrap(),
            )
            .await
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(body["total"], 1);
    assert_eq!(body["items"][0]["movement_type"], "restock");

    // 7. GET /v1/materials/reservations
    let (st, body, _) = read_json(
        app.clone()
            .oneshot(
                Request::get("/v1/materials/reservations?status=reserved&commission_id=comm-1")
                    .header("authorization", "Bearer tok")
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(body["total"], 1);
    let res_filter = svc
        .last_reservations_filter
        .lock()
        .unwrap()
        .clone()
        .unwrap();
    assert_eq!(res_filter.status, Some(ReservationStatus::Reserved));
    assert_eq!(res_filter.commission_id.as_deref(), Some("comm-1"));

    // 8. Domain error status mapping
    let error_cases = [
        (
            DomainError::Forbidden("no".to_string()),
            StatusCode::FORBIDDEN,
            "forbidden",
        ),
        (
            DomainError::NotFound("missing".to_string()),
            StatusCode::NOT_FOUND,
            "not_found",
        ),
        (
            DomainError::Conflict("dup".to_string()),
            StatusCode::CONFLICT,
            "conflict",
        ),
        (
            DomainError::InsufficientStock {
                material_id: mat_id,
                requested: 10,
                available: 2,
            },
            StatusCode::CONFLICT,
            "conflict",
        ),
        (
            DomainError::InvalidReservationState("expired".to_string()),
            StatusCode::CONFLICT,
            "conflict",
        ),
        (
            DomainError::Internal("db password secret".to_string()),
            StatusCode::INTERNAL_SERVER_ERROR,
            "internal_error",
        ),
    ];
    for (err, expected_status, expected_code) in error_cases {
        *svc.next_error.lock().unwrap() = Some(err);
        let (st, body, _) = read_json(
            app.clone()
                .oneshot(
                    Request::get(format!("/v1/materials/{mat_id}"))
                        .header("authorization", "Bearer tok")
                        .body(Body::empty())
                        .unwrap(),
                )
                .await
                .unwrap(),
        )
        .await;
        assert_eq!(st, expected_status);
        assert_eq!(body["code"], expected_code);
        if expected_status == StatusCode::INTERNAL_SERVER_ERROR {
            assert_eq!(body["message"], "internal server error");
        }
    }
}

#[tokio::test]
async fn tracing_middleware_emits_low_cardinality_server_spans_and_skips_probes() {
    init_propagator();
    let exporter = InMemorySpanExporter::default();
    let provider = SdkTracerProvider::builder()
        .with_simple_exporter(exporter.clone())
        .build();
    let subscriber = Registry::default()
        .with(tracing_opentelemetry::layer().with_tracer(provider.tracer("http-mw-test")))
        .with(tracing_subscriber::fmt::layer().with_writer(std::io::sink));

    let svc = Arc::new(FakeHttpService::default());
    let verifier = Arc::new(FakeVerifier {
        result: Mutex::new(Ok(steward_claims())),
    });
    let app = make_app(svc.clone(), verifier, true);
    let mat_id = Uuid::now_v7();
    let trace_hex = "4bf92f3577b34da6a3ce929d0e0e4736";
    let parent_span_hex = "00f067aa0ba902b7";

    async {
        // Probes emit zero spans
        let _ = app
            .clone()
            .oneshot(Request::get("/healthz").body(Body::empty()).unwrap())
            .await
            .unwrap();
        let _ = app
            .clone()
            .oneshot(Request::get("/readyz").body(Body::empty()).unwrap())
            .await
            .unwrap();

        // Parameterized route emits low-cardinality span name using MatchedPath
        let resp = app
            .clone()
            .oneshot(
                Request::get(format!("/v1/materials/{mat_id}"))
                    .header("authorization", "Bearer tok")
                    .header("x-request-id", "req-otel-1")
                    .header(
                        "traceparent",
                        format!("00-{trace_hex}-{parent_span_hex}-01"),
                    )
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(resp.status(), StatusCode::OK);

        // 500 marks span as ERROR
        *svc.next_error.lock().unwrap() = Some(DomainError::Internal("boom".to_string()));
        let err_resp = app
            .oneshot(
                Request::get(format!("/v1/materials/{mat_id}"))
                    .header("authorization", "Bearer tok")
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(err_resp.status(), StatusCode::INTERNAL_SERVER_ERROR);
    }
    .with_subscriber(subscriber)
    .await;

    let spans = exporter.get_finished_spans().unwrap();
    assert_eq!(spans.len(), 2);

    let ok_span = &spans[0];
    assert_eq!(ok_span.name.as_ref(), "GET /v1/materials/{material_id}");
    assert_eq!(ok_span.span_kind, SpanKind::Server);
    assert_eq!(ok_span.span_context.trace_id().to_string(), trace_hex);
    assert_eq!(ok_span.parent_span_id.to_string(), parent_span_hex);
    let has_attr = |s: &opentelemetry_sdk::trace::SpanData, k: &str, v: &str| {
        s.attributes
            .iter()
            .any(|kv| kv.key.as_str() == k && kv.value.as_str() == v)
    };
    assert!(has_attr(
        ok_span,
        "http.route",
        "/v1/materials/{material_id}"
    ));
    assert!(has_attr(ok_span, "forge.request_id", "req-otel-1"));

    let err_span = &spans[1];
    assert!(matches!(err_span.status, OtelStatus::Error { .. }));

    let _ = provider.shutdown();
}

#[tokio::test]
async fn real_materials_service_wires_cleanly_into_http_router() {
    let store = FakeAppStore::new();
    let clock = FixedClock::new(fixed_time());
    let service = Arc::new(MaterialsService::with_clock(
        Arc::new(store.clone()),
        Arc::new(store),
        Arc::new(clock),
        0,
    ));
    let verifier = Arc::new(FakeVerifier {
        result: Mutex::new(Ok(steward_claims())),
    });
    let app = make_app(service, verifier, true);

    let (st, created, _) = read_json(
        app.clone()
            .oneshot(
                Request::post("/v1/materials")
                    .header("authorization", "Bearer tok")
                    .header("content-type", "application/json")
                    .body(Body::from(
                        json!({
                            "code": "star_iron",
                            "name": "Star Iron",
                            "category": "metal",
                            "unit": "bar",
                            "rarity": "rare",
                            "initial_qty": 20,
                            "low_stock_threshold": 5
                        })
                        .to_string(),
                    ))
                    .unwrap(),
            )
            .await
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::CREATED);
    let id = created["id"].as_str().unwrap();

    let (st, listed, _) = read_json(
        app.clone()
            .oneshot(
                Request::get(format!("/v1/materials/{id}/movements"))
                    .header("authorization", "Bearer tok")
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(listed["total"], 1);

    let (st, list_all, _) = read_json(
        app.clone()
            .oneshot(
                Request::get("/v1/materials")
                    .header("authorization", "Bearer tok")
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(list_all["total"], 1);

    let (st, fetched, _) = read_json(
        app.clone()
            .oneshot(
                Request::get(format!("/v1/materials/{id}"))
                    .header("authorization", "Bearer tok")
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(fetched["code"], "star_iron");

    let (st, updated, _) = read_json(
        app.clone()
            .oneshot(
                Request::patch(format!("/v1/materials/{id}"))
                    .header("authorization", "Bearer tok")
                    .header("content-type", "application/json")
                    .body(Body::from(json!({ "notes": "Refined" }).to_string()))
                    .unwrap(),
            )
            .await
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(updated["notes"], "Refined");

    let (st, adjusted, _) = read_json(
        app.clone()
            .oneshot(
                Request::post(format!("/v1/materials/{id}/adjustments"))
                    .header("authorization", "Bearer tok")
                    .header("content-type", "application/json")
                    .body(Body::from(
                        json!({
                            "movement_type": "restock",
                            "delta": 5,
                            "reason": "delivery"
                        })
                        .to_string(),
                    ))
                    .unwrap(),
            )
            .await
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(adjusted["available_qty"], 25);

    let (st, reservations, _) = read_json(
        app.oneshot(
            Request::get("/v1/materials/reservations")
                .header("authorization", "Bearer tok")
                .body(Body::empty())
                .unwrap(),
        )
        .await
        .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(reservations["total"], 0);
}
