#!/bin/zsh
# 面向主人的中文构建入口：阶段提示、详细日志与明确的成功/失败/取消结果。
# 实际构建、签名、校验和 keychain 搜索列表恢复仍由 Scripts/build-keyline-app.sh
# 完成。本脚本只在终端交互执行 security unlock-keychain（不接收、不保存、
# 不通过参数/环境/stdin/日志传递密码），退出/中断时总会重新锁定专用 keychain。
set -euo pipefail
ROOT="${0:A:h:h}"
cd "$ROOT"
APP="${KEYLINE_OUTPUT_APP:-$ROOT/dist/Keyline Development.app}"
LOG_DIR="${KEYLINE_BUILD_LOG_DIR:-$ROOT/.build/logs}"
[[ "$LOG_DIR" == /* ]] || LOG_DIR="$ROOT/$LOG_DIR"
/bin/mkdir -p "$LOG_DIR"
STAMP="$(/bin/date +%Y%m%d-%H%M%S)"
LOG="$LOG_DIR/build-${STAMP}.log"
suffix=1
while [[ -e "$LOG" ]]; do
  LOG="$LOG_DIR/build-${STAMP}-${suffix}.log"
  suffix=$((suffix + 1))
done
: > "$LOG"

KEYCHAIN=""
print_result() { print -r -- "$*" >> "$LOG"; }
fail() {
  local reason="$1"
  print -r -- "构建失败：$reason" >&2
  print -r -- "日志：$LOG" >&2
  print_result "构建失败：$reason"
  exit 1
}
cancel() {
  print -r -- "已取消，未生成新版本"
  print -r -- "日志：$LOG" >&2
  print_result "已取消，未生成新版本"
  exit 130
}
cleanup() {
  local rc=$?
  trap - EXIT INT TERM
  if [[ -n "$KEYCHAIN" && -e "$KEYCHAIN" ]]; then
    /usr/bin/security lock-keychain "$KEYCHAIN" >>"$LOG" 2>&1 || true
  fi
  exit "$rc"
}
trap cleanup EXIT
trap 'cancel' INT
trap 'cancel' TERM

[[ "$APP" == /* && "${APP:e}" == app ]] || fail "输出必须是绝对 .app 路径"

print -r -- "[1/4] 解锁专用钥匙串"
print_result "[1/4] 解锁专用钥匙串"
SIGNING_DIR="${KEYLINE_SIGNING_DIR:-$HOME/Library/Application Support/Keyline/LocalSigning}"
DEFAULT_KEYCHAIN_DB="$SIGNING_DIR/KeylineLocalSigning.keychain-db"
DEFAULT_KEYCHAIN_LEGACY="$SIGNING_DIR/KeylineLocalSigning.keychain"
if [[ -n "${KEYLINE_SIGNING_KEYCHAIN:-}" ]]; then
  KEYCHAIN="$KEYLINE_SIGNING_KEYCHAIN"
elif [[ -f "$DEFAULT_KEYCHAIN_DB" && -f "$DEFAULT_KEYCHAIN_LEGACY" ]]; then
  KEYCHAIN="$DEFAULT_KEYCHAIN_DB"
  print_result "WARNING: both $DEFAULT_KEYCHAIN_DB and $DEFAULT_KEYCHAIN_LEGACY exist; using $KEYCHAIN."
elif [[ -f "$DEFAULT_KEYCHAIN_DB" ]]; then
  KEYCHAIN="$DEFAULT_KEYCHAIN_DB"
elif [[ -f "$DEFAULT_KEYCHAIN_LEGACY" ]]; then
  KEYCHAIN="$DEFAULT_KEYCHAIN_LEGACY"
else
  KEYCHAIN="$DEFAULT_KEYCHAIN_DB"
fi
[[ -f "$KEYCHAIN" ]] || fail "缺少专用钥匙串，请先运行 zsh Scripts/keyline-local-signing.sh create"
# 不依赖钥匙串信息查询判断锁定状态（锁定时该查询仍会成功返回）。
# 总是交互解锁一次；即使已解锁，security unlock-keychain 也会提示输入密码，
# 这是可接受的：每次构建由主人交互输入一次密码。
# 交互解锁提示必须留在当前终端，不能被日志重定向吞掉。
if ! /usr/bin/security unlock-keychain "$KEYCHAIN"; then
  print_result "keychain unlock was cancelled or failed"
  cancel
fi

print -r -- "[2/4] 构建并签名"
print_result "[2/4] 构建并签名"
set +e
KEYLINE_OUTPUT_APP="$APP" /bin/zsh "$ROOT/Scripts/build-keyline-app.sh" >>"$LOG" 2>&1
build_rc=$?
set -e
if (( build_rc != 0 )); then
  if (( build_rc == 130 || build_rc == 143 )) \
      || /usr/bin/grep -Eiq '(user cancel(l)?ed|errSecUserCanceled|AuthorizationCanceled|authorization cancel(l)?ed|-128|\(-128\))' "$LOG"; then
    cancel
  fi
  fail "构建并签名未通过"
fi

print -r -- "[3/4] 校验签名与版本"
print_result "[3/4] 校验签名与版本"
[[ -d "$APP/Contents" ]] || fail "签名与版本校验未通过"
if ! /usr/bin/codesign --verify --deep --strict "$APP" >>"$LOG" 2>&1; then
  fail "签名与版本校验未通过"
fi
if ! /usr/bin/plutil -lint "$APP/Contents/Info.plist" >>"$LOG" 2>&1; then
  fail "签名与版本校验未通过"
fi

print -r -- "[4/4] 构建成功"
print -r -- "新版本：$APP"
print_result "[4/4] 构建成功"
print_result "新版本：$APP"
