use std::str::FromStr;

use chrono::Utc;
use uuid::Uuid;

use super::errors::DomainError;
use super::events::{
    EventMeta, OutboundMaterialEvent, EVENT_PRODUCER, SUBJECT_CONSUMED, SUBJECT_CREATED,
    SUBJECT_LOW_STOCK_DETECTED, SUBJECT_RELEASED, SUBJECT_RESERVED, SUBJECT_STOCK_ADJUSTED,
};
use super::model::{
    Claims, ListMaterialsFilter, ListReservationsFilter, Material, MaterialCategory,
    MaterialRarity, MaterialUnit, MovementType, ReservationItem, ReservationStatus, Role,
};
use super::ports::{Clock, SystemClock};

fn sample_material(available_qty: i64, low_stock_threshold: i64) -> Material {
    let now = Utc::now();
    Material {
        id: Uuid::now_v7(),
        code: "mithril_ingot".to_string(),
        name: "Mithril Ingot".to_string(),
        category: MaterialCategory::Metal,
        unit: MaterialUnit::Ingot,
        rarity: MaterialRarity::Legendary,
        available_qty,
        reserved_qty: 0,
        low_stock_threshold,
        notes: String::new(),
        created_at: now,
        updated_at: now,
    }
}

#[test]
fn enum_string_roundtrips_and_rejects_unknown_values() {
    for (v, s) in [
        (Role::Steward, "steward"),
        (Role::MasterSmith, "master_smith"),
        (Role::Smith, "smith"),
        (Role::Patron, "patron"),
    ] {
        assert_eq!(v.as_str(), s);
        assert_eq!(v.to_string(), s);
        assert_eq!(Role::from_str(s).unwrap(), v);
    }
    assert!(Role::from_str("orc").is_err());

    for (v, s) in [
        (MaterialCategory::Metal, "metal"),
        (MaterialCategory::Wood, "wood"),
        (MaterialCategory::Gem, "gem"),
        (MaterialCategory::Reagent, "reagent"),
    ] {
        assert_eq!(v.to_string(), s);
        assert_eq!(MaterialCategory::from_str(s).unwrap(), v);
    }
    assert!(MaterialCategory::from_str("stone").is_err());

    for (v, s) in [
        (MaterialUnit::Ingot, "ingot"),
        (MaterialUnit::Bar, "bar"),
        (MaterialUnit::Plank, "plank"),
        (MaterialUnit::Gram, "gram"),
        (MaterialUnit::Shard, "shard"),
    ] {
        assert_eq!(v.to_string(), s);
        assert_eq!(MaterialUnit::from_str(s).unwrap(), v);
    }
    assert!(MaterialUnit::from_str("ton").is_err());

    for (v, s) in [
        (MaterialRarity::Common, "common"),
        (MaterialRarity::Rare, "rare"),
        (MaterialRarity::Legendary, "legendary"),
    ] {
        assert_eq!(v.to_string(), s);
        assert_eq!(MaterialRarity::from_str(s).unwrap(), v);
    }
    assert!(MaterialRarity::from_str("mythic").is_err());

    for (v, s) in [
        (MovementType::Restock, "restock"),
        (MovementType::Adjustment, "adjustment"),
        (MovementType::Reserve, "reserve"),
        (MovementType::Release, "release"),
        (MovementType::Consume, "consume"),
        (MovementType::Expire, "expire"),
    ] {
        assert_eq!(v.to_string(), s);
        assert_eq!(MovementType::from_str(s).unwrap(), v);
    }
    assert!(MovementType::from_str("burn").is_err());

    for (v, s) in [
        (ReservationStatus::Reserved, "reserved"),
        (ReservationStatus::Consumed, "consumed"),
        (ReservationStatus::Released, "released"),
        (ReservationStatus::Expired, "expired"),
    ] {
        assert_eq!(v.to_string(), s);
        assert_eq!(ReservationStatus::from_str(s).unwrap(), v);
    }
    assert!(ReservationStatus::from_str("pending").is_err());
}

