# shellcheck shell=sh
# ntfsmac guest prune: appended to the first-boot vm-setup.sh by build/lib/patch-runtime-alpine.sh
# and run once by the guest's busybox sh after every package is installed.
#
# Removes files that nothing on the mount path executes or links: no binary that vmproxy,
# entrypoint.sh (NFSv3, no Kerberos, no idmapd) or "anylinuxfs list" runs needs them. The audit
# behind every entry is next_ver/perf/microvm-trim.md.
#
# Safety: the removal is staged. Every path is moved aside first, then every binary the guest runs
# is load-checked with the musl loader. If one check fails, everything is moved back. The prune is
# skipped when the user configured custom packages or a setup script, since those may need any of it.
#
# apk-tools and the TLS stack only it uses go too: every package is installed by then, so the
# upstream "anylinuxfs apk add/del" command fails cleanly ("apk: not found") on a pruned guest.
# Custom packages belong in config.toml, which re-initializes the guest and skips this prune.
#
# Go fmt.Sprintf embeds this file: it must not contain a backtick, and the patch escapes percent signs.

NTFSMAC_PRUNE_PATHS="
/usr/lib/python3*
/usr/lib/libpython3*
/usr/bin/python*
/usr/bin/pydoc*
/usr/bin/2to3*
/usr/sbin/mountstats
/usr/sbin/nfsiostat
/usr/sbin/nfsdclddb
/usr/sbin/nfsdclnts
/usr/sbin/rpcctl
/usr/lib/libstdc++.so*
/usr/lib/libgcc_s.so*
/usr/lib/libmpdec*
/usr/lib/libsqlite3.so*
/usr/lib/libffi.so*
/usr/lib/libgdbm*
/usr/lib/libexpat.so*
/usr/lib/libbz2.so*
/usr/lib/libpanelw.so*
/usr/sbin/rpc.gssd
/usr/sbin/rpc.svcgssd
/usr/sbin/rpc.idmapd
/usr/sbin/nfsidmap
/usr/sbin/blkmapd
/usr/sbin/nfsdcld
/usr/sbin/fsidd
/usr/sbin/nfsstat
/usr/sbin/nfsconf
/usr/sbin/rpcdebug
/usr/sbin/showmount
/usr/sbin/start-statd
/sbin/nfsdcltrack
/sbin/mount.nfs*
/sbin/umount.nfs*
/sbin/rpcinfo
/usr/libexec/nfsrahead
/usr/lib/udev
/usr/lib/libnfsidmap*
/usr/lib/libevent*
/usr/lib/libkadm5*
/usr/lib/libkdb5*
/usr/lib/libgssrpc*
/usr/lib/libkrad*
/usr/lib/libverto*
/usr/lib/krb5
/usr/lib/liblvm2cmd*
/usr/lib/libdevmapper-event-lvm2*
/usr/lib/device-mapper
/sbin/lvmpersist
/sbin/fsadm
/sbin/lvmdump
/sbin/lvm_import_vdo
/sbin/blkdeactivate
/sbin/integritysetup
/sbin/veritysetup
/usr/lib/bash
/usr/bin/unsquashfs
/usr/bin/mksquashfs
/usr/bin/sqfscat
/usr/bin/sqfstar
/usr/lib/liblzo2*
/usr/lib/liblz4*
/usr/lib/liblzma*
/usr/lib/libzstd*
/lib/modules/*/fs/zfs
/usr/lib/engines-3
/bin/lowntfs-3g
/sbin/mount.lowntfs-3g
/usr/bin/scanelf
/usr/bin/ssl_client
/etc/lvm/profile
/usr/bin/econftool
/usr/bin/getent
/usr/bin/getconf
/usr/bin/iconv
/usr/lib/libpsx*
/usr/include
/usr/share/man
/usr/share/doc
/usr/share/info
/sbin/apk
/usr/lib/libapk*
/usr/lib/libssl*
/usr/share/apk
/etc/apk/keys
/etc/ssl/certs
/etc/ssl/cert.pem
/etc/ssl/*.dist
/etc/ssl/ct_log_list.cnf
/var/cache/apk
"

# Each must exist and load with every library it links after the prune.
NTFSMAC_PRUNE_KEEP="
/bin/busybox
/bin/bash
/bin/mount
/bin/lsblk
/bin/ntfs-3g
/sbin/mount.ntfs-3g
/sbin/blkid
/sbin/cryptsetup
/sbin/lvm
/sbin/vgchange
/sbin/rpcbind
/sbin/rpc.statd
/usr/sbin/sm-notify
/usr/sbin/exportfs
/usr/sbin/rpc.mountd
/usr/sbin/rpc.nfsd
/usr/lib/ossl-modules/legacy.so
"

ntfsmac_prune_check() {
  /lib/ld-musl-aarch64.so.1 --list "$1"
}

ntfsmac_prune() {
  if [ "${NTFSMAC_GUEST_PRUNE:-0}" != 1 ]; then
    echo "ntfsmac-prune: skipped (custom packages or a setup script are configured)"
    return 0
  fi
  _root="${NTFSMAC_PRUNE_ROOT:-}"
  _check="${NTFSMAC_PRUNE_CHECK:-ntfsmac_prune_check}"
  _stage="$_root/.ntfsmac-prune"
  rm -rf "$_stage"
  if ! mkdir -p "$_stage"; then
    echo "ntfsmac-prune: skipped (cannot create the staging directory)"
    return 0
  fi

  _moved=0
  _failed=""
  # Patterns are split with globbing off, then globbed only below the guest root.
  set -f
  for _pattern in $NTFSMAC_PRUNE_PATHS; do
    set +f
    for _path in "$_root"$_pattern; do
      [ -e "$_path" ] || [ -L "$_path" ] || continue
      _rel="${_path#"$_root"}"
      mkdir -p "$_stage$(dirname "$_rel")" && mv "$_path" "$_stage$_rel" || _failed="$_failed move:$_rel"
      _moved=$((_moved + 1))
    done
    set -f
  done
  set +f

  for _bin in $NTFSMAC_PRUNE_KEEP; do
    if { [ ! -e "$_root$_bin" ] && [ ! -L "$_root$_bin" ]; } || ! "$_check" "$_root$_bin" >/dev/null 2>&1; then
      _failed="$_failed $_bin"
    fi
  done

  if [ -n "$_failed" ]; then
    echo "ntfsmac-prune: check failed for:$_failed — restoring every staged path"
    cp -a "$_stage/." "$_root/" && rm -rf "$_stage"
  else
    rm -rf "$_stage"
    echo "ntfsmac-prune: removed $_moved paths"
  fi
  if [ -z "$_root" ] && [ -d "/lib/modules/$(uname -r)" ] && command -v depmod >/dev/null 2>&1; then
    depmod -a
  fi
  return 0
}
