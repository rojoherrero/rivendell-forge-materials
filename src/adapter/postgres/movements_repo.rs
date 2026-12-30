use sqlx::{PgConnection, PgExecutor};
use uuid::Uuid;

use crate::domain::errors::DomainError;
use crate::domain::model::{NewStockMovement, Page, StockMovement};

use super::mapping::StockMovementRow;

pub(crate) async fn insert_movement<'e, E>(
    executor: E,
    movement: &NewStockMovement,
) -> Result<(), DomainError>
where
    E: PgExecutor<'e>,
{
    sqlx::query(
        "INSERT INTO stock_movements (
            material_id, movement_type, delta_available, delta_reserved,
            reservation_id, actor_id, reason, created_at
         ) VALUES ($1, $2, $3, $4, $5, $6, $7, $8)",
    )
    .bind(movement.material_id)
    .bind(movement.movement_type.as_str())
    .bind(movement.delta_available)
    .bind(movement.delta_reserved)
    .bind(movement.reservation_id)
    .bind(movement.actor_id)
    .bind(&movement.reason)
    .bind(movement.created_at)
    .execute(executor)
    .await
    .map_err(|e| DomainError::Internal(format!("insert_movement: {e}")))?;

    Ok(())
}

pub(crate) async fn list_movements(
    conn: &mut PgConnection,
    material_id: Uuid,
    limit: i64,
    offset: i64,
) -> Result<Page<StockMovement>, DomainError> {
    let (total,): (i64,) =
        sqlx::query_as("SELECT COUNT(*) FROM stock_movements WHERE material_id = $1")
            .bind(material_id)
            .fetch_one(&mut *conn)
            .await
            .map_err(|e| DomainError::Internal(format!("count list_movements: {e}")))?;

    if total == 0 {
        return Ok(Page {
            items: Vec::new(),
            total: 0,
        });
    }

    let rows: Vec<StockMovementRow> = sqlx::query_as(
        "SELECT id, material_id, movement_type, delta_available, delta_reserved,
                reservation_id, actor_id, reason, created_at
         FROM stock_movements
         WHERE material_id = $1
         ORDER BY id DESC
         LIMIT $2 OFFSET $3",
    )
    .bind(material_id)
    .bind(limit)
    .bind(offset)
    .fetch_all(&mut *conn)
    .await
    .map_err(|e| DomainError::Internal(format!("list_movements: {e}")))?;

    let items = rows
        .into_iter()
        .map(StockMovementRow::into_domain)
        .collect::<Result<Vec<_>, _>>()?;

    Ok(Page { items, total })
}
