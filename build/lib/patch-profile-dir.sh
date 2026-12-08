#!/usr/bin/env bash
# patch_anylinuxfs_profile_dir <cache_dir> / patch_init_rootfs_profile_dir <init_rootfs_dir>
#
# T16c + D8: the CLI and the GUI each keep their own guest, settings and logs under
# ~/Library/Application Support/ntfsmac-{cli,app} and ~/Library/Logs/ntfsmac-{cli,app}. Upstream
# hard-codes ~/.anylinuxfs (profile + config.toml) and ~/Library/Logs, so these patches let the
# caller choose with two env vars:
#   NTFSMAC_PROFILE_DIR  replaces ~/.anylinuxfs   (anylinuxfs profile/config, init-rootfs user store)
#   NTFSMAC_LOG_DIR      replaces ~/Library/Logs  (anylinuxfs run, dmesg and log commands)
# Unset = upstream behaviour. Set but not an absolute path without `..` = error: a typo must never
# silently fall back to ~/.anylinuxfs. Host-side only (no guest content changes), so this file is
# not a guest-profile input. Patches the CACHE_DIR copy only; a drifted marker is a HARD-STOP.

patch_anylinuxfs_profile_dir() {
  local cache_dir="$1"
  python3 - "$cache_dir/anylinuxfs/src/main.rs" <<'PYEOF'
import sys

path = sys.argv[1]
DONE = "// ntfsmac-profile-dir:begin"


def stop(msg):
    print(f"patch-profile-dir: HARD-STOP — {msg} (upstream shape changed, update build/lib/patch-profile-dir.sh)", file=sys.stderr)
    sys.exit(1)


with open(path) as f:
    text = f.read()
if DONE in text:
    sys.exit(0)

replacements = [
    (
        '''    let profile_path = home_dir.join(".anylinuxfs");
    let config_file_path = home_dir.join(".anylinuxfs").join("config.toml");
    #[cfg(target_os = "macos")]
    let log_dir = home_dir.join("Library").join("Logs");
''',
        '''    let profile_path = ntfsmac_dir_override("NTFSMAC_PROFILE_DIR")?
        .unwrap_or_else(|| home_dir.join(".anylinuxfs"));
    let config_file_path = profile_path.join("config.toml");
    #[cfg(target_os = "macos")]
    let log_dir = {
        let dir = ntfsmac_dir_override("NTFSMAC_LOG_DIR")?
            .unwrap_or_else(|| home_dir.join("Library").join("Logs"));
        fs::create_dir_all(&dir)
            .with_context(|| format!("Failed to create log directory {}", dir.display()))?;
        dir
    };
''',
        1,
    ),
    (
        '''        #[cfg(target_os = "macos")]
        let log_dir = config.paths.home_dir.join("Library").join("Logs");
''',
        '''        #[cfg(target_os = "macos")]
        let log_dir = ntfsmac_dir_override("NTFSMAC_LOG_DIR")?
            .unwrap_or_else(|| config.paths.home_dir.join("Library").join("Logs"));
''',
        2,  # run_dmesg and run_log
    ),
]
for old, new, count in replacements:
    if text.count(old) != count:
        stop(f"expected {count} marker(s) in {path}: {old.strip().splitlines()[0]!r}")
    text = text.replace(old, new)

text = text.rstrip("\n") + '''

// ntfsmac-profile-dir:begin
/// ntfsmac: a state folder chosen by the caller (`NTFSMAC_PROFILE_DIR`, `NTFSMAC_LOG_DIR`). Unset is
/// `None` (upstream default). Set but empty, relative or containing `..` is an error, so a bad value
/// never falls back to ~/.anylinuxfs without anyone noticing.
pub(crate) fn ntfsmac_dir_override(name: &str) -> anyhow::Result<Option<PathBuf>> {
    ntfsmac_check_dir(name, env::var_os(name))
}

fn ntfsmac_check_dir(name: &str, value: Option<std::ffi::OsString>) -> anyhow::Result<Option<PathBuf>> {
    let Some(value) = value else { return Ok(None) };
    let path = PathBuf::from(&value);
    if value.is_empty()
        || !path.is_absolute()
        || path.components().any(|c| matches!(c, std::path::Component::ParentDir))
    {
        anyhow::bail!("{name} must be an absolute path without '..'");
    }
    Ok(Some(path))
}

#[cfg(test)]
mod ntfsmac_dir_override_tests {
    use super::ntfsmac_check_dir;
    use std::path::PathBuf;

    #[test]
    fn unset_is_none() {
        assert!(ntfsmac_check_dir("X", None).unwrap().is_none());
    }

    #[test]
    fn absolute_is_used() {
        let got = ntfsmac_check_dir("X", Some("/Users/a/Library/Application Support/ntfsmac-cli/guest".into())).unwrap();
        assert_eq!(got, Some(PathBuf::from("/Users/a/Library/Application Support/ntfsmac-cli/guest")));
    }

    #[test]
    fn unsafe_values_are_errors() {
        for bad in ["", "relative/dir", "/Users/a/../b", "../x"] {
            assert!(ntfsmac_check_dir("X", Some(bad.into())).is_err(), "{bad:?}");
        }
    }
}
// ntfsmac-profile-dir:end
'''
with open(path, "w") as f:
    f.write(text)
print("patch-profile-dir: anylinuxfs profile/log folders follow NTFSMAC_PROFILE_DIR / NTFSMAC_LOG_DIR")
PYEOF
}

patch_init_rootfs_profile_dir() {
  local init_rootfs_dir="$1"
  python3 - "$init_rootfs_dir/main.go" <<'PYEOF'
import sys

path = sys.argv[1]
DONE = "// ntfsmac-profile-dir:begin"

with open(path) as f:
    text = f.read()
if DONE in text:
    sys.exit(0)

old = '\tuserStore := filepath.Join(userHomeDir, ".anylinuxfs")\n'
if text.count(old) != 1:
    print(f"patch-profile-dir: HARD-STOP — init-rootfs userStore marker not found exactly once in {path} (upstream shape changed, update build/lib/patch-profile-dir.sh)", file=sys.stderr)
    sys.exit(1)
text = text.replace(old, '\tuserStore := ntfsmacUserStore(userHomeDir)\n', 1)
text = text.rstrip("\n") + '''

// ntfsmac-profile-dir:begin
// ntfsmacUserStore: the anylinuxfs profile folder chosen by the caller (NTFSMAC_PROFILE_DIR), same
// rules as anylinuxfs: unset = ~/.anylinuxfs; set but empty, relative or containing ".." = exit.
func ntfsmacUserStore(userHomeDir string) string {
\tdir, set := os.LookupEnv("NTFSMAC_PROFILE_DIR")
\tif !set {
\t\treturn filepath.Join(userHomeDir, ".anylinuxfs")
\t}
\tif dir == "" || !filepath.IsAbs(dir) {
\t\tfmt.Println("NTFSMAC_PROFILE_DIR must be an absolute path without '..'")
\t\tos.Exit(1)
\t}
\tfor _, part := range strings.Split(dir, "/") {
\t\tif part == ".." {
\t\t\tfmt.Println("NTFSMAC_PROFILE_DIR must be an absolute path without '..'")
\t\t\tos.Exit(1)
\t\t}
\t}
\treturn dir
}
// ntfsmac-profile-dir:end
'''
with open(path, "w") as f:
    f.write(text)
print("patch-profile-dir: init-rootfs user store follows NTFSMAC_PROFILE_DIR")
PYEOF
}
