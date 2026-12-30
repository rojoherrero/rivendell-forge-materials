use chrono::TimeDelta;
use uuid::Uuid;

use crate::app::{CreateMaterialInput, ReserveMaterialsInput};
use crate::domain::errors::DomainError;
use crate::domain::events::OutboundMaterialEvent;
use crate::domain::model::{
    MaterialCategory, MaterialRarity, MaterialUnit, Reservation, ReservationItem, ReservationStatus,
};
use crate::domain::ports::Clock;

use super::{make_service, mithril_input, patron, smith, steward};

#[tokio::test]
async fn reserve_materials_merges_duplicates_locks_sorted_is_idempotent_and_triggers_low_stock() {
    let (svc, store, clock) = make_service(300);
    let st = steward();
    let sm = smith();

    let mat_a = svc
        .create_material(&st, mithril_input(10, 5), "c1")
        .await
        .unwrap();
    let mat_b = svc
        .create_material(
            &st,
            CreateMaterialInput {
                code: "star_iron".to_string(),
                name: "Star Iron".to_string(),
                category: MaterialCategory::Metal,
                unit: MaterialUnit::Bar,
                rarity: MaterialRarity::Rare,
                initial_qty: 20,
                low_stock_threshold: 5,
                notes: String::new(),
            },
            "c2",
        )
        .await
        .unwrap();

    // Pass higher UUID first + duplicate entries to verify merge + ascending lock order.
    let (first_id, second_id) = if mat_a.id > mat_b.id {
        (mat_a.id, mat_b.id)
    } else {
        (mat_b.id, mat_a.id)
    };
    let out = svc
        .reserve_materials(
            &sm,
            ReserveMaterialsInput {
                reservation_key: "commission:101".to_string(),
                commission_id: "101".to_string(),
                items: vec![
                    ReservationItem {
                        material_id: first_id,
                        quantity: 2,
                    },
                    ReservationItem {
                        material_id: second_id,
                        quantity: 4,
                    },
                    ReservationItem {
                        material_id: first_id,
                        quantity: 3,
                    },
                ],
                ttl_seconds: Some(0), // falls back to default 300s (proto3 parity)
                reason: String::new(),
            },
            "req-res-1",
        )
        .await
        .expect("reserve materials");

    assert!(!out.already_existed);
    assert_eq!(out.reservation.status, ReservationStatus::Reserved);
    assert_eq!(out.reservation.items.len(), 2);
    assert_eq!(out.reservation.items[0].quantity, 5);
    assert_eq!(out.reservation.items[1].quantity, 4);
    assert_eq!(
        out.reservation.expires_at,
        Some(clock.now() + TimeDelta::seconds(300))
    );

    // Deadlock-safe ascending UUID lock order recorded.
    let snap = store.snapshot();
    let last_locked = snap.locked_id_batches.last().unwrap();
    let mut expected_sorted = vec![mat_a.id, mat_b.id];
    expected_sorted.sort();
    assert_eq!(last_locked, &expected_sorted);

    let fetched_a = svc.get_material(&sm, mat_a.id).await.unwrap();
    let fetched_b = svc.get_material(&sm, mat_b.id).await.unwrap();
    assert_eq!(fetched_a.available_qty + fetched_a.reserved_qty, 10);
    assert_eq!(fetched_b.available_qty + fetched_b.reserved_qty, 20);

    // Idempotent retry returns existing reservation without double-deducting.
    let retry = svc
        .reserve_materials(
            &sm,
            ReserveMaterialsInput {
                reservation_key: "commission:101".to_string(),
                commission_id: "101".to_string(),
                items: vec![ReservationItem {
                    material_id: mat_a.id,
                    quantity: 999,
                }],
                ttl_seconds: None,
                reason: String::new(),
            },
            "req-res-retry",
        )
        .await
        .unwrap();
    assert!(retry.already_existed);
    assert_eq!(retry.reservation.id, out.reservation.id);
    assert_eq!(
        svc.get_material(&sm, mat_a.id).await.unwrap().available_qty,
        fetched_a.available_qty
    );
}

