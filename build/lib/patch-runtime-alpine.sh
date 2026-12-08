#!/bin/bash
# Deterministic source transformations applied only to scratch build copies of pinned anylinuxfs.
# The vendored submodule remains byte-for-byte at ANYLINUXFS_COMMIT.

# shellcheck source=guest-profile.sh
source "$(dirname "${BASH_SOURCE[0]}")/guest-profile.sh"
_PATCH_RUNTIME_REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"

patch_anylinuxfs_runtime_alpine() {
  local build_root="$1"
  guest_profile_verify "$_PATCH_RUNTIME_REPO_ROOT" || return 1
  python3 - "$build_root" "$ALPINE_RUNTIME_REF" "$ALPINE_RUNTIME_BASE_DIR" "$ALPINE_RUNTIME_VERSION" <<'PYEOF'
from pathlib import Path
import sys

root = Path(sys.argv[1])
ref, base_dir, version = sys.argv[2:]

settings = root / "anylinuxfs/src/settings.rs"
text = settings.read_text()
replacements = {
    'base_dir: "alpine".into(),': f'base_dir: "{base_dir}".into(),',
    'docker_ref: Some("alpine:latest".into()),': f'docker_ref: Some("{ref}".into()),',
    '''pub struct NetworkPrefs {
    pub helper: Option<NetHelper>,
    #[serde(default)]
    pub vmnet_pool: Option<Ipv4Net>,
    #[serde(default)]
    pub vmnet_offloading: Option<VmnetOffloading>,
}''': '''pub struct NetworkPrefs {
    pub helper: Option<NetHelper>,
    #[serde(default)]
    pub vmnet_pool: Option<Ipv4Net>,
    #[serde(default)]
    pub vmnet_offloading: Option<VmnetOffloading>,
    #[serde(default)]
    pub proxy: Option<String>,
}''',
    '''impl NetworkPrefs {
    fn merge_with(&self, other: &NetworkPrefs) -> NetworkPrefs {
        NetworkPrefs {
            helper: other.helper.or(self.helper),
            vmnet_pool: other.vmnet_pool.clone().or(self.vmnet_pool.clone()),
            vmnet_offloading: other.vmnet_offloading.or(self.vmnet_offloading),
        }
    }
}''': '''impl NetworkPrefs {
    fn merge_with(&self, other: &NetworkPrefs) -> NetworkPrefs {
        NetworkPrefs {
            helper: other.helper.or(self.helper),
            vmnet_pool: other.vmnet_pool.clone().or(self.vmnet_pool.clone()),
            vmnet_offloading: other.vmnet_offloading.or(self.vmnet_offloading),
            proxy: other.proxy.clone().or_else(|| self.proxy.clone()),
        }
    }
}''',
}
for old, new in replacements.items():
    if text.count(old) != 1:
        raise SystemExit(f"build-all: HARD-STOP — expected exactly one marker in {settings}: {old}")
    text = text.replace(old, new, 1)
settings.write_text(text)

vm_image = root / "anylinuxfs/src/vm_image.rs"
text = vm_image.read_text()
old = 'src.docker_ref.as_deref().unwrap_or("alpine:latest")'
new = f'src.docker_ref.as_deref().unwrap_or("{ref}")'
if text.count(old) != 1:
    raise SystemExit(f"build-all: HARD-STOP — expected exactly one fallback marker in {vm_image}")
text = text.replace(old, new, 1)

old_script_proxy = '''        if let Some(script) = src.setup_script.as_deref() {
            init_rootfs_cmd.args(&["-setup-script", script]);
        }'''
new_script_proxy = '''        if let Some(script) = src.setup_script.as_deref() {
            init_rootfs_cmd.args(&["-setup-script", script]);
        }
        use crate::settings::Preferences;
        let env_proxy = std::env::var("NTFSMAC_PROXY").ok()
            .or_else(|| std::env::var("HTTP_PROXY").ok())
            .or_else(|| std::env::var("http_proxy").ok());
        let effective_proxy = config.preferences.user().network.proxy.as_deref().or(env_proxy.as_deref());
        if let Some(p) = effective_proxy {
            init_rootfs_cmd.args(&["-proxy", p]);
            init_rootfs_cmd.env("HTTP_PROXY", p);
            init_rootfs_cmd.env("HTTPS_PROXY", p);
            init_rootfs_cmd.env("http_proxy", p);
            init_rootfs_cmd.env("https_proxy", p);
        }'''
if text.count(old_script_proxy) != 1:
    raise SystemExit(f"build-all: HARD-STOP — expected exactly one setup-script marker in {vm_image}")
text = text.replace(old_script_proxy, new_script_proxy, 1)
vm_image.write_text(text)

main_rs = root / "anylinuxfs/src/main.rs"
text = main_rs.read_text()
old_apk_cmd = '''        let _inner = guard.upgrade()?;
        let vm_command = format!("{vm_prelude} && {apk_command}");'''
new_apk_cmd = '''        let _inner = guard.upgrade()?;
        let env_proxy = std::env::var("NTFSMAC_PROXY").ok()
            .or_else(|| std::env::var("HTTP_PROXY").ok())
            .or_else(|| std::env::var("http_proxy").ok());
        let proxy_export = config.preferences.user().network.proxy.as_deref().or(env_proxy.as_deref())
            .map(|p| format!("export http_proxy='{p}' https_proxy='{p}' HTTP_PROXY='{p}' HTTPS_PROXY='{p}' && "))
            .unwrap_or_default();
        let vm_command = format!("{vm_prelude} && {proxy_export}{apk_command}");'''
if text.count(old_apk_cmd) != 1:
    raise SystemExit(f"build-all: HARD-STOP — expected exactly one apk_command marker in {main_rs}")
text = text.replace(old_apk_cmd, new_apk_cmd, 1)
main_rs.write_text(text)

cmd_mount = root / "anylinuxfs/src/cmd_mount.rs"
text = cmd_mount.read_text()
# T18b: forward NTFSMAC_NFSD_THREADS (1-99 only) to the guest as NFS_SERVER_THREAD_COUNT, which the
# pinned entrypoint.sh reads. Unset or invalid: nothing is added, so the guest keeps one nfsd thread
# per vCPU exactly as before.
old_env = '''            env_has_passphrase = true;
        }
    }
    if let Some(action) = config.get_action() {
        action.prepare_environment(&mut env_vars)?;
    }
    Ok((env_vars, env_has_passphrase))
}
'''
new_env = '''            env_has_passphrase = true;
        }
    }
    if let Some(threads) = ntfsmac_nfsd_threads(env::var("NTFSMAC_NFSD_THREADS").ok().as_deref()) {
        env_vars.push(BString::from(format!("NFS_SERVER_THREAD_COUNT={threads}")));
    }
    if let Some(action) = config.get_action() {
        action.prepare_environment(&mut env_vars)?;
    }
    Ok((env_vars, env_has_passphrase))
}

// ntfsmac-nfsd-threads:begin
/// ntfsmac: guest nfsd thread count from NTFSMAC_NFSD_THREADS. Only a plain 1-99 is accepted
/// (no sign, spaces or leading zero); anything else is ignored and never passed to the guest.
pub(crate) fn ntfsmac_nfsd_threads(value: Option<&str>) -> Option<u8> {
    let value = value?;
    let bytes = value.as_bytes();
    if bytes.is_empty() || bytes.len() > 2 || bytes[0] == b'0' || !bytes.iter().all(u8::is_ascii_digit) {
        return None;
    }
    value.parse().ok()
}

#[cfg(test)]
mod ntfsmac_nfsd_threads_tests {
    use super::ntfsmac_nfsd_threads;

    #[test]
    fn accepts_one_to_ninety_nine() {
        assert_eq!(ntfsmac_nfsd_threads(Some("1")), Some(1));
        assert_eq!(ntfsmac_nfsd_threads(Some("8")), Some(8));
        assert_eq!(ntfsmac_nfsd_threads(Some("99")), Some(99));
    }

    #[test]
    fn rejects_everything_else() {
        assert_eq!(ntfsmac_nfsd_threads(None), None);
        for bad in ["", "0", "00", "01", "100", "-1", "+4", " 4", "4 ", "x", "4;", "1e1"] {
            assert_eq!(ntfsmac_nfsd_threads(Some(bad)), None, "{bad:?}");
        }
    }
}
// ntfsmac-nfsd-threads:end
'''
if text.count(old_env) != 1:
    raise SystemExit(f"build-all: HARD-STOP — expected exactly one prepare_vm_environment marker in {cmd_mount}")
text = text.replace(old_env, new_env, 1)
cmd_mount.write_text(text)

for config_name in ("anylinuxfs.toml", "anylinuxfs-linux.toml"):
    config = root / "etc" / config_name
    text = config.read_text()
    if text.count('base_dir = "alpine"') != 1 or text.count('docker_ref = "alpine:latest"') != 1:
        raise SystemExit(f"build-all: HARD-STOP — Alpine config markers drifted in {config}")
    text = text.replace('base_dir = "alpine"', f'base_dir = "{base_dir}"', 1)
    text = text.replace('docker_ref = "alpine:latest"', f'docker_ref = "{ref}"', 1)
    config.write_text(text)

version_path = root / "share/alpine/rootfs.ver"
version_path.write_text(version)

remaining = []
for path in (settings, vm_image, root / "etc/anylinuxfs.toml", root / "etc/anylinuxfs-linux.toml"):
    if "alpine:latest" in path.read_text():
        remaining.append(str(path))
if remaining:
    raise SystemExit("build-all: HARD-STOP — floating Alpine reference remains in " + ", ".join(remaining))
print(f"build-all: pinned runtime Alpine to {ref} in cache directory {base_dir}")
PYEOF
}

