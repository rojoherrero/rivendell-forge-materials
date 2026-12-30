pub mod auth;
pub mod dto;
pub mod error;
pub mod handlers;
pub mod router;
pub mod tracing_middleware;

#[cfg(test)]
mod tests;

pub use router::{build_router, AppState, MaterialsHttpUseCases};
