mod precedence;
mod validation;

use std::collections::HashMap;
use std::io;

use super::{Config, LoadOptions};

pub(super) const REAL_DEFAULT_YAML: &str = include_str!("../../../config/default.yaml");

pub(super) fn load_with(
    files: HashMap<String, String>,
    env: HashMap<String, String>,
) -> anyhow::Result<Config> {
    let paths: &[&str] = &["/etc/forge/default.yaml", "config/default.yaml"];
    let getenv = |k: &str| env.get(k).cloned();
    let read_file = |p: &str| {
        files
            .get(p)
            .cloned()
            .ok_or_else(|| io::Error::new(io::ErrorKind::NotFound, format!("not found: {p}")))
    };
    Config::load_with_options(&LoadOptions {
        default_paths: paths,
        getenv: &getenv,
        read_file: &read_file,
    })
}

pub(super) fn base_files() -> HashMap<String, String> {
    HashMap::from([(
        "config/default.yaml".to_string(),
        REAL_DEFAULT_YAML.to_string(),
    )])
}

pub(super) fn base_env() -> HashMap<String, String> {
    HashMap::from([("DATABASE_PASSWORD".to_string(), "s3cr3t@p#ss".to_string())])
}
