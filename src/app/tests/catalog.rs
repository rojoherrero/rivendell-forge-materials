use uuid::Uuid;

use crate::app::{CreateMaterialInput, MaterialsService, UpdateMaterialInput};
use crate::domain::errors::DomainError;
use crate::domain::events::OutboundMaterialEvent;
use crate::domain::model::{
    ListMaterialsFilter, MaterialCategory, MaterialRarity, MaterialUnit, MovementType,
};

use super::{make_service, mithril_input, patron, smith, steward};

#[tokio::test]
async fn create_material_normalizes_code_writes_initial_restock_and_emits_events() {
    let (svc, store, _) = make_service(0);
    let caller = steward();

    // Above threshold: initial restock movement + Created event only.
    let created = svc
        .create_material(&caller, mithril_input(12, 5), "req-create-1")
        .await
        .expect("create material");
    assert_eq!(created.code, "mithril_ingot");
    assert_eq!(created.available_qty, 12);
    assert_eq!(created.reserved_qty, 0);

    let snap = store.snapshot();
    assert_eq!(snap.movements.len(), 1);
    assert_eq!(snap.movements[0].movement_type, MovementType::Restock);
    assert_eq!(snap.movements[0].delta_available, 12);
    assert_eq!(snap.movements[0].reason, "initial_stock");
    assert_eq!(snap.events.len(), 1);
    assert!(matches!(
        snap.events[0],
        OutboundMaterialEvent::Created { .. }
    ));

    // Zero initial qty <= threshold: no initial movement, emits Created + LowStockDetected.
    let low = svc
        .create_material(
            &caller,
            CreateMaterialInput {
                code: "moonstone".to_string(),
                name: "Moonstone".to_string(),
                category: MaterialCategory::Gem,
                unit: MaterialUnit::Shard,
                rarity: MaterialRarity::Legendary,
                initial_qty: 0,
                low_stock_threshold: 4,
                notes: String::new(),
            },
            "req-create-2",
        )
        .await
        .expect("create low stock material");
    assert!(low.is_low_stock());

    let snap = store.snapshot();
    assert_eq!(snap.movements.len(), 1);
    assert_eq!(snap.events.len(), 3);
    assert!(matches!(
        snap.events[2],
        OutboundMaterialEvent::LowStockDetected {
            available_quantity: 0,
            low_stock_threshold: 4,
            ..
        }
    ));
}

#[tokio::test]
async fn create_material_enforces_rbac_validation_and_uniqueness() {
    let (svc, store, _) = make_service(0);
    let st = steward();

    // RBAC: smith & patron cannot create.
    assert!(matches!(
        svc.create_material(&smith(), mithril_input(5, 2), "r1")
            .await,
        Err(DomainError::Forbidden(_))
    ));
    assert!(matches!(
        svc.create_material(&patron(), mithril_input(5, 2), "r2")
            .await,
        Err(DomainError::Forbidden(_))
    ));

    // Validation errors.
    let bad_inputs = [
        CreateMaterialInput {
            code: "a".to_string(),
            ..mithril_input(1, 0)
        },
        CreateMaterialInput {
            code: "bad code!".to_string(),
            ..mithril_input(1, 0)
        },
        CreateMaterialInput {
            name: "   ".to_string(),
            ..mithril_input(1, 0)
        },
        CreateMaterialInput {
            name: "x".repeat(121),
            ..mithril_input(1, 0)
        },
        CreateMaterialInput {
            initial_qty: -1,
            ..mithril_input(1, 0)
        },
        CreateMaterialInput {
            low_stock_threshold: -1,
            ..mithril_input(1, 0)
        },
        CreateMaterialInput {
            notes: "n".repeat(501),
            ..mithril_input(1, 0)
        },
    ];
    for input in bad_inputs {
        assert!(matches!(
            svc.create_material(&st, input, "r").await,
            Err(DomainError::Validation(_))
        ));
    }

    // Duplicate code -> Conflict and zero extra events.
    svc.create_material(&st, mithril_input(5, 2), "r-ok")
        .await
        .unwrap();
    assert!(matches!(
        svc.create_material(&st, mithril_input(5, 2), "r-dup").await,
        Err(DomainError::Conflict(_))
    ));
    assert_eq!(store.snapshot().events.len(), 1);
}