patch_init_rootfs_runtime_alpine() {
  local init_rootfs_dir="$1"
  guest_profile_verify "$_PATCH_RUNTIME_REPO_ROOT" || return 1
  local entrypoint_commit entrypoint_sha256
  entrypoint_commit="$(lock_get ENTRYPOINT_COMMIT)" || return 1
  entrypoint_sha256="$(lock_get ENTRYPOINT_SHA256)" || return 1
  python3 - "$init_rootfs_dir/main.go" "$ALPINE_RUNTIME_REF" "$_PATCH_RUNTIME_REPO_ROOT/build/lib/guest-prune.sh" \
    "$entrypoint_commit" "$entrypoint_sha256" <<'PYEOF'
from pathlib import Path
import hashlib, re, sys

path = Path(sys.argv[1])
ref = sys.argv[2]
entrypoint_commit, entrypoint_sha256 = sys.argv[4], sys.argv[5]
text = path.read_text()

if not re.fullmatch(r"[0-9a-f]{40}", entrypoint_commit) or not re.fullmatch(r"[0-9a-f]{64}", entrypoint_sha256):
    raise SystemExit("init-rootfs: HARD-STOP — ENTRYPOINT_COMMIT/ENTRYPOINT_SHA256 in sources.lock are not a commit and a sha256")

# Upstream downloads the guest's NFS start script from a floating branch with no checksum, and on a
# non-200 response returns a nil error after creating an empty file. Replace the whole function
# (hash-checked so upstream drift hard-stops) with a pinned, verified, fail-closed download.
start = text.find("func downloadEntrypointScript(rootfsPath string) error {")
end = text.find("\n\nfunc copyFile(", start)
if start < 0 or end < 0 or hashlib.sha256(text[start:end].encode()).hexdigest() != "c4304e4b6b6aa796554dff02378c0f7ff81302eb592899c2b390bcdab3136c62":
    raise SystemExit(f"init-rootfs: HARD-STOP — downloadEntrypointScript drifted in {path}; re-audit the entrypoint pin patch")
pinned = f"""func downloadEntrypointScript(rootfsPath string) error {{
\t// ntfsmac: pinned to one commit and checked against sources.lock before it is installed.
\tentrypointScriptURL := "https://raw.githubusercontent.com/nohajc/docker-nfs-server/{entrypoint_commit}/entrypoint.sh"
\tconst entrypointScriptSHA256 = "{entrypoint_sha256}"
\tentrypointScriptPath := fmt.Sprintf("%s/usr/local/bin/entrypoint.sh", rootfsPath)

\tresp, err := http.Get(entrypointScriptURL)
\tif err != nil {{
\t\tfmt.Printf("Error downloading entrypoint.sh: %v\\n", err)
\t\treturn err
\t}}
\tdefer resp.Body.Close()
\tif resp.StatusCode != http.StatusOK {{
\t\terr = fmt.Errorf("failed to download entrypoint.sh, status code: %d", resp.StatusCode)
\t\tfmt.Println(err)
\t\treturn err
\t}}
\tbody, err := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
\tif err != nil {{
\t\tfmt.Printf("Error downloading entrypoint.sh: %v\\n", err)
\t\treturn err
\t}}
\tsum := sha256.Sum256(body)
\tif hex.EncodeToString(sum[:]) != entrypointScriptSHA256 {{
\t\terr = fmt.Errorf("entrypoint.sh does not match the pinned sha256; refusing to install it")
\t\tfmt.Println(err)
\t\treturn err
\t}}
\tif err := os.WriteFile(entrypointScriptPath, body, 0755); err != nil {{
\t\tfmt.Printf("Error saving entrypoint.sh: %v\\n", err)
\t\treturn err
\t}}
\treturn nil
}}"""
text = text[:start] + pinned + text[end:]

# The guest prune is appended to the Go raw-string vm-setup.sh template: it must not close the raw
# string, and fmt.Sprintf must see its percent signs as literals.
prune = Path(sys.argv[3]).read_text()
if "`" in prune:
    raise SystemExit("init-rootfs: HARD-STOP — guest-prune.sh contains a backtick and cannot be embedded")
prune = prune.replace("%", "%%").rstrip("\n")

markers = [
    ("// reference when no explicit base_dir is configured. Both the image name and\n// tag are included to avoid collisions (e.g. alpine:latest vs alpine:edge).\n",
     "// reference when no explicit base_dir is configured. Both the image name and\n// tag are included to avoid collisions between tagged or digest-pinned variants.\n"),
    ("\tImageName         string\n", "\tImageName         string\n\tSourceReference   string\n"),
    (
        "\t// Parse docker reference into image name and tag.\n\timageName := dockerRef\n\ttag := \"latest\"\n\tif idx := strings.LastIndex(dockerRef, \":\"); idx >= 0 {\n\t\timageName = dockerRef[:idx]\n\t\ttag = dockerRef[idx+1:]\n\t}\n",
        "\t// Keep the complete source reference (including an optional digest) for the registry.\n\t// The OCI layout still needs a local tag, derived deterministically from the digest.\n\timageName := dockerRef\n\ttag := \"runtime\"\n\tif at := strings.LastIndex(dockerRef, \"@\"); at >= 0 {\n\t\timageName = dockerRef[:at]\n\t\tdigest := strings.TrimPrefix(dockerRef[at+1:], \"sha256:\")\n\t\tif len(digest) < 12 {\n\t\t\tfmt.Println(\"Pinned Docker/OCI reference has an invalid digest\")\n\t\t\tos.Exit(1)\n\t\t}\n\t\ttag = \"pinned-\" + digest[:12]\n\t} else if idx := strings.LastIndex(dockerRef, \":\"); idx >= 0 {\n\t\timageName = dockerRef[:idx]\n\t\ttag = dockerRef[idx+1:]\n\t}\n",
    ),
    ("\t\tImageName:         imageName,\n", "\t\tImageName:         imageName,\n\t\tSourceReference:   dockerRef,\n"),
    ('docker.ParseReference(fmt.Sprintf("//%s:%s", cfg.ImageName, cfg.Tag))', 'docker.ParseReference("//" + cfg.SourceReference)'),
    ('flag.StringVar(&dockerRef, "docker-ref", "alpine:latest", "Docker/OCI image reference (e.g. alpine:latest, alpine:edge)")', f'flag.StringVar(&dockerRef, "docker-ref", "{ref}", "Digest-pinned Docker/OCI image reference")'),
    (
        '\t"net/http"\n',
        '\t"net/http"\n\t"net/url"\n',
    ),
    (
        '\t"crypto/x509"\n',
        '\t"crypto/sha256"\n\t"crypto/x509"\n',
    ),
    (
        '\t"encoding/pem"\n',
        '\t"encoding/hex"\n\t"encoding/pem"\n',
    ),
    (
        '''type Preferences struct {
\tAlpine AlpineConfig `toml:"alpine"`
}

type AlpineConfig struct {
\tCustomPackages []string `toml:"custom_packages"`
}''',
        '''type NetworkConfig struct {
\tProxy string `toml:"proxy"`
}

type Preferences struct {
\tAlpine  AlpineConfig  `toml:"alpine"`
\tNetwork NetworkConfig `toml:"network"`
}

type AlpineConfig struct {
\tCustomPackages []string `toml:"custom_packages"`
\tProxy          string   `toml:"proxy"`
}

func resolveProxy(userStore string, cliProxy string) string {
\tif cliProxy != "" {
\t\treturn cliProxy
\t}
\tfor _, envKey := range []string{"NTFSMAC_PROXY", "HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "http_proxy", "https_proxy", "all_proxy"} {
\t\tif val := os.Getenv(envKey); val != "" {
\t\t\treturn val
\t\t}
\t}
\tconfigPath := filepath.Join(userStore, "config.toml")
\tif _, err := os.Stat(configPath); err == nil {
\t\tvar preferences Preferences
\t\tif _, err := toml.DecodeFile(configPath, &preferences); err == nil {
\t\t\tif preferences.Network.Proxy != "" {
\t\t\t\treturn preferences.Network.Proxy
\t\t\t}
\t\t\tif preferences.Alpine.Proxy != "" {
\t\t\t\treturn preferences.Alpine.Proxy
\t\t\t}
\t\t}
\t}
\treturn ""
}''',
    ),
    (
        '''\tvmSetupScriptPath := fmt.Sprintf("%s%s", cfg.RootfsPath, cfg.VmSetupScriptPath)
\tvmSetupScriptContent := fmt.Sprintf(`#!/bin/sh

%s
apk --update --no-cache add %s''',
        '''\tvmSetupScriptPath := fmt.Sprintf("%s%s", cfg.RootfsPath, cfg.VmSetupScriptPath)
\tproxyExport := ""
\tif p := resolveProxy(cfg.UserStore, ""); p != "" {
\t\tproxyExport = fmt.Sprintf("export http_proxy=%q\\nexport https_proxy=%q\\nexport HTTP_PROXY=%q\\nexport HTTPS_PROXY=%q\\n", p, p, p, p)
\t}
\tvmSetupScriptContent := fmt.Sprintf(`#!/bin/sh

export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
NTFSMAC_GUEST_PRUNE=%s
%s
%s
if [ "$NTFSMAC_GUEST_PRUNE" = 1 ]; then
  # ntfsmac download trim (default packages only): every one is in Alpine main, so skip the
  # community index; python3 is a hard dependency of nfs-utils that nothing on the mount path
  # runs, so an empty virtual package satisfies it instead of downloading ~9 MB of python.
  sed -i '/\\/community$/d' /etc/apk/repositories
  apk --no-network --no-cache add --virtual python3 >/dev/null 2>&1 || true
fi
apk --update --no-cache upgrade || exit 1
ntfsmac_add() { apk --update --no-cache add %s; }
# If apk refuses the virtual python3, drop it and install exactly as upstream does.
ntfsmac_add || { apk --no-network --no-cache del python3 >/dev/null 2>&1; ntfsmac_add; }''',
    ),
    (
        '''MOD_PATH="modules/$(uname -r)"
cd /lib
mkdir -p $MOD_PATH
unsquashfs -mem 32M -d $MOD_PATH modules.squashfs
rm modules.squashfs
depmod -a
''',
        '''if [ "$NTFSMAC_GUEST_PRUNE" = 1 ]; then
  # ntfsmac: the pinned modules.squashfs holds only ZFS (spl.ko, zfs.ko); everything ntfsmac mounts
  # with is built into the kernel and entrypoint.sh never runs modprobe, so skip the extraction.
  rm -f /lib/modules.squashfs
else
apk --update --no-cache add squashfs-tools
MOD_PATH="modules/$(uname -r)"
cd /lib
mkdir -p $MOD_PATH
unsquashfs -mem 32M -d $MOD_PATH modules.squashfs
rm modules.squashfs
depmod -a
fi
''',
    ),
    (
        '''mkdir /.config /.cache
`, setupScript, packagesStr)''',
        '''mkdir /.config /.cache
''' + prune + '''
ntfsmac_prune
`, ntfsmacGuestPrune, proxyExport, setupScript, packagesStr)''',
    ),
    (
        '''\tproxyExport := ""
''',
        '''\tproxyExport := ""
\tntfsmacGuestPrune := "0"
\tif len(customPackages) == 0 && strings.TrimSpace(setupScript) == "" {
\t\tntfsmacGuestPrune = "1"
\t}
''',
    ),
    (
        '''func initRootfs(cfg *Config, nameserver string, setupScript string) error {
\tif _, err := os.Stat(cfg.ImageBasePath); err == nil {''',
        '''func initRootfs(cfg *Config, nameserver string, setupScript string, cliProxy string) error {
\tif proxyURL := resolveProxy(cfg.UserStore, cliProxy); proxyURL != "" {
\t\tfmt.Printf("Using network proxy: %s\\n", proxyURL)
\t\tos.Setenv("HTTP_PROXY", proxyURL)
\t\tos.Setenv("HTTPS_PROXY", proxyURL)
\t\tos.Setenv("http_proxy", proxyURL)
\t\tos.Setenv("https_proxy", proxyURL)
\t\tif parsed, err := url.Parse(proxyURL); err == nil {
\t\t\thttp.DefaultTransport = &http.Transport{Proxy: http.ProxyURL(parsed)}
\t\t}
\t}
\tif _, err := os.Stat(cfg.ImageBasePath); err == nil {''',
    ),
    (
        '\tvar setupScript string\n\tflag.StringVar(&nameserver, "n", DEFAULT_DNS_SERVER, "Nameserver IP to write into /etc/resolv.conf")\n',
        '\tvar setupScript string\n\tvar proxyFlag string\n\tflag.StringVar(&nameserver, "n", DEFAULT_DNS_SERVER, "Nameserver IP to write into /etc/resolv.conf")\n\tflag.StringVar(&proxyFlag, "proxy", "", "HTTP/HTTPS proxy URL for OCI downloads and package installation")\n',
    ),
    (
        '\terr = initRootfs(&cfg, nameserver, setupScript)\n',
        '\terr = initRootfs(&cfg, nameserver, setupScript, proxyFlag)\n',
    ),
]
for old, new in markers:
    if text.count(old) != 1:
        raise SystemExit(f"init-rootfs: HARD-STOP — runtime pin patch marker drifted in {path}: {old[:80]!r}")
    text = text.replace(old, new, 1)

if "alpine:latest" in text:
    raise SystemExit(f"init-rootfs: HARD-STOP — floating Alpine reference remains in {path}")
path.write_text(text)
print(f"init-rootfs: patched Docker reference parsing and default to {ref}")
PYEOF
}
