use std::sync::{Arc, Mutex};

use async_trait::async_trait;
use chrono::{DateTime, Utc};
use opentelemetry::trace::{SpanKind, Status as OtelStatus, TracerProvider as _};
use opentelemetry_sdk::trace::{InMemorySpanExporter, SdkTracerProvider};
use tonic::{Code, Request};
use tracing::instrument::WithSubscriber;
use tracing_subscriber::layer::SubscriberExt;
use tracing_subscriber::Registry;
use uuid::Uuid;

use crate::app::test_fakes::{FakeStore as FakeAppStore, FixedClock};
use crate::app::{
    CreateMaterialInput, MaterialsService, ReserveMaterialsInput, ReserveMaterialsOutput,
};
use crate::domain::errors::DomainError;
use crate::domain::model::{
    Claims, MaterialAvailabilityResult, MaterialCategory, MaterialRarity, MaterialUnit,
    Reservation, ReservationItem, ReservationStatus, Role,
};
use crate::domain::ports::TokenVerifier;
use crate::gen::forge::materials::v1 as pb;
use crate::gen::forge::materials::v1::materials_service_server::MaterialsService as GrpcMaterialsService;

use super::mappers::map_domain_error;
use super::ports::MaterialsGrpcUseCases;
use super::service::{MaterialsGrpcService, GRPC_SERVICE_NAME};

fn init_propagator() {
    crate::observability::tests::init_test_tracing();
}

fn fixed_time() -> DateTime<Utc> {
    DateTime::parse_from_rfc3339("2026-12-30T21:30:00Z")
        .unwrap()
        .with_timezone(&Utc)
}

