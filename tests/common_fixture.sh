#!/bin/sh
# Host-only tests. No privileges, devices, actual mounts or app storage.
set -eu
here="$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)"
t="$(mktemp -d)"; trap 'rm -rf "$t"' EXIT
MODDIR="$t/module"; mkdir "$MODDIR"
. "$here/module/common.sh"
BASE="$t/user"; FUSE_BASE="$t/fuse"; mkdir -p "$BASE/Download" "$BASE/src/a" "$BASE/src/b" "$BASE/src/empty" "$BASE/src/mixed" "$BASE/src/share"
printf z > "$BASE/src/a/file.pdf"; printf z > "$BASE/src/b/photo.jpg"
printf z > "$BASE/src/mixed/doc.pdf"; printf z > "$BASE/src/mixed/trace.log"
printf z > "$BASE/src/share/data.zip"
mkdir "$BASE/Download/mishare"
dir_has_user_files "$BASE/src/a"; ! dir_has_user_files "$BASE/src/mixed" || exit 1
! dir_has_user_files "$BASE/src/empty" || exit 1
is_mounted() { grep -Fxq -- "$1" "$t/mounts"; }
same_bind() { return 0; }
run_global() {
    case "$1" in
        mount) printf '%s\n' "$4" >> "$t/mounts"; printf '%s|%s\n' "$3" "$4" >> "$t/history" ;;
        umount) grep -Fxv -- "$2" "$t/mounts" > "$t/remainder" || :; mv "$t/remainder" "$t/mounts" ;;
        *) return 1 ;;
    esac
}
is_fuse_storage() { return 0; }
log_msg() { :; }; trim_log() { :; }; update_module_desc() { :; }
: > "$t/mounts"
cat > "$CONF" <<'RULES'
LAYOUT_MODE=2
mishare|src/share
小米互传|src/share
微信|src/mixed
WeChat|src/a
微信|src/b
Empty|src/empty
Missing|src/not_created
RULES
# Some production code uses harmless false tests as status; don't impose set -e there.
set +e
apply_bind_rules 0
result=$?
set -e
[ "$result" = 0 ]
[ "$(wc -l < "$t/mounts")" -eq 1 ]
grep -Fxq "$BASE/Download/应用下载/微信" "$t/mounts"
[ ! -e "$BASE/Download/应用下载/小米互传" ]
[ ! -e "$BASE/Download/应用下载/Empty" ] && [ ! -e "$BASE/src/not_created" ]
[ -d "$BASE/Download/mishare" ]
# Legacy empty targets can be removed after reboot; never remove real files.
mkdir -p "$BASE/Download/legacy" "$BASE/Download/App/mine"
printf z > "$BASE/Download/App/mine/.nomedia"
printf '%s\n' Download/legacy >> "$MOUNTED_LIST"
set +e; unmount_bind_rules; result=$?; set -e; [ "$result" = 0 ]
[ ! -e "$BASE/Download/legacy" ] && [ ! -e "$BASE/Download/应用下载" ]
[ -f "$BASE/Download/App/mine/.nomedia" ] && [ -s "$BASE/src/a/file.pdf" ]
echo 'PASS: native Mi Share, alias deduplication, pure-only selection, no empty sources, conservative cleanup.'
