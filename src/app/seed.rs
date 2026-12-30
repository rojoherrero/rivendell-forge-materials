use uuid::Uuid;

use crate::domain::errors::DomainError;
use crate::domain::model::{
    Material, MaterialCategory, MaterialRarity, MaterialUnit, MovementType, NewStockMovement,
};

use super::MaterialsService;

struct StarterMaterial {
    code: &'static str,
    name: &'static str,
    category: MaterialCategory,
    unit: MaterialUnit,
    rarity: MaterialRarity,
    qty: i64,
    threshold: i64,
    notes: &'static str,
}

const STARTER_CATALOG: &[StarterMaterial] = &[
    StarterMaterial {
        code: "mithril_ingot",
        name: "Mithril Ingot",
        category: MaterialCategory::Metal,
        unit: MaterialUnit::Ingot,
        rarity: MaterialRarity::Legendary,
        qty: 12,
        threshold: 5,
        notes: "True-silver forged from ancient veins of Khazad-dum.",
    },
    StarterMaterial {
        code: "star_iron_bar",
        name: "Star-Iron Bar",
        category: MaterialCategory::Metal,
        unit: MaterialUnit::Bar,
        rarity: MaterialRarity::Rare,
        qty: 30,
        threshold: 10,
        notes: "Meteoric galvorn-grade ore suited for masterwork blades.",
    },
    StarterMaterial {
        code: "elven_silver",
        name: "Elven Silver",
        category: MaterialCategory::Metal,
        unit: MaterialUnit::Ingot,
        rarity: MaterialRarity::Rare,
        qty: 45,
        threshold: 15,
        notes: "Refined Rivendell silver used for inlay, hilts, and rings.",
    },
    StarterMaterial {
        code: "mallorn_timber",
        name: "Mallorn Timber",
        category: MaterialCategory::Wood,
        unit: MaterialUnit::Plank,
        rarity: MaterialRarity::Rare,
        qty: 24,
        threshold: 8,
        notes: "Golden-barked timber gifted from Lothlorien for bows and hafts.",
    },
    StarterMaterial {
        code: "noldorin_moonstone",
        name: "Noldorin Moonstone",
        category: MaterialCategory::Gem,
        unit: MaterialUnit::Shard,
        rarity: MaterialRarity::Legendary,
        qty: 6,
        threshold: 8,
        notes: "Luminous gem shards prized for rune-inscribed artifacts.",
    },
    StarterMaterial {
        code: "ithildin_dust",
        name: "Ithildin Dust",
        category: MaterialCategory::Reagent,
        unit: MaterialUnit::Gram,
        rarity: MaterialRarity::Rare,
        qty: 80,
        threshold: 20,
        notes: "Starlight-reactive powder for hidden elven inscriptions.",
    },
];

impl MaterialsService {
    pub async fn seed_default_materials_if_empty(&self) -> Result<usize, DomainError> {
        let now = self.clock.now();
        let mut tx = self.uow.begin_tx().await?;
        if tx.count_materials().await? > 0 {
            return Ok(0);
        }

        for entry in STARTER_CATALOG {
            let material = Material {
                id: Uuid::now_v7(),
                code: entry.code.to_string(),
                name: entry.name.to_string(),
                category: entry.category,
                unit: entry.unit,
                rarity: entry.rarity,
                available_qty: entry.qty,
                reserved_qty: 0,
                low_stock_threshold: entry.threshold,
                notes: entry.notes.to_string(),
                created_at: now,
                updated_at: now,
            };
            tx.insert_material(&material).await?;
            if entry.qty > 0 {
                tx.insert_movement(&NewStockMovement {
                    material_id: material.id,
                    movement_type: MovementType::Restock,
                    delta_available: entry.qty,
                    delta_reserved: 0,
                    reservation_id: None,
                    actor_id: None,
                    reason: "initial_seed_catalog".to_string(),
                    created_at: now,
                })
                .await?;
            }
        }

        tx.commit().await?;
        Ok(STARTER_CATALOG.len())
    }
}
