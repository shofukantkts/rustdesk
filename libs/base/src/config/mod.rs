pub mod keys;

use std::{collections::HashMap, path::PathBuf};

use serde_derive::{Deserialize, Serialize};

#[derive(Debug, Default, Deserialize, Serialize)]
struct RawLocalConfig {
    #[serde(default)]
    options: HashMap<String, String>,
}

pub fn local_config_file_path() -> PathBuf {
    let name = format!("{}_local", *hbb_common::config::APP_NAME.read().unwrap());
    let path = hbb_common::config::Config::path(name);
    match path.extension() {
        Some(ext) => {
            let ext = format!("{}.toml", ext.to_string_lossy());
            path.with_extension(ext)
        }
        None => path.with_extension("toml"),
    }
}

pub fn get_local_option_raw_from_path(key: &str, path: PathBuf) -> Option<String> {
    let cfg: RawLocalConfig = hbb_common::config::load_path(path);
    raw_local_option(key, &cfg.options)
}

/// Returns the raw stored value for `key` from an already loaded options map.
/// Unlike `LocalConfig::get_option`, missing keys stay `None`, empty strings
/// stay empty, and no overwrite/default layers are applied.
pub fn raw_local_option(key: &str, options: &HashMap<String, String>) -> Option<String> {
    options.get(key).cloned()
}

/// Reads the stored local option without overlay settings or default values.
///
/// `hbb_common::config::LocalConfig` only exposes `get_option` (with overwrite
/// and default layers) and `get_option_from_file`; its in-memory `options` map
/// and `LOCAL_CONFIG` lock are private. `LocalConfig::set_option` persists every
/// change to the `_local.toml` file built with the same path/extension logic as
/// `local_config_file_path`, so reading that file's `[options]` table yields
/// the raw stored values without modifying `hbb_common`.
pub fn get_local_option_raw(key: &str) -> Option<String> {
    get_local_option_raw_from_path(key, local_config_file_path())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn raw_option_distinguishes_missing_empty_and_stored_value() {
        let dir =
            std::env::temp_dir().join(format!("rustdesk_raw_local_option_{}", std::process::id()));
        std::fs::create_dir_all(&dir).expect("create temp dir");
        let path = dir.join("RustDesk_local.toml");
        let _ = std::fs::remove_file(&path);

        assert_eq!(
            get_local_option_raw_from_path("enable-udp-punch", path.clone()),
            None
        );

        let mut options = HashMap::new();
        options.insert("enable-udp-punch".to_owned(), String::new());
        options.insert("enable-webrtc".to_owned(), "N".to_owned());
        hbb_common::config::store_path(path.clone(), RawLocalConfig { options })
            .expect("store raw local config");

        assert_eq!(
            get_local_option_raw_from_path("enable-udp-punch", path.clone()),
            Some(String::new())
        );
        assert_eq!(
            get_local_option_raw_from_path("enable-webrtc", path.clone()).as_deref(),
            Some("N")
        );
        assert_eq!(get_local_option_raw_from_path("missing", path), None);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn raw_option_distinguishes_missing_empty_and_stored_value_in_memory() {
        let fixture: RawLocalConfig = serde_json::from_str(
            r#"{"options":{"enable-udp-punch":"","enable-webrtc":"N"}}"#,
        )
        .expect("parse in-memory raw local config");

        assert_eq!(raw_local_option("missing", &fixture.options), None);
        assert_eq!(
            raw_local_option("enable-udp-punch", &fixture.options),
            Some(String::new())
        );
        assert_eq!(
            raw_local_option("enable-webrtc", &fixture.options).as_deref(),
            Some("N")
        );
    }
}
