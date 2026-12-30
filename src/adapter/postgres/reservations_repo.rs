use chrono::{DateTime, Utc};
use sqlx::{PgConnection, PgExecutor, Postgres, QueryBuilder};
use uuid::Uuid;

use crate::domain::errors::DomainError;
use crate::domain::model::{ListReservationsFilter, Page, Reservation, ReservationStatus};

use super::mapping::{
    hydrate_reservations, is_unique_violation, push_reservations_filters, ReservationItemRow,
    ReservationRow,
};

const SELECT_RESERVATIONS_COLUMNS: &str =
    "SELECT id, reservation_key, commission_id, status, expires_at, reason,
            created_by, created_at, updated_at, resolved_at
     FROM reservations";

async fn load_with_items(
    conn: &mut PgConnection,
    rows: Vec<ReservationRow>,
) -> Result<Vec<Reservation>, DomainError> {
    if rows.is_empty() {
        return Ok(Vec::new());
    }

    let ids: Vec<Uuid> = rows.iter().map(|r| r.id).collect();
    let item_rows: Vec<ReservationItemRow> = sqlx::query_as(
        "SELECT reservation_id, material_id, quantity
         FROM reservation_items
         WHERE reservation_id = ANY($1)
         ORDER BY material_id ASC",
    )
    .bind(&ids)
    .fetch_all(&mut *conn)
    .await
    .map_err(|e| DomainError::Internal(format!("load reservation_items: {e}")))?;

    hydrate_reservations(rows, item_rows)
}

pub(crate) async fn find_reservation_by_id(
    conn: &mut PgConnection,
    id: Uuid,
) -> Result<Option<Reservation>, DomainError> {
    let rows: Vec<ReservationRow> =
        sqlx::query_as(&format!("{SELECT_RESERVATIONS_COLUMNS} WHERE id = $1"))
            .bind(id)
            .fetch_all(&mut *conn)
            .await
            .map_err(|e| DomainError::Internal(format!("find_reservation_by_id: {e}")))?;

    Ok(load_with_items(conn, rows).await?.into_iter().next())
}

pub(crate) async fn find_reservation_by_key(
    conn: &mut PgConnection,
    key: &str,
) -> Result<Option<Reservation>, DomainError> {
    let rows: Vec<ReservationRow> = sqlx::query_as(&format!(
        "{SELECT_RESERVATIONS_COLUMNS} WHERE reservation_key = $1"
    ))
    .bind(key)
    .fetch_all(&mut *conn)
    .await
    .map_err(|e| DomainError::Internal(format!("find_reservation_by_key: {e}")))?;

    Ok(load_with_items(conn, rows).await?.into_iter().next())
}

pub(crate) async fn find_reservation_for_update(
    conn: &mut PgConnection,
    id: Uuid,
) -> Result<Option<Reservation>, DomainError> {
    let rows: Vec<ReservationRow> = sqlx::query_as(&format!(
        "{SELECT_RESERVATIONS_COLUMNS} WHERE id = $1 FOR UPDATE"
    ))
    .bind(id)
    .fetch_all(&mut *conn)
    .await
    .map_err(|e| DomainError::Internal(format!("find_reservation_for_update: {e}")))?;

    Ok(load_with_items(conn, rows).await?.into_iter().next())
}