fn smith_claims() -> Claims {
    Claims {
        identity_id: Uuid::now_v7(),
        email: "celebrimbor@rivendell.forge".to_string(),
        roles: vec![Role::Smith],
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

#[derive(Default)]
struct FakeGrpcUseCases {
    last_ttl: Mutex<Option<Option<i64>>>,
    last_correlation_id: Mutex<Option<String>>,
    next_error: Mutex<Option<DomainError>>,
}

impl FakeGrpcUseCases {
    fn take_err(&self) -> Option<DomainError> {
        self.next_error.lock().unwrap().take()
    }

    fn sample_reservation(id: Uuid, status: ReservationStatus) -> Reservation {
        let ts = fixed_time();
        Reservation {
            id,
            reservation_key: "commission:42".to_string(),
            commission_id: "comm-42".to_string(),
            status,
            items: vec![ReservationItem {
                material_id: Uuid::now_v7(),
                quantity: 2,
            }],
            expires_at: Some(ts),
            reason: "forging".to_string(),
            created_by: None,
            created_at: ts,
            updated_at: ts,
            resolved_at: (status != ReservationStatus::Reserved).then_some(ts),
        }
    }
}

#[async_trait]
impl MaterialsGrpcUseCases for FakeGrpcUseCases {
    async fn check_availability(
        &self,
        _caller: &Claims,
        items: &[ReservationItem],
    ) -> Result<Vec<MaterialAvailabilityResult>, DomainError> {
        if let Some(err) = self.take_err() {
            return Err(err);
        }
        Ok(items
            .iter()
            .map(|i| MaterialAvailabilityResult {
                material_id: i.material_id,
                requested_quantity: i.quantity,
                available_quantity: 10,
                sufficient: i.quantity <= 10,
                found: true,
            })
            .collect())
    }

    async fn reserve_materials(
        &self,
        _caller: &Claims,
        input: ReserveMaterialsInput,
        correlation_id: &str,
    ) -> Result<ReserveMaterialsOutput, DomainError> {
        *self.last_ttl.lock().unwrap() = Some(input.ttl_seconds);
        *self.last_correlation_id.lock().unwrap() = Some(correlation_id.to_string());
        if let Some(err) = self.take_err() {
            return Err(err);
        }
        Ok(ReserveMaterialsOutput {
            reservation: Self::sample_reservation(Uuid::now_v7(), ReservationStatus::Reserved),
            already_existed: false,
        })
    }

    async fn consume_reservation(
        &self,
        _caller: &Claims,
        reservation_id: Uuid,
        _reason: &str,
        correlation_id: &str,
    ) -> Result<Reservation, DomainError> {
        *self.last_correlation_id.lock().unwrap() = Some(correlation_id.to_string());
        if let Some(err) = self.take_err() {
            return Err(err);
        }
        Ok(Self::sample_reservation(
            reservation_id,
            ReservationStatus::Consumed,
        ))
    }

    async fn release_reservation(
        &self,
        _caller: &Claims,
        reservation_id: Uuid,
        _reason: &str,
        correlation_id: &str,
    ) -> Result<Reservation, DomainError> {
        *self.last_correlation_id.lock().unwrap() = Some(correlation_id.to_string());
        if let Some(err) = self.take_err() {
            return Err(err);
        }
        Ok(Self::sample_reservation(
            reservation_id,
            ReservationStatus::Released,
        ))
    }

    async fn get_reservation(
        &self,
        _caller: &Claims,
        id: Option<Uuid>,
        _key: Option<&str>,
    ) -> Result<Reservation, DomainError> {
        if let Some(err) = self.take_err() {
            return Err(err);
        }
        Ok(Self::sample_reservation(
            id.unwrap_or_else(Uuid::now_v7),
            ReservationStatus::Reserved,
        ))
    }
}

fn authed_request<T>(msg: T, req_id: Option<&str>) -> Request<T> {
    let mut req = Request::new(msg);
    req.metadata_mut()
        .insert("authorization", "Bearer good-jwt".parse().unwrap());
    if let Some(id) = req_id {
        req.metadata_mut()
            .insert("x-request-id", id.parse().unwrap());
    }
    req
}

#[test]
fn domain_error_mapping_covers_every_grpc_status_code() {
    let mat_id = Uuid::now_v7();
    assert_eq!(
        map_domain_error(DomainError::Validation("bad".into())).code(),
        Code::InvalidArgument
    );
    assert_eq!(
        map_domain_error(DomainError::Unauthorized("unauth".into())).code(),
        Code::Unauthenticated
    );
    assert_eq!(
        map_domain_error(DomainError::Forbidden("denied".into())).code(),
        Code::PermissionDenied
    );
    assert_eq!(
        map_domain_error(DomainError::NotFound("nope".into())).code(),
        Code::NotFound
    );
    assert_eq!(
        map_domain_error(DomainError::Conflict("dup".into())).code(),
        Code::AlreadyExists
    );
    assert_eq!(
        map_domain_error(DomainError::InsufficientStock {
            material_id: mat_id,
            requested: 5,
            available: 1,
        })
        .code(),
        Code::FailedPrecondition
    );
    assert_eq!(
        map_domain_error(DomainError::InvalidReservationState("released".into())).code(),
        Code::FailedPrecondition
    );
    assert_eq!(
        map_domain_error(DomainError::Unavailable("down".into())).code(),
        Code::Unavailable
    );
    let internal = map_domain_error(DomainError::Internal("secret stack".into()));
    assert_eq!(internal.code(), Code::Internal);
    assert_eq!(internal.message(), "internal server error");
}

#[tokio::test]
async fn grpc_service_enforces_auth_and_handles_all_five_rpcs() {
    let uc = Arc::new(FakeGrpcUseCases::default());
    let verifier = Arc::new(FakeVerifier {
        result: Mutex::new(Ok(smith_claims())),
    });
    let grpc = MaterialsGrpcService::new(uc.clone(), verifier.clone());
    let mat_id = Uuid::now_v7();
    let res_id = Uuid::now_v7();

    // Missing / malformed auth metadata -> Unauthenticated
    let unauth = grpc
        .check_availability(Request::new(pb::CheckAvailabilityRequest { items: vec![] }))
        .await
        .unwrap_err();
    assert_eq!(unauth.code(), Code::Unauthenticated);

    let mut bad_scheme = Request::new(pb::CheckAvailabilityRequest { items: vec![] });
    bad_scheme
        .metadata_mut()
        .insert("authorization", "Basic xyz".parse().unwrap());
    assert_eq!(
        grpc.check_availability(bad_scheme)
            .await
            .unwrap_err()
            .code(),
        Code::Unauthenticated
    );

    // 1. CheckAvailability
    let resp = grpc
        .check_availability(authed_request(
            pb::CheckAvailabilityRequest {
                items: vec![pb::MaterialQuantity {
                    material_id: mat_id.to_string(),
                    quantity: 3,
                }],
            },
            Some("req-check"),
        ))
        .await
        .unwrap()
        .into_inner();
    assert!(resp.all_sufficient);
    assert_eq!(resp.items.len(), 1);
    assert_eq!(resp.items[0].available_quantity, 10);

    // Invalid material_id UUID -> InvalidArgument
    let bad_uuid = grpc
        .check_availability(authed_request(
            pb::CheckAvailabilityRequest {
                items: vec![pb::MaterialQuantity {
                    material_id: "bad-uuid".to_string(),
                    quantity: 1,
                }],
            },
            None,
        ))
        .await
        .unwrap_err();
    assert_eq!(bad_uuid.code(), Code::InvalidArgument);

    // 2. ReserveMaterials (ttl_seconds = 0 -> None, positive -> Some)
    let resp = grpc
        .reserve_materials(authed_request(
            pb::ReserveMaterialsRequest {
                reservation_key: "commission:42".to_string(),
                commission_id: "comm-42".to_string(),
                items: vec![pb::MaterialQuantity {
                    material_id: mat_id.to_string(),
                    quantity: 2,
                }],
                ttl_seconds: 0,
                reason: "forging".to_string(),
            },
            Some("req-reserve"),
        ))
        .await
        .unwrap()
        .into_inner();
    assert!(!resp.already_existed);
    assert!(resp.reservation.is_some());
    assert_eq!(*uc.last_ttl.lock().unwrap(), Some(None));
    assert_eq!(
        uc.last_correlation_id.lock().unwrap().as_deref(),
        Some("req-reserve")
    );

    // 3. ConsumeReservation
    let consumed = grpc
        .consume_reservation(authed_request(
            pb::ConsumeReservationRequest {
                reservation_id: res_id.to_string(),
                reason: "done".to_string(),
            },
            Some("req-consume"),
        ))
        .await
        .unwrap()
        .into_inner();
    assert_eq!(
        consumed.reservation.unwrap().status,
        pb::ReservationStatus::Consumed as i32
    );

    // Invalid reservation_id -> InvalidArgument
    assert_eq!(
        grpc.consume_reservation(authed_request(
            pb::ConsumeReservationRequest {
                reservation_id: "nope".to_string(),
                reason: String::new(),
            },
            None,
        ))
        .await
        .unwrap_err()
        .code(),
        Code::InvalidArgument
    );

    // 4. ReleaseReservation
    let released = grpc
        .release_reservation(authed_request(
            pb::ReleaseReservationRequest {
                reservation_id: res_id.to_string(),
                reason: "cancelled".to_string(),
            },
            Some("req-release"),
        ))
        .await
        .unwrap()
        .into_inner();
    assert_eq!(
        released.reservation.unwrap().status,
        pb::ReservationStatus::Released as i32
    );

    // 5. GetReservation (by id and by key)
    let fetched = grpc
        .get_reservation(authed_request(
            pb::GetReservationRequest {
                reservation_id: res_id.to_string(),
                reservation_key: String::new(),
            },
            None,
        ))
        .await
        .unwrap()
        .into_inner();
    assert_eq!(
        fetched.reservation.unwrap().reservation_id,
        res_id.to_string()
    );

    let fetched_by_key = grpc
        .get_reservation(authed_request(
            pb::GetReservationRequest {
                reservation_id: String::new(),
                reservation_key: "commission:42".to_string(),
            },
            None,
        ))
        .await
        .unwrap()
        .into_inner();
    assert!(fetched_by_key.reservation.is_some());
}

#[tokio::test]
async fn grpc_service_extracts_traceparent_and_records_server_spans() {
    init_propagator();
    let exporter = InMemorySpanExporter::default();
    let provider = SdkTracerProvider::builder()
        .with_simple_exporter(exporter.clone())
        .build();
    let subscriber = Registry::default()
        .with(tracing_opentelemetry::layer().with_tracer(provider.tracer("grpc-test")))
        .with(tracing_subscriber::fmt::layer().with_writer(std::io::sink));

    let uc = Arc::new(FakeGrpcUseCases::default());
    let verifier = Arc::new(FakeVerifier {
        result: Mutex::new(Ok(smith_claims())),
    });
    let grpc = MaterialsGrpcService::new(uc.clone(), verifier);

    let trace_hex = "0af7651916cd43dd8448eb211c80319c";
    let parent_span_hex = "b7ad6b7169203331";
    let mat_id = Uuid::now_v7();

    async {
        let mut req = authed_request(
            pb::ReserveMaterialsRequest {
                reservation_key: "commission:trace".to_string(),
                commission_id: "comm-trace".to_string(),
                items: vec![pb::MaterialQuantity {
                    material_id: mat_id.to_string(),
                    quantity: 1,
                }],
                ttl_seconds: 60,
                reason: "trace".to_string(),
            },
            Some("req-grpc-trace"),
        );
        req.metadata_mut().insert(
            "traceparent",
            format!("00-{trace_hex}-{parent_span_hex}-01")
                .parse()
                .unwrap(),
        );
        grpc.reserve_materials(req).await.unwrap();

        grpc.check_availability(authed_request(
            pb::CheckAvailabilityRequest {
                items: vec![pb::MaterialQuantity {
                    material_id: mat_id.to_string(),
                    quantity: 1,
                }],
            },
            Some("req-grpc-avail"),
        ))
        .await
        .unwrap();

        let res_id = Uuid::now_v7();
        grpc.consume_reservation(authed_request(
            pb::ConsumeReservationRequest {
                reservation_id: res_id.to_string(),
                reason: "done".to_string(),
            },
            Some("req-grpc-consume"),
        ))
        .await
        .unwrap();

        grpc.release_reservation(authed_request(
            pb::ReleaseReservationRequest {
                reservation_id: res_id.to_string(),
                reason: "rel".to_string(),
            },
            Some("req-grpc-release"),
        ))
        .await
        .unwrap();

        *uc.next_error.lock().unwrap() = Some(DomainError::Forbidden("patron denied".to_string()));
        let err = grpc
            .get_reservation(authed_request(
                pb::GetReservationRequest {
                    reservation_id: String::new(),
                    reservation_key: "k".to_string(),
                },
                Some("req-grpc-err"),
            ))
            .await
            .unwrap_err();
        assert_eq!(err.code(), Code::PermissionDenied);
    }
    .with_subscriber(subscriber)
    .await;

    let spans = exporter.get_finished_spans().unwrap();
    assert_eq!(spans.len(), 5);

    let ok_span = &spans[0];
    assert_eq!(
        ok_span.name.as_ref(),
        format!("{GRPC_SERVICE_NAME}/ReserveMaterials")
    );
    assert_eq!(ok_span.span_kind, SpanKind::Server);
    assert_eq!(ok_span.span_context.trace_id().to_string(), trace_hex);
    assert_eq!(ok_span.parent_span_id.to_string(), parent_span_hex);
    let has_attr = |s: &opentelemetry_sdk::trace::SpanData, k: &str, v: &str| {
        s.attributes
            .iter()
            .any(|kv| kv.key.as_str() == k && kv.value.as_str() == v)
    };
    assert!(has_attr(ok_span, "rpc.system", "grpc"));
    assert!(has_attr(ok_span, "rpc.service", GRPC_SERVICE_NAME));
    assert!(has_attr(ok_span, "rpc.method", "ReserveMaterials"));
    assert!(has_attr(ok_span, "forge.request_id", "req-grpc-trace"));

    let err_span = &spans[4];
    assert!(matches!(err_span.status, OtelStatus::Error { .. }));

    let _ = provider.shutdown();
}

#[tokio::test]
async fn real_materials_service_wires_cleanly_into_grpc_service() {
    let store = FakeAppStore::new();
    let clock = FixedClock::new(fixed_time());
    let service = Arc::new(MaterialsService::with_clock(
        Arc::new(store.clone()),
        Arc::new(store),
        Arc::new(clock),
        0,
    ));
    let steward = Claims {
        identity_id: Uuid::now_v7(),
        email: "elrond@rivendell.forge".to_string(),
        roles: vec![Role::Steward],
    };
    let mat = service
        .create_material(
            &steward,
            CreateMaterialInput {
                code: "mithril_ingot".to_string(),
                name: "Mithril Ingot".to_string(),
                category: MaterialCategory::Metal,
                unit: MaterialUnit::Ingot,
                rarity: MaterialRarity::Legendary,
                initial_qty: 10,
                low_stock_threshold: 2,
                notes: String::new(),
            },
            "corr-seed",
        )
        .await
        .unwrap();

    let verifier = Arc::new(FakeVerifier {
        result: Mutex::new(Ok(steward)),
    });
    let grpc = MaterialsGrpcService::new(service, verifier);

    // Negative ttl_seconds rejected as InvalidArgument
    let neg_ttl = grpc
        .reserve_materials(authed_request(
            pb::ReserveMaterialsRequest {
                reservation_key: "commission:neg".to_string(),
                commission_id: "comm-neg".to_string(),
                items: vec![pb::MaterialQuantity {
                    material_id: mat.id.to_string(),
                    quantity: 1,
                }],
                ttl_seconds: -5,
                reason: "bad ttl".to_string(),
            },
            None,
        ))
        .await
        .unwrap_err();
    assert_eq!(neg_ttl.code(), Code::InvalidArgument);

    // Reserve -> CheckAvailability -> Release
    let reserved = grpc
        .reserve_materials(authed_request(
            pb::ReserveMaterialsRequest {
                reservation_key: "commission:e2e".to_string(),
                commission_id: "comm-e2e".to_string(),
                items: vec![pb::MaterialQuantity {
                    material_id: mat.id.to_string(),
                    quantity: 4,
                }],
                ttl_seconds: 120,
                reason: "blade".to_string(),
            },
            Some("corr-e2e"),
        ))
        .await
        .unwrap()
        .into_inner();
    let res_id = reserved.reservation.unwrap().reservation_id;

    let avail = grpc
        .check_availability(authed_request(
            pb::CheckAvailabilityRequest {
                items: vec![pb::MaterialQuantity {
                    material_id: mat.id.to_string(),
                    quantity: 7,
                }],
            },
            None,
        ))
        .await
        .unwrap()
        .into_inner();
    assert!(!avail.all_sufficient);
    assert_eq!(avail.items[0].available_quantity, 6);

    let released = grpc
        .release_reservation(authed_request(
            pb::ReleaseReservationRequest {
                reservation_id: res_id.clone(),
                reason: "cancelled".to_string(),
            },
            None,
        ))
        .await
        .unwrap()
        .into_inner();
    assert_eq!(
        released.reservation.unwrap().status,
        pb::ReservationStatus::Released as i32
    );

    let fetched = grpc
        .get_reservation(authed_request(
            pb::GetReservationRequest {
                reservation_id: res_id,
                reservation_key: String::new(),
            },
            None,
        ))
        .await
        .unwrap()
        .into_inner();
    assert_eq!(
        fetched.reservation.unwrap().status,
        pb::ReservationStatus::Released as i32
    );

    let res2 = grpc
        .reserve_materials(authed_request(
            pb::ReserveMaterialsRequest {
                reservation_key: "commission:e2e-consume".to_string(),
                commission_id: "comm-e2e-consume".to_string(),
                items: vec![pb::MaterialQuantity {
                    material_id: mat.id.to_string(),
                    quantity: 2,
                }],
                ttl_seconds: 0,
                reason: "consume test".to_string(),
            },
            None,
        ))
        .await
        .unwrap()
        .into_inner();
    let consumed = grpc
        .consume_reservation(authed_request(
            pb::ConsumeReservationRequest {
                reservation_id: res2.reservation.unwrap().reservation_id,
                reason: "forged".to_string(),
            },
            None,
        ))
        .await
        .unwrap()
        .into_inner();
    assert_eq!(
        consumed.reservation.unwrap().status,
        pb::ReservationStatus::Consumed as i32
    );
}
