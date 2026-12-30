use std::net::SocketAddr;
use std::sync::Arc;
use std::time::Duration;

use anyhow::Context;
use tokio::sync::{watch, Notify};
use tonic::transport::Server as GrpcServer;

use rivendell_forge_materials::adapter::background::{
    OutboxRelay, OutboxRelayConfig, ReservationSweeper, ReservationSweeperConfig,
};
use rivendell_forge_materials::adapter::grpc::MaterialsGrpcService;
use rivendell_forge_materials::adapter::http::{build_router, AppState};
use rivendell_forge_materials::adapter::jwks::{JwksTokenVerifier, JwksVerifierConfig};
use rivendell_forge_materials::adapter::nats::NatsEventPublisher;
use rivendell_forge_materials::adapter::postgres::{
    connect_and_migrate, PostgresMaterialsReader, PostgresUnitOfWork,
};
use rivendell_forge_materials::adapter::readiness::CompositeReadinessChecker;
use rivendell_forge_materials::app::MaterialsService;
use rivendell_forge_materials::config::{load_healthcheck_port, Config};
use rivendell_forge_materials::gen::forge::materials::v1::materials_service_server::MaterialsServiceServer;
use rivendell_forge_materials::observability::init_tracing;

const SHUTDOWN_DRAIN_TIMEOUT: Duration = Duration::from_secs(10);

async fn run_healthcheck(port: u16) -> i32 {
    let url = format!("http://127.0.0.1:{port}/healthz");
    run_healthcheck_url(&url).await
}

async fn run_healthcheck_url(url: &str) -> i32 {
    let client = match reqwest::Client::builder()
        .no_proxy()
        .timeout(Duration::from_secs(2))
        .build()
    {
        Ok(c) => c,
        Err(_) => return 1,
    };

    match client.get(url).send().await {
        Ok(resp) if resp.status().is_success() => 0,
        _ => 1,
    }
}

