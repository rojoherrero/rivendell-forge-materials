use std::sync::Arc;
use std::time::Duration;

use async_trait::async_trait;
use tokio::sync::watch;

use crate::app::MaterialsService;
use crate::domain::errors::DomainError;

pub const DEFAULT_SWEEP_BATCH_LIMIT: i64 = 50;

/// Narrow DIP port used by [`ReservationSweeper`] to expire overdue reservations.
#[async_trait]
pub trait OverdueReservationExpirer: Send + Sync {
    async fn expire_overdue(&self, batch_limit: i64) -> Result<usize, DomainError>;
}

#[async_trait]
impl OverdueReservationExpirer for MaterialsService {
    async fn expire_overdue(&self, batch_limit: i64) -> Result<usize, DomainError> {
        self.expire_overdue_reservations(batch_limit).await
    }
}

#[derive(Debug, Clone)]
pub struct ReservationSweeperConfig {
    pub interval: Duration,
    pub batch_limit: i64,
}

impl Default for ReservationSweeperConfig {
    fn default() -> Self {
        Self {
            interval: Duration::from_secs(5),
            batch_limit: DEFAULT_SWEEP_BATCH_LIMIT,
        }
    }
}

/// Periodically drains overdue `reserved` rows back into `available_qty`.
pub struct ReservationSweeper {
    expirer: Arc<dyn OverdueReservationExpirer>,
    cfg: ReservationSweeperConfig,
}

impl ReservationSweeper {
    pub fn new(expirer: Arc<dyn OverdueReservationExpirer>, cfg: ReservationSweeperConfig) -> Self {
        Self {
            expirer,
            cfg: ReservationSweeperConfig {
                interval: cfg.interval,
                batch_limit: cfg.batch_limit.max(1),
            },
        }
    }

    /// Drains all currently overdue reservations in chunks of `batch_limit`,
    /// stopping cleanly if `shutdown_rx` signals mid-drain.
    pub async fn sweep_once(&self, shutdown_rx: &watch::Receiver<bool>) -> usize {
        let mut total_expired = 0usize;

        while !*shutdown_rx.borrow() {
            match self.expirer.expire_overdue(self.cfg.batch_limit).await {
                Ok(expired) => {
                    total_expired += expired;
                    if (expired as i64) < self.cfg.batch_limit {
                        break;
                    }
                }
                Err(err) => {
                    tracing::error!(error = %err, "reservation sweep failed");
                    break;
                }
            }
        }

        if total_expired > 0 {
            tracing::info!(count = total_expired, "expired overdue reservations");
        }

        total_expired
    }

    pub async fn run(self, mut shutdown_rx: watch::Receiver<bool>) {
        if *shutdown_rx.borrow() {
            tracing::info!("reservation sweeper stopped before start");
            return;
        }

        let mut ticker = tokio::time::interval(self.cfg.interval);
        ticker.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
        // Consume the immediate first tick because we sweep explicitly right away.
        ticker.tick().await;

        self.sweep_once(&shutdown_rx).await;

        loop {
            if *shutdown_rx.borrow() {
                tracing::info!("reservation sweeper stopped gracefully");
                return;
            }
            tokio::select! {
                _ = shutdown_rx.changed() => {
                    tracing::info!("reservation sweeper stopped gracefully");
                    return;
                }
                _ = ticker.tick() => {
                    self.sweep_once(&shutdown_rx).await;
                }
            }
        }
    }
}
