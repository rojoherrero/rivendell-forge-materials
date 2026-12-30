use uuid::Uuid;

use crate::app::ReserveMaterialsInput;
use crate::domain::errors::DomainError;
use crate::domain::events::OutboundMaterialEvent;
use crate::domain::model::{ListMaterialsFilter, MovementType, ReservationItem, ReservationStatus};
use crate::domain::ports::Clock;

use super::{make_service, mithril_input, patron, smith, steward};

#[tokio::test]
async fn consume_and_release_transitions_are_idempotent_and_reject_invalid_states() {
    let (svc, store, clock) = make_service(0);
    let st = steward();
    let sm = smith();

    let mat = svc
        .create_material(&st, mithril_input(10, 2), "c1")
        .await
        .unwrap();

    // Reserve 4 -> avail 6, reserved 4
    let r1 = svc
        .reserve_materials(
            &sm,
            ReserveMaterialsInput {
                reservation_key: "commission:consume".to_string(),
                commission_id: "consume".to_string(),
                items: vec![ReservationItem {
                    material_id: mat.id,
                    quantity: 4,
                }],
                ttl_seconds: None,
                reason: "forge sword".to_string(),
            },
            "req-1",
        )
        .await
        .unwrap()
        .reservation;

    // Patron blocked.
    assert!(matches!(
        svc.consume_reservation(&patron(), r1.id, "done", "req")
            .await,
        Err(DomainError::Forbidden(_))
    ));
    assert!(matches!(
        svc.release_reservation(&patron(), r1.id, "cancel", "req")
            .await,
        Err(DomainError::Forbidden(_))
    ));

    // Consume -> avail stays 6, reserved 0
    clock.advance_secs(10);
    let consumed = svc
        .consume_reservation(&sm, r1.id, "forging started", "req-consume")
        .await
        .unwrap();
    assert_eq!(consumed.status, ReservationStatus::Consumed);
    assert_eq!(consumed.resolved_at, Some(clock.now()));
    let m = svc.get_material(&sm, mat.id).await.unwrap();
    assert_eq!((m.available_qty, m.reserved_qty), (6, 0));
    let snap = store.snapshot();
    assert_eq!(snap.movements.last().unwrap().delta_reserved, -4);
    assert!(matches!(
        snap.events.last().unwrap(),
        OutboundMaterialEvent::Consumed { reservation_id, .. } if *reservation_id == r1.id
    ));

    // Idempotent second consume -> no extra events/movements.
    let event_count_before = store.snapshot().events.len();
    let consumed_again = svc
        .consume_reservation(&sm, r1.id, "retry", "req-consume-2")
        .await
        .unwrap();
    assert_eq!(consumed_again.status, ReservationStatus::Consumed);
    assert_eq!(store.snapshot().events.len(), event_count_before);

    // Releasing an already consumed reservation -> InvalidReservationState("cannot release ...").
    let rel_err = svc
        .release_reservation(&sm, r1.id, "too late", "req-rel")
        .await
        .unwrap_err();
    assert!(matches!(
        rel_err,
        DomainError::InvalidReservationState(ref msg) if msg.contains("cannot release")
    ));

    // Reserve 3 more -> avail 3, reserved 3, then release -> avail 6, reserved 0.
    let r2 = svc
        .reserve_materials(
            &sm,
            ReserveMaterialsInput {
                reservation_key: "commission:release".to_string(),
                commission_id: "release".to_string(),
                items: vec![ReservationItem {
                    material_id: mat.id,
                    quantity: 3,
                }],
                ttl_seconds: None,
                reason: "original reason".to_string(),
            },
            "req-2",
        )
        .await
        .unwrap()
        .reservation;

    let released = svc
        .release_reservation(&sm, r2.id, "", "req-release")
        .await
        .unwrap();
    assert_eq!(released.status, ReservationStatus::Released);
    assert_eq!(released.reason, "original reason");
    let m = svc.get_material(&sm, mat.id).await.unwrap();
    assert_eq!((m.available_qty, m.reserved_qty), (6, 0));
    let snap = store.snapshot();
    assert_eq!(snap.movements.last().unwrap().delta_reserved, -3);
    assert!(matches!(
        snap.events.last().unwrap(),
        OutboundMaterialEvent::Released { reservation_id, expired: false, .. } if *reservation_id == r2.id
    ));

    // Idempotent second release; consuming released fails with "cannot consume".
    assert_eq!(
        svc.release_reservation(&sm, r2.id, "again", "r")
            .await
            .unwrap()
            .status,
        ReservationStatus::Released
    );
    let cons_err = svc
        .consume_reservation(&sm, r2.id, "nope", "r")
        .await
        .unwrap_err();
    assert!(matches!(
        cons_err,
        DomainError::InvalidReservationState(ref msg) if msg.contains("cannot consume")
    ));
    assert!(matches!(
        svc.consume_reservation(&sm, Uuid::now_v7(), "nope", "r")
            .await,
        Err(DomainError::NotFound(_))
    ));

    // Missing reserved material during explicit consume returns Internal error.
    let r3 = svc
        .reserve_materials(
            &sm,
            ReserveMaterialsInput {
                reservation_key: "commission:missing-mat".to_string(),
                commission_id: "missing-mat".to_string(),
                items: vec![ReservationItem {
                    material_id: mat.id,
                    quantity: 1,
                }],
                ttl_seconds: None,
                reason: "test".to_string(),
            },
            "req-3",
        )
        .await
        .unwrap()
        .reservation;
    store.remove_material_directly(mat.id);
    assert!(matches!(
        svc.consume_reservation(&sm, r3.id, "done", "r").await,
        Err(DomainError::Internal(_))
    ));
}

