use uuid::Uuid;

use crate::app::AdjustStockInput;
use crate::domain::errors::DomainError;
use crate::domain::events::OutboundMaterialEvent;
use crate::domain::model::MovementType;

use super::{make_service, mithril_input, patron, smith, steward};

#[tokio::test]
async fn adjust_stock_updates_ledger_and_emits_low_stock_only_on_crossing() {
    let (svc, store, _) = make_service(0);
    let st = steward();

    let mat = svc
        .create_material(&st, mithril_input(10, 5), "r-create")
        .await
        .unwrap();

    // Positive restock -> 15
    let restocked = svc
        .adjust_stock(
            &st,
            AdjustStockInput {
                material_id: mat.id,
                movement_type: MovementType::Restock,
                delta: 5,
                reason: "caravan arrived".to_string(),
            },
            "r-restock",
        )
        .await
        .unwrap();
    assert_eq!(restocked.available_qty, 15);
    assert_eq!(store.snapshot().events.len(), 2); // Created + StockAdjusted

    // Negative adjustment crossing threshold (15 -> 4 <= 5) emits StockAdjusted + LowStockDetected.
    let crossed = svc
        .adjust_stock(
            &st,
            AdjustStockInput {
                material_id: mat.id,
                movement_type: MovementType::Adjustment,
                delta: -11,
                reason: "inventory audit".to_string(),
            },
            "r-adj-1",
        )
        .await
        .unwrap();
    assert_eq!(crossed.available_qty, 4);
    let events = store.snapshot().events;
    assert_eq!(events.len(), 4);
    assert!(matches!(
        events[2],
        OutboundMaterialEvent::StockAdjusted {
            delta_available: -11,
            available_after: 4,
            ..
        }
    ));
    assert!(matches!(
        events[3],
        OutboundMaterialEvent::LowStockDetected {
            available_quantity: 4,
            ..
        }
    ));

    // Already low stock (4 -> 2): emits StockAdjusted ONLY, no duplicate LowStockDetected!
    let still_low = svc
        .adjust_stock(
            &st,
            AdjustStockInput {
                material_id: mat.id,
                movement_type: MovementType::Adjustment,
                delta: -2,
                reason: "damage".to_string(),
            },
            "r-adj-2",
        )
        .await
        .unwrap();
    assert_eq!(still_low.available_qty, 2);
    assert_eq!(store.snapshot().events.len(), 5);

    // Boundary: adjusting down to exact 0 with a 256-character reason must succeed.
    let exact_zero = svc
        .adjust_stock(
            &st,
            AdjustStockInput {
                material_id: mat.id,
                movement_type: MovementType::Adjustment,
                delta: -2,
                reason: "a".repeat(256),
            },
            "r-adj-zero",
        )
        .await
        .unwrap();
    assert_eq!(exact_zero.available_qty, 0);
}

#[tokio::test]
async fn adjust_stock_rejects_underflow_overflow_validation_and_rbac() {
    let (svc, store, _) = make_service(0);
    let st = steward();

    let mat = svc
        .create_material(&st, mithril_input(5, 2), "r-create")
        .await
        .unwrap();

    // RBAC
    assert!(matches!(
        svc.adjust_stock(
            &smith(),
            AdjustStockInput {
                material_id: mat.id,
                movement_type: MovementType::Restock,
                delta: 1,
                reason: "nope".to_string(),
            },
            "r",
        )
        .await,
        Err(DomainError::Forbidden(_))
    ));

    // Validation cases
    let bad = [
        (MovementType::Reserve, 1, "bad type"),
        (MovementType::Adjustment, 0, "zero delta"),
        (MovementType::Restock, -1, "negative restock"),
        (MovementType::Restock, 1, "   "),
        (MovementType::Restock, 1, &"a".repeat(257)),
    ];
    for (mtype, delta, reason) in bad {
        assert!(matches!(
            svc.adjust_stock(
                &st,
                AdjustStockInput {
                    material_id: mat.id,
                    movement_type: mtype,
                    delta,
                    reason: reason.to_string(),
                },
                "r",
            )
            .await,
            Err(DomainError::Validation(_))
        ));
    }

    // Not found
    assert!(matches!(
        svc.adjust_stock(
            &st,
            AdjustStockInput {
                material_id: Uuid::now_v7(),
                movement_type: MovementType::Restock,
                delta: 1,
                reason: "missing".to_string(),
            },
            "r",
        )
        .await,
        Err(DomainError::NotFound(_))
    ));

    // Underflow -> InsufficientStock + rollback
    assert!(matches!(
        svc.adjust_stock(
            &st,
            AdjustStockInput {
                material_id: mat.id,
                movement_type: MovementType::Adjustment,
                delta: -6,
                reason: "too much".to_string(),
            },
            "r",
        )
        .await,
        Err(DomainError::InsufficientStock {
            material_id,
            requested: 6,
            available: 5,
        }) if material_id == mat.id
    ));

    // i64::MAX overflow guard
    assert!(matches!(
        svc.adjust_stock(
            &st,
            AdjustStockInput {
                material_id: mat.id,
                movement_type: MovementType::Restock,
                delta: i64::MAX,
                reason: "overflow".to_string(),
            },
            "r",
        )
        .await,
        Err(DomainError::Validation(_))
    ));

    assert_eq!(
        svc.get_material(&st, mat.id).await.unwrap().available_qty,
        5
    );
    assert_eq!(store.snapshot().events.len(), 1);
}

#[tokio::test]
async fn list_movements_enforces_staff_rbac_and_returns_newest_first() {
    let (svc, _, _) = make_service(0);
    let st = steward();

    let mat = svc
        .create_material(&st, mithril_input(10, 5), "r1")
        .await
        .unwrap();
    svc.adjust_stock(
        &st,
        AdjustStockInput {
            material_id: mat.id,
            movement_type: MovementType::Restock,
            delta: 3,
            reason: "second".to_string(),
        },
        "r2",
    )
    .await
    .unwrap();

    // Patron denied; smith allowed.
    assert!(matches!(
        svc.list_movements(&patron(), mat.id, 10, 0).await,
        Err(DomainError::Forbidden(_))
    ));
    assert!(matches!(
        svc.list_movements(&smith(), Uuid::now_v7(), 10, 0).await,
        Err(DomainError::NotFound(_))
    ));

    let page = svc.list_movements(&smith(), mat.id, 0, 0).await.unwrap();
    assert_eq!(page.total, 2);
    assert_eq!(page.items[0].reason, "second");
    assert_eq!(page.items[1].reason, "initial_stock");
}
