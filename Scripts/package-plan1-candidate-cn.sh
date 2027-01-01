#!/bin/zsh
# 面向主人的中文打包入口：自动归档已有同名旧候选包，输出中文结果与日志。
# 实际校验、ZIP 生成与元数据写入仍由 Scripts/package-plan1-candidate.sh 完成。
set -euo pipefail
ROOT="${0:A:h:h}"
cd "$ROOT"
APP="${1:-}"
OUT_DIR="${2:-$ROOT/dist/Keyline-package}"
[[ "$OUT_DIR" == /* ]] || OUT_DIR="$ROOT/$OUT_DIR"
/bin/mkdir -p "$OUT_DIR"
STAMP="$(/bin/date +%Y%m%d-%H%M%S)"
LOG="$OUT_DIR/package-${STAMP}.log"
suffix=1
while [[ -e "$LOG" ]]; do
  LOG="$OUT_DIR/package-${STAMP}-${suffix}.log"
  suffix=$((suffix + 1))
done
: > "$LOG"
ZIP_NAME="Keyline.zip"
ZIP="$OUT_DIR/$ZIP_NAME"

ARCHIVED_ZIP=""
ARCHIVED_INFO=""
print_result() { print -r -- "$*" >> "$LOG"; }
restore_archived_candidate() {
  if [[ -n "$ARCHIVED_ZIP" && -e "$ARCHIVED_ZIP" && ! -e "$ZIP" ]]; then
    /bin/mv -n "$ARCHIVED_ZIP" "$ZIP" || true
  fi
  if [[ -n "$ARCHIVED_INFO" && -e "$ARCHIVED_INFO" && ! -e "$OUT_DIR/candidate-release.txt" ]]; then
    /bin/mv -n "$ARCHIVED_INFO" "$OUT_DIR/candidate-release.txt" || true
  fi
}
fail() {
  local reason="$1"
  restore_archived_candidate
  print -r -- "打包失败：$reason" >&2
  print -r -- "日志：$LOG" >&2
  print_result "打包失败：$reason"
  exit 1
}
translate_reason() {
  case "$1" in
    "pass an absolute signed .app path") print -r -- "请传入已签名的 .app 绝对路径" ;;
    "bundle verification failed") print -r -- "候选包校验未通过" ;;
    "codesign verification failed") print -r -- "签名校验未通过" ;;
    "invalid Info.plist") print -r -- "Info.plist 无效" ;;
    "invalid daemon plist") print -r -- "LaunchDaemon plist 无效" ;;
    "unexpected CFBundleShortVersionString:"*) print -r -- "版本号不符合候选规格" ;;
    "unexpected CFBundleVersion:"*) print -r -- "构建号不符合候选规格" ;;
    "unexpected CFBundleIdentifier:"*) print -r -- "应用标识不符合候选规格" ;;
    "zip creation failed") print -r -- "创建 ZIP 失败" ;;
    "zip integrity check failed") print -r -- "ZIP 完整性校验失败" ;;
    "archive contains forbidden entry pattern:"*) print -r -- "ZIP 包含禁止的文件" ;;
    "zip extraction check failed") print -r -- "ZIP 展开校验失败" ;;
    "zip contents differ from signed app") print -r -- "ZIP 内容与签名 App 不一致" ;;
    "unpacked bundle verification failed") print -r -- "解包后的应用校验失败" ;;
    "final zip move failed") print -r -- "ZIP 写入目标位置失败" ;;
    *) print -r -- "打包校验未通过" ;;
  esac
}

[[ "$APP" == /* && -d "$APP/Contents" && "$APP" == *.app ]] || fail "请传入已签名的 .app 绝对路径"
INFO_PLIST="$APP/Contents/Info.plist"
DAEMON_PLIST="$APP/Contents/Library/LaunchDaemons/local.keyline.mac.hid-helper.plist"
[[ -f "$INFO_PLIST" ]] || fail "Info.plist 无效"
if ! /usr/bin/plutil -lint "$INFO_PLIST" >>"$LOG" 2>&1; then
  fail "Info.plist 无效"
fi
[[ -f "$DAEMON_PLIST" ]] || fail "LaunchDaemon plist 无效"
if ! /usr/bin/plutil -lint "$DAEMON_PLIST" >>"$LOG" 2>&1; then
  fail "LaunchDaemon plist 无效"
fi
short_version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$INFO_PLIST" 2>>"$LOG")" || fail "版本号不符合候选规格"
build_version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$INFO_PLIST" 2>>"$LOG")" || fail "构建号不符合候选规格"
bundle_id="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$INFO_PLIST" 2>>"$LOG")" || fail "应用标识不符合候选规格"
expected_short="$(/usr/bin/tr -d '[:space:]' < "$ROOT/VERSION" 2>/dev/null || true)"
expected_build="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$ROOT/Packaging/Info.plist" 2>/dev/null || true)"
[[ -n "$expected_short" && "$short_version" == "$expected_short" ]] || fail "版本号不符合候选规格"
[[ -n "$expected_build" && "$build_version" == "$expected_build" ]] || fail "构建号不符合候选规格"
[[ "$bundle_id" == "local.keyline.mac" ]] || fail "应用标识不符合候选规格"

if [[ -e "$ZIP" ]]; then
  archive="$OUT_DIR/Keyline-${STAMP}.zip"
  suffix=1
  while [[ -e "$archive" ]]; do
    archive="$OUT_DIR/Keyline-${STAMP}-${suffix}.zip"
    suffix=$((suffix + 1))
  done
  /bin/mv -n "$ZIP" "$archive" || fail "无法归档旧候选包"
  ARCHIVED_ZIP="$archive"
  if [[ -f "$OUT_DIR/candidate-release.txt" ]]; then
    old_info="$OUT_DIR/candidate-release-${STAMP}.txt"
    suffix=1
    while [[ -e "$old_info" ]]; do
      old_info="$OUT_DIR/candidate-release-${STAMP}-${suffix}.txt"
      suffix=$((suffix + 1))
    done
    /bin/mv -n "$OUT_DIR/candidate-release.txt" "$old_info" || true
    ARCHIVED_INFO="$old_info"
  fi
  print_result "旧候选包已归档：$archive"
fi

set +e
/bin/zsh "$ROOT/Scripts/package-plan1-candidate.sh" "$APP" "$OUT_DIR" >>"$LOG" 2>&1
package_rc=$?
set -e
if (( package_rc != 0 )); then
  raw="$(/usr/bin/sed -n 's/^Candidate packaging rejected: //p' "$LOG" | /usr/bin/tail -1)"
  fail "$(translate_reason "$raw")"
fi
[[ -f "$ZIP" ]] || fail "未找到生成的 ZIP"
sha="$(/usr/bin/shasum -a 256 "$ZIP" | /usr/bin/awk '{print $1}')" || fail "无法计算 SHA-256"
if [[ -n "$ARCHIVED_ZIP" ]]; then
  print -r -- "旧候选包已归档：$ARCHIVED_ZIP"
fi
print -r -- "打包成功"
print -r -- "ZIP：$ZIP"
print -r -- "SHA-256：$sha"
print_result "打包成功"
print_result "ZIP：$ZIP"
print_result "SHA-256：$sha"