pub(crate) async fn list_reservations(
    conn: &mut PgConnection,
    filter: &ListReservationsFilter,
) -> Result<Page<Reservation>, DomainError> {
    let mut count_qb: QueryBuilder<'_, Postgres> =
        QueryBuilder::new("SELECT COUNT(*) FROM reservations");
    push_reservations_filters(&mut count_qb, filter);

    let (total,): (i64,) = count_qb
        .build_query_as()
        .fetch_one(&mut *conn)
        .await
        .map_err(|e| DomainError::Internal(format!("count list_reservations: {e}")))?;

    if total == 0 {
        return Ok(Page {
            items: Vec::new(),
            total: 0,
        });
    }

    let mut list_qb: QueryBuilder<'_, Postgres> = QueryBuilder::new(SELECT_RESERVATIONS_COLUMNS);
    push_reservations_filters(&mut list_qb, filter);
    list_qb
        .push(" ORDER BY created_at DESC, id DESC LIMIT ")
        .push_bind(filter.limit)
        .push(" OFFSET ")
        .push_bind(filter.offset);

    let rows: Vec<ReservationRow> = list_qb
        .build_query_as()
        .fetch_all(&mut *conn)
        .await
        .map_err(|e| DomainError::Internal(format!("list_reservations: {e}")))?;

    let items = load_with_items(conn, rows).await?;
    Ok(Page { items, total })
}

pub(crate) async fn insert_reservation(
    conn: &mut PgConnection,
    reservation: &Reservation,
) -> Result<(), DomainError> {
    let result = sqlx::query(
        "INSERT INTO reservations (
            id, reservation_key, commission_id, status, expires_at,
            reason, created_by, created_at, updated_at, resolved_at
         ) VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10)",
    )
    .bind(reservation.id)
    .bind(&reservation.reservation_key)
    .bind(&reservation.commission_id)
    .bind(reservation.status.as_str())
    .bind(reservation.expires_at)
    .bind(&reservation.reason)
    .bind(reservation.created_by)
    .bind(reservation.created_at)
    .bind(reservation.updated_at)
    .bind(reservation.resolved_at)
    .execute(&mut *conn)
    .await;

    match result {
        Ok(_) => {}
        Err(err) if is_unique_violation(&err) => {
            return Err(DomainError::Conflict(format!(
                "reservation_key '{}' already exists",
                reservation.reservation_key
            )));
        }
        Err(err) => {
            return Err(DomainError::Internal(format!("insert_reservation: {err}")));
        }
    }

    for item in &reservation.items {
        sqlx::query(
            "INSERT INTO reservation_items (reservation_id, material_id, quantity)
             VALUES ($1, $2, $3)",
        )
        .bind(reservation.id)
        .bind(item.material_id)
        .bind(item.quantity)
        .execute(&mut *conn)
        .await
        .map_err(|e| DomainError::Internal(format!("insert_reservation_item: {e}")))?;
    }

    Ok(())
}

pub(crate) async fn update_reservation_status<'e, E>(
    executor: E,
    id: Uuid,
    status: ReservationStatus,
    reason: &str,
    updated_at: DateTime<Utc>,
    resolved_at: DateTime<Utc>,
) -> Result<(), DomainError>
where
    E: PgExecutor<'e>,
{
    sqlx::query(
        "UPDATE reservations
         SET status = $2,
             reason = $3,
             updated_at = $4,
             resolved_at = $5
         WHERE id = $1",
    )
    .bind(id)
    .bind(status.as_str())
    .bind(reason)
    .bind(updated_at)
    .bind(resolved_at)
    .execute(executor)
    .await
    .map_err(|e| DomainError::Internal(format!("update_reservation_status: {e}")))?;

    Ok(())
}

pub(crate) async fn find_expired_reservations_for_update(
    conn: &mut PgConnection,
    now: DateTime<Utc>,
    limit: i64,
) -> Result<Vec<Reservation>, DomainError> {
    let rows: Vec<ReservationRow> = sqlx::query_as(&format!(
        "{SELECT_RESERVATIONS_COLUMNS}
         WHERE status = 'reserved'
           AND expires_at IS NOT NULL
           AND expires_at <= $1
         ORDER BY expires_at ASC, id ASC
         LIMIT $2
         FOR UPDATE SKIP LOCKED"
    ))
    .bind(now)
    .bind(limit)
    .fetch_all(&mut *conn)
    .await
    .map_err(|e| DomainError::Internal(format!("find_expired_reservations_for_update: {e}")))?;

    load_with_items(conn, rows).await
}
