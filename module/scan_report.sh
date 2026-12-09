#!/system/bin/sh
MODDIR="$(cd "$(dirname "$0")" && pwd)"
. "$MODDIR/common.sh"

REPORT_FILE="$MODDIR/scan_report.txt"
AUTO_APPLY=0
APPLY_MOUNT=0
case "$1" in
    --apply)
        AUTO_APPLY=1
        APPLY_MOUNT=1
        ;;
    --scan-only-apply)
        AUTO_APPLY=1
        APPLY_MOUNT=0
        ;;
esac

echo "========================================="
echo "  全机 App 真实存储路径扫描器"
echo "  作者: KrisWu & Antigravity"
echo "========================================="
echo "[1/3] 正在扫描 Android/data 第三方应用..."

# Each invocation owns its scratch files (manual and scheduled scans may overlap).
SCAN_WORK="$(mktemp -d "$MODDIR/.scan.XXXXXX")" || exit 1
trap 'rm -f "$SCAN_WORK/hits" "$SCAN_WORK/sorted"; rmdir "$SCAN_WORK" 2>/dev/null' 0
trap 'exit 1' HUP INT TERM
TMP_HITS="$SCAN_WORK/hits"
: > "$TMP_HITS"

# Only emit explicit download directories, never generic files/, app caches or
# incidental documents. Whole-directory eligibility is shared with the binder.
record_hit() (
    label=$1
    rel=$2
    case "$rel" in *'|'*|*[[:cntrl:]]*) return ;; esac
    [ -d "$BASE/$rel" ] && [ ! -L "$BASE/$rel" ] || return
    is_junk_path "$rel" && return
    dir_has_user_files "$BASE/$rel" || return
    cnt="$(count_user_files "$BASE/$rel")"
    [ "$cnt" -gt 0 ] || return
    printf '%s|%s|%s\n' "$cnt" "$label" "$rel" >> "$TMP_HITS"
)

DATA_ROOT="$BASE/Android/data"
SCANNED_PKGS=0
for PKG_PATH in "$DATA_ROOT"/*; do
    [ -d "$PKG_PATH" ] && [ ! -L "$PKG_PATH" ] || continue
    PKG="${PKG_PATH##*/}"
    case "$PKG" in ''|*[!a-zA-Z0-9._]*) continue ;; esac
    is_ignored_pkg "$PKG" && continue
    SCANNED_PKGS=$((SCANNED_PKGS + 1))
    APP_LABEL="$(normalize_app_name "$PKG")"
    REL="Android/data/$PKG"
    case "$PKG" in
        com.tencent.mm) record_hit "$APP_LABEL" "$REL/MicroMsg/Download" ;;
        com.tencent.wework) record_hit "$APP_LABEL" "$REL/files/download" ;;
        org.telegram.messenger|org.telegram.messenger.web|tw.nekomimi.nekogram)
            for SUB in 'Telegram Files' 'Telegram Documents'; do
                record_hit "$APP_LABEL" "$REL/files/Telegram/$SUB"
            done ;;
        *)
            # Match the leaf, not package names or an ancestor named files/.
            for SUB in "$PKG_PATH"/* "$PKG_PATH/files"/*; do
                [ -d "$SUB" ] || continue
                LEAF="$(printf '%s' "${SUB##*/}" | tr 'A-Z' 'a-z')"
                case "$LEAF" in
                    download|downloads|documents|qqfile_recv|timfile_recv|exports)
                        record_hit "$APP_LABEL" "${SUB#"$BASE/"}" ;;
                esac
            done ;;
    esac
done
echo "  已扫描 ${SCANNED_PKGS} 个第三方应用。"

echo "[2/3] 正在检查公共下载目录 (Download)..."
for SUB in "$BASE/Download"/*; do
    [ -d "$SUB" ] && [ ! -L "$SUB" ] || continue
    SNAME="${SUB##*/}"
    case "$(printf '%s' "$SNAME" | tr 'A-Z' 'a-z')" in 应用下载|app) continue ;; esac
    is_mounted "$SUB" && continue
    record_hit "$(normalize_app_name "$SNAME")" "Download/$SNAME"
done

echo "[3/3] 正在生成报告..."
{
    echo "# ========================================================="
    echo "# 全机 App 真实存储路径扫描报告"
    echo "# 作者: KrisWu & Antigravity"
    echo "# 扫描时间: $(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null)"
    echo "# 说明: 未识别出中文名的包名不会自动挂载，如需使用请手动改为中文名复制到 $CONF"
    echo "# ========================================================="
    echo ""
} > "$REPORT_FILE"

SORTED="$SCAN_WORK/sorted"
LC_ALL=C sort -t'|' -k1,1nr -k3,3 "$TMP_HITS" | awk -F'|' '!seen[tolower($3)]++' > "$SORTED"

TOTAL_FOUND=0
NEW_UNCONFIGURED=0

echo "-----------------------------------------"
while IFS='|' read -r CNT PKG_OR_NAME REL_DIR; do
    [ -z "$REL_DIR" ] && continue
    TOTAL_FOUND=$((TOTAL_FOUND + 1))

    if [ "${REL_DIR%%/*}" = "Download" ]; then
        STATUS="公共原目录，无需挂载"
    elif has_native_download "$PKG_OR_NAME"; then
        STATUS="已有公共原目录，跳过别名"
    elif rule_exists_in_conf "$REL_DIR"; then
        STATUS="已配置"
    elif is_raw_pkg_name "$PKG_OR_NAME"; then
        STATUS="未识别包名(跳过自动挂载)"
    else
        STATUS="未配置"
        NEW_UNCONFIGURED=$((NEW_UNCONFIGURED + 1))
    fi

    LINE_RULE="$PKG_OR_NAME|$REL_DIR"
    {
        echo "# [$STATUS] 命中 ${CNT} 个文件"
        if [ "$STATUS" = "未配置" ]; then
            echo "$LINE_RULE"
        else
            echo "# $LINE_RULE"
        fi
    } >> "$REPORT_FILE"

    echo "[$STATUS] (${CNT}项) [$PKG_OR_NAME] $REL_DIR"

    if [ "$AUTO_APPLY" = "1" ] && [ "$STATUS" = "未配置" ]; then
        append_auto_rule "$PKG_OR_NAME" "$REL_DIR" 1
    fi
done < "$SORTED"

rm -f "$TMP_HITS" "$SORTED"

echo "-----------------------------------------"
echo "扫描完成：共发现 ${TOTAL_FOUND} 个目录（其中可自动挂载的新目录 ${NEW_UNCONFIGURED} 个）"
echo "完整报告已保存: $REPORT_FILE"
if [ "$APPLY_MOUNT" = "1" ]; then
    echo "正在自动应用并挂载全部规则..."
    apply_bind_rules 1
elif [ "$AUTO_APPLY" = "1" ]; then
    echo "新发现的规则已写入 $CONF，重启解锁手机后将自动挂载生效。"
else
    echo "提示: 如需把上面 [未配置] 全部自动加入并挂载，直接运行 一键扫描并重载挂载.sh"
fi
echo "========================================="
