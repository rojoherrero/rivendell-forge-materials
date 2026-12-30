use std::sync::Arc;
use std::time::Duration;

use axum::body::Body;
use axum::http::{Request, StatusCode};
use base64::engine::general_purpose::URL_SAFE_NO_PAD;
use base64::Engine;
use http_body_util::BodyExt;
use jsonwebtoken::{encode, Algorithm, EncodingKey, Header};
use ring::rand::SystemRandom;
use ring::signature::{Ed25519KeyPair, KeyPair};
use serde::Serialize;
use serde_json::{json, Value};
use tokio::sync::{watch, Notify};
use tonic::transport::Server as GrpcServer;
use tonic::{Code, Request as GrpcRequest};
use tower::ServiceExt;
use uuid::Uuid;

use rivendell_forge_materials::adapter::background::{
    OutboxRelay, OutboxRelayConfig, ReservationSweeper, ReservationSweeperConfig,
};
use rivendell_forge_materials::adapter::grpc::MaterialsGrpcService;
use rivendell_forge_materials::adapter::http::{build_router, AppState};
use rivendell_forge_materials::adapter::jwks::JwksTokenVerifier;
use rivendell_forge_materials::adapter::nats::NatsEventPublisher;
use rivendell_forge_materials::adapter::postgres::{
    connect_and_migrate, PostgresMaterialsReader, PostgresUnitOfWork,
};
use rivendell_forge_materials::adapter::readiness::CompositeReadinessChecker;
use rivendell_forge_materials::app::MaterialsService;
use rivendell_forge_materials::config::Config;
use rivendell_forge_materials::gen::forge::materials::v1 as pb;
use rivendell_forge_materials::gen::forge::materials::v1::materials_service_client::MaterialsServiceClient;
use rivendell_forge_materials::gen::forge::materials::v1::materials_service_server::MaterialsServiceServer;

#[derive(Serialize)]
struct IntegrationJwtClaims {
    iss: String,
    aud: Vec<String>,
    sub: String,
    email: String,
    roles: Vec<String>,
    exp: usize,
}

struct IntegrationJwtSigner {
    pkcs8: Vec<u8>,
    pub_x_b64url: String,
    issuer: String,
    audience: String,
}

impl IntegrationJwtSigner {
    fn new(issuer: String, audience: String) -> Self {
        let rng = SystemRandom::new();
        let pkcs8 = Ed25519KeyPair::generate_pkcs8(&rng).unwrap();
        let kp = Ed25519KeyPair::from_pkcs8(pkcs8.as_ref()).unwrap();
        let pub_x_b64url = URL_SAFE_NO_PAD.encode(kp.public_key().as_ref());
        Self {
            pkcs8: pkcs8.as_ref().to_vec(),
            pub_x_b64url,
            issuer,
            audience,
        }
    }

    fn sign(&self, roles: &[&str]) -> String {
        let mut header = Header::new(Algorithm::EdDSA);
        header.kid = Some("it-key".to_string());
        let claims = IntegrationJwtClaims {
            iss: self.issuer.clone(),
            aud: vec![self.audience.clone()],
            sub: Uuid::now_v7().to_string(),
            email: "elrond@rivendell.elf".to_string(),
            roles: roles.iter().map(|r| (*r).to_string()).collect(),
            exp: (chrono::Utc::now() + chrono::Duration::minutes(15)).timestamp() as usize,
        };
        let enc = EncodingKey::from_ed_der(&self.pkcs8);
        encode(&header, &claims, &enc).unwrap()
    }
}

async fn read_http_json(resp: axum::response::Response) -> (StatusCode, Value) {
    let status = resp.status();
    let bytes = resp.into_body().collect().await.unwrap().to_bytes();
    let body: Value = serde_json::from_slice(&bytes).unwrap();
    (status, body)
}

fn authed_grpc<T>(msg: T, token: &str, req_id: &str) -> GrpcRequest<T> {
    let mut req = GrpcRequest::new(msg);
    req.metadata_mut()
        .insert("authorization", format!("Bearer {token}").parse().unwrap());
    req.metadata_mut()
        .insert("x-request-id", req_id.parse().unwrap());
    req
}

async fn truncate_all(pool: &sqlx::PgPool) {
    sqlx::query(
        "TRUNCATE TABLE outbox_events, stock_movements, reservation_items, reservations, materials RESTART IDENTITY CASCADE",
    )
    .execute(pool)
    .await
    .unwrap();
}