#[tokio::test]
async fn list_get_and_update_material_cover_filters_pagination_and_noop_patch() {
    let (svc, store, clock) = make_service(0);
    let st = steward();

    let mat = svc
        .create_material(&st, mithril_input(10, 5), "r1")
        .await
        .unwrap();

    // Any authenticated role (including patron) can list & get.
    let page = svc
        .list_materials(
            &patron(),
            ListMaterialsFilter {
                category: Some(MaterialCategory::Metal),
                rarity: Some(MaterialRarity::Legendary),
                low_stock_only: Some(false),
                limit: 0, // normalizes to 50
                offset: 0,
            },
        )
        .await
        .unwrap();
    assert_eq!(page.total, 1);
    assert_eq!(page.items[0].id, mat.id);

    let fetched = svc.get_material(&patron(), mat.id).await.unwrap();
    assert_eq!(fetched, mat);
    assert!(matches!(
        svc.get_material(&patron(), Uuid::now_v7()).await,
        Err(DomainError::NotFound(_))
    ));

    // Pagination bounds.
    assert!(matches!(
        svc.list_materials(
            &patron(),
            ListMaterialsFilter {
                limit: 101,
                ..Default::default()
            }
        )
        .await,
        Err(DomainError::Validation(_))
    ));
    assert!(matches!(
        svc.list_materials(
            &patron(),
            ListMaterialsFilter {
                offset: -1,
                ..Default::default()
            }
        )
        .await,
        Err(DomainError::Validation(_))
    ));

    // Update RBAC, not found, validation.
    assert!(matches!(
        svc.update_material(&smith(), mat.id, UpdateMaterialInput::default())
            .await,
        Err(DomainError::Forbidden(_))
    ));
    assert!(matches!(
        svc.update_material(&st, Uuid::now_v7(), UpdateMaterialInput::default())
            .await,
        Err(DomainError::NotFound(_))
    ));
    assert!(matches!(
        svc.update_material(
            &st,
            mat.id,
            UpdateMaterialInput {
                name: Some("  ".to_string()),
                ..Default::default()
            }
        )
        .await,
        Err(DomainError::Validation(_))
    ));
    assert!(matches!(
        svc.update_material(
            &st,
            mat.id,
            UpdateMaterialInput {
                low_stock_threshold: Some(-5),
                ..Default::default()
            }
        )
        .await,
        Err(DomainError::Validation(_))
    ));
    assert!(matches!(
        svc.update_material(
            &st,
            mat.id,
            UpdateMaterialInput {
                notes: Some("z".repeat(501)),
                ..Default::default()
            }
        )
        .await,
        Err(DomainError::Validation(_))
    ));

    // No-op patch does not advance updated_at.
    clock.advance_secs(60);
    let unchanged = svc
        .update_material(
            &st,
            mat.id,
            UpdateMaterialInput {
                name: Some("  Mithril Ingot  ".to_string()),
                ..Default::default()
            },
        )
        .await
        .unwrap();
    assert_eq!(unchanged.updated_at, mat.updated_at);

    // Real metadata update (including raising threshold above available_qty) stays metadata-only (no LowStockDetected).
    let updated = svc
        .update_material(
            &st,
            mat.id,
            UpdateMaterialInput {
                name: Some("Refined Mithril".to_string()),
                rarity: Some(MaterialRarity::Rare),
                low_stock_threshold: Some(20),
                notes: Some("Updated note".to_string()),
            },
        )
        .await
        .unwrap();
    assert_eq!(updated.name, "Refined Mithril");
    assert_eq!(updated.rarity, MaterialRarity::Rare);
    assert_eq!(updated.low_stock_threshold, 20);
    assert_eq!(updated.notes, "Updated note");
    assert!(updated.updated_at > mat.updated_at);
    assert_eq!(store.snapshot().events.len(), 1);

    // Also exercise MaterialsService::new default constructor.
    let _svc_default_clock = MaterialsService::new(store.clone() as _, store.clone() as _, -10);
}
