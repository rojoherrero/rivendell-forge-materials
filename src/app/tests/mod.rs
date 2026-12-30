mod catalog;
mod reservation_create;
mod reservation_queries;
mod resolution_and_seed;
mod stock;

use std::sync::Arc;

use chrono::{TimeZone, Utc};
use uuid::Uuid;

use crate::domain::model::{Claims, MaterialCategory, MaterialRarity, MaterialUnit, Role};

use super::test_fakes::{FakeStore, FixedClock};
use super::{CreateMaterialInput, MaterialsService};

pub(super) fn steward() -> Claims {
    Claims {
        identity_id: Uuid::now_v7(),
        email: "elrond@rivendell.elf".to_string(),
        roles: vec![Role::Steward],
    }
}

pub(super) fn smith() -> Claims {
    Claims {
        identity_id: Uuid::now_v7(),
        email: "celebrimbor@rivendell.elf".to_string(),
        roles: vec![Role::Smith],
    }
}

pub(super) fn patron() -> Claims {
    Claims {
        identity_id: Uuid::now_v7(),
        email: "aragorn@gondor.men".to_string(),
        roles: vec![Role::Patron],
    }
}

pub(super) fn make_service(
    default_ttl_secs: i64,
) -> (MaterialsService, Arc<FakeStore>, Arc<FixedClock>) {
    let store = Arc::new(FakeStore::new());
    let clock = Arc::new(FixedClock::new(
        Utc.with_ymd_and_hms(2026, 12, 30, 12, 0, 0).unwrap(),
    ));
    let svc = MaterialsService::with_clock(
        Arc::clone(&store) as _,
        Arc::clone(&store) as _,
        Arc::clone(&clock) as _,
        default_ttl_secs,
    );
    (svc, store, clock)
}

pub(super) fn mithril_input(initial_qty: i64, low_stock_threshold: i64) -> CreateMaterialInput {
    CreateMaterialInput {
        code: "Mithril_Ingot".to_string(),
        name: "Mithril Ingot".to_string(),
        category: MaterialCategory::Metal,
        unit: MaterialUnit::Ingot,
        rarity: MaterialRarity::Legendary,
        initial_qty,
        low_stock_threshold,
        notes: "Khazad-dum silver".to_string(),
    }
}
