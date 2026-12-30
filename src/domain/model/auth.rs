use std::fmt;
use std::str::FromStr;

use serde::{Deserialize, Serialize};
use uuid::Uuid;

use crate::domain::errors::DomainError;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Role {
    Steward,
    MasterSmith,
    Smith,
    Patron,
}

impl Role {
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Steward => "steward",
            Self::MasterSmith => "master_smith",
            Self::Smith => "smith",
            Self::Patron => "patron",
        }
    }
}

impl fmt::Display for Role {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(self.as_str())
    }
}

impl FromStr for Role {
    type Err = DomainError;

    fn from_str(s: &str) -> Result<Self, Self::Err> {
        match s {
            "steward" => Ok(Self::Steward),
            "master_smith" => Ok(Self::MasterSmith),
            "smith" => Ok(Self::Smith),
            "patron" => Ok(Self::Patron),
            other => Err(DomainError::Validation(format!("unknown role {other:?}"))),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Claims {
    pub identity_id: Uuid,
    pub email: String,
    pub roles: Vec<Role>,
}

impl Claims {
    pub fn has_role(&self, role: Role) -> bool {
        self.roles.contains(&role)
    }

    pub fn can_manage_catalog(&self) -> bool {
        self.has_role(Role::Steward) || self.has_role(Role::MasterSmith)
    }

    pub fn is_forge_staff(&self) -> bool {
        self.has_role(Role::Steward)
            || self.has_role(Role::MasterSmith)
            || self.has_role(Role::Smith)
    }
}
