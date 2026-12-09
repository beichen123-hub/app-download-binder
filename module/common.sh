#!/system/bin/sh

# 兼容 KernelSU / KernelSU Next / APatch / Magisk 的工具链 PATH
export PATH="/data/adb/ksu/bin:/data/adb/ap/bin:/data/adb/magisk:/system/bin:/vendor/bin:$PATH"

BASE="/data/media/0"
FUSE_BASE="/storage/emulated/0"

CONF="$MODDIR/rules.conf"
BUILTIN_DB="$MODDIR/builtin_rules.db"
LOG_FILE="$MODDIR/bind.log"
LAST_SCAN_FILE="$MODDIR/last_scan.ts"
MOUNTED_LIST="$MODDIR/mounted_paths.list"
PROP_FILE="$MODDIR/module.prop"

# LAYOUT_MODE: 1=Download/<软件名>, 2=Download/应用下载/<软件名>, 3=Download/应用下载/<分类>/<软件名>
LAYOUT_MODE=2
OUT_ROOT="Download/应用下载"
AUTO_SCAN=1
SCAN_INTERVAL_HOURS=24

run_global() {
    if command -v nsenter >/dev/null 2>&1; then
        nsenter -t 1 -m -- "$@"
    else
        "$@"
    fi
}

log_msg() {
    TS="$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null || echo 'boot')"
    echo "[$TS] $1" >> "$LOG_FILE"
}

trim_log() {
    if [ -f "$LOG_FILE" ]; then
        LINES="$(wc -l < "$LOG_FILE" 2>/dev/null || echo 0)"
        if [ "$LINES" -gt 500 ]; then
            tail -n 300 "$LOG_FILE" > "${LOG_FILE}.tmp" && mv "${LOG_FILE}.tmp" "$LOG_FILE"
        fi
    fi
}

update_module_desc() {
    STATUS_TEXT="$1"
    [ ! -f "$PROP_FILE" ] && return
    NOW_STR="$(date '+%m-%d %H:%M' 2>/dev/null || echo 'ok')"
    case "$LAYOUT_MODE" in
        1) _MODE_TXT="平铺" ;;
        3) _MODE_TXT="三级分类" ;;
        *) _MODE_TXT="二级收纳" ;;
    esac
    NEW_DESC="[$STATUS_TEXT | ${_MODE_TXT} | $NOW_STR] 目录:/sdcard/$OUT_ROOT/ | 作者:KrisWu & Antigravity"
    sed "s|^description=.*|description=$NEW_DESC|" "$PROP_FILE" > "${PROP_FILE}.tmp" 2>/dev/null && mv "${PROP_FILE}.tmp" "$PROP_FILE"
}

is_fuse_storage() {
    run_global grep -Eq ' /storage/emulated(/0)? fuse ' /proc/mounts 2>/dev/null
}

ensure_conf() {
    if [ ! -s "$CONF" ]; then
        cp -f "$MODDIR/default_rules.conf" "$CONF"
        chmod 644 "$CONF" 2>/dev/null
    fi
}

load_settings() {
    ensure_conf
    LAYOUT_MODE=2
    AUTO_SCAN=1
    SCAN_INTERVAL_HOURS=24
    while IFS= read -r RAW_LINE || [ -n "$RAW_LINE" ]; do
        LINE="$(printf '%s' "$RAW_LINE" | tr -d '\r' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
        case "$LINE" in
            LAYOUT_MODE=*)
                VAL="${LINE#LAYOUT_MODE=}"
                case "$VAL" in
                    1|2|3) LAYOUT_MODE="$VAL" ;;
                esac
                ;;
            AUTO_SCAN=*)
                VAL="${LINE#AUTO_SCAN=}"
                [ "$VAL" = "0" ] && AUTO_SCAN=0 || AUTO_SCAN=1
                ;;
            SCAN_INTERVAL_HOURS=*)
                VAL="${LINE#SCAN_INTERVAL_HOURS=}"
                case "$VAL" in
                    ''|*[!0-9]*) ;;
                    *) [ "$VAL" -ge 1 ] && SCAN_INTERVAL_HOURS="$VAL" ;;
                esac
                ;;
        esac
    done < "$CONF"

    if [ "$LAYOUT_MODE" = "1" ]; then
        OUT_ROOT="Download"
    else
        OUT_ROOT="Download/应用下载"
    fi
}

