use std::fmt;
use std::str::FromStr;

use chrono::{DateTime, Utc};
use serde::{Deserialize, Serialize};
use uuid::Uuid;

use crate::domain::errors::DomainError;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum MaterialCategory {
    Metal,
    Wood,
    Gem,
    Reagent,
}

impl MaterialCategory {
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Metal => "metal",
            Self::Wood => "wood",
            Self::Gem => "gem",
            Self::Reagent => "reagent",
        }
    }
}

impl fmt::Display for MaterialCategory {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(self.as_str())
    }
}

impl FromStr for MaterialCategory {
    type Err = DomainError;

    fn from_str(s: &str) -> Result<Self, Self::Err> {
        match s {
            "metal" => Ok(Self::Metal),
            "wood" => Ok(Self::Wood),
            "gem" => Ok(Self::Gem),
            "reagent" => Ok(Self::Reagent),
            other => Err(DomainError::Validation(format!(
                "invalid material category {other:?}"
            ))),
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum MaterialUnit {
    Ingot,
    Bar,
    Plank,
    Gram,
    Shard,
}

impl MaterialUnit {
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Ingot => "ingot",
            Self::Bar => "bar",
            Self::Plank => "plank",
            Self::Gram => "gram",
            Self::Shard => "shard",
        }
    }
}

impl fmt::Display for MaterialUnit {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(self.as_str())
    }
}

impl FromStr for MaterialUnit {
    type Err = DomainError;

    fn from_str(s: &str) -> Result<Self, Self::Err> {
        match s {
            "ingot" => Ok(Self::Ingot),
            "bar" => Ok(Self::Bar),
            "plank" => Ok(Self::Plank),
            "gram" => Ok(Self::Gram),
            "shard" => Ok(Self::Shard),
            other => Err(DomainError::Validation(format!(
                "invalid material unit {other:?}"
            ))),
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum MaterialRarity {
    Common,
    Rare,
    Legendary,
}

impl MaterialRarity {
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Common => "common",
            Self::Rare => "rare",
            Self::Legendary => "legendary",
        }
    }
}

impl fmt::Display for MaterialRarity {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(self.as_str())
    }
}

impl FromStr for MaterialRarity {
    type Err = DomainError;

    fn from_str(s: &str) -> Result<Self, Self::Err> {
        match s {
            "common" => Ok(Self::Common),
            "rare" => Ok(Self::Rare),
            "legendary" => Ok(Self::Legendary),
            other => Err(DomainError::Validation(format!(
                "invalid material rarity {other:?}"
            ))),
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum MovementType {
    Restock,
    Adjustment,
    Reserve,
    Release,
    Consume,
    Expire,
}

impl MovementType {
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Restock => "restock",
            Self::Adjustment => "adjustment",
            Self::Reserve => "reserve",
            Self::Release => "release",
            Self::Consume => "consume",
            Self::Expire => "expire",
        }
    }
}

impl fmt::Display for MovementType {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(self.as_str())
    }
}

impl FromStr for MovementType {
    type Err = DomainError;

    fn from_str(s: &str) -> Result<Self, Self::Err> {
        match s {
            "restock" => Ok(Self::Restock),
            "adjustment" => Ok(Self::Adjustment),
            "reserve" => Ok(Self::Reserve),
            "release" => Ok(Self::Release),
            "consume" => Ok(Self::Consume),
            "expire" => Ok(Self::Expire),
            other => Err(DomainError::Validation(format!(
                "invalid movement type {other:?}"
            ))),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Material {
    pub id: Uuid,
    pub code: String,
    pub name: String,
    pub category: MaterialCategory,
    pub unit: MaterialUnit,
    pub rarity: MaterialRarity,
    pub available_qty: i64,
    pub reserved_qty: i64,
    pub low_stock_threshold: i64,
    pub notes: String,
    pub created_at: DateTime<Utc>,
    pub updated_at: DateTime<Utc>,
}

impl Material {
    pub const fn is_low_stock(&self) -> bool {
        self.available_qty <= self.low_stock_threshold
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct StockMovement {
    pub id: i64,
    pub material_id: Uuid,
    pub movement_type: MovementType,
    pub delta_available: i64,
    pub delta_reserved: i64,
    pub reservation_id: Option<Uuid>,
    pub actor_id: Option<Uuid>,
    pub reason: String,
    pub created_at: DateTime<Utc>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct NewStockMovement {
    pub material_id: Uuid,
    pub movement_type: MovementType,
    pub delta_available: i64,
    pub delta_reserved: i64,
    pub reservation_id: Option<Uuid>,
    pub actor_id: Option<Uuid>,
    pub reason: String,
    pub created_at: DateTime<Utc>,
}
