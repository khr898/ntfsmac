#!/usr/bin/env bash
# patch_anylinuxfs_vm_shutdown <cache_dir> — host-side bounded VM shutdown for issue #32.
#
# In upstream `anylinuxfs/src/cmd_mount.rs`:
#   1. `wait_for_vm_status(child_pid)` calls an unbounded `waitpid(pid, &mut status, 0)`.
#      If `send_quit_cmd` fails or the guest hangs during unmount, `run_mount_child` blocks
#      indefinitely, never terminates `vmnet-helper`, and never drops `_disks` (holding the
#      exclusive flock on /dev/rdiskNsM).
#   2. `api_socket_path` is removed by LIFO `deferred` BEFORE `vm_wait_action` and
#      `terminate_child(&mut net_helper_proc)`, making `anylinuxfs stop` unable to discover
#      a hung session.
#
# This patch replaces the unbounded wait with a bounded poll -> SIGTERM -> SIGKILL -> reap
# helper, keeps the API socket alive until after both the VM and `vmnet-helper` have exited,
# and guarantees `send_quit_cmd` failure still terminates the VM (with zero grace wait).
#
# Host-side scratch patch only (deliberately excluded from guest-profile.sh). Patches the
# CACHE_DIR copy only; the pinned `vendor/src/anylinuxfs` submodule is never edited.