is_mounted() {
    TARGET_ESC="$(printf '%s' "$1" | sed 's/ /\\040/g')"
    run_global grep -Fq " $TARGET_ESC " /proc/mounts 2>/dev/null
}

# A bind exposes the entire tree. A mixed/unknown tree is never a clean candidate.
count_user_files() (
    [ -d "$1" ] && [ ! -L "$1" ] && [ -r "$1" ] && [ -x "$1" ] || { echo 0; return; }
    depth=${2:-0}
    [ "$depth" -lt 16 ] || { echo 0; return 1; }
    total=0
    for item in "$1"/* "$1"/.[!.]* "$1"/..?*; do
        if [ -L "$item" ]; then echo 0; return 1; fi
        [ -e "$item" ] || continue
        name="$(printf '%s' "${item##*/}" | tr 'A-Z' 'a-z')"
        # .nomedia is a standard media-scanner marker, not a user download.
        if [ "$name" = .nomedia ] && [ -f "$item" ]; then continue; fi
        case "$name" in .*|cache|caches|log|logs|tmp|temp|thumbnails|thumbs) echo 0; return 1 ;; esac
        if [ -d "$item" ]; then
            n="$(count_user_files "$item" "$((depth + 1))")" || { echo 0; return 1; }
            total=$((total+n)); continue
        fi
        [ -f "$item" ] && [ -r "$item" ] && [ -s "$item" ] || { echo 0; return 1; }
        case "$name" in
            *.pdf|*.txt|*.md|*.csv|*.doc|*.docx|*.xls|*.xlsx|*.ppt|*.pptx|*.odt|*.ods|*.odp|*.rtf|*.epub|*.mobi|*.jpg|*.jpeg|*.png|*.gif|*.webp|*.bmp|*.heic|*.heif|*.avif|*.tif|*.tiff|*.svg|*.mp3|*.m4a|*.aac|*.flac|*.wav|*.ogg|*.opus|*.mp4|*.m4v|*.mkv|*.mov|*.avi|*.webm|*.m4b|*.srt|*.ass|*.zip|*.7z|*.rar|*.gz|*.tar|*.bz2|*.xz|*.apk|*.apks|*.xapk|*.iso|*.torrent) total=$((total+1)) ;;
            *) echo 0; return 1 ;;
        esac
    done
    echo "$total"
)
dir_has_user_files() {
    [ "$(count_user_files "$1")" -gt 0 ]
}