#[test]
fn claims_role_predicates_enforce_rbac_boundaries() {
    let make = |roles: Vec<Role>| Claims {
        identity_id: Uuid::now_v7(),
        email: "user@rivendell.elf".to_string(),
        roles,
    };

    let steward = make(vec![Role::Steward]);
    assert!(steward.can_manage_catalog());
    assert!(steward.is_forge_staff());

    let master = make(vec![Role::MasterSmith]);
    assert!(master.can_manage_catalog());
    assert!(master.is_forge_staff());

    let smith = make(vec![Role::Smith]);
    assert!(!smith.can_manage_catalog());
    assert!(smith.is_forge_staff());

    let patron = make(vec![Role::Patron]);
    assert!(!patron.can_manage_catalog());
    assert!(!patron.is_forge_staff());
}

#[test]
fn material_low_stock_threshold_is_inclusive() {
    assert!(sample_material(5, 5).is_low_stock());
    assert!(sample_material(4, 5).is_low_stock());
    assert!(!sample_material(6, 5).is_low_stock());
}

#[test]
fn outbound_events_expose_canonical_subjects_and_meta() {
    let now = Utc::now();
    let meta = EventMeta::new(now, "req-123");
    assert_eq!(meta.producer, EVENT_PRODUCER);
    assert_eq!(meta.correlation_id, "req-123");

    let mat = sample_material(10, 5);
    let item = ReservationItem {
        material_id: mat.id,
        quantity: 2,
    };

    let cases: Vec<(OutboundMaterialEvent, &str)> = vec![
        (
            OutboundMaterialEvent::Created {
                meta: meta.clone(),
                material: mat.clone(),
            },
            SUBJECT_CREATED,
        ),
        (
            OutboundMaterialEvent::StockAdjusted {
                meta: meta.clone(),
                material_id: mat.id,
                code: mat.code.clone(),
                movement_type: MovementType::Restock,
                delta_available: 5,
                available_after: 15,
                reason: "shipment".to_string(),
            },
            SUBJECT_STOCK_ADJUSTED,
        ),
        (
            OutboundMaterialEvent::Reserved {
                meta: meta.clone(),
                reservation_id: Uuid::now_v7(),
                reservation_key: "k1".to_string(),
                commission_id: "c1".to_string(),
                items: vec![item.clone()],
            },
            SUBJECT_RESERVED,
        ),
        (
            OutboundMaterialEvent::Released {
                meta: meta.clone(),
                reservation_id: Uuid::now_v7(),
                commission_id: "c1".to_string(),
                items: vec![item.clone()],
                reason: "cancelled".to_string(),
                expired: false,
            },
            SUBJECT_RELEASED,
        ),
        (
            OutboundMaterialEvent::Consumed {
                meta: meta.clone(),
                reservation_id: Uuid::now_v7(),
                commission_id: "c1".to_string(),
                items: vec![item],
                reason: "forged".to_string(),
            },
            SUBJECT_CONSUMED,
        ),
        (
            OutboundMaterialEvent::LowStockDetected {
                meta: meta.clone(),
                material_id: mat.id,
                code: mat.code,
                name: mat.name,
                available_quantity: 3,
                low_stock_threshold: 5,
            },
            SUBJECT_LOW_STOCK_DETECTED,
        ),
    ];

    for (ev, expected_subject) in cases {
        assert_eq!(ev.subject(), expected_subject);
        assert_eq!(ev.meta().event_id, meta.event_id);
    }

    let id = Uuid::nil();
    let err = DomainError::InsufficientStock {
        material_id: id,
        requested: 5,
        available: 2,
    };
    assert_eq!(
        err.to_string(),
        format!("insufficient stock for material {id}: requested 5, available 2")
    );

    let default_mat_filter = ListMaterialsFilter::default();
    assert_eq!(default_mat_filter.limit, 50);
    assert_eq!(default_mat_filter.offset, 0);

    let default_res_filter = ListReservationsFilter::default();
    assert_eq!(default_res_filter.limit, 50);
    assert_eq!(default_res_filter.offset, 0);

    let _ = SystemClock.now();
}
