#[allow(clippy::all, dead_code)]
pub mod forge {
    pub mod common {
        pub mod v1 {
            include!("proto/forge.common.v1.rs");
        }
    }
    pub mod materials {
        pub mod v1 {
            include!("proto/forge.materials.v1.rs");
        }
    }
}