safe_rel() {
    case "/$1/" in *'/../'*|*'/./'*|*'//'*|*'|'*|*'\'*|*'
'*) return 1 ;; esac
    return 0
}
safe_under() (
    safe_rel "$2" || return 1
    canonical="$(readlink -f "$1/$2")" || return 1
    [ "$canonical" = "$1/$2" ]
)
has_native_download() (
    app="$(normalize_app_name "$1")"
    if [ -n "${NATIVE_LIST:-}" ] && [ -f "$NATIVE_LIST" ]; then
        grep -Fxq -- "$app" "$NATIVE_LIST"; return
    fi
    for d in "$BASE/Download"/*; do
        case "${d##*/}" in 应用下载|App|app) continue ;; esac
        [ -d "$d" ] && [ ! -L "$d" ] && ! is_mounted "$d" || continue
        [ "$(normalize_app_name "${d##*/}")" = "$app" ] && return 0
    done
    return 1
)

# 判断是否属于缓存、日志、缩略图、更新包或系统相册（Pictures/DCIM）等非纯下载路径
is_junk_path() {
    _LOWER="$(printf '%s' "$1" | tr 'A-Z' 'a-z')"
    case "$_LOWER" in
        *cache*|*log*|*thumb*|*temp*|*/tmp*|*sticker*|*avatar*|*emoji*|*voice*|\
        *update*|*upgrade*|*preprocess*|*/asr*|*taolive*|*theme*|*patch*|*plugin*|*webview*|\
        pictures/*|dcim/*)

            return 0
            ;;
        *)
            return 1
            ;;
    esac
}

is_raw_pkg_name() {
    _LOWER="$(printf '%s' "$1" | tr 'A-Z' 'a-z')"
    case "$_LOWER" in
        com.*.*|cn.*.*|org.*.*|net.*.*|tv.*.*|me.*.*|io.*.*|app.*.*|jp.*.*|tw.*.*)
            return 0
            ;;
        *)
            return 1
            ;;
    esac
}

normalize_app_name() {
    _LOW="$(printf '%s' "$1" | tr 'A-Z' 'a-z')"
    case "$_LOW" in
        weixin|wechat|com.tencent.mm|微信|微信保存|微信图片视频|微信-隔离) echo "微信" ;;
        qq|com.tencent.mobileqq|com.tencent.qqlite|qqlite|qqkddi|tencent|qq保存|qq-隔离) echo "QQ" ;;
        tim|com.tencent.tim|tim-隔离) echo "TIM" ;;
        weixinwork|wecom|com.tencent.wework|企业微信|企业微信保存) echo "企业微信" ;;
        telegram|org.telegram.messenger|org.telegram.messenger.web|telegram文档|telegram-web|telegram-web文档|telegram保存) echo "Telegram" ;;
        nekogram|tw.nekomimi.nekogram|nekogram文档) echo "Nekogram" ;;
        nekox|nekox.messenger) echo "NekoX" ;;
        dingtalk|com.alibaba.android.rimet|钉钉) echo "钉钉" ;;
        lark|com.ss.android.lark|飞书) echo "飞书" ;;
        quark|com.quark.browser|夸克) echo "夸克" ;;
        baidunetdisk|bdy_download|com.baidu.netdisk|百度网盘) echo "百度网盘" ;;
        aliyundrive|aliyunpan|com.alicloud.databox|阿里云盘) echo "阿里云盘" ;;
        thunder|com.xunlei.downloadprovider|迅雷) echo "迅雷" ;;
        115|115download|com.ylmf.androidclient|115网盘) echo "115网盘" ;;
        weiyun|com.qq.qcloud|腾讯微云) echo "腾讯微云" ;;
        tencentdocs|com.tencent.docs|腾讯文档) echo "腾讯文档" ;;
        qqbrowser|com.tencent.mtt|qq浏览器) echo "QQ浏览器" ;;
        ucdownloads|ucmobile|com.ucmobile|com.ucmobile.lite|uc浏览器) echo "UC浏览器" ;;
        coolmarket|com.coolapk.market|酷安) echo "酷安" ;;
        tv.danmaku.bili|bilibili|哔哩哔哩) echo "哔哩哔哩" ;;
        com.xingin.xhs|xhs|小红书) echo "小红书" ;;
        douyin|抖音图片|com.ss.android.ugc.aweme|抖音) echo "抖音" ;;
        kuaishou|com.smile.gifmaker|快手) echo "快手" ;;
        zhihu|com.zhihu.android|知乎) echo "知乎" ;;
        weibo|com.sina.weibo|微博) echo "微博" ;;
        alipay|com.eg.android.alipaygphone|支付宝) echo "支付宝" ;;
        jdimage|com.jingdong.app.mall|京东) echo "京东" ;;
        pindd|com.xunmeng.pinduoduo|拼多多) echo "拼多多" ;;
        taobao|com.taobao.taobao|淘宝) echo "淘宝" ;;
        bosszhipin|com.hpbr.bosszhipin|boss直聘) echo "BOSS直聘" ;;
        mishare|小米互传) echo "小米互传" ;;
        insta360download|insta360|影石*) echo "影石Insta360" ;;
        miwatch|小米手表) echo "小米手表" ;;
        gcam|agc.*|谷歌相机) echo "谷歌相机" ;;
        myapp|com.tencent.android.qqdownloader|应用宝) echo "应用宝" ;;
        paintpad|画板) echo "画板" ;;
        com.greenpoint.android.mc10086.activity|中国移动) echo "中国移动" ;;
        com.cainiao.wireless|菜鸟) echo "菜鸟" ;;
        com.mi.health|小米运动健康) echo "小米运动健康" ;;
        com.omarea.vtools|scene) echo "Scene" ;;
        com.sup.android.superb|pipixia|皮皮虾) echo "皮皮虾" ;;
        neteasedj|com.netease.cloudmusic|网易云音乐) echo "网易云音乐" ;;
        qqmusic|com.tencent.qqmusic|qq音乐) echo "QQ音乐" ;;
        com.kugou.android|酷狗音乐) echo "酷狗音乐" ;;
        kuwo|cn.kuwo.player|酷我音乐) echo "酷我音乐" ;;
        *) echo "$1" ;;
    esac
}

get_app_category() {
    case "$1" in
        微信|QQ|TIM|企业微信|Telegram|Nekogram|NekoX|Telegram-X|钉钉|飞书|微博|小红书|知乎|BOSS直聘|知识星球|BaiduHi)
            echo "社交办公"
            ;;
        百度网盘|百度网盘企业版|阿里云盘|115网盘|PikPak|天翼云盘|移动云盘|腾讯微云|曲奇云盘|文叔叔|MEGA|speedpan)
            echo "网盘传输"
            ;;
        夸克|UC浏览器|QQ浏览器|X浏览器|Via浏览器|360极速浏览器|百度App)
            echo "浏览器"
            ;;
        哔哩哔哩|抖音|快手|皮皮虾|人人视频|网易云音乐|QQ音乐|酷狗音乐|酷我音乐|YMusic|歌词适配|PiliPlus|Muse|影石Insta360|谷歌相机)
            echo "影音图片"
            ;;
        淘宝|京东|拼多多|支付宝|菜鸟)
            echo "购物生活"
            ;;
        迅雷|ADM|IDM|1DM|酷安|腾讯文档|网易邮箱大师|小米互传|小米快传|小米手表|小米运动健康|应用宝|Scene|中国移动|葫芦侠|百度文库|Winrar|AirDroid|Xender|画板)
            echo "下载工具"
            ;;
        *)
            echo "其他应用"
            ;;
    esac
}

resolve_pub_rel() {
    _RAW_LEFT="$1"
    case "$_RAW_LEFT" in
        Download/应用下载/*)
            _NAME="${_RAW_LEFT##*/}"
            ;;
        Download/app/*|Download/App/*)
            _NAME="${_RAW_LEFT##*/}"
            ;;
        Download/*)
            _NAME="${_RAW_LEFT#Download/}"
            _NAME="${_NAME%%/*}"
            ;;
        */*) _NAME="${_RAW_LEFT##*/}" ;;
        *)
            _NAME="$_RAW_LEFT"
            ;;
    esac

    _NAME="$(normalize_app_name "$_NAME")"
    case "$LAYOUT_MODE" in
        1)
            echo "Download/$_NAME"
            ;;
        3)
            _CAT="$(get_app_category "$_NAME")"
            echo "Download/应用下载/$_CAT/$_NAME"
            ;;
        *)
            echo "Download/应用下载/$_NAME"
            ;;
    esac
}