#[tokio::test]
async fn expire_overdue_reservations_restores_stock_and_emits_expired_release() {
    let (svc, store, clock) = make_service(0);
    let st = steward();
    let sm = smith();

    let mat = svc
        .create_material(&st, mithril_input(10, 2), "c1")
        .await
        .unwrap();

    let res = svc
        .reserve_materials(
            &sm,
            ReserveMaterialsInput {
                reservation_key: "commission:ttl".to_string(),
                commission_id: "ttl-1".to_string(),
                items: vec![ReservationItem {
                    material_id: mat.id,
                    quantity: 4,
                }],
                ttl_seconds: Some(60),
                reason: "short hold".to_string(),
            },
            "req-ttl",
        )
        .await
        .unwrap()
        .reservation;

    assert!(matches!(
        svc.expire_overdue_reservations(0).await,
        Err(DomainError::Validation(_))
    ));
    assert_eq!(svc.expire_overdue_reservations(25).await.unwrap(), 0);

    // Advance past TTL -> sweeper expires it, restores available_qty, writes expire movement + Released(expired=true).
    clock.advance_secs(61);
    assert_eq!(svc.expire_overdue_reservations(25).await.unwrap(), 1);
    assert_eq!(svc.expire_overdue_reservations(25).await.unwrap(), 0);

    let m = svc.get_material(&sm, mat.id).await.unwrap();
    assert_eq!((m.available_qty, m.reserved_qty), (10, 0));

    let fetched = svc.get_reservation(&sm, Some(res.id), None).await.unwrap();
    assert_eq!(fetched.status, ReservationStatus::Expired);

    let snap = store.snapshot();
    assert_eq!(
        snap.movements.last().unwrap().movement_type,
        MovementType::Expire
    );
    assert_eq!(snap.movements.last().unwrap().actor_id, None);
    assert!(matches!(
        snap.events.last().unwrap(),
        OutboundMaterialEvent::Released {
            meta,
            expired: true,
            reason,
            ..
        } if meta.correlation_id == "ttl-sweeper" && reason == "reservation_expired"
    ));

    // Missing material defensive branch during expiry succeeds cleanly without error.
    let res2 = svc
        .reserve_materials(
            &sm,
            ReserveMaterialsInput {
                reservation_key: "commission:ttl-missing".to_string(),
                commission_id: "ttl-2".to_string(),
                items: vec![ReservationItem {
                    material_id: mat.id,
                    quantity: 1,
                }],
                ttl_seconds: Some(10),
                reason: "hold".to_string(),
            },
            "req-ttl-2",
        )
        .await
        .unwrap()
        .reservation;
    store.remove_material_directly(mat.id);
    clock.advance_secs(11);
    assert_eq!(svc.expire_overdue_reservations(10).await.unwrap(), 1);
    assert_eq!(
        svc.get_reservation(&sm, Some(res2.id), None)
            .await
            .unwrap()
            .status,
        ReservationStatus::Expired
    );
}

#[tokio::test]
async fn seed_default_materials_populates_six_middle_earth_materials_idempotently() {
    let (svc, store, _) = make_service(0);

    let seeded = svc.seed_default_materials_if_empty().await.unwrap();
    assert_eq!(seeded, 6);
    assert_eq!(svc.seed_default_materials_if_empty().await.unwrap(), 0);

    let page = svc
        .list_materials(&steward(), ListMaterialsFilter::default())
        .await
        .unwrap();
    assert_eq!(page.total, 6);
    assert_eq!(store.snapshot().movements.len(), 6);

    let low = svc
        .list_materials(
            &steward(),
            ListMaterialsFilter {
                low_stock_only: Some(true),
                ..Default::default()
            },
        )
        .await
        .unwrap();
    assert_eq!(low.total, 1);
    assert_eq!(low.items[0].code, "noldorin_moonstone");
}
