#!/bin/zsh

set -euo pipefail

usage() {
  cat <<'USAGE'
微信多开 / WeChat Multi Launch

用法 / Usage:
  WeChat-Multi-Launch.command                    交互式创建 / 重建副本
  WeChat-Multi-Launch.command --list-backups     列出废纸篓里可回退的副本备份
  WeChat-Multi-Launch.command --rollback         回退到最近一次重建前的副本
  WeChat-Multi-Launch.command --rollback STAMP   回退到指定批次（STAMP 见 --list-backups）

选项 / Options:
  --lang 1|2     跳过语言选择 / skip the language prompt
  --yes, -y      不再询问确认 / never prompt, assume yes
  -h, --help     显示本帮助 / show this help

微信升级后副本无法启动时，用 --rollback 把 /Applications/WeChatN.app 换回重建前的版本。
聊天数据不受影响：脚本只替换应用本身，~/Library/Containers 里的数据目录始终保留。
USAGE
}

MODE="build"
FORCE_LANG=""
ROLLBACK_STAMP=""
ASSUME_YES=0
while (( $# > 0 )); do
  case "$1" in
    --lang)
      FORCE_LANG="${2:-}"
      if (( $# >= 2 )); then shift 2; else shift; fi
      ;;
    --rollback)
      MODE="rollback"
      shift
      if (( $# > 0 )) && [[ "$1" != --* ]]; then
        ROLLBACK_STAMP="$1"
        shift
      fi
      ;;
    --list-backups)
      MODE="list"
      shift
      ;;
    --yes|-y)
      ASSUME_YES=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      printf '未知参数 / Unknown argument: %s\n\n' "$1" >&2
      usage >&2
      exit 64
      ;;
  esac
done

if [[ -n "$FORCE_LANG" ]]; then
  UI_LANGUAGE="$FORCE_LANG"
elif [[ "$MODE" == "build" ]]; then
  # Select once per run; all operations below share the same implementation.
  printf '%s\n' '微信多开 / WeChat Multi Launch' '1. 中文（默认）' '2. English'
  printf '%s' '选择语言 / Choose language [1/2]: '
  read -r UI_LANGUAGE || UI_LANGUAGE="1"
else
  UI_LANGUAGE="1"
fi
[[ "$UI_LANGUAGE" == "2" ]] || UI_LANGUAGE="1"

localize() {
  if [[ "$UI_LANGUAGE" == "2" ]]; then
    builtin printf '%s' "$1"
  else
    builtin printf '%s' "$2"
  fi
}

SOURCE_APP="/Applications/WeChat.app"
SCRIPT_DIR="${0:A:h}"
CUSTOM_ICON_DIR="$SCRIPT_DIR/wechat_icons"
# Used when the script runs without the downloaded package, e.g. one-liner mode.
REPO_ICON_ARCHIVE="https://github.com/yueshaosheng/wechat-multi-launch/archive/refs/heads/main.tar.gz"
ICON_CACHE_DIR="${XDG_CACHE_HOME:-$HOME/.cache}/wechat-multi-launch"
# Icon files ship as wechat_<style>.icns; order here is the rotation order.
ICON_STYLES=(flat classic minimal blue purple dark gradient)
ICON_MODE="rotate"
ICON_STYLE=""
ICON_ORDER=()
LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
BUILD_DIR=""
BUILD_APP=""
BACKUP_APP=""
BACKUP_APPS=()
BUILT_CLONES=()
SOURCE_PROCESS_PATTERN='^/Applications/WeChat\.app/Contents/MacOS/WeChat( |$)'
TRASH_DIR="$HOME/.Trash"
# One stamp per run, so every copy rebuilt in this run shares a rollback batch.
RUN_STAMP=""
# Clone index -> backup path created by this run, used by the automatic rollback.
typeset -A BACKUP_BY_INDEX=()
# "index:stamp" -> backup path discovered in Trash, used by --rollback.
typeset -A BACKUP_FOR=()

blue() {
  printf '\033[1;34m%s\033[0m\n' "$1"
}

green() {
  printf '\033[1;32m%s\033[0m\n' "$1"
}

yellow() {
  printf '\033[1;33m%s\033[0m\n' "$1"
}

red() {
  printf '\033[1;31m%s\033[0m\n' "$1" >&2
}

pause_before_close() {
  # Non-interactive runs (--yes, --rollback, --list-backups) must never block.
  if (( ASSUME_YES == 1 )) || [[ "$MODE" != "build" ]]; then
    return 0
  fi
  printf "$(localize '\nPress Return to close...' '\n按回车键关闭窗口…')"
  # EOF (GUI or piped stdin) must not turn into a non-zero exit.
  read -r _unused || true
}

confirm() {
  if (( ASSUME_YES == 1 )); then
    return 0
  fi
  printf '%s ' "$1"
  local answer=""
  read -r answer || return 1
  [[ "$answer" == "y" || "$answer" == "Y" ]]
}

cleanup() {
  if [[ -n "${BUILD_DIR:-}" && "$BUILD_DIR" == /Applications/.wechat-multi-build.* && -d "$BUILD_DIR" ]]; then
    rm -rf -- "$BUILD_DIR"
  fi
}

fail() {
  red "$(localize "Failed: $1" "失败：$1")"
  if [[ -n "${BACKUP_APP:-}" ]]; then
    yellow "$(localize "The previous copy remains at: $BACKUP_APP" "旧版副本仍保存在：$BACKUP_APP")"
  fi
  pause_before_close
  exit 1
}

# --- rollback support -------------------------------------------------------
# Every clone that already exists is moved to ~/.Trash before it is replaced, so
# a WeChat upgrade that breaks multi-launch can always be undone by putting those
# backups back. Chat data is never touched: only /Applications/WeChatN.app moves.

clone_pattern() {
  printf '^/Applications/WeChat%s\\.app/Contents/MacOS/WeChat( |$)' "$1"
}

clone_bundle_id() {
  printf 'com.tencent.xinWeChat%s' "$1"
}

# Parses WeChatN-backup-STAMP[-PID].app and WeChatN-old-STAMP.app names.
parse_backup_name() {
  local name="${1:t}"
  REPLY_INDEX=""
  REPLY_STAMP=""
  if [[ "$name" =~ '^WeChat([0-9])-(backup|old)-([0-9]{8}-[0-9]{6})(-[0-9]+)?\.app$' ]]; then
    REPLY_INDEX="${match[1]}"
    REPLY_STAMP="${match[3]}"
    return 0
  fi
  return 1
}

# Collects every usable backup in Trash; newest matching copy wins per slot.
index_backups() {
  BACKUP_FOR=()
  local file
  for file in "$TRASH_DIR"/WeChat[0-9]-(backup|old)-*.app(Nom); do
    parse_backup_name "$file" || continue
    local key="${REPLY_INDEX}:${REPLY_STAMP}"
    (( ${+BACKUP_FOR[$key]} )) || BACKUP_FOR[$key]="$file"
  done
}

backup_stamps() {
  local key
  local -a stamps=()
  for key in "${(k)BACKUP_FOR[@]}"; do
    stamps+=("${key#*:}")
  done
  printf '%s\n' ${(Onu)stamps}
}

backup_indexes_for_stamp() {
  local stamp="$1" key
  local -a indexes=()
  for key in "${(k)BACKUP_FOR[@]}"; do
    if [[ "${key#*:}" == "$stamp" ]]; then
      indexes+=("${key%%:*}")
    fi
  done
  printf '%s\n' ${(on)indexes}
}

list_backups() {
  index_backups
  local -a stamps=(${(f)"$(backup_stamps)"})
  if (( ${#stamps} == 0 )); then
    yellow "$(localize "No rollback copies in Trash yet." "废纸篓中还没有可回退的副本备份。")"
    return 1
  fi
  blue "$(localize 'Rollback copies in Trash' '废纸篓中可回退的副本备份')"
  printf "$(localize '  batch                 copies                    WeChat build  size\n' '  批次                  副本                      微信构建号    大小\n')"
  local stamp key names size version
  local -a targets
  for stamp in "${stamps[@]}"; do
    targets=(${(f)"$(backup_indexes_for_stamp "$stamp")"})
    names=""
    for key in "${targets[@]}"; do
      names+="WeChat${key} "
    done
    version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "${BACKUP_FOR[${targets[1]}:${stamp}]}/Contents/Info.plist" 2>/dev/null || printf '?')
    size=$(du -shc -- "$TRASH_DIR"/WeChat[0-9]-(backup|old)-${stamp}*.app(N) 2>/dev/null | tail -1 | awk '{print $1}')
    printf '  %-20s %-25s %-13s %s\n' "$stamp" "$names" "$version" "${size:-?}"
  done
  printf "\n$(localize 'Roll back every copy: --rollback    A specific batch: --rollback %s\n' '回退每个副本的最新备份：--rollback    指定批次：--rollback %s\n')" "${stamps[1]}"
}

stop_clone() {
  local index="$1"
  local pattern
  pattern=$(clone_pattern "$index")
  pgrep -f "$pattern" >/dev/null 2>&1 || return 0
  yellow "$(localize "Quitting WeChat ${index}..." "正在退出微信 ${index}…")"
  osascript -e "tell application id \"$(clone_bundle_id "$index")\" to quit" >/dev/null 2>&1 || true
  local attempt
  for attempt in {1..20}; do
    pgrep -f "$pattern" >/dev/null 2>&1 || return 0
    sleep 0.5
  done
  pgrep -f "$pattern" >/dev/null 2>&1 && return 1
  return 0
}

# Puts a backup app back at /Applications/WeChatN.app; the app it replaces is
# kept in Trash so the rollback itself can be undone.
restore_clone() {
  local index="$1" source_app="$2"
  local target="/Applications/WeChat${index}.app"

  if [[ ! -d "$source_app" ]]; then
    red "$(localize "Backup missing: $source_app" "备份不存在：$source_app")"
    return 1
  fi
  if ! stop_clone "$index"; then
    red "$(localize "WeChat ${index} is still running; quit it and retry." "微信 ${index} 仍在运行，请手动退出后重试。")"
    return 1
  fi

  if [[ -e "$target" ]]; then
    local replaced="$TRASH_DIR/WeChat${index}-replaced-$(date '+%Y%m%d-%H%M%S').app"
    mv "$target" "$replaced" || return 1
    yellow "$(localize "Replaced copy moved to Trash: $replaced" "被替换的副本已移到废纸篓：$replaced")"
  fi

  if ! mv "$source_app" "$target"; then
    red "$(localize "Could not restore $target" "无法恢复 $target")"
    return 1
  fi
  if [[ -x "$LSREGISTER" ]]; then
    "$LSREGISTER" -f "$target" >/dev/null 2>&1 || true
  fi
  return 0
}

undo_clone() {
  local index="$1"
  local target="/Applications/WeChat${index}.app"
  [[ -e "$target" ]] || return 0
  stop_clone "$index" || return 1
  local moved="$TRASH_DIR/WeChat${index}-new-$(date '+%Y%m%d-%H%M%S').app"
  mv "$target" "$moved" || return 1
  if [[ -x "$LSREGISTER" ]]; then
    "$LSREGISTER" -u "$target" >/dev/null 2>&1 || true
  fi
  green "$(localize "WeChat ${index} (created by this run) moved to Trash." "本次新建的微信 ${index} 已移到废纸篓。")"
  return 0
}

run_rollback() {
  local stamp="$1"
  index_backups

  if (( ${#BACKUP_FOR} == 0 )); then
    red "$(localize "No rollback copies in Trash." "废纸篓中没有可回退的副本备份。")"
    exit 1
  fi

  # Clone index -> backup to put back.
  typeset -A chosen=()
  local file scope index
  if [[ -z "$stamp" ]]; then
    # Newest backup per clone; a single rebuild run shares one stamp anyway.
    for file in "$TRASH_DIR"/WeChat[0-9]-(backup|old)-*.app(Nom); do
      parse_backup_name "$file" || continue
      (( ${+chosen[$REPLY_INDEX]} )) || chosen[$REPLY_INDEX]="$file"
    done
    scope="$(localize 'newest backup per copy' '每个副本最新的备份')"
  else
    local -a stamps=(${(f)"$(backup_stamps)"})
    if (( ${stamps[(I)$stamp]} == 0 )); then
      red "$(localize "Unknown batch: $stamp (see --list-backups)" "未知批次：$stamp（可用 --list-backups 查看）")"
      exit 1
    fi
    for index in ${(f)"$(backup_indexes_for_stamp "$stamp")"}; do
      chosen[$index]="${BACKUP_FOR[$index:$stamp]}"
    done
    scope="$(localize "batch $stamp" "批次 $stamp")"
  fi

  if (( ${#chosen} == 0 )); then
    red "$(localize "Nothing to restore." "没有可恢复的副本。")"
    exit 1
  fi

  blue "$(localize "Rolling back to $scope" "正在回退到$scope")"
  for index in ${(ok)chosen}; do
    printf "  %s -> %s\n" "${chosen[$index]:t}" "/Applications/WeChat${index}.app"
  done
  if ! confirm "$(localize 'Continue? [y/N] ' '继续？[y/N] ')"; then
    yellow "$(localize "Cancelled. Nothing was changed." "已取消，没有修改任何内容。")"
    exit 0
  fi

  local -a restored=()
  local -a failed=()
  for index in ${(ok)chosen}; do
    if restore_clone "$index" "${chosen[$index]}"; then
      restored+=("$index")
      green "$(localize "WeChat ${index} restored." "微信 ${index} 已回退。")"
    else
      failed+=("$index")
      red "$(localize "WeChat ${index} could not be restored." "微信 ${index} 回退失败。")"
    fi
  done

  (( ${#restored} > 0 )) || exit 1

  blue "$(localize 'Starting the restored copies...' '正在启动回退后的副本…')"
  for index in "${restored[@]}"; do
    open "/Applications/WeChat${index}.app" >/dev/null 2>&1 || true
  done
  sleep 8

  local -a dead=()
  for index in "${restored[@]}"; do
    pgrep -f "$(clone_pattern "$index")" >/dev/null 2>&1 || dead+=("$index")
  done
  if (( ${#dead} > 0 )); then
    yellow "$(localize "Restored but not running: WeChat${(j:,:)dead}" "已回退但未运行：WeChat${(j:,:)dead}")"
    pause_before_close
    exit 2
  fi
  if (( ${#failed} > 0 )); then
    yellow "$(localize "Rolled back: WeChat${(j:,:)restored}. Failed: WeChat${(j:,:)failed}" "已回退：WeChat${(j:,:)restored}。失败：WeChat${(j:,:)failed}")"
    pause_before_close
    exit 2
  fi

  green "$(localize "Rollback done: WeChat${(j:,:)restored} is running again." "回退完成：WeChat${(j:,:)restored} 已恢复运行。")"
  pause_before_close
}
# --- end rollback support ---------------------------------------------------

# Prints the icon style for a clone index, or returns 1 when the original
# WeChat icon should be kept.
icon_style_for_index() {
  local index="$1"
  local slot
  case "$ICON_MODE" in
    none)  return 1 ;;
    style) printf '%s' "$ICON_STYLE" ;;
    order) slot=$(( index - 1 ))
           if (( slot >= 1 && slot <= ${#ICON_ORDER[@]} )); then
             printf '%s' "${ICON_ORDER[$slot]}"
           else
             slot=$(( ((index - 2) % ${#ICON_STYLES[@]}) + 1 ))
             printf '%s' "${ICON_STYLES[$slot]}"
           fi ;;
    *)     slot=$(( ((index - 2) % ${#ICON_STYLES[@]}) + 1 ))
           printf '%s' "${ICON_STYLES[$slot]}" ;;
  esac
}

# Replaces the bundle icon before signing, so the new art is covered by the
# ad-hoc signature. CFBundleIconName is removed because it points at the
# AppIcon asset inside Assets.car, which would win over CFBundleIconFile.
apply_clone_icon() {
  local style="$1"
  local app="$2"
  local index="$3"
  local source_icon="$CUSTOM_ICON_DIR/wechat-${style}.icns"
  local plist="$app/Contents/Info.plist"
  local icon_name="WeChat${index}Icon"

  if [[ ! -f "$source_icon" ]]; then
    yellow "$(localize "Icon wechat-${style}.icns is missing; keeping the original icon." "缺少 wechat-${style}.icns，保留原图标。")"
    return 0
  fi

  ditto "$source_icon" "$app/Contents/Resources/${icon_name}.icns" || fail "$(localize "Could not copy the icon file." "复制图标文件失败。")"

  /usr/libexec/PlistBuddy -c "Delete :CFBundleIconName" "$plist" >/dev/null 2>&1 || true
  /usr/libexec/PlistBuddy -c "Delete :CFBundleIconFile" "$plist" >/dev/null 2>&1 || true
  /usr/libexec/PlistBuddy -c "Add :CFBundleIconFile string ${icon_name}" "$plist" || fail "$(localize "Could not set the bundle icon." "设置副本图标失败。")"

  if [[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIconFile' "$plist")" != "$icon_name" ]]; then
    fail "$(localize "Icon setting verification failed." "图标设置校验失败。")"
  fi
}

# One-liner runs have no local wechat_icons folder. Resolve it from the script
# directory first, then from the cache, and only then fetch the archive once.
resolve_icon_dir() {
  local candidate
  local -a found
  for candidate in "$CUSTOM_ICON_DIR" "$ICON_CACHE_DIR/wechat_icons"; do
    found=("$candidate"/wechat-*.icns(N))
    if (( ${#found} > 0 )); then
      CUSTOM_ICON_DIR="$candidate"
      return 0
    fi
  done
  return 1
}

download_icons() {
  command -v curl >/dev/null 2>&1 || return 1
  command -v tar >/dev/null 2>&1 || return 1

  local staging="$ICON_CACHE_DIR/.staging.$$"
  local -a extracted
  mkdir -p "$staging" || return 1

  if ! curl -fsSL --max-time 90 "$REPO_ICON_ARCHIVE" -o "$staging/archive.tar.gz"; then
    rm -rf -- "$staging"
    return 1
  fi

  if ! tar -xzf "$staging/archive.tar.gz" -C "$staging" 2>/dev/null; then
    rm -rf -- "$staging"
    return 1
  fi

  extracted=("$staging"/*/wechat_icons(N))
  if (( ${#extracted} == 0 )); then
    rm -rf -- "$staging"
    return 1
  fi

  mkdir -p "$ICON_CACHE_DIR" || { rm -rf -- "$staging"; return 1; }
  rm -rf -- "$ICON_CACHE_DIR/wechat_icons"
  if ! mv "${extracted[1]}" "$ICON_CACHE_DIR/wechat_icons"; then
    rm -rf -- "$staging"
    return 1
  fi

  rm -rf -- "$staging"
  CUSTOM_ICON_DIR="$ICON_CACHE_DIR/wechat_icons"
  return 0
}

trap cleanup EXIT INT TERM

# Rollback and listing never touch the installed app, so they run before the
# build preamble (which requires a writable /Applications and a valid WeChat).
if [[ "$MODE" == "list" ]]; then
  list_backups
  LIST_STATUS=$?
  pause_before_close
  exit $LIST_STATUS
fi
if [[ "$MODE" == "rollback" ]]; then
  run_rollback "$ROLLBACK_STAMP"
  exit 0
fi

printf '\033c'
blue "$(localize "WeChat Multi Launch" "微信多开 / WeChat Multi Launch")"
printf '%s\n' "----------------------------------------"
printf '%s\n' "$(localize "Create WeChat2.app, WeChat3.app and more from the installed WeChat.app." "从最新版 WeChat.app 创建 WeChat2.app、WeChat3.app 等多个副本。")"
printf '%s\n' "$(localize "Each copy uses its own Bundle ID, data directory and icon." "每个副本使用独立的 Bundle ID、数据目录和图标。")"
printf '%s\n\n' "$(localize "Existing app copies move to Trash only after replacements pass verification." "新副本通过验证后，已有应用副本才会移到废纸篓。")"

if (( EUID == 0 )); then
  fail "$(localize "Double-click this script; do not run it with sudo." "请直接双击运行，不要通过 sudo 启动此脚本。")"
fi

if [[ ! -d "$SOURCE_APP" ]]; then
  fail "$(localize "Cannot find $SOURCE_APP. Install the original WeChat app first." "没有找到 $SOURCE_APP，请先安装原版微信。")"
fi

if [[ ! -w /Applications ]]; then
  fail "$(localize "Your account cannot write to /Applications. Check its permissions in Finder." "当前账户不能写入 /Applications。请在 Finder 中确认你有应用程序目录的管理权限。")"
fi

if ! codesign --verify --deep --strict "$SOURCE_APP" >/dev/null 2>&1; then
  fail "$(localize "The original app failed signature verification. Reinstall or update it first." "原版微信的代码签名校验失败，请先重新安装或更新原版微信。")"
fi

SOURCE_VERSION=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$SOURCE_APP/Contents/Info.plist" 2>/dev/null || printf "$(localize 'unknown' '未知')")
printf "$(localize 'Installed WeChat version: %s\n' '检测到原版微信版本：%s\n')" "$SOURCE_VERSION"
printf "$(localize 'Total instances, including the original [2-9]: ' '请输入总开数，包含原版微信 [2-9]：')"
read -r TOTAL_INSTANCES

if [[ ! "$TOTAL_INSTANCES" =~ '^[2-9]$' ]]; then
  fail "$(localize "Enter one number from 2 through 9." "请输入 2 到 9 之间的一个数字。")"
fi

printf '\n'
if ! resolve_icon_dir; then
  printf "$(localize 'Fetching icon files from the repository...\n' '正在从仓库获取图标资源…\n')"
  if download_icons; then
    green "$(localize 'Icon files ready.' '图标资源已就绪。')"
  else
    yellow "$(localize 'Could not fetch the icon files; copies will keep the original icon.' '获取图标资源失败，副本将保留原图标。')"
  fi
fi

blue "$(localize 'Copy icons' '副本图标')"
printf '%s\n' "$(localize '  a. A different icon per copy (default)' '  a. 自动：每个副本使用不同图标（默认）')"
printf '%s\n' "$(localize '  n. Keep the original WeChat icon' '  n. 保持微信原图标')"
printf '%s\n' '  1. flat      2. classic   3. minimal   4. blue'
printf '%s\n' '  5. purple    6. dark      7. gradient'
printf "$(localize 'Choose an icon option [a/n/1-7]: ' '请选择图标方案 [a/n/1-7]：')"
read -r ICON_CHOICE

case "$ICON_CHOICE" in
  ''|a|A) ICON_MODE="rotate" ;;
  n|N|0) ICON_MODE="none" ;;
  o:*)
    # Custom per-copy order, e.g. o:3,1,2 (GUI drag-and-drop). Each number is a
    # style index 1-7 assigned to WeChat2, WeChat3, ... in sequence.
    ICON_MODE="order"
    ICON_ORDER=()
    ORDER_REST="${ICON_CHOICE#o:}"
    for ORDER_PART in ${(s:,:)ORDER_REST}; do
      if [[ "$ORDER_PART" =~ '^[1-7]$' ]]; then
        ICON_ORDER+=("${ICON_STYLES[$ORDER_PART]}")
      fi
    done
    (( ${#ICON_ORDER[@]} > 0 )) || ICON_MODE="rotate"
    ;;
  [1-7]) ICON_MODE="style"; ICON_STYLE="${ICON_STYLES[$ICON_CHOICE]}" ;;
  *)
    yellow "$(localize "Unrecognised choice; using a different icon per copy." "无法识别该选项，改为每个副本使用不同图标。")"
    ICON_MODE="rotate"
    ;;
esac

if [[ "$ICON_MODE" != "none" && ! -d "$CUSTOM_ICON_DIR" ]]; then
  yellow "$(localize "The wechat_icons folder is missing; keeping the original icon." "缺少 wechat_icons 文件夹，保留原图标。")"
  ICON_MODE="none"
fi

printf "$(localize '\nThe following copies will be created or rebuilt:\n' '\n将创建或重建以下副本：\n')"
for (( CLONE_INDEX = 2; CLONE_INDEX <= TOTAL_INSTANCES; CLONE_INDEX++ )); do
  printf '  /Applications/WeChat%s.app\n' "$CLONE_INDEX"
  printf '  %s/Library/Containers/com.tencent.xinWeChat%s\n' "$HOME" "$CLONE_INDEX"
  if ICON_PREVIEW=$(icon_style_for_index "$CLONE_INDEX"); then
    printf "$(localize '    icon: %s\n' '    图标：%s\n')" "$ICON_PREVIEW"
  fi
done
printf "$(localize '\nType y and press Return to start; anything else cancels: ' '\n输入 y 并按回车开始，输入其他内容取消：')"
read -r CONFIRMATION

if [[ "$CONFIRMATION" != "y" && "$CONFIRMATION" != "Y" ]]; then
  yellow "$(localize "Cancelled. Nothing was changed." "已取消，没有修改任何内容。")"
  pause_before_close
  exit 0
fi

RUN_STAMP=$(date '+%Y%m%d-%H%M%S')
for (( CLONE_INDEX = 2; CLONE_INDEX <= TOTAL_INSTANCES; CLONE_INDEX++ )); do
CLONE_APP="/Applications/WeChat${CLONE_INDEX}.app"
CLONE_BUNDLE_ID="com.tencent.xinWeChat${CLONE_INDEX}"
CLONE_DATA_DIR="$HOME/Library/Containers/com.tencent.xinWeChat${CLONE_INDEX}"
CLONE_PROCESS_PATTERN="^/Applications/WeChat${CLONE_INDEX}\\.app/Contents/MacOS/WeChat( |$)"
BACKUP_APP=""

printf '\n'
blue "$(localize "Building WeChat${CLONE_INDEX}.app" "正在构建 WeChat${CLONE_INDEX}.app")"
blue "$(localize "[1/7] Creating a temporary build directory..." "[1/7] 创建临时构建目录…")"
BUILD_DIR=$(mktemp -d /Applications/.wechat-multi-build.XXXXXX)
BUILD_APP="$BUILD_DIR/WeChat${CLONE_INDEX}.app"

blue "$(localize "[2/7] Copying the installed WeChat app (may take a few minutes)..." "[2/7] 复制最新版微信（约需数秒至数分钟）…")"
ditto "$SOURCE_APP" "$BUILD_APP" || fail "$(localize "Could not copy WeChat." "复制微信失败。")"

blue "$(localize "[3/7] Changing the copy's Bundle ID..." "[3/7] 修改副本 Bundle ID…")"
/usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $CLONE_BUNDLE_ID" "$BUILD_APP/Contents/Info.plist" || fail "$(localize "Could not change the Bundle ID." "修改 Bundle ID 失败。")"

ACTUAL_BUNDLE_ID=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$BUILD_APP/Contents/Info.plist")
if [[ "$ACTUAL_BUNDLE_ID" != "$CLONE_BUNDLE_ID" ]]; then
  fail "$(localize "Bundle ID verification failed." "Bundle ID 校验失败。")"
fi

ICON_APPLIED=""
if ICON_APPLIED=$(icon_style_for_index "$CLONE_INDEX"); then
  blue "$(localize "[4/7] Applying the ${ICON_APPLIED} icon..." "[4/7] 应用 ${ICON_APPLIED} 图标…")"
  apply_clone_icon "$ICON_APPLIED" "$BUILD_APP" "$CLONE_INDEX"
else
  blue "$(localize "[4/7] Keeping the original WeChat icon." "[4/7] 保留微信原图标…")"
fi

blue "$(localize "[5/7] Re-signing the copy and its nested components..." "[5/7] 重新签署副本及其内部组件…")"
# WeChat 4.1.x shipped real libraries under Contents/Resources while
# Contents/Frameworks held forwarding stubs, so copies needed the payloads
# moved into Frameworks before signing. WeChat 4.2.1's loader (libwxld.dylib)
# authenticates every image it loads against signed metadata (stmeta.data) and
# treats Frameworks/* as the authoritative stubs: replacing them makes the
# loader bail out and the copy quits silently right after launch. Apply the
# workaround only to the versions that actually need it.
RESOURCE_CODE=()
if [[ "$SOURCE_VERSION" == 4.1.* ]]; then
  RESOURCE_CODE=("$BUILD_APP"/Contents/Resources/*.framework(N) "$BUILD_APP"/Contents/Resources/*.dylib(N))
  for RESOURCE_ITEM in "${RESOURCE_CODE[@]}"; do
    FRAMEWORK_TARGET="$BUILD_APP/Contents/Frameworks/${RESOURCE_ITEM:t}"
    if [[ -e "$FRAMEWORK_TARGET" ]]; then
      ditto "$RESOURCE_ITEM" "$FRAMEWORK_TARGET" || fail "$(localize "Could not install the bundled runtime library." "无法复制应用自带的运行库。")"
    fi
    # Resources is not a standard nested-code location for codesign --deep.
    if ! codesign --force --deep --sign - "$RESOURCE_ITEM" >"$BUILD_DIR/resource-sign.log" 2>&1; then
      cat "$BUILD_DIR/resource-sign.log" >&2
      fail "$(localize "Could not sign a resource library." "资源目录中的运行库签名失败。")"
    fi
  done
fi
if ! codesign --force --deep --sign - "$BUILD_APP" >"$BUILD_DIR/codesign.log" 2>&1; then
  tail -40 "$BUILD_DIR/codesign.log" >&2
  fail "$(localize "Re-signing failed." "重新签名失败。")"
fi

blue "$(localize "[6/7] Verifying the new copy..." "[6/7] 严格验证新副本…")"
if ! codesign --verify --deep --strict --verbose=2 "$BUILD_APP" >"$BUILD_DIR/verify.log" 2>&1; then
  cat "$BUILD_DIR/verify.log" >&2
  fail "$(localize "Signature verification failed. The previous copy has not been replaced." "新副本签名验证失败。旧副本尚未被替换。")"
fi
if (( ${#RESOURCE_CODE[@]} > 0 )); then
  for RESOURCE_ITEM in "${RESOURCE_CODE[@]}"; do
    if ! codesign --verify --deep --strict "$RESOURCE_ITEM"; then
      fail "$(localize "Resource library verification failed." "资源目录中的运行库校验失败。")"
    fi
  done
fi

if pgrep -f "$CLONE_PROCESS_PATTERN" >/dev/null 2>&1; then
  yellow "$(localize "Asking WeChat ${CLONE_INDEX} to quit..." "正在退出微信 ${CLONE_INDEX}…")"
  osascript -e "tell application id \"$CLONE_BUNDLE_ID\" to quit" >/dev/null 2>&1 || true

  for _attempt in {1..20}; do
    if ! pgrep -f "$CLONE_PROCESS_PATTERN" >/dev/null 2>&1; then
      break
    fi
    sleep 0.5
  done

  if pgrep -f "$CLONE_PROCESS_PATTERN" >/dev/null 2>&1; then
    fail "$(localize "WeChat ${CLONE_INDEX} is still running. Quit it manually and run this script again." "微信 ${CLONE_INDEX} 仍在运行。请手动退出后重新运行脚本。")"
  fi
fi

if [[ -e "$CLONE_APP" ]]; then
  BACKUP_APP="$TRASH_DIR/WeChat${CLONE_INDEX}-backup-${RUN_STAMP}.app"

  if [[ -e "$BACKUP_APP" ]]; then
    BACKUP_APP="$TRASH_DIR/WeChat${CLONE_INDEX}-backup-${RUN_STAMP}-$$.app"
  fi

  mv "$CLONE_APP" "$BACKUP_APP" || fail "$(localize "Could not move the previous copy to Trash." "无法把旧副本移到废纸篓。")"
  BACKUP_BY_INDEX[$CLONE_INDEX]="$BACKUP_APP"
fi

if ! mv "$BUILD_APP" "$CLONE_APP"; then
  if [[ -n "$BACKUP_APP" && -d "$BACKUP_APP" && ! -e "$CLONE_APP" ]]; then
    if mv "$BACKUP_APP" "$CLONE_APP"; then
      BACKUP_APP=""
    fi
  fi
  fail "$(localize "Could not install the new copy; attempted to restore the previous copy." "无法安装新副本；已尝试恢复旧副本。")"
fi

# Same Bundle ID as the replaced copy, so drop the cached icon for this path.
if [[ -x "$LSREGISTER" ]]; then
  "$LSREGISTER" -f "$CLONE_APP" >/dev/null 2>&1 || true
fi

BUILT_CLONES+=("$CLONE_APP")
if [[ -n "$BACKUP_APP" ]]; then
  BACKUP_APPS+=("$BACKUP_APP")
fi
cleanup
BUILD_DIR=""
done

blue "$(localize "[7/7] Starting and checking all WeChat instances..." "[7/7] 启动并检查所有微信实例…")"
open "$SOURCE_APP" || fail "$(localize "Could not launch the original app." "原版微信启动失败。")"
for CLONE_APP in "${BUILT_CLONES[@]}"; do
  open "$CLONE_APP" || fail "$(localize "Could not launch ${CLONE_APP:t}. Previous copies remain in Trash." "${CLONE_APP:t} 启动失败，旧副本仍在废纸篓中。")"
done
sleep 15

ALL_RUNNING=1
if pgrep -f "$SOURCE_PROCESS_PATTERN" >/dev/null 2>&1; then
  SOURCE_RUNNING="$(localize "yes" "是")"
else
  SOURCE_RUNNING="$(localize "no" "否")"
  ALL_RUNNING=0
fi

printf "$(localize '\nOriginal WeChat running: %s\n' '\n原版微信运行：%s\n')" "$SOURCE_RUNNING"
for (( CLONE_INDEX = 2; CLONE_INDEX <= TOTAL_INSTANCES; CLONE_INDEX++ )); do
  CLONE_PROCESS_PATTERN="^/Applications/WeChat${CLONE_INDEX}\\.app/Contents/MacOS/WeChat( |$)"
  if pgrep -f "$CLONE_PROCESS_PATTERN" >/dev/null 2>&1; then
    CLONE_RUNNING="$(localize "yes" "是")"
  else
    CLONE_RUNNING="$(localize "no" "否")"
    ALL_RUNNING=0
  fi
  printf "$(localize 'WeChat %s running: %s\n' '微信 %s 运行：%s\n')" "$CLONE_INDEX" "$CLONE_RUNNING"
done

if (( ALL_RUNNING == 0 )); then
  yellow "$(localize "The copies were installed and verified, but not all requested instances are running." "副本均已安装并通过验证，但没有检测到所有请求的微信实例。")"
  yellow "$(localize "This usually means the updated WeChat no longer accepts re-signed copies." "这通常意味着更新后的微信不再接受重新签署的副本。")"

  ROLLBACK_INDEXES=(${(ok)BACKUP_BY_INDEX})
  if (( ${#ROLLBACK_INDEXES} == 0 && ${#BUILT_CLONES} == 0 )); then
    pause_before_close
    exit 2
  fi

  if confirm "$(localize 'Roll the copies back to the version from before this run? [y/N] ' '是否回退到本次重建前的副本？[y/N] ')"; then
    blue "$(localize 'Rolling back...' '正在回退…')"
    RESTORED=()
    for CLONE_INDEX in "${ROLLBACK_INDEXES[@]}"; do
      if restore_clone "$CLONE_INDEX" "${BACKUP_BY_INDEX[$CLONE_INDEX]}"; then
        RESTORED+=("$CLONE_INDEX")
        green "$(localize "WeChat ${CLONE_INDEX} restored." "微信 ${CLONE_INDEX} 已回退。")"
      else
        red "$(localize "WeChat ${CLONE_INDEX} could not be restored." "微信 ${CLONE_INDEX} 回退失败。")"
      fi
    done
    # Copies that did not exist before this run are removed again.
    for (( CLONE_INDEX = 2; CLONE_INDEX <= TOTAL_INSTANCES; CLONE_INDEX++ )); do
      if (( ! ${+BACKUP_BY_INDEX[$CLONE_INDEX]} )); then
        undo_clone "$CLONE_INDEX" || true
      fi
    done

    if (( ${#RESTORED} == 0 )); then
      yellow "$(localize "There was nothing older to restore; the copies from this run were removed." "本次没有更早的副本可回退，本次新建的副本已移除。")"
      pause_before_close
      exit 2
    fi

    if (( ${#RESTORED} > 0 )); then
      blue "$(localize 'Starting the restored copies...' '正在启动回退后的副本…')"
      for CLONE_INDEX in "${RESTORED[@]}"; do
        open "/Applications/WeChat${CLONE_INDEX}.app" >/dev/null 2>&1 || true
      done
      sleep 8
      ROLLBACK_OK=1
      for CLONE_INDEX in "${RESTORED[@]}"; do
        pgrep -f "$(clone_pattern "$CLONE_INDEX")" >/dev/null 2>&1 || ROLLBACK_OK=0
      done
      if (( ROLLBACK_OK == 1 )); then
        green "$(localize "Rolled back: WeChat${(j:,:)RESTORED} is running again." "回退完成：WeChat${(j:,:)RESTORED} 已恢复运行。")"
        pause_before_close
        exit 0
      fi
      yellow "$(localize "Rolled back, but WeChat${(j:,:)RESTORED} still does not start." "已回退，但 WeChat${(j:,:)RESTORED} 仍未能启动。")"
      pause_before_close
      exit 2
    fi
  fi

  for BACKUP_APP in "${BACKUP_APPS[@]}"; do
    yellow "$(localize "Previous copy backup: $BACKUP_APP" "旧副本备份：$BACKUP_APP")"
  done
  printf '%s\n' "$(localize "Roll back later with: WeChat-Multi-Launch.command --rollback" "之后可执行 WeChat-Multi-Launch.command --rollback 回退。")"
  pause_before_close
  exit 2
fi

green "$(localize "Done: all ${TOTAL_INSTANCES} WeChat instances are running." "完成：${TOTAL_INSTANCES} 个微信实例均已运行。")"
if (( ${#BACKUP_APPS[@]} > 0 )); then
  for BACKUP_APP in "${BACKUP_APPS[@]}"; do
    printf "$(localize 'Previous copy moved to Trash: %s\n' '旧副本已移到废纸篓：%s\n')" "$BACKUP_APP"
  done
  printf '%s\n' "$(localize "Delete the backup manually after checking your second account and chat history." "确认第二个账号和聊天记录正常后，可以手动删除它。")"
fi

printf '%s\n' "$(localize "If macOS asks for notification, camera or microphone access, grant access as needed." "如果系统询问通知、相机或麦克风权限，请按需要重新授权。")"
printf '%s\n' "$(localize "If a later WeChat update breaks the copies, roll back with: WeChat-Multi-Launch.command --rollback" "以后微信更新导致副本无法启动时，可用 WeChat-Multi-Launch.command --rollback 回退到本次的副本。")"

printf '\n'
blue "$(localize "Icons" "图标")"
if [[ "$ICON_MODE" == "none" ]]; then
  printf '%s\n' "$(localize "Copies keep the original WeChat icon." "副本保留了微信原图标。")"
else
  for (( CLONE_INDEX = 2; CLONE_INDEX <= TOTAL_INSTANCES; CLONE_INDEX++ )); do
    if ICON_APPLIED=$(icon_style_for_index "$CLONE_INDEX"); then
      printf "$(localize 'WeChat%s.app icon: %s\n' 'WeChat%s.app 图标：%s\n')" "$CLONE_INDEX" "$ICON_APPLIED"
    fi
  done
fi
printf "$(localize 'Icon folder: %s\n' '图标文件夹：%s\n')" "$CUSTOM_ICON_DIR"
printf '%s\n' "$(localize "Change one copy later: right-click WeChatN.app in Applications, choose Get Info, then drag any icon from the folder onto the small icon at the top left." "之后单独换图标：在“应用程序”中右键点击 WeChatN.app，选择“显示简介”，把文件夹中的任意图标拖到窗口左上角的小图标上。")"
printf '%s\n' "$(localize "If Finder or the Dock still shows an old icon, run: killall Dock" "如果访达或程序坞仍显示旧图标，可在终端执行：killall Dock")"
pause_before_close