patch_anylinuxfs_vm_shutdown() {
  local cache_dir="${1:-}"
  if [[ -z "$cache_dir" || -e "$cache_dir/.git" \
    || -L "$cache_dir/anylinuxfs" || -L "$cache_dir/anylinuxfs/src" \
    || -L "$cache_dir/anylinuxfs/src/cmd_mount.rs" \
    || ! -f "$cache_dir/anylinuxfs/src/cmd_mount.rs" ]]; then
    echo "patch-vm-shutdown: HARD-STOP — expected a plain anylinuxfs build copy" >&2
    return 1
  fi

  python3 - "$cache_dir/anylinuxfs/src/cmd_mount.rs" <<'PYEOF'
import sys

cmd_mount_path = sys.argv[1]
DONE = "// ntfsmac-vm-shutdown:begin"


def stop(msg):
    print(
        f"patch-vm-shutdown: HARD-STOP — {msg} "
        "(upstream shape changed, update build/lib/patch-vm-shutdown.sh)",
        file=sys.stderr,
    )
    sys.exit(1)


def replace_once(text, old, new, label):
    if text.count(old) != 1:
        stop(f"marker not found exactly once: {label}")
    return text.replace(old, new, 1)


with open(cmd_mount_path, encoding="utf-8") as f:
    text = f.read()

if DONE in text:
    print("patch-vm-shutdown: already patched, skipping")
    sys.exit(0)

# 1. Replace wait_for_vm_status with bounded wait + SIGTERM/SIGKILL escalation.
old_wait = """fn wait_for_vm_status(pid: libc::pid_t) -> anyhow::Result<Option<i32>> {
    let mut status = 0;
    let wait_result = unsafe { libc::waitpid(pid, &mut status, 0) };
    let last_error = io::Error::last_os_error();
    if wait_result < 0 {
        if last_error.raw_os_error().unwrap() == libc::ECHILD {
            return Ok(None);
        }
        host_eprintln!("Failed to wait for child process: {}", last_error);
        return Err(last_error.into());
    }
    host_println!("libkrun VM exited with status: {}", to_exit_code(status));
    Ok(Some(status))
}"""

new_wait = """// ntfsmac-vm-shutdown:begin
const NTFSMAC_VM_SHUTDOWN_GRACE: Duration = Duration::from_secs(10);
const NTFSMAC_VM_TERM_GRACE: Duration = Duration::from_secs(2);

fn ntfsmac_poll_wait_exit(
    pid: libc::pid_t,
    timeout: Duration,
) -> anyhow::Result<Option<Option<i32>>> {
    let start = Instant::now();
    loop {
        let mut status = 0;
        let ret = unsafe { libc::waitpid(pid, &mut status, libc::WNOHANG) };
        if ret == pid {
            return Ok(Some(Some(status)));
        }
        if ret < 0 {
            let err = io::Error::last_os_error();
            match err.raw_os_error() {
                Some(libc::EINTR) => continue,
                Some(libc::ECHILD) => return Ok(Some(None)),
                _ => return Err(err.into()),
            }
        }
        if start.elapsed() >= timeout {
            return Ok(None);
        }
        thread::sleep(Duration::from_millis(50));
    }
}

fn ntfsmac_wait_for_vm_bounded_with(
    pid: libc::pid_t,
    grace: Duration,
    term_grace: Duration,
) -> anyhow::Result<Option<i32>> {
    let status = if let Some(done) = ntfsmac_poll_wait_exit(pid, grace)? {
        done
    } else {
        unsafe {
            libc::kill(pid, libc::SIGTERM);
        }
        if let Some(done) = ntfsmac_poll_wait_exit(pid, term_grace)? {
            done
        } else {
            unsafe {
                libc::kill(pid, libc::SIGKILL);
            }
            loop {
                let mut status = 0;
                let ret = unsafe { libc::waitpid(pid, &mut status, 0) };
                if ret == pid {
                    break Some(status);
                }
                let err = io::Error::last_os_error();
                match err.raw_os_error() {
                    Some(libc::EINTR) => continue,
                    Some(libc::ECHILD) => break None,
                    _ => return Err(err.into()),
                }
            }
        }
    };
    if let Some(code) = status {
        host_println!("libkrun VM exited with status: {}", to_exit_code(code));
    }
    Ok(status)
}

fn wait_for_vm_status(pid: libc::pid_t) -> anyhow::Result<Option<i32>> {
    ntfsmac_wait_for_vm_bounded_with(pid, NTFSMAC_VM_SHUTDOWN_GRACE, NTFSMAC_VM_TERM_GRACE)
}
// ntfsmac-vm-shutdown:end"""

text = replace_once(text, old_wait, new_wait, "fn wait_for_vm_status")

# 2. Register API socket cleanup BEFORE vmnet-helper and vm_wait_action so LIFO teardown keeps
#    the socket discoverable for `anylinuxfs stop` until both VM and vmnet-helper have exited.
old_decl = """        let api_socket_path: String;
        let mut deferred = Deferred::new();"""

new_decl = """        let api_socket_path: String;
        let mut deferred = Deferred::new();
        let api_socket_cleanup_path: Arc<Mutex<Option<String>>> = Arc::new(Mutex::new(None));
        {
            let cleanup_slot = api_socket_cleanup_path.clone();
            _ = deferred.add(move || {
                if let Some(path) = cleanup_slot.lock().unwrap().take() {
                    if let Err(e) = fs::remove_file(&path) {
                        if e.kind() != io::ErrorKind::NotFound {
                            host_eprintln!("Error removing API socket file {}: {}", &path, e);
                        }
                    }
                }
            });
        }
        let mut ntfsmac_vm_grace = NTFSMAC_VM_SHUTDOWN_GRACE;
        let mut ntfsmac_quit_err: Option<anyhow::Error> = None;"""

text = replace_once(text, old_decl, new_decl, "api_socket_path / deferred init")

old_sock_remove = """            _ = deferred.add(move || {
                if let Err(e) = fs::remove_file(&api_socket_path) {
                    if e.kind() != io::ErrorKind::NotFound {
                        host_eprintln!(
                            "Error removing API socket file {}: {}",
                            &api_socket_path,
                            e
                        );
                    }
                }
            });"""

new_sock_remove = """            *api_socket_cleanup_path.lock().unwrap() = Some(api_socket_path);"""

text = replace_once(text, old_sock_remove, new_sock_remove, "deferred api_socket_path removal")

# 3. On send_quit_cmd failure, skip waiting the full grace period and escalate straight to
#    SIGTERM -> SIGKILL while still reaping the VM and letting vmnet-helper tear down.
old_quit = """                deferred.remove(quit_action);
                send_quit_cmd(&config.common, vm_native_ip)?;"""

new_quit = """                deferred.remove(quit_action);
                if let Err(e) = send_quit_cmd(&config.common, vm_native_ip) {
                    host_eprintln!("Failed to send quit command to VM: {:#}", e);
                    ntfsmac_vm_grace = Duration::ZERO;
                    ntfsmac_quit_err = Some(e);
                }"""

text = replace_once(text, old_quit, new_quit, "send_quit_cmd call")

old_final_wait = """            deferred.remove(vm_wait_action);
            if let Some(mut status) = wait_for_vm_status(child_pid)? {
                if status == 0 {
                    if let NfsStatus::Failed(Some(exit_code)) = nfs_status {
                        status = exit_code;
                    }
                }

                if status != 0 {
                    return Err(StatusError::new("VM exited with status", status).into());
                }
            }"""

new_final_wait = """            deferred.remove(vm_wait_action);
            if let Some(mut status) = ntfsmac_wait_for_vm_bounded_with(
                child_pid,
                ntfsmac_vm_grace,
                NTFSMAC_VM_TERM_GRACE,
            )? {
                if status == 0 {
                    if let NfsStatus::Failed(Some(exit_code)) = nfs_status {
                        status = exit_code;
                    }
                }

                if status != 0 {
                    return Err(StatusError::new("VM exited with status", status).into());
                }
            }
            if let Some(e) = ntfsmac_quit_err {
                return Err(e);
            }"""

text = replace_once(text, old_final_wait, new_final_wait, "final wait_for_vm_status call")

with open(cmd_mount_path, "w", encoding="utf-8") as f:
    f.write(text)
print("patch-vm-shutdown: patched anylinuxfs/src/cmd_mount.rs")
PYEOF
}
