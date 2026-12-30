#!/usr/bin/env bash
# patch_anylinuxfs_multibyte_labels <cache_dir> — host-side fix for multibyte volume labels.
#
# Upstream `trunc_with_ellipsis` in `anylinuxfs/src/diskutil/mod.rs` slices by UTF-8 byte index
# (`&s[..max_len - 3]`) whenever `s.len() > max_len`. Listing a volume whose multibyte label
# crosses the 23-column width in bytes (e.g. an 8-character CJK label = 24 UTF-8 bytes) slices
# inside a multi-byte character and panics `anylinuxfs list`. It also underflows `max_len - 3`
# for widths below 3.
#
# This patch counts Unicode scalar values (`chars().count()`, matching Rust's `{:<23}` column
# padding), handles widths below 3 safely, and adds host unit tests for both `trunc_with_ellipsis`
# and `darwin::augment_line`.
#
# Host-side scratch patch only (no guest content changes, so deliberately not a guest-profile
# input). Patches the CACHE_DIR copy only; the pinned `vendor/src/anylinuxfs` submodule is never
# edited. A drifted marker is an atomic HARD-STOP before any file is written. Drop this file once
# an audited upstream `anylinuxfs` pin carries the fix natively.

patch_anylinuxfs_multibyte_labels() {
  local cache_dir="${1:-}"
  if [[ -z "$cache_dir" || -e "$cache_dir/.git" \
    || -L "$cache_dir/anylinuxfs" || -L "$cache_dir/anylinuxfs/src" \
    || -L "$cache_dir/anylinuxfs/src/diskutil" \
    || -L "$cache_dir/anylinuxfs/src/diskutil/mod.rs" \
    || -L "$cache_dir/anylinuxfs/src/diskutil/darwin.rs" \
    || ! -f "$cache_dir/anylinuxfs/src/diskutil/mod.rs" \
    || ! -f "$cache_dir/anylinuxfs/src/diskutil/darwin.rs" ]]; then
    echo "patch-multibyte-labels: HARD-STOP — expected a plain anylinuxfs build copy" >&2
    return 1
  fi

  python3 - \
    "$cache_dir/anylinuxfs/src/diskutil/mod.rs" \
    "$cache_dir/anylinuxfs/src/diskutil/darwin.rs" <<'PYEOF'
import sys

mod_path, darwin_path = sys.argv[1], sys.argv[2]
DONE = "// ntfsmac-multibyte-labels:begin"


def stop(msg):
    print(
        f"patch-multibyte-labels: HARD-STOP — {msg} "
        "(upstream shape changed, update build/lib/patch-multibyte-labels.sh)",
        file=sys.stderr,
    )
    sys.exit(1)


def replace_once(text, old, new, where):
    if text.count(old) != 1:
        stop(f"marker not found exactly once in {where}: {old.splitlines()[0].strip()!r}")
    return text.replace(old, new, 1)


with open(mod_path, encoding="utf-8") as f:
    mod_rs = f.read()
with open(darwin_path, encoding="utf-8") as f:
    darwin_rs = f.read()

has_mod = DONE in mod_rs
has_darwin = DONE in darwin_rs
if has_mod and has_darwin:
    print("patch-multibyte-labels: already patched, skipping")
    sys.exit(0)
if has_mod or has_darwin:
    stop("only one of diskutil/mod.rs and diskutil/darwin.rs is patched")

old_trunc = """pub(super) fn trunc_with_ellipsis(s: &str, max_len: usize) -> String {
    if s.len() > max_len {
        format!("{}...", &s[..max_len - 3])
    } else {
        s.to_string()
    }
}"""

new_trunc = """// ntfsmac-multibyte-labels:begin
pub(super) fn trunc_with_ellipsis(s: &str, max_len: usize) -> String {
    // Rust's formatted column widths count Unicode scalar values, not bytes.
    if s.chars().count() <= max_len {
        return s.to_owned();
    }
    let dots = max_len.min(3);
    format!("{:.width$}{}", s, ".".repeat(dots), width = max_len - dots)
}

#[cfg(test)]
mod ntfsmac_multibyte_label_tests {
    use super::trunc_with_ellipsis;

    #[test]
    fn truncates_only_at_unicode_scalar_boundaries() {
        let label = "家庭照片備份硬碟";
        assert_eq!(trunc_with_ellipsis(label, 23), label);
        assert_eq!(trunc_with_ellipsis("ABC📷繁體中文", 7), "ABC📷...");
        assert_eq!(trunc_with_ellipsis("a📷📷📷📷📷📷", 23), "a📷📷📷📷📷📷");
        assert_eq!(trunc_with_ellipsis("a📷📷📷📷📷📷", 5), "a📷...");
        assert_eq!(trunc_with_ellipsis(&"盘".repeat(23), 23), "盘".repeat(23));
        assert_eq!(
            trunc_with_ellipsis(&"盘".repeat(24), 23),
            "盘".repeat(20) + "..."
        );
        assert_eq!(trunc_with_ellipsis("", 23), "");
        assert_eq!(trunc_with_ellipsis("abcde", 5), "abcde");
        assert_eq!(trunc_with_ellipsis("abcdef", 5), "ab...");
        assert_eq!(trunc_with_ellipsis("abcdef", 3), "...");
        assert_eq!(trunc_with_ellipsis(label, 3), "...");
        assert_eq!(trunc_with_ellipsis(label, 2), "..");
        assert_eq!(trunc_with_ellipsis(label, 1), ".");
        assert_eq!(trunc_with_ellipsis(label, 0), "");
    }
}
// ntfsmac-multibyte-labels:end"""

mod_rs = replace_once(mod_rs, old_trunc, new_trunc, "diskutil/mod.rs")

augment_marker = """pub(super) fn augment_line(
    line: &str,
    part_type: &str,
    dev_info: Option<&DevInfo>,
    fs_type: &str,
) -> String {
    let label = trunc_with_ellipsis("""

if darwin_rs.count(augment_marker) != 1:
    stop("marker not found exactly once in diskutil/darwin.rs: 'pub(super) fn augment_line('")

darwin_tests = """

// ntfsmac-multibyte-labels:begin
#[cfg(test)]
mod ntfsmac_multibyte_label_darwin_tests {
    use super::augment_line;
    use crate::devinfo::DevInfo;

    #[test]
    fn disk_list_retains_multibyte_label_exceeding_byte_width() {
        let label = "家庭照片備份硬碟";
        let disk = DevInfo::lv("/dev/disk4s2", Some(label), "/dev/vda").unwrap();
        let line = format!(
            "  1: {:>27} {:<23}  40 GB   disk4s2",
            "Microsoft Basic Data", ""
        );
        let out = augment_line(&line, "Microsoft Basic Data", Some(&disk), "ntfs");
        assert!(out.contains(label));
        assert!(out.ends_with("40 GB   disk4s2"));
    }

    #[test]
    fn disk_list_truncates_overlong_multibyte_label_safely() {
        let label = "盘".repeat(24);
        let expected = format!("{}...", "盘".repeat(20));
        let disk = DevInfo::lv("/dev/disk4s2", Some(&label), "/dev/vda").unwrap();
        let line = format!(
            "  1: {:>27} {:<23}  40 GB   disk4s2",
            "Microsoft Basic Data", ""
        );
        let out = augment_line(&line, "Microsoft Basic Data", Some(&disk), "ntfs");
        assert!(out.contains(&expected));
        assert!(out.ends_with("40 GB   disk4s2"));
    }
}
// ntfsmac-multibyte-labels:end
"""

darwin_rs = darwin_rs.rstrip("\n") + darwin_tests

with open(mod_path, "w", encoding="utf-8") as f:
    f.write(mod_rs)
with open(darwin_path, "w", encoding="utf-8") as f:
    f.write(darwin_rs)
print("patch-multibyte-labels: patched diskutil/mod.rs and diskutil/darwin.rs")
PYEOF
}
