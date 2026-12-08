#!/usr/bin/env bash
# patch_anylinuxfs_unplug_watch <cache_dir> — host-side hot-unplug cleanup for the CLI.
#
# Upstream anylinuxfs, once the NFS share is mounted, waits only for the share itself to be
# unmounted (DiskArbitration "disappeared" for the NFS volume). A surprise unplug never triggers
# that: the guest VM keeps running and its nfsd keeps answering with I/O errors, so the `soft`
# mount stays listed until someone runs `ntfsmac unmount` (the GUI has its own watcher; the CLI had
# none). This patch makes the same wait also stop when the source partition (or its whole disk)
# disappears, then force-unmounts the stale share with `diskutil unmount force` and lets the
# existing path send the VM its quit command. Mount transport, NFS options (still `soft`) and the
# guest are untouched, so this file is deliberately not a guest-profile input.
#
# Patches the CACHE_DIR copy only; the submodule is never edited. A drifted marker is a HARD-STOP.

patch_anylinuxfs_unplug_watch() {
  local cache_dir="$1"
  python3 - "$cache_dir/anylinuxfs/src/cmd_mount.rs" "$cache_dir/anylinuxfs/src/diskutil/darwin.rs" <<'PYEOF'
import sys

cmd_mount, darwin = sys.argv[1], sys.argv[2]
DONE = "// ntfsmac-unplug-watch:begin"


def stop(msg):
    print(f"patch-unplug-watch: HARD-STOP — {msg} (upstream shape changed, update build/lib/patch-unplug-watch.sh)", file=sys.stderr)
    sys.exit(1)


def replace_once(text, old, new, where):
    if text.count(old) != 1:
        stop(f"marker not found exactly once in {where}: {old.splitlines()[0].strip()!r}")
    return text.replace(old, new, 1)


with open(cmd_mount) as f:
    cm = f.read()
with open(darwin) as f:
    dw = f.read()

if DONE in cm:
    if "wait_for_unmount_or_source_gone" not in dw:
        stop("cmd_mount.rs is patched but darwin.rs is not")
    print("patch-unplug-watch: already patched, skipping")
    sys.exit(0)

# --- cmd_mount.rs: watch the source while waiting, force-unmount if it vanished -------------------
cm = replace_once(cm, """                if let Some(mount_point) = &mount_point_opt {
                    event_session.wait_for_unmount(mount_point.real());
                    host_println!("Share {} was unmounted", mount_point.display());
                }
""", """                if let Some(mount_point) = &mount_point_opt {
                    let source_bsd =
                        ntfsmac_source_bsd_name(&mnt_dev_info.disk().display().to_string());
                    if event_session
                        .wait_for_unmount_or_source_gone(mount_point.real(), source_bsd.as_deref())
                    {
                        host_println!(
                            "Source disk disappeared; force-unmounting {}",
                            mount_point.display()
                        );
                        if let Err(e) = ntfsmac_force_unmount(mount_point.real()) {
                            host_eprintln!("Force unmount after unplug failed: {:#}", e);
                        }
                    }
                    host_println!("Share {} was unmounted", mount_point.display());
                }
""", "cmd_mount.rs")

cm = replace_once(cm, """pub(crate) fn unmount_fs(volume_path: &Path) -> anyhow::Result<()> {""",
"""// The stale share after a surprise unplug: fixed diskutil arguments, mount point from
// DiskArbitration (never user input).
fn ntfsmac_force_unmount(mount_point: &str) -> anyhow::Result<()> {
    let status = Command::new("/usr/sbin/diskutil")
        .args(["unmount", "force"])
        .arg(mount_point)
        .status()?;
    if !status.success() {
        anyhow::bail!("diskutil unmount force exited with {}", status);
    }
    Ok(())
}

pub(crate) fn unmount_fs(volume_path: &Path) -> anyhow::Result<()> {""", "cmd_mount.rs")

cm += """
// ntfsmac-unplug-watch:begin
// The BSD name DiskArbitration reports for the mounted source, or None when the source is not a
// plain /dev/diskN or /dev/diskNsM (LVM/RAID/multi-disk sources keep upstream behaviour).
pub(crate) fn ntfsmac_source_bsd_name(disk: &str) -> Option<String> {
    let name = disk.strip_prefix("/dev/")?;
    let rest = name.strip_prefix("disk")?;
    let (whole, slice) = match rest.split_once('s') {
        Some((w, s)) => (w, Some(s)),
        None => (rest, None),
    };
    let digits = |s: &str| !s.is_empty() && s.bytes().all(|b| b.is_ascii_digit());
    if !digits(whole) || slice.is_some_and(|s| !digits(s)) {
        return None;
    }
    Some(name.to_string())
}

// True when the disappeared BSD name is the source itself or the whole disk it lives on.
pub(crate) fn ntfsmac_is_source_gone(disappeared: &str, source: &str) -> bool {
    // "disk10" is the whole disk of "disk10s4"; "disk1" is not (the rest would be "0s4").
    disappeared == source
        || source
            .strip_prefix(disappeared)
            .is_some_and(|rest| rest.starts_with('s'))
}

#[cfg(test)]
mod ntfsmac_unplug_watch_tests {
    use super::*;

    #[test]
    fn source_names() {
        assert_eq!(ntfsmac_source_bsd_name("/dev/disk10s4").as_deref(), Some("disk10s4"));
        assert_eq!(ntfsmac_source_bsd_name("/dev/disk7").as_deref(), Some("disk7"));
        for bad in ["", "disk4s2", "/dev/rdisk4s2", "/dev/disk", "/dev/disks2", "/dev/disk4s",
                    "/dev/disk4s2s1", "/dev/disk4;x", "/dev/vg0/lv0", "lvm:vg0:disk4s2", "/dev/disk4s2 "] {
            assert_eq!(ntfsmac_source_bsd_name(bad), None, "{bad:?}");
        }
    }

    #[test]
    fn gone_matching() {
        assert!(ntfsmac_is_source_gone("disk10s4", "disk10s4"));
        assert!(ntfsmac_is_source_gone("disk10", "disk10s4"));
        assert!(ntfsmac_is_source_gone("disk7", "disk7"));
        assert!(!ntfsmac_is_source_gone("disk1", "disk10s4"));
        assert!(!ntfsmac_is_source_gone("disk10s1", "disk10s4"));
        assert!(!ntfsmac_is_source_gone("disk100", "disk10s4"));
        assert!(!ntfsmac_is_source_gone("disk11s4", "disk10s4"));
        assert!(!ntfsmac_is_source_gone("", "disk10s4"));
    }
}
// ntfsmac-unplug-watch:end
"""

# --- diskutil/darwin.rs: the existing unmount wait also watches the source BSD name --------------
dw = replace_once(dw, """unsafe extern "C-unwind" fn disk_unmount_event(disk: NonNull<DADisk>, context: *mut c_void) {
    let args = DaDiskArgs::<UnmountContext>::new(disk, context);

    if let (Some(volume_path), Some(volume_kind)) = (args.volume_path(), args.volume_kind()) {""",
"""unsafe extern "C-unwind" fn disk_unmount_event(disk: NonNull<DADisk>, context: *mut c_void) {
    let mut args = DaDiskArgs::<UnmountContext>::new(disk, context);

    if let Some(source) = args.context().source_bsd {
        let media_bsd_name: Option<String> = args.descr().and_then(|d| {
            let name: Option<&CFString> = unsafe { cfdict_get_value(d, "DAMediaBSDName") };
            name.map(|n| n.to_string())
        });
        if media_bsd_name.is_some_and(|name| crate::cmd_mount::ntfsmac_is_source_gone(&name, source)) {
            args.context_mut().source_gone = true;
            CFRunLoop::stop(&CFRunLoop::main().unwrap());
            return;
        }
    }

    if let (Some(volume_path), Some(volume_kind)) = (args.volume_path(), args.volume_kind()) {""", "darwin.rs")

dw = replace_once(dw, """struct UnmountContext<'a> {
    mount_point: &'a str,
}""", """struct UnmountContext<'a> {
    mount_point: &'a str,
    source_bsd: Option<&'a str>,
    source_gone: bool,
}""", "darwin.rs")

dw = replace_once(dw, """    pub fn wait_for_unmount(&self, mount_point: &str) {
        let mut unmount_ctx = UnmountContext { mount_point };""",
"""    // Returns true when it stopped because the source partition or its whole disk disappeared
    // (surprise unplug) rather than because the share itself was unmounted.
    pub fn wait_for_unmount_or_source_gone(&self, mount_point: &str, source_bsd: Option<&str>) -> bool {
        let mut unmount_ctx = UnmountContext {
            mount_point,
            source_bsd,
            source_gone: false,
        };""", "darwin.rs")

dw = replace_once(dw, """        unsafe { DAUnregisterCallback(&self.session, callback_nonnull, null_mut()) };
    }
}""", """        unsafe { DAUnregisterCallback(&self.session, callback_nonnull, null_mut()) };
        unmount_ctx.source_gone
    }
}""", "darwin.rs")

with open(cmd_mount, "w") as f:
    f.write(cm)
with open(darwin, "w") as f:
    f.write(dw)
print("patch-unplug-watch: patched cmd_mount.rs and diskutil/darwin.rs")
PYEOF
}