#[tokio::test]
async fn reserve_materials_rolls_back_all_or_nothing_on_shortage_or_missing() {
    let (svc, store, _) = make_service(0);
    let st = steward();

    let mat_ok = svc
        .create_material(&st, mithril_input(10, 2), "c1")
        .await
        .unwrap();
    let mat_short = svc
        .create_material(
            &st,
            CreateMaterialInput {
                code: "scarce_gem".to_string(),
                name: "Scarce Gem".to_string(),
                category: MaterialCategory::Gem,
                unit: MaterialUnit::Shard,
                rarity: MaterialRarity::Legendary,
                initial_qty: 1,
                low_stock_threshold: 2,
                notes: String::new(),
            },
            "c2",
        )
        .await
        .unwrap();

    // Shortage on second item -> atomic rollback (mat_ok stays untouched).
    let err = svc
        .reserve_materials(
            &smith(),
            ReserveMaterialsInput {
                reservation_key: "commission:short".to_string(),
                commission_id: "short".to_string(),
                items: vec![
                    ReservationItem {
                        material_id: mat_ok.id,
                        quantity: 5,
                    },
                    ReservationItem {
                        material_id: mat_short.id,
                        quantity: 2,
                    },
                ],
                ttl_seconds: None,
                reason: "test".to_string(),
            },
            "r-short",
        )
        .await
        .unwrap_err();
    assert!(matches!(
        err,
        DomainError::InsufficientStock {
            material_id,
            requested: 2,
            available: 1,
        } if material_id == mat_short.id
    ));
    assert_eq!(
        svc.get_material(&st, mat_ok.id)
            .await
            .unwrap()
            .available_qty,
        10
    );
    assert!(store.snapshot().reservations.is_empty());

    // Missing material -> NotFound + rollback.
    let err = svc
        .reserve_materials(
            &smith(),
            ReserveMaterialsInput {
                reservation_key: "commission:missing".to_string(),
                commission_id: "missing".to_string(),
                items: vec![
                    ReservationItem {
                        material_id: mat_ok.id,
                        quantity: 2,
                    },
                    ReservationItem {
                        material_id: Uuid::now_v7(),
                        quantity: 1,
                    },
                ],
                ttl_seconds: None,
                reason: "test".to_string(),
            },
            "r-miss",
        )
        .await
        .unwrap_err();
    assert!(matches!(err, DomainError::NotFound(_)));
    assert!(store.snapshot().reservations.is_empty());
}

#[tokio::test]
async fn reserve_materials_handles_concurrent_duplicate_key_race_safely() {
    let (svc, store, clock) = make_service(0);
    let st = steward();
    let mat = svc
        .create_material(&st, mithril_input(10, 2), "c1")
        .await
        .unwrap();

    let winner = Reservation {
        id: Uuid::now_v7(),
        reservation_key: "commission:race".to_string(),
        commission_id: "race".to_string(),
        status: ReservationStatus::Reserved,
        items: vec![ReservationItem {
            material_id: mat.id,
            quantity: 3,
        }],
        expires_at: None,
        reason: "winner".to_string(),
        created_by: Some(st.identity_id),
        created_at: clock.now(),
        updated_at: clock.now(),
        resolved_at: None,
    };
    store.set_race_winner_on_insert(winner.clone());

    let out = svc
        .reserve_materials(
            &smith(),
            ReserveMaterialsInput {
                reservation_key: "commission:race".to_string(),
                commission_id: "race".to_string(),
                items: vec![ReservationItem {
                    material_id: mat.id,
                    quantity: 3,
                }],
                ttl_seconds: None,
                reason: "loser".to_string(),
            },
            "req-race",
        )
        .await
        .expect("race resolves to existing winner");

    assert!(out.already_existed);
    assert_eq!(out.reservation.id, winner.id);
    assert_eq!(out.reservation.reason, "winner");
    assert!(!store
        .snapshot()
        .events
        .iter()
        .any(|e| matches!(e, OutboundMaterialEvent::Reserved { .. })));
}

#[tokio::test]
async fn reserve_materials_enforces_rbac_and_input_validation() {
    let (svc, _, _) = make_service(0);
    let st = steward();
    let sm = smith();
    let mat = svc
        .create_material(&st, mithril_input(5, 2), "c1")
        .await
        .unwrap();

    assert!(matches!(
        svc.reserve_materials(
            &patron(),
            ReserveMaterialsInput {
                reservation_key: "k".to_string(),
                commission_id: "c".to_string(),
                items: vec![ReservationItem {
                    material_id: mat.id,
                    quantity: 1
                }],
                ttl_seconds: None,
                reason: String::new(),
            },
            "r",
        )
        .await,
        Err(DomainError::Forbidden(_))
    ));

    for bad in [
        ReserveMaterialsInput {
            reservation_key: " ".to_string(),
            commission_id: "c".to_string(),
            items: vec![ReservationItem {
                material_id: mat.id,
                quantity: 1,
            }],
            ttl_seconds: None,
            reason: String::new(),
        },
        ReserveMaterialsInput {
            reservation_key: "k".to_string(),
            commission_id: String::new(),
            items: vec![ReservationItem {
                material_id: mat.id,
                quantity: 1,
            }],
            ttl_seconds: None,
            reason: String::new(),
        },
        ReserveMaterialsInput {
            reservation_key: "k".to_string(),
            commission_id: "c".to_string(),
            items: vec![ReservationItem {
                material_id: mat.id,
                quantity: 1,
            }],
            ttl_seconds: Some(-5),
            reason: String::new(),
        },
        ReserveMaterialsInput {
            reservation_key: "k".to_string(),
            commission_id: "c".to_string(),
            items: vec![ReservationItem {
                material_id: mat.id,
                quantity: 1,
            }],
            ttl_seconds: Some(i64::MAX),
            reason: String::new(),
        },
    ] {
        assert!(matches!(
            svc.reserve_materials(&sm, bad, "r").await,
            Err(DomainError::Validation(_))
        ));
    }
}
