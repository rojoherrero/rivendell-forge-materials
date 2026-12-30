use sqlx::{PgConnection, PgExecutor, Postgres, QueryBuilder};
use uuid::Uuid;

use crate::domain::errors::DomainError;
use crate::domain::model::{ListMaterialsFilter, Material, Page};

use super::mapping::{is_unique_violation, push_materials_filters, MaterialRow};

const SELECT_MATERIALS_COLUMNS: &str =
    "SELECT id, code, name, category, unit, rarity, available_qty, reserved_qty,
            low_stock_threshold, notes, created_at, updated_at
     FROM materials";

pub(crate) async fn count_materials<'e, E>(executor: E) -> Result<i64, DomainError>
where
    E: PgExecutor<'e>,
{
    let (count,): (i64,) = sqlx::query_as("SELECT COUNT(*) FROM materials")
        .fetch_one(executor)
        .await
        .map_err(|e| DomainError::Internal(format!("count_materials: {e}")))?;
    Ok(count)
}

pub(crate) async fn list_materials(
    conn: &mut PgConnection,
    filter: &ListMaterialsFilter,
) -> Result<Page<Material>, DomainError> {
    let mut count_qb: QueryBuilder<'_, Postgres> =
        QueryBuilder::new("SELECT COUNT(*) FROM materials");
    push_materials_filters(&mut count_qb, filter);

    let (total,): (i64,) = count_qb
        .build_query_as()
        .fetch_one(&mut *conn)
        .await
        .map_err(|e| DomainError::Internal(format!("count list_materials: {e}")))?;

    if total == 0 {
        return Ok(Page {
            items: Vec::new(),
            total: 0,
        });
    }

    let mut list_qb: QueryBuilder<'_, Postgres> = QueryBuilder::new(SELECT_MATERIALS_COLUMNS);
    push_materials_filters(&mut list_qb, filter);
    list_qb
        .push(" ORDER BY name ASC, id ASC LIMIT ")
        .push_bind(filter.limit)
        .push(" OFFSET ")
        .push_bind(filter.offset);

    let rows: Vec<MaterialRow> = list_qb
        .build_query_as()
        .fetch_all(&mut *conn)
        .await
        .map_err(|e| DomainError::Internal(format!("list_materials: {e}")))?;

    let items = rows
        .into_iter()
        .map(MaterialRow::into_domain)
        .collect::<Result<Vec<_>, _>>()?;

    Ok(Page { items, total })
}

pub(crate) async fn find_material<'e, E>(
    executor: E,
    id: Uuid,
) -> Result<Option<Material>, DomainError>
where
    E: PgExecutor<'e>,
{
    let row: Option<MaterialRow> =
        sqlx::query_as(&format!("{SELECT_MATERIALS_COLUMNS} WHERE id = $1"))
            .bind(id)
            .fetch_optional(executor)
            .await
            .map_err(|e| DomainError::Internal(format!("find_material: {e}")))?;

    row.map(MaterialRow::into_domain).transpose()
}

pub(crate) async fn find_materials_by_ids<'e, E>(
    executor: E,
    ids: &[Uuid],
) -> Result<Vec<Material>, DomainError>
where
    E: PgExecutor<'e>,
{
    if ids.is_empty() {
        return Ok(Vec::new());
    }

    let rows: Vec<MaterialRow> = sqlx::query_as(&format!(
        "{SELECT_MATERIALS_COLUMNS} WHERE id = ANY($1) ORDER BY id ASC"
    ))
    .bind(ids)
    .fetch_all(executor)
    .await
    .map_err(|e| DomainError::Internal(format!("find_materials_by_ids: {e}")))?;

    rows.into_iter().map(MaterialRow::into_domain).collect()
}

pub(crate) async fn find_materials_for_update<'e, E>(
    executor: E,
    ids: &[Uuid],
) -> Result<Vec<Material>, DomainError>
where
    E: PgExecutor<'e>,
{
    if ids.is_empty() {
        return Ok(Vec::new());
    }

    let rows: Vec<MaterialRow> = sqlx::query_as(&format!(
        "{SELECT_MATERIALS_COLUMNS} WHERE id = ANY($1) ORDER BY id ASC FOR UPDATE"
    ))
    .bind(ids)
    .fetch_all(executor)
    .await
    .map_err(|e| DomainError::Internal(format!("find_materials_for_update: {e}")))?;

    rows.into_iter().map(MaterialRow::into_domain).collect()
}

pub(crate) async fn insert_material<'e, E>(
    executor: E,
    material: &Material,
) -> Result<(), DomainError>
where
    E: PgExecutor<'e>,
{
    let result = sqlx::query(
        "INSERT INTO materials (
            id, code, name, category, unit, rarity,
            available_qty, reserved_qty, low_stock_threshold,
            notes, created_at, updated_at
         ) VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11, $12)",
    )
    .bind(material.id)
    .bind(&material.code)
    .bind(&material.name)
    .bind(material.category.as_str())
    .bind(material.unit.as_str())
    .bind(material.rarity.as_str())
    .bind(material.available_qty)
    .bind(material.reserved_qty)
    .bind(material.low_stock_threshold)
    .bind(&material.notes)
    .bind(material.created_at)
    .bind(material.updated_at)
    .execute(executor)
    .await;

    match result {
        Ok(_) => Ok(()),
        Err(err) if is_unique_violation(&err) => Err(DomainError::Conflict(format!(
            "material code '{}' already exists",
            material.code
        ))),
        Err(err) => Err(DomainError::Internal(format!("insert_material: {err}"))),
    }
}

pub(crate) async fn update_material<'e, E>(
    executor: E,
    material: &Material,
) -> Result<(), DomainError>
where
    E: PgExecutor<'e>,
{
    sqlx::query(
        "UPDATE materials
         SET name = $2,
             rarity = $3,
             available_qty = $4,
             reserved_qty = $5,
             low_stock_threshold = $6,
             notes = $7,
             updated_at = $8
         WHERE id = $1",
    )
    .bind(material.id)
    .bind(&material.name)
    .bind(material.rarity.as_str())
    .bind(material.available_qty)
    .bind(material.reserved_qty)
    .bind(material.low_stock_threshold)
    .bind(&material.notes)
    .bind(material.updated_at)
    .execute(executor)
    .await
    .map_err(|e| DomainError::Internal(format!("update_material: {e}")))?;

    Ok(())
}