extract_pkg_root() {
    REL="$1"
    _LOW="$(printf '%s' "$REL" | tr 'A-Z' 'a-z')"
    case "$_LOW" in
        android/data/*)
            REST="${REL#Android/data/}"
            PKG="${REST%%/*}"
            [ -n "$PKG" ] && echo "$BASE/Android/data/$PKG"
            ;;
        android/media/*)
            REST="${REL#Android/media/}"
            PKG="${REST%%/*}"
            [ -n "$PKG" ] && echo "$BASE/Android/media/$PKG"
            ;;
        android/obb/*)
            REST="${REL#Android/obb/}"
            PKG="${REST%%/*}"
            [ -n "$PKG" ] && echo "$BASE/Android/obb/$PKG"
            ;;
        download/weixin)
            echo "$BASE/Android/data/com.tencent.mm"
            ;;
        download/qq)
            echo "$BASE/Android/data/com.tencent.mobileqq"
            ;;
        download/wecom)
            echo "$BASE/Android/data/com.tencent.wework"
            ;;
        download/telegram)
            if [ -d "$BASE/Android/data/org.telegram.messenger" ]; then
                echo "$BASE/Android/data/org.telegram.messenger"
            else
                echo "$BASE/Android/data/org.telegram.messenger.web"
            fi
            ;;
        *)
            echo ""
            ;;
    esac
}

rule_exists_in_conf() {
    DST_CHECK="$1"
    tr -d '\r' < "$CONF" | grep -Fiq "|$DST_CHECK"
}

append_auto_rule() {
    APP_OR_PUB="$1"
    ORIG_REL="$2"
    VERBOSE="$3"

    if rule_exists_in_conf "$ORIG_REL"; then
        return 1
    fi

    printf '%s|%s\n' "$APP_OR_PUB" "$ORIG_REL" >> "$CONF"
    chmod 644 "$CONF" 2>/dev/null

    log_msg "[自动发现] 新增规则: $APP_OR_PUB <- $ORIG_REL"
    [ "$VERBOSE" = "1" ] && echo "[自动发现] + $APP_OR_PUB <- $ORIG_REL"
    return 0
}

is_ignored_pkg() {
    case "$1" in
        android|com.android.*|com.google.android.*|com.miui.*|com.xiaomi.*|com.oplus.*|com.coloros.*|com.oppo.*|com.vivo.*|com.bbk.*|com.huawei.*|com.hihonor.*|com.samsung.*|com.sec.*|com.qualcomm.*|com.mediatek.*|org.lineageos.*)
            return 0
            ;;
        *)
            return 1
            ;;
    esac
}

scan_new_apps() {
    VERBOSE="$1"
    load_settings

    if [ "$AUTO_SCAN" != "1" ]; then
        log_msg "[自动检测] 已关闭 (AUTO_SCAN=0)"
        [ "$VERBOSE" = "1" ] && echo "[自动检测] 已在配置中关闭 (AUTO_SCAN=0)"
        return
    fi

    DB_CNT="$(grep -cv '^[[:space:]]*\(#\|$\)' "$BUILTIN_DB" 2>/dev/null || echo 0)"
    log_msg "[自动检测] 开始扫描（内置规则库 ${DB_CNT} 条）..."
    [ "$VERBOSE" = "1" ] && echo "[自动检测] 正在匹配内置规则库 (${DB_CNT} 条) 与本机应用..."

    if [ -f "$BUILTIN_DB" ]; then
        while IFS= read -r RAW_ENTRY || [ -n "$RAW_ENTRY" ]; do
            ENTRY="$(printf '%s' "$RAW_ENTRY" | tr -d '\r' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
            [ -z "$ENTRY" ] && continue
            case "$ENTRY" in
                \#*) continue ;;
            esac
            APP_NAME="$(normalize_app_name "${ENTRY%%|*}")"
            ORIG_REL="${ENTRY#*|}"
            [ -z "$APP_NAME" ] || [ -z "$ORIG_REL" ] && continue
            is_raw_pkg_name "$APP_NAME" && continue
            is_junk_path "$ORIG_REL" && continue

            ORIG_FULL="$BASE/$ORIG_REL"
            if [ -d "$ORIG_FULL" ] && dir_has_user_files "$ORIG_FULL"; then
                append_auto_rule "$APP_NAME" "$ORIG_REL" "$VERBOSE"
            fi
        done < "$BUILTIN_DB"
    fi

    DATA_ROOT="$BASE/Android/data"
    if [ -d "$DATA_ROOT" ]; then
        for PKG_PATH in "$DATA_ROOT"/*; do
            [ ! -d "$PKG_PATH" ] && continue
            PKG="$(basename "$PKG_PATH")"
            is_ignored_pkg "$PKG" && continue
            case "$PKG" in
                org.telegram.*|tw.nekomimi.nekogram|nekox.messenger|org.thunderdog.challegram) continue ;;
            esac

            APP_LABEL="$(normalize_app_name "$PKG")"
            is_raw_pkg_name "$APP_LABEL" && continue

            for CANDIDATE in "files/Download" "files/Downloads" "files/download" "files/downloads" "Download" "Downloads" "download"; do
                CAND_FULL="$PKG_PATH/$CANDIDATE"
                ORIG_REL="Android/data/$PKG/$CANDIDATE"
                is_junk_path "$ORIG_REL" && continue
                if [ -d "$CAND_FULL" ] && dir_has_user_files "$CAND_FULL"; then
                    append_auto_rule "$APP_LABEL" "$ORIG_REL" "$VERBOSE"
                    break
                fi
            done
        done
    fi

    date +%s > "$LAST_SCAN_FILE" 2>/dev/null
    log_msg "[自动检测] 扫描完成"
    [ "$VERBOSE" = "1" ] && echo "[自动检测] 完成（每 ${SCAN_INTERVAL_HOURS} 小时自动扫描一次）"
}

safe_remove_empty_mountpoint() {
    DIR_PATH="$1"
    if [ -d "$DIR_PATH" ] && ! is_mounted "$DIR_PATH"; then
        rmdir "$DIR_PATH" 2>/dev/null
    fi
}

# Older cleanup recursively walked user-owned folders. Never sweep a public tree.
safe_unmount_and_clean_root() { :; }

same_bind() (
    a="$(run_global stat -Lc '%d:%i' "$1" 2>/dev/null)" || return 1
    b="$(run_global stat -Lc '%d:%i' "$2" 2>/dev/null)" || return 1
    [ -n "$a" ] && [ "$a" = "$b" ]
)
unmount_recorded_paths() (
    [ -f "$MOUNTED_LIST" ] || return 0
    keep="$MOUNTED_LIST.keep.$$"
    : > "$keep" || return 1
    while IFS='|' read -r rel src extra || [ -n "$rel" ]; do
        case "$rel" in Download/*) ;; *) continue ;; esac
        [ -z "$extra" ] && safe_under "$BASE" "$rel" || continue
        lower="$BASE/$rel"; upper="$FUSE_BASE/$rel"
        # Legacy records have no source: never detach an unverifiable live mount.
        if [ -n "$src" ] && safe_under "$BASE" "$src"; then
            for path in "$upper" "$lower"; do
                is_mounted "$path" && same_bind "$path" "$BASE/$src" && run_global umount "$path" 2>/dev/null
            done
        fi
        if is_mounted "$lower" || is_mounted "$upper"; then
            if [ -n "$src" ]; then printf '%s|%s\n' "$rel" "$src"; else printf '%s\n' "$rel"; fi >> "$keep"
        else
            rmdir "$lower" 2>/dev/null || :
        fi
    done < "$MOUNTED_LIST"
    mv "$keep" "$MOUNTED_LIST"
)

record_mounted_path() {
    printf '%s|%s\n' "$1" "$2" >> "$MOUNTED_LIST"
}
# Create only missing ancestors; record them for empty-only cleanup on next reload.
make_parent() (
    p="$1"
    case "$p" in "$BASE/Download"|"$BASE/Download/"*) ;; *) return 1 ;; esac
    case "$p" in "$BASE/Download") [ -d "$p" ] && [ ! -L "$p" ]; return ;; esac
    if [ -d "$p" ]; then safe_under "$BASE" "${p#"$BASE/"}"; return; fi
    make_parent "${p%/*}" || return 1
    mkdir "$p" || return 1
    printf '%s\n' "${p#"$BASE/"}" >> "$MODDIR/created_parents.list"
)
clean_parents() (
    file="$MODDIR/created_parents.list"
    [ -s "$file" ] || return 0
    tmp="$file.keep.$$"
    : > "$tmp" || return 1
    sort -ru "$file" | while IFS= read -r rel; do
        case "$rel" in Download/*) ;; *) continue ;; esac
        safe_under "$BASE" "$rel" || continue
        [ -d "$BASE/$rel" ] || continue
        if is_mounted "$BASE/$rel" || ! rmdir "$BASE/$rel" 2>/dev/null; then printf '%s\n' "$rel" >> "$tmp"; fi
    done
    mv "$tmp" "$file"
)
mount_single_target() {
    ORIG_LOWER="$1"; TARGET_REL="$2"; ORIG_REL="$3"; VERBOSE="$4"
    TARGET_LOWER="$BASE/$TARGET_REL"; TARGET_FUSE="$FUSE_BASE/$TARGET_REL"
    # Never cover, chmod, or claim an existing directory, even when it is empty.
    if [ -e "$TARGET_LOWER" ] || [ -L "$TARGET_LOWER" ] || is_mounted "$TARGET_FUSE"; then
        SKIPPED_COUNT=$((SKIPPED_COUNT+1)); return 0
    fi
    make_parent "${TARGET_LOWER%/*}" && safe_under "$BASE" "${TARGET_REL%/*}" &&
        mkdir "$TARGET_LOWER" || { FAILED_COUNT=$((FAILED_COUNT+1)); return 1; }
    if ! run_global mount --bind "$ORIG_LOWER" "$TARGET_LOWER"; then
        rmdir "$TARGET_LOWER" 2>/dev/null
        FAILED_COUNT=$((FAILED_COUNT+1)); return 1
    fi
    record_mounted_path "$TARGET_REL" "$ORIG_REL"
    if [ "$USE_FUSE" = 0 ] && [ -d "$FUSE_BASE" ] && ! is_mounted "$TARGET_FUSE"; then
        if ! run_global mount --bind "$ORIG_LOWER" "$TARGET_FUSE"; then
            if same_bind "$TARGET_LOWER" "$ORIG_LOWER" && run_global umount "$TARGET_LOWER" 2>/dev/null; then rmdir "$TARGET_LOWER" 2>/dev/null; fi
            FAILED_COUNT=$((FAILED_COUNT+1)); log_msg "[失败] 用户存储入口 $TARGET_REL"; return 1
        fi
    fi
    log_msg "[成功] $TARGET_REL <- $ORIG_REL"
    MOUNTED_COUNT=$((MOUNTED_COUNT+1))
}

# Advisory locks are released by the kernel, including after an interrupted scan.
with_bind_lock() (
    exec 9>"$MODDIR/.bind.lock" || return 1
    if command -v flock >/dev/null 2>&1; then flock -n 9
    elif command -v busybox >/dev/null 2>&1; then busybox flock -n 9
    else log_msg "[跳过] 缺少 flock，不能安全更新挂载"; return 1
    fi || { log_msg "[跳过] 另一挂载操作正在执行"; return 1; }
    "$@"
)
apply_bind_rules() { with_bind_lock apply_bind_rules_locked "$@"; }
apply_bind_rules_locked() {
    VERBOSE="$1"
    load_settings
    trim_log

    USE_FUSE=0
    is_fuse_storage && USE_FUSE=1

    # Reconcile old module-owned entries before checking native folders.
    unmount_recorded_paths || return 1
    clean_parents
    [ -d "$BASE/Download" ] && [ ! -L "$BASE/Download" ] || return 1
    NATIVE_LIST="$MODDIR/.native_dirs.$$"
    : > "$NATIVE_LIST" || return 1
    for native in "$BASE/Download"/*; do
        case "${native##*/}" in 应用下载|App|app) continue ;; esac
        [ -d "$native" ] && [ ! -L "$native" ] && ! is_mounted "$native" || continue
        normalize_app_name "${native##*/}" >> "$NATIVE_LIST"
    done

    log_msg "开始应用规则 (LAYOUT_MODE=$LAYOUT_MODE, OUT_ROOT=$OUT_ROOT, 一软件一直达)"

    MOUNTED_COUNT=0
    SKIPPED_COUNT=0
    FAILED_COUNT=0

    # Pass 1: 收集每个软件(PUB_REL)的所有有效候选源目录及其文件数
    CAND_LIST="$MODDIR/.cand_rules.tmp"
    PUB_LIST="$MODDIR/.pub_list.tmp"
    SEEN_ORIG_LOW="$MODDIR/.seen_orig.tmp"
    : > "$CAND_LIST"
    : > "$PUB_LIST"
    : > "$SEEN_ORIG_LOW"

    while IFS= read -r RAW_LINE || [ -n "$RAW_LINE" ]; do
        LINE="$(printf '%s' "$RAW_LINE" | tr -d '\r' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
        [ -z "$LINE" ] && continue
        case "$LINE" in
            \#*|LAYOUT_MODE=*|AUTO_SCAN=*|SCAN_INTERVAL_HOURS=*|SKIP_EMPTY=*) continue ;;
        esac

        RAW_LEFT="${LINE%%|*}"
        ORIG_REL="${LINE#*|}"

        if [ "$RAW_LEFT" = "$LINE" ] || [ -z "$RAW_LEFT" ] || [ -z "$ORIG_REL" ]; then
            SKIPPED_COUNT=$((SKIPPED_COUNT + 1))
            continue
        fi

        safe_rel "$RAW_LEFT" && safe_rel "$ORIG_REL" && safe_under "$BASE" "$ORIG_REL" || continue
        is_junk_path "$ORIG_REL" && continue

        PUB_REL="$(resolve_pub_rel "$RAW_LEFT")"
        _FINAL_APP="${PUB_REL##*/}"
        if is_raw_pkg_name "$_FINAL_APP"; then
            log_msg "[跳过] 已拦截原始包名目录: $_FINAL_APP ($ORIG_REL)"
            SKIPPED_COUNT=$((SKIPPED_COUNT + 1))
            continue
        fi

        has_native_download "$_FINAL_APP" && { SKIPPED_COUNT=$((SKIPPED_COUNT+1)); continue; }
        PUB_LOWER="$BASE/$PUB_REL"
        ORIG_LOWER="$BASE/$ORIG_REL"

        # 防止同路径自挂或递归套娃
        _PUB_LOW_CI="$(printf '%s' "$PUB_LOWER" | tr 'A-Z' 'a-z')"
        _ORIG_LOW_CI="$(printf '%s' "$ORIG_LOWER" | tr 'A-Z' 'a-z')"
        case "$_PUB_LOW_CI/" in
            "$_ORIG_LOW_CI/"*)
                SKIPPED_COUNT=$((SKIPPED_COUNT + 1))
                continue
                ;;
        esac
        case "$_ORIG_LOW_CI/" in
            "$_PUB_LOW_CI/"*)
                SKIPPED_COUNT=$((SKIPPED_COUNT + 1))
                continue
                ;;
        esac

        SCORE="$(count_user_files "$ORIG_LOWER")"
        [ "$SCORE" -gt 0 ] || { SKIPPED_COUNT=$((SKIPPED_COUNT+1)); continue; }

        _ORIG_KEY="$(printf '%s' "$ORIG_REL" | tr 'A-Z' 'a-z')"
        if ! grep -Fqx "$_ORIG_KEY" "$SEEN_ORIG_LOW" 2>/dev/null; then
            printf '%s\n' "$_ORIG_KEY" >> "$SEEN_ORIG_LOW"
            printf '%s|%s|%s\n' "$PUB_REL" "$SCORE" "$ORIG_REL" >> "$CAND_LIST"
            if ! grep -Fqx "$PUB_REL" "$PUB_LIST" 2>/dev/null; then
                printf '%s\n' "$PUB_REL" >> "$PUB_LIST"
            fi
        fi
    done < "$CONF"

    # Pass 2: 每个软件严格 1 对 1 直挂得分最高的唯一主下载目录，绝不在软件文件夹下建子分类！
    while IFS= read -r PUB_REL || [ -n "$PUB_REL" ]; do
        [ -z "$PUB_REL" ] && continue
        BEST_SCORE=-1
        BEST_ORIG=""

        while IFS='|' read -r _P _S _O; do
            [ "$_P" != "$PUB_REL" ] && continue
            if [ "$_S" -gt "$BEST_SCORE" ]; then
                BEST_SCORE="$_S"
                BEST_ORIG="$_O"
            fi
        done < "$CAND_LIST"

        [ -z "$BEST_ORIG" ] && continue

        ORIG_LOWER="$BASE/$BEST_ORIG"
        [ -d "$ORIG_LOWER" ] || continue

        mount_single_target "$ORIG_LOWER" "$PUB_REL" "$BEST_ORIG" "$VERBOSE"
    done < "$PUB_LIST"

    rm -f "$CAND_LIST" "$PUB_LIST" "$SEEN_ORIG_LOW"

    rm -f "$NATIVE_LIST"
    unset NATIVE_LIST

    SUMMARY="生效 ${MOUNTED_COUNT} | 跳过 ${SKIPPED_COUNT} | 失败 ${FAILED_COUNT}"
    log_msg "执行汇总: $SUMMARY"
    update_module_desc "$SUMMARY"

    if [ "$VERBOSE" = "1" ]; then
        echo "-----------------------------------------"
        echo "执行汇总: $SUMMARY (模式: LAYOUT_MODE=$LAYOUT_MODE，直达无子分类)"
        echo "生效目录根路径: /sdcard/$OUT_ROOT/"
        echo "提示: 手动新增 App 请编辑 $CONF（格式: 软件名|App原目录相对路径）"
    fi
}

unmount_bind_rules() { with_bind_lock unmount_bind_rules_locked; }
unmount_bind_rules_locked() {
    unmount_recorded_paths
    clean_parents

}
