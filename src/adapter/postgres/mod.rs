pub(crate) mod mapping;
pub(crate) mod materials_repo;
pub(crate) mod movements_repo;
pub mod outbox_repo;
pub(crate) mod reservations_repo;
pub mod unit_of_work;

#[cfg(test)]
mod tests;

pub use outbox_repo::{OutboxBatchTx, OutboxRecord, OutboxStore, PostgresOutboxStore};
pub use unit_of_work::{PostgresMaterialsReader, PostgresUnitOfWork};

use sqlx::postgres::PgPoolOptions;
use sqlx::PgPool;

pub async fn connect_and_migrate(
    database_url: &str,
    max_connections: u32,
) -> Result<PgPool, sqlx::Error> {
    let pool = PgPoolOptions::new()
        .max_connections(max_connections.max(1))
        .connect(database_url)
        .await?;

    sqlx::migrate!("./migrations").run(&pool).await?;

    Ok(pool)
}