#[tokio::test]
#[ignore = "requires live Postgres and NATS via infra/compose.test.yml"]
async fn materials_end_to_end_postgres_http_grpc_sweeper_and_nats() {
    let cfg = Config::load().expect("load config from env + default.yaml");

    // 1. Connect & verify idempotent embedded migrations
    let pool = connect_and_migrate(&cfg.database.url, cfg.database.max_connections)
        .await
        .expect("connect postgres and run migrations");
    let _pool2 = connect_and_migrate(&cfg.database.url, 2)
        .await
        .expect("second migration run must be idempotent");

    // 2. Schema isolation: materials_user must be denied access to identity.identities
    let isolation_res = sqlx::query("SELECT 1 FROM identity.identities LIMIT 1")
        .fetch_optional(&pool)
        .await;
    assert!(
        isolation_res.is_err(),
        "materials_user must be denied access to identity schema"
    );

    truncate_all(&pool).await;

    // 3. Connect NATS JetStream and ensure FORGE_MATERIALS stream
    let nats_publisher = NatsEventPublisher::connect(&cfg.nats.url, &cfg.nats.stream_name)
        .await
        .expect("connect NATS JetStream");
    assert!(nats_publisher.is_connected());

    let signer = IntegrationJwtSigner::new(cfg.auth.issuer.clone(), cfg.auth.audience.clone());
    let verifier = Arc::new(
        JwksTokenVerifier::from_static_keys(
            cfg.auth.issuer.clone(),
            cfg.auth.audience.clone(),
            vec![("it-key".to_string(), signer.pub_x_b64url.clone())],
        )
        .unwrap(),
    );
    let steward_token = signer.sign(&["steward"]);
    let patron_token = signer.sign(&["patron"]);

    let outbox_notify = Arc::new(Notify::new());
    let reader = Arc::new(PostgresMaterialsReader::new(pool.clone()));
    let uow = Arc::new(PostgresUnitOfWork::with_outbox_notify(
        pool.clone(),
        outbox_notify.clone(),
    ));
    let service = Arc::new(MaterialsService::new(reader, uow, 0));
    let readiness = Arc::new(CompositeReadinessChecker::postgres_and_nats(
        pool.clone(),
        nats_publisher.clone(),
    ));

    // 4. Verify starter catalog seed & idempotency, then clean for REST/gRPC checks
    assert_eq!(service.seed_default_materials_if_empty().await.unwrap(), 6);
    assert_eq!(service.seed_default_materials_if_empty().await.unwrap(), 0);
    truncate_all(&pool).await;

    // 5. Axum REST checks (probes, RBAC, CRUD, adjustments, movements, filters)
    let app = build_router(AppState {
        materials_service: service.clone(),
        token_verifier: verifier.clone(),
        readiness,
    });

    let (st, body) = read_http_json(
        app.clone()
            .oneshot(Request::get("/healthz").body(Body::empty()).unwrap())
            .await
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(body["status"], "ok");

    let (st, body) = read_http_json(
        app.clone()
            .oneshot(Request::get("/readyz").body(Body::empty()).unwrap())
            .await
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(body["status"], "ok");

    // Patron forbidden from creating materials
    let (st, _) = read_http_json(
        app.clone()
            .oneshot(
                Request::post("/v1/materials")
                    .header("authorization", format!("Bearer {patron_token}"))
                    .header("content-type", "application/json")
                    .body(Body::from(
                        json!({
                            "code": "mithril_it",
                            "name": "Mithril",
                            "category": "metal",
                            "unit": "ingot",
                            "rarity": "legendary",
                            "initial_qty": 10,
                            "low_stock_threshold": 3
                        })
                        .to_string(),
                    ))
                    .unwrap(),
            )
            .await
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::FORBIDDEN);

    // Steward creates material
    let (st, created) = read_http_json(
        app.clone()
            .oneshot(
                Request::post("/v1/materials")
                    .header("authorization", format!("Bearer {steward_token}"))
                    .header("content-type", "application/json")
                    .body(Body::from(
                        json!({
                            "code": "mithril_it",
                            "name": "Mithril Ingot",
                            "category": "metal",
                            "unit": "ingot",
                            "rarity": "legendary",
                            "initial_qty": 10,
                            "low_stock_threshold": 3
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
    let material_id = created["id"].as_str().unwrap().to_string();

    // Steward updates metadata & restocks +5 (total available = 15)
    let (st, updated) = read_http_json(
        app.clone()
            .oneshot(
                Request::patch(format!("/v1/materials/{material_id}"))
                    .header("authorization", format!("Bearer {steward_token}"))
                    .header("content-type", "application/json")
                    .body(Body::from(json!({ "notes": "Khazad-dum" }).to_string()))
                    .unwrap(),
            )
            .await
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(updated["notes"], "Khazad-dum");

    let (st, adjusted) = read_http_json(
        app.clone()
            .oneshot(
                Request::post(format!("/v1/materials/{material_id}/adjustments"))
                    .header("authorization", format!("Bearer {steward_token}"))
                    .header("content-type", "application/json")
                    .body(Body::from(
                        json!({
                            "movement_type": "restock",
                            "delta": 5,
                            "reason": "caravan restock"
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
    assert_eq!(adjusted["available_qty"], 15);

    let (st, movements) = read_http_json(
        app.clone()
            .oneshot(
                Request::get(format!("/v1/materials/{material_id}/movements"))
                    .header("authorization", format!("Bearer {steward_token}"))
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(movements["total"], 2);

    // 6. Live Tonic gRPC server + generated client over loopback HTTP/2
    let free_port = std::net::TcpListener::bind("127.0.0.1:0")
        .unwrap()
        .local_addr()
        .unwrap();
    let (grpc_shutdown_tx, mut grpc_shutdown_rx) = watch::channel(false);
    let grpc_service = MaterialsGrpcService::new(service.clone(), verifier);
    let grpc_handle = tokio::spawn(async move {
        GrpcServer::builder()
            .add_service(MaterialsServiceServer::new(grpc_service))
            .serve_with_shutdown(free_port, async move {
                let _ = grpc_shutdown_rx.changed().await;
            })
            .await
            .unwrap();
    });
    tokio::time::sleep(Duration::from_millis(100)).await;

    let mut client = MaterialsServiceClient::connect(format!("http://{free_port}"))
        .await
        .expect("connect tonic gRPC client");

    // CheckAvailability
    let avail = client
        .check_availability(authed_grpc(
            pb::CheckAvailabilityRequest {
                items: vec![pb::MaterialQuantity {
                    material_id: material_id.clone(),
                    quantity: 4,
                }],
            },
            &steward_token,
            "grpc-it-check",
        ))
        .await
        .unwrap()
        .into_inner();
    assert!(avail.all_sufficient);
    assert_eq!(avail.items[0].available_quantity, 15);

    // ReserveMaterials + idempotent retry
    let reserve_req = pb::ReserveMaterialsRequest {
        reservation_key: "it-comm-1".to_string(),
        commission_id: "comm-1".to_string(),
        items: vec![pb::MaterialQuantity {
            material_id: material_id.clone(),
            quantity: 4,
        }],
        ttl_seconds: 120,
        reason: "Forge Anduril".to_string(),
    };
    let res1 = client
        .reserve_materials(authed_grpc(
            reserve_req.clone(),
            &steward_token,
            "grpc-it-reserve-1",
        ))
        .await
        .unwrap()
        .into_inner();
    assert!(!res1.already_existed);
    let res1_pb = res1.reservation.unwrap();
    assert_eq!(res1_pb.status, pb::ReservationStatus::Reserved as i32);

    let res1_dup = client
        .reserve_materials(authed_grpc(
            reserve_req,
            &steward_token,
            "grpc-it-reserve-dup",
        ))
        .await
        .unwrap()
        .into_inner();
    assert!(res1_dup.already_existed);
    assert_eq!(
        res1_dup.reservation.unwrap().reservation_id,
        res1_pb.reservation_id
    );

    // GetReservation by key
    let fetched = client
        .get_reservation(authed_grpc(
            pb::GetReservationRequest {
                reservation_id: String::new(),
                reservation_key: "it-comm-1".to_string(),
            },
            &steward_token,
            "grpc-it-get",
        ))
        .await
        .unwrap()
        .into_inner();
    assert_eq!(
        fetched.reservation.unwrap().reservation_id,
        res1_pb.reservation_id
    );

    // ConsumeReservation + verify subsequent Release fails with FailedPrecondition
    let consumed = client
        .consume_reservation(authed_grpc(
            pb::ConsumeReservationRequest {
                reservation_id: res1_pb.reservation_id.clone(),
                reason: "Forging completed".to_string(),
            },
            &steward_token,
            "grpc-it-consume",
        ))
        .await
        .unwrap()
        .into_inner();
    assert_eq!(
        consumed.reservation.unwrap().status,
        pb::ReservationStatus::Consumed as i32
    );

    let bad_release = client
        .release_reservation(authed_grpc(
            pb::ReleaseReservationRequest {
                reservation_id: res1_pb.reservation_id,
                reason: "too late".to_string(),
            },
            &steward_token,
            "grpc-it-release-invalid",
        ))
        .await
        .unwrap_err();
    assert_eq!(bad_release.code(), Code::FailedPrecondition);

    // Reserve + ReleaseReservation
    let res2 = client
        .reserve_materials(authed_grpc(
            pb::ReserveMaterialsRequest {
                reservation_key: "it-comm-2".to_string(),
                commission_id: "comm-2".to_string(),
                items: vec![pb::MaterialQuantity {
                    material_id: material_id.clone(),
                    quantity: 3,
                }],
                ttl_seconds: 120,
                reason: "Cancelled blade".to_string(),
            },
            &steward_token,
            "grpc-it-reserve-2",
        ))
        .await
        .unwrap()
        .into_inner();
    let res2_id = res2.reservation.unwrap().reservation_id;
    let released = client
        .release_reservation(authed_grpc(
            pb::ReleaseReservationRequest {
                reservation_id: res2_id,
                reason: "Commission cancelled".to_string(),
            },
            &steward_token,
            "grpc-it-release-2",
        ))
        .await
        .unwrap()
        .into_inner();
    assert_eq!(
        released.reservation.unwrap().status,
        pb::ReservationStatus::Released as i32
    );

    // 7. Reserve + TTL expiration via ReservationSweeper
    let res3 = client
        .reserve_materials(authed_grpc(
            pb::ReserveMaterialsRequest {
                reservation_key: "it-comm-ttl".to_string(),
                commission_id: "comm-ttl".to_string(),
                items: vec![pb::MaterialQuantity {
                    material_id: material_id.clone(),
                    quantity: 2,
                }],
                ttl_seconds: 60,
                reason: "TTL test".to_string(),
            },
            &steward_token,
            "grpc-it-reserve-ttl",
        ))
        .await
        .unwrap()
        .into_inner();
    let res3_id = Uuid::parse_str(&res3.reservation.unwrap().reservation_id).unwrap();

    // Backdate expires_at so sweeper treats it as overdue
    sqlx::query("UPDATE reservations SET expires_at = NOW() - INTERVAL '5 seconds' WHERE id = $1")
        .bind(res3_id)
        .execute(&pool)
        .await
        .unwrap();

    let sweeper = ReservationSweeper::new(service.clone(), ReservationSweeperConfig::default());
    let (_sw_tx, sw_rx) = watch::channel(false);
    assert_eq!(sweeper.sweep_once(&sw_rx).await, 1);

    let expired_res = client
        .get_reservation(authed_grpc(
            pb::GetReservationRequest {
                reservation_id: res3_id.to_string(),
                reservation_key: String::new(),
            },
            &steward_token,
            "grpc-it-get-expired",
        ))
        .await
        .unwrap()
        .into_inner();
    assert_eq!(
        expired_res.reservation.unwrap().status,
        pb::ReservationStatus::Expired as i32
    );

    // Verify REST GET /v1/materials/{id} shows available=11 (15 - 4 consumed), reserved=0
    let (st, final_mat) = read_http_json(
        app.oneshot(
            Request::get(format!("/v1/materials/{material_id}"))
                .header("authorization", format!("Bearer {steward_token}"))
                .body(Body::empty())
                .unwrap(),
        )
        .await
        .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(final_mat["available_qty"], 11);
    assert_eq!(final_mat["reserved_qty"], 0);

    // 8. Flush OutboxRelay to NATS JetStream FORGE_MATERIALS and verify delivery
    let relay = OutboxRelay::new(
        pool.clone(),
        Arc::new(nats_publisher.clone()),
        outbox_notify,
        OutboxRelayConfig::default(),
    );
    let mut total_published = 0usize;
    loop {
        let processed = relay.process_batch().await.unwrap();
        total_published += processed;
        if processed == 0 {
            break;
        }
    }
    assert!(
        total_published >= 7,
        "expected >= 7 outbox events published, got {total_published}"
    );

    let (unpublished,): (i64,) =
        sqlx::query_as("SELECT COUNT(*) FROM outbox_events WHERE published_at IS NULL")
            .fetch_one(&pool)
            .await
            .unwrap();
    assert_eq!(unpublished, 0);

    let mut stream = nats_publisher
        .jetstream()
        .get_stream(&cfg.nats.stream_name)
        .await
        .unwrap();
    let stream_info = stream.info().await.unwrap();
    assert!(
        stream_info.state.messages >= total_published as u64,
        "expected JetStream stream {} to store at least {} messages, got {}",
        cfg.nats.stream_name,
        total_published,
        stream_info.state.messages
    );

    // Graceful gRPC teardown + deterministic DB cleanup
    let _ = grpc_shutdown_tx.send(true);
    let _ = grpc_handle.await;
    truncate_all(&pool).await;
}
