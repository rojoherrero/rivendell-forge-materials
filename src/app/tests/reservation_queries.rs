use uuid::Uuid;

use crate::app::ReserveMaterialsInput;
use crate::domain::errors::DomainError;
use crate::domain::model::{ListReservationsFilter, ReservationItem, ReservationStatus};

use super::{make_service, mithril_input, patron, smith, steward};

#[tokio::test]
async fn list_and_get_reservations_support_id_key_filters_and_rbac() {
    let (svc, _, _) = make_service(0);
    let st = steward();
    let sm = smith();

    let mat = svc
        .create_material(&st, mithril_input(10, 2), "c1")
        .await
        .unwrap();
    let created = svc
        .reserve_materials(
            &sm,
            ReserveMaterialsInput {
                reservation_key: "commission:q1".to_string(),
                commission_id: "q1".to_string(),
                items: vec![ReservationItem {
                    material_id: mat.id,
                    quantity: 2,
                }],
                ttl_seconds: None,
                reason: "query-test".to_string(),
            },
            "req-q1",
        )
        .await
        .unwrap()
        .reservation;

    let by_id = svc
        .get_reservation(&sm, Some(created.id), None)
        .await
        .unwrap();
    let by_key = svc
        .get_reservation(&sm, None, Some("commission:q1"))
        .await
        .unwrap();
    assert_eq!(by_id.id, by_key.id);

    let list = svc
        .list_reservations(
            &sm,
            ListReservationsFilter {
                status: Some(ReservationStatus::Reserved),
                commission_id: Some("q1".to_string()),
                limit: 0,
                offset: 0,
            },
        )
        .await
        .unwrap();
    assert_eq!(list.total, 1);

    assert!(matches!(
        svc.list_reservations(&patron(), ListReservationsFilter::default())
            .await,
        Err(DomainError::Forbidden(_))
    ));
    assert!(matches!(
        svc.get_reservation(&patron(), Some(created.id), None).await,
        Err(DomainError::Forbidden(_))
    ));
    assert!(matches!(
        svc.get_reservation(&sm, None, Some("   ")).await,
        Err(DomainError::Validation(_))
    ));
    assert!(matches!(
        svc.get_reservation(&sm, Some(Uuid::now_v7()), None).await,
        Err(DomainError::NotFound(_))
    ));
    assert!(matches!(
        svc.get_reservation(&sm, None, Some("nonexistent")).await,
        Err(DomainError::NotFound(_))
    ));
}

#[tokio::test]
async fn check_availability_batches_merges_and_validates_inputs() {
    let (svc, _, _) = make_service(0);
    let st = steward();
    let sm = smith();

    let mat = svc
        .create_material(&st, mithril_input(5, 2), "c1")
        .await
        .unwrap();
    let missing_id = Uuid::now_v7();

    let results = svc
        .check_availability(
            &sm,
            &[
                ReservationItem {
                    material_id: mat.id,
                    quantity: 2,
                },
                ReservationItem {
                    material_id: mat.id,
                    quantity: 3,
                },
                ReservationItem {
                    material_id: missing_id,
                    quantity: 1,
                },
            ],
        )
        .await
        .unwrap();
    assert_eq!(results.len(), 2);
    assert!(results[0].found && results[0].sufficient && results[0].requested_quantity == 5);
    assert!(!results[1].found && !results[1].sufficient && results[1].available_quantity == 0);

    assert!(matches!(
        svc.check_availability(
            &patron(),
            &[ReservationItem {
                material_id: mat.id,
                quantity: 1
            }]
        )
        .await,
        Err(DomainError::Forbidden(_))
    ));
    assert!(matches!(
        svc.check_availability(&sm, &[]).await,
        Err(DomainError::Validation(_))
    ));
    assert!(matches!(
        svc.check_availability(
            &sm,
            &[ReservationItem {
                material_id: mat.id,
                quantity: 0
            }]
        )
        .await,
        Err(DomainError::Validation(_))
    ));
    assert!(matches!(
        svc.check_availability(
            &sm,
            &[
                ReservationItem {
                    material_id: mat.id,
                    quantity: i64::MAX
                },
                ReservationItem {
                    material_id: mat.id,
                    quantity: 1
                },
            ]
        )
        .await,
        Err(DomainError::Validation(_))
    ));
}