#[tokio::main]
async fn main() -> anyhow::Result<()> {
    if std::env::args().any(|arg| arg == "--healthcheck") {
        let port = match load_healthcheck_port() {
            Ok(p) => p,
            Err(err) => {
                eprintln!("load healthcheck port: {err:#}");
                std::process::exit(1);
            }
        };
        let code = run_healthcheck(port).await;
        std::process::exit(code);
    }

    let cfg = Config::load().context("load configuration")?;
    let tracer_guard = init_tracing(&cfg.observability, &cfg.logging)
        .context("initialize tracing and observability")?;

    tracing::info!(config = %cfg, "configuration loaded");

    let pool = connect_and_migrate(&cfg.database.url, cfg.database.max_connections)
        .await
        .context("connect postgres and run migrations")?;
    tracing::info!(
        max_connections = cfg.database.max_connections,
        "postgres connected and migrations applied"
    );

    let nats_publisher = NatsEventPublisher::connect(&cfg.nats.url, &cfg.nats.stream_name)
        .await
        .context("connect NATS JetStream and ensure stream")?;
    tracing::info!(
        stream = %cfg.nats.stream_name,
        "nats jetstream connected"
    );

    let jwks_verifier = Arc::new(
        JwksTokenVerifier::from_config(JwksVerifierConfig::from(&cfg.auth))
            .context("initialize JWKS token verifier")?,
    );
    if let Err(err) = jwks_verifier.refresh().await {
        tracing::warn!(
            url = %cfg.auth.jwks_url,
            error = %err,
            "initial JWKS fetch failed; will retry on demand"
        );
    } else {
        tracing::info!(url = %cfg.auth.jwks_url, "initial JWKS fetched");
    }

    let outbox_notify = Arc::new(Notify::new());
    let reader = Arc::new(PostgresMaterialsReader::new(pool.clone()));
    let uow = Arc::new(PostgresUnitOfWork::with_outbox_notify(
        pool.clone(),
        outbox_notify.clone(),
    ));
    let materials_service = Arc::new(MaterialsService::new(
        reader,
        uow,
        cfg.materials.reservation_default_ttl.as_secs() as i64,
    ));

    if cfg.materials.seed_default_materials {
        let seeded = materials_service
            .seed_default_materials_if_empty()
            .await
            .context("seed default materials catalog")?;
        if seeded > 0 {
            tracing::info!(count = seeded, "seeded default materials catalog");
        }
    }

    let readiness = Arc::new(CompositeReadinessChecker::postgres_and_nats(
        pool.clone(),
        nats_publisher.clone(),
    ));

    let (shutdown_tx, shutdown_rx) = watch::channel(false);

    let outbox_relay = OutboxRelay::new(
        pool,
        Arc::new(nats_publisher),
        outbox_notify,
        OutboxRelayConfig::from(&cfg.outbox),
    );
    let relay_handle = tokio::spawn(outbox_relay.run(shutdown_rx.clone()));

    let sweeper = ReservationSweeper::new(
        materials_service.clone(),
        ReservationSweeperConfig {
            interval: cfg.materials.reservation_sweep_interval,
            ..ReservationSweeperConfig::default()
        },
    );
    let sweeper_handle = tokio::spawn(sweeper.run(shutdown_rx.clone()));

    let signal_tx = shutdown_tx.clone();
    let signal_handle = tokio::spawn(async move {
        shutdown_signal(signal_tx).await;
    });

    let app = build_router(AppState {
        materials_service: materials_service.clone(),
        token_verifier: jwks_verifier.clone(),
        readiness,
    });
    let http_addr = SocketAddr::from(([0, 0, 0, 0], cfg.server.port));
    let http_listener = tokio::net::TcpListener::bind(http_addr)
        .await
        .with_context(|| format!("bind http listener on {http_addr}"))?;
    tracing::info!(addr = %http_addr, "http server listening");

    let grpc_service = MaterialsGrpcService::new(materials_service, jwks_verifier);
    let grpc_addr = SocketAddr::from(([0, 0, 0, 0], cfg.server.grpc_port));
    tracing::info!(addr = %grpc_addr, "grpc server listening");

    let http_shutdown_tx = shutdown_tx.clone();
    let http_shutdown_rx = shutdown_rx.clone();
    let http_fut = async move {
        let res = axum::serve(http_listener, app)
            .with_graceful_shutdown(wait_for_shutdown(http_shutdown_rx))
            .await
            .context("http server error");
        let _ = http_shutdown_tx.send(true);
        res
    };

    let grpc_shutdown_tx = shutdown_tx.clone();
    let grpc_shutdown_rx = shutdown_rx.clone();
    let grpc_fut = async move {
        let res = GrpcServer::builder()
            .add_service(MaterialsServiceServer::new(grpc_service))
            .serve_with_shutdown(grpc_addr, wait_for_shutdown(grpc_shutdown_rx))
            .await
            .context("grpc server error");
        let _ = grpc_shutdown_tx.send(true);
        res
    };

    let (http_res, grpc_res) = tokio::join!(http_fut, grpc_fut);
    signal_handle.abort();

    let drain_result = tokio::time::timeout(SHUTDOWN_DRAIN_TIMEOUT, async {
        let _ = relay_handle.await;
        let _ = sweeper_handle.await;
    })
    .await;
    if drain_result.is_err() {
        tracing::warn!(
            timeout = ?SHUTDOWN_DRAIN_TIMEOUT,
            "background tasks did not finish before shutdown drain timeout"
        );
    }

    tracing::info!("materials service shut down cleanly");
    tracer_guard.shutdown().await;

    http_res?;
    grpc_res?;
    Ok(())
}

async fn wait_for_shutdown(mut shutdown_rx: watch::Receiver<bool>) {
    if *shutdown_rx.borrow() {
        return;
    }
    let _ = shutdown_rx.changed().await;
}

async fn shutdown_signal(shutdown_tx: watch::Sender<bool>) {
    let ctrl_c = async {
        let _ = tokio::signal::ctrl_c().await;
    };

    #[cfg(unix)]
    let terminate = async {
        if let Ok(mut sigterm) =
            tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate())
        {
            sigterm.recv().await;
        }
    };

    #[cfg(not(unix))]
    let terminate = std::future::pending::<()>();

    tokio::select! {
        _ = ctrl_c => {},
        _ = terminate => {},
    }

    tracing::info!("shutdown signal received");
    let _ = shutdown_tx.send(true);
}

#[cfg(test)]
mod tests {
    use axum::http::StatusCode;
    use axum::routing::get;
    use axum::Router;
    use tokio::net::TcpListener;

    use super::{run_healthcheck, run_healthcheck_url};

    #[tokio::test]
    async fn healthcheck_url_reports_ok_error_and_unreachable() {
        let app = Router::new()
            .route("/healthz", get(|| async { StatusCode::OK }))
            .route("/ok", get(|| async { StatusCode::OK }))
            .route("/fail", get(|| async { StatusCode::INTERNAL_SERVER_ERROR }));

        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        tokio::spawn(async move {
            let _ = axum::serve(listener, app).await;
        });

        assert_eq!(run_healthcheck(addr.port()).await, 0);
        assert_eq!(run_healthcheck_url(&format!("http://{addr}/ok")).await, 0);
        assert_eq!(run_healthcheck_url(&format!("http://{addr}/fail")).await, 1);
        assert_eq!(run_healthcheck_url("http://127.0.0.1:1/healthz").await, 1);
    }
}
