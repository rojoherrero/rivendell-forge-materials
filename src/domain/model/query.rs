use super::material::{MaterialCategory, MaterialRarity};
use super::reservation::ReservationStatus;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ListMaterialsFilter {
    pub category: Option<MaterialCategory>,
    pub rarity: Option<MaterialRarity>,
    pub low_stock_only: Option<bool>,
    pub limit: i64,
    pub offset: i64,
}

impl Default for ListMaterialsFilter {
    fn default() -> Self {
        Self {
            category: None,
            rarity: None,
            low_stock_only: None,
            limit: 50,
            offset: 0,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ListReservationsFilter {
    pub status: Option<ReservationStatus>,
    pub commission_id: Option<String>,
    pub limit: i64,
    pub offset: i64,
}

impl Default for ListReservationsFilter {
    fn default() -> Self {
        Self {
            status: None,
            commission_id: None,
            limit: 50,
            offset: 0,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Page<T> {
    pub items: Vec<T>,
    pub total: i64,
}
