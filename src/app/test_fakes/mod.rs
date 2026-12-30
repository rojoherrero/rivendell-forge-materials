mod reader;
mod tx;

use std::collections::HashMap;
use std::sync::{Arc, Mutex};

use chrono::{DateTime, TimeDelta, Utc};
use uuid::Uuid;

use crate::domain::events::OutboundMaterialEvent;
use crate::domain::model::{Material, Reservation, StockMovement};
use crate::domain::ports::Clock;

#[derive(Clone)]
pub(crate) struct FixedClock {
    now: Arc<Mutex<DateTime<Utc>>>,
}

impl FixedClock {
    pub(crate) fn new(now: DateTime<Utc>) -> Self {
        Self {
            now: Arc::new(Mutex::new(now)),
        }
    }

    pub(crate) fn advance_secs(&self, secs: i64) {
        let mut guard = self.now.lock().unwrap();
        *guard += TimeDelta::seconds(secs);
    }
}

impl Clock for FixedClock {
    fn now(&self) -> DateTime<Utc> {
        *self.now.lock().unwrap()
    }
}

#[derive(Clone, Default)]
pub(crate) struct StoreState {
    pub(crate) materials: HashMap<Uuid, Material>,
    pub(crate) reservations: HashMap<Uuid, Reservation>,
    pub(crate) movements: Vec<StockMovement>,
    pub(crate) events: Vec<OutboundMaterialEvent>,
    pub(crate) next_movement_id: i64,
    pub(crate) locked_id_batches: Vec<Vec<Uuid>>,
    pub(crate) race_winner_on_insert: Option<Reservation>,
}

#[derive(Clone, Default)]
pub(crate) struct FakeStore {
    pub(super) state: Arc<Mutex<StoreState>>,
}

impl FakeStore {
    pub(crate) fn new() -> Self {
        Self::default()
    }

    pub(crate) fn snapshot(&self) -> StoreState {
        self.state.lock().unwrap().clone()
    }

    pub(crate) fn set_race_winner_on_insert(&self, winner: Reservation) {
        self.state.lock().unwrap().race_winner_on_insert = Some(winner);
    }

    pub(crate) fn remove_material_directly(&self, id: Uuid) {
        self.state.lock().unwrap().materials.remove(&id);
    }
}
