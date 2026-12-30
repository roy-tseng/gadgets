#!/usr/bin/env bash
# =============================================================================
#  wsl2-setup.sh
#  WSL2 Ubuntu：版本升級（22.04 → 24.04）、GPU 加速（D3D12）、
#  Windows 版 herdr-app + WSL 整合、嘸蝦米輸入法（fcitx5，備案）、
#  升級後修復與檢查
#
#  用法：
#    ./wsl2-setup.sh <指令> [選項]
#
#  指令（建議依序執行）：
#    preflight     環境檢查（WSL、網路、sudo、版本）
#    preupgrade    升級前準備：更新系統、記錄 PHP 擴充與套件清單、Prompt=lts
#    upgrade       執行 do-release-upgrade（互動式，完成後需 wsl --shutdown）
#    postupgrade   升級後修復：DNS、第三方來源、nginx、PHP 比對
#    gpu           啟用 OpenGL GPU 加速（GALLIUM_DRIVER=d3d12）
#    herdr         改用 Windows 版 herdr-app + WSL 整合（建議做法）：
#                  檢查 herdr-core / hc、找 herdr-app.exe、關閉 WSL 版、列出設定步驟
#    ime           （備案）安裝 fcitx5 + 嘸蝦米、中文字型、herdr-app X11 alias
#                  只有 Linux GUI 程式需要打中文時才需要
#    cleanup       檢查並清除升級後殘留的舊套件（autoremove）
#    check         全面檢查，輸出 PASS / WARN / FAIL 報告
#    all-post      依序執行 postupgrade → gpu → herdr → cleanup → check
#                  （加 --with-ime 會在 herdr 之後多執行 ime）
#
#  選項：
#    -y, --yes     不詢問，直接執行需要確認的動作
#    --fix         check / postupgrade 時，自動修正可修正的問題
#                  （例如移除 nginx 壞掉的 symlink）
#    --with-ime    all-post 時一併執行 ime
#    -h, --help    顯示說明
#
#  紀錄：
#    每次執行會建立 ~/wsl2-setup-logs/<時間>/
#      NN-<步驟>.log   每個步驟的完整輸出
#      errors.log      所有失敗的指令與錯誤碼
#      summary.log     各步驟結果摘要
#    升級前記錄的資料放在 ~/.wsl2-setup/
# =============================================================================

set -o pipefail
set -u

# ---------- 全域設定 ---------------------------------------------------------
SCRIPT_NAME="$(basename "$0")"
TS="$(date +%Y%m%d-%H%M%S)"
LOG_DIR="${HOME}/wsl2-setup-logs/${TS}"
STATE_DIR="${HOME}/.wsl2-setup"
ERR_LOG="${LOG_DIR}/errors.log"
SUMMARY_LOG="${LOG_DIR}/summary.log"
BASHRC="${HOME}/.bashrc"

ASSUME_YES=0
AUTO_FIX=0
WITH_IME=0
STEP_NO=0
CUR_STEP_LOG="/dev/null"

# check 指令的計數
N_PASS=0; N_WARN=0; N_FAIL=0

# 第三方 PPA（升級後若升級前存在就重新加入）
PPAS=("ondrej/php" "deadsnakes/ppa" "dotnet/backports")

# ---------- 輸出工具 ---------------------------------------------------------
if [ -t 1 ]; then
  C_RED=$'\e[31m'; C_GRN=$'\e[32m'; C_YLW=$'\e[33m'; C_BLU=$'\e[34m'; C_DIM=$'\e[2m'; C_RST=$'\e[0m'
else
  C_RED=""; C_GRN=""; C_YLW=""; C_BLU=""; C_DIM=""; C_RST=""
fi

log()   { printf '%s\n' "$*" | tee -a "$CUR_STEP_LOG"; }
info()  { printf '%s[INFO]%s %s\n' "$C_BLU" "$C_RST" "$*" | tee -a "$CUR_STEP_LOG"; }
ok()    { printf '%s[ OK ]%s %s\n' "$C_GRN" "$C_RST" "$*" | tee -a "$CUR_STEP_LOG"; }
warn()  { printf '%s[WARN]%s %s\n' "$C_YLW" "$C_RST" "$*" | tee -a "$CUR_STEP_LOG"; }
err()   { printf '%s[FAIL]%s %s\n' "$C_RED" "$C_RST" "$*" | tee -a "$CUR_STEP_LOG"; }

# 把錯誤寫進 errors.log
record_error() {
  # $1=步驟 $2=說明 $3=結束碼
  printf '[%s] step=%s rc=%s :: %s\n' "$(date '+%F %T')" "$1" "$3" "$2" >> "$ERR_LOG"
}

# 執行一個指令並記錄；失敗時寫入 errors.log，回傳原本的結束碼
#   run "說明" 指令 參數...
run() {
  local desc="$1"; shift
  printf '%s$ %s%s\n' "$C_DIM" "$*" "$C_RST" | tee -a "$CUR_STEP_LOG"
  "$@" >>"$CUR_STEP_LOG" 2>&1
  local rc=$?
  if [ $rc -eq 0 ]; then
    ok "$desc"
  else
    err "$desc（結束碼 $rc，詳見 $CUR_STEP_LOG）"
    record_error "${CUR_STEP_NAME:-?}" "$desc :: $*" "$rc"
  fi
  return $rc
}

# 跟 run 一樣，但輸出也顯示在畫面上（互動式或需要看進度的指令）
run_visible() {
  local desc="$1"; shift
  printf '%s$ %s%s\n' "$C_DIM" "$*" "$C_RST" | tee -a "$CUR_STEP_LOG"
  "$@" 2>&1 | tee -a "$CUR_STEP_LOG"
  local rc=${PIPESTATUS[0]}
  if [ $rc -eq 0 ]; then ok "$desc"; else
    err "$desc（結束碼 $rc）"; record_error "${CUR_STEP_NAME:-?}" "$desc :: $*" "$rc"
  fi
  return $rc
}

confirm() {
  [ "$ASSUME_YES" -eq 1 ] && return 0
  local ans
  read -r -p "$1 [y/N] " ans
  [[ "$ans" =~ ^[Yy]$ ]]
}

# 執行一個步驟：建立獨立 log、記錄結果
run_step() {
  local name="$1" fn="$2"
  STEP_NO=$((STEP_NO + 1))
  CUR_STEP_NAME="$name"
  CUR_STEP_LOG="$(printf '%s/%02d-%s.log' "$LOG_DIR" "$STEP_NO" "$name")"
  : > "$CUR_STEP_LOG"
  printf '\n%s========== [%02d] %s ==========%s\n' "$C_BLU" "$STEP_NO" "$name" "$C_RST" | tee -a "$CUR_STEP_LOG"
  "$fn"
  local rc=$?
  if [ $rc -eq 0 ]; then
    printf '%-14s OK\n' "$name" >> "$SUMMARY_LOG"
  else
    printf '%-14s FAILED (rc=%s) -> %s\n' "$name" "$rc" "$CUR_STEP_LOG" >> "$SUMMARY_LOG"
  fi
  CUR_STEP_LOG="/dev/null"
  return $rc
}

# 在 ~/.bashrc 裡寫入（或更新）一個有標記的區塊，寫入前先備份
write_bashrc_block() {
  local name="$1" content="$2"
  local begin="# >>> wsl2-setup:${name} >>>"
  local end="# <<< wsl2-setup:${name} <<<"
  cp "$BASHRC" "${BASHRC}.bak.${TS}" 2>/dev/null || true
  # 移除舊區塊
  if grep -qF "$begin" "$BASHRC" 2>/dev/null; then
    sed -i "\|${begin}|,\|${end}|d" "$BASHRC"
  fi
  # 確保檔案結尾有換行，避免接到上一行（這次就踩過這個坑）
  [ -s "$BASHRC" ] && [ "$(tail -c1 "$BASHRC" | wc -l)" -eq 0 ] && echo >> "$BASHRC"
  { echo "$begin"; echo "$content"; echo "$end"; } >> "$BASHRC"
  ok "已更新 ~/.bashrc 區塊 [${name}]（備份：${BASHRC}.bak.${TS}）"
}

ubuntu_release()  { . /etc/os-release && echo "${VERSION_ID:-unknown}"; }
ubuntu_codename() { . /etc/os-release && echo "${VERSION_CODENAME:-unknown}"; }

# ---------- check 用的工具 ---------------------------------------------------
c_pass() { N_PASS=$((N_PASS+1)); ok   "$*"; }
c_warn() { N_WARN=$((N_WARN+1)); warn "$*"; }
c_fail() { N_FAIL=$((N_FAIL+1)); err  "$*"; record_error "check" "$*" 1; }

# =============================================================================
#  步驟：preflight
# =============================================================================
step_preflight() {
  local rc=0
  if grep -qi microsoft /proc/version; then ok "執行環境是 WSL"; else err "不是 WSL 環境"; rc=1; fi
  if [ -e /dev/dxg ]; then ok "/dev/dxg 存在（Windows GPU 已接到 WSL）"; else warn "/dev/dxg 不存在：GPU 加速無法使用，請更新 Windows 顯示卡驅動並執行 wsl --update"; fi
  info "Ubuntu 版本：$(ubuntu_release) ($(ubuntu_codename))"
  info "預設 shell：${SHELL}"
  if [ "$(id -u)" -eq 0 ]; then err "請用一般使用者執行（腳本內部會用 sudo）"; rc=1; fi
  run "取得 sudo 權限" sudo -v || rc=1
  if ping -c1 -W3 8.8.8.8 >/dev/null 2>&1; then ok "網路連線正常"; else err "無法連到 8.8.8.8"; rc=1; fi
  if getent hosts archive.ubuntu.com >/dev/null; then ok "DNS 解析正常"; else err "DNS 解析失敗（參考 postupgrade 的 DNS 修復）"; rc=1; fi
  info "DISPLAY=${DISPLAY:-<空>}  WAYLAND_DISPLAY=${WAYLAND_DISPLAY:-<空>}"
  return $rc
}

# =============================================================================
#  步驟：preupgrade
# =============================================================================
step_preupgrade() {
  local rc=0
  mkdir -p "$STATE_DIR"

  cat <<'EOF' | tee -a "$CUR_STEP_LOG"
------------------------------------------------------------------
 升級前請先在 Windows PowerShell 備份整個 WSL（強烈建議）：
   wsl -l -v
   wsl --shutdown
   wsl --export Ubuntu D:\backup\ubuntu-2204.tar
 還原方式：
   wsl --import Ubuntu-restore D:\wsl\Ubuntu-restore D:\backup\ubuntu-2204.tar
------------------------------------------------------------------
EOF
  confirm "已經完成備份了嗎？" || { warn "使用者尚未備份，停止"; return 1; }

  run "apt update" sudo apt-get update || rc=1
  run_visible "apt full-upgrade" sudo DEBIAN_FRONTEND=noninteractive apt-get -y full-upgrade || rc=1

  # 記錄升級前狀態
  if command -v php >/dev/null; then
    php -v  > "$STATE_DIR/php-version-before.txt" 2>&1
    php -m  > "$STATE_DIR/php-modules-before.txt" 2>&1
    ok "已記錄 PHP 版本與擴充 → $STATE_DIR/php-modules-before.txt"
  else
    info "沒有安裝 PHP，略過"
  fi
  apt-mark showmanual > "$STATE_DIR/apt-manual-before.txt"
  ls /etc/apt/sources.list.d/ > "$STATE_DIR/apt-sources-before.txt"
  cp "$BASHRC" "$STATE_DIR/bashrc-before.txt" 2>/dev/null || true
  ok "已記錄手動安裝套件、APT 來源、.bashrc → $STATE_DIR/"

  # Prompt=lts
  local f=/etc/update-manager/release-upgrades
  if [ -f "$f" ]; then
    if grep -q '^Prompt=lts' "$f"; then ok "Prompt 已經是 lts"
    else run "設定 Prompt=lts（原本：$(grep '^Prompt' "$f")）" sudo sed -i 's/^Prompt=.*/Prompt=lts/' "$f" || rc=1; fi
  else
    run "安裝 update-manager-core" sudo apt-get install -y update-manager-core || rc=1
  fi
  return $rc
}

# =============================================================================
#  步驟：upgrade（互動式）
# =============================================================================
step_upgrade() {
  cat <<'EOF' | tee -a "$CUR_STEP_LOG"
------------------------------------------------------------------
 do-release-upgrade 互動提示建議：
   - Third party sources disabled        → Enter（升級後由 postupgrade 加回）
   - Continue [yN] Details [d]           → 先按 d 檢查 Remove 清單，再按 y
   - Restart services without asking?    → Yes（開發機）
   - 設定檔是否覆蓋（nginx/redis/php）   → N（保留目前版本）
   - Remove obsolete packages?           → N（之後用 cleanup 處理）
   - Exit all other instances of WSL     → 先關掉其他 WSL 視窗、herdr-app，再 Enter
 完成後請在 PowerShell 執行：wsl --shutdown，重開後執行：
   ./wsl2-setup.sh all-post
------------------------------------------------------------------
EOF
  confirm "開始執行 do-release-upgrade？" || { warn "已取消"; return 1; }
  # 互動式程式不能把 stdout 導進檔案，用 script 指令錄下整個過程
  if command -v script >/dev/null; then
    script -q -e -c "sudo do-release-upgrade" "${LOG_DIR}/do-release-upgrade.typescript"
  else
    sudo do-release-upgrade
  fi
  local rc=$?
  [ $rc -ne 0 ] && record_error upgrade "do-release-upgrade" "$rc"
  info "現在版本：$(ubuntu_release) ($(ubuntu_codename))"
  return $rc
}

# =============================================================================
#  步驟：postupgrade
# =============================================================================
fix_dns() {
  local target; target="$(readlink -f /etc/resolv.conf 2>/dev/null || true)"
  if getent hosts archive.ubuntu.com >/dev/null; then
    ok "DNS 正常（/etc/resolv.conf → ${target:-一般檔案}）"; return 0
  fi
  warn "DNS 解析失敗，/etc/resolv.conf → ${target}"
  grep -n -i generateResolvConf /etc/wsl.conf 2>/dev/null | tee -a "$CUR_STEP_LOG"
  run "移除 /etc/resolv.conf" sudo rm -f /etc/resolv.conf
  run "停用 systemd-resolved（避免再次被改回 stub）" sudo systemctl disable --now systemd-resolved || true
  if [ -s /mnt/wsl/resolv.conf ]; then
    run "改用 WSL 產生的 /mnt/wsl/resolv.conf" sudo ln -sf /mnt/wsl/resolv.conf /etc/resolv.conf
  else
    run "暫時寫入 nameserver 8.8.8.8（wsl --shutdown 後 WSL 會重新產生）" \
      sudo sh -c 'echo "nameserver 8.8.8.8" > /etc/resolv.conf'
  fi
  if getent hosts archive.ubuntu.com >/dev/null; then ok "DNS 已修復"; return 0
  else err "DNS 仍然失敗"; return 1; fi
}

fix_sources() {
  local rc=0 codename; codename="$(ubuntu_codename)"
  local d=/etc/apt/sources.list.d bk="$STATE_DIR/apt-distUpgrade-${TS}"

  # 1) PPA：升級前存在的就重新加入（add-apt-repository 會用目前的 codename）
  for ppa in "${PPAS[@]}"; do
    local key="${ppa%%/*}-ubuntu-${ppa##*/}"          # 例如 ondrej-ubuntu-php
    local was=0
    grep -q "^${key}" "$STATE_DIR/apt-sources-before.txt" 2>/dev/null && was=1
    ls "$d"/"${key}"-* >/dev/null 2>&1 && was=1
    [ $was -eq 0 ] && continue
    if ls "$d"/"${key}-${codename}".* >/dev/null 2>&1; then
      ok "PPA ${ppa} 已是 ${codename}"
    else
      run "重新加入 PPA ${ppa}" sudo add-apt-repository -y "ppa:${ppa}" || rc=1
    fi
  done

  # 2) 舊的 jammy PPA 設定與 .distUpgrade 備份檔移到 STATE_DIR
  mkdir -p "$bk"
  for f in "$d"/*-jammy.sources "$d"/*-jammy.list; do
    [ -e "$f" ] || continue
    [ "$codename" = "jammy" ] && break
    run "移走舊的 jammy 來源 $(basename "$f")" sudo mv "$f" "$bk/" || rc=1
  done

  # 3) 手動加的來源（nginx.org、GitHub CLI 等）：從 .distUpgrade 還原
  for f in "$d"/*.distUpgrade; do
    [ -e "$f" ] || continue
    local base; base="$(basename "$f" .distUpgrade)"
    case "$base" in
      *-ubuntu-*-jammy.list) run "PPA 備份檔 $base 已由 add-apt-repository 取代，移走" sudo mv "$f" "$bk/" ;;
      *)
        if [ -e "$d/$base" ]; then
          info "$base 已存在，移走備份檔"; sudo mv "$f" "$bk/"
        else
          run "還原 $base（jammy → ${codename}）" \
            sudo sh -c "sed 's/\bjammy\b/${codename}/g' '$f' > '$d/$base'" || rc=1
          sudo mv "$f" "$bk/"
        fi ;;
    esac
  done

  run "apt update" sudo apt-get update || rc=1
  if grep -q -E "^(W|E):" "$CUR_STEP_LOG"; then
    warn "apt update 有警告或錯誤，請查看 $CUR_STEP_LOG"
  fi
  run_visible "apt upgrade（讓 PHP 等套件換成 ${codename} 版本）" sudo apt-get -y upgrade || rc=1
  run "完成未設定完的套件 (dpkg --configure -a)" sudo dpkg --configure -a || rc=1
  return $rc
}

check_php_modules() {
  command -v php >/dev/null || { info "沒有 PHP，略過"; return 0; }
  php -v 2>&1 | head -1 | tee -a "$CUR_STEP_LOG"
  php -m > "$STATE_DIR/php-modules-after.txt" 2>&1
  if [ -f "$STATE_DIR/php-modules-before.txt" ]; then
    if diff -q "$STATE_DIR/php-modules-before.txt" "$STATE_DIR/php-modules-after.txt" >/dev/null; then
      ok "PHP 擴充與升級前一致"
    else
      warn "PHP 擴充有差異（< 升級前 / > 升級後）："
      diff "$STATE_DIR/php-modules-before.txt" "$STATE_DIR/php-modules-after.txt" | tee -a "$CUR_STEP_LOG"
      info "補裝範例：sudo apt install php8.4-<名稱>"
      return 1
    fi
  fi
}

fix_nginx() {
  command -v nginx >/dev/null || { info "沒有 nginx，略過"; return 0; }
  local broken; broken="$(find /etc/nginx/sites-enabled -xtype l 2>/dev/null)"
  if [ -n "$broken" ]; then
    warn "發現壞掉的 symlink（目標檔案不存在）："; echo "$broken" | tee -a "$CUR_STEP_LOG"
    if [ "$AUTO_FIX" -eq 1 ] || confirm "要把它們移到 $STATE_DIR/nginx-broken-links/ 嗎？"; then
      mkdir -p "$STATE_DIR/nginx-broken-links"
      while read -r l; do run "移走 $l" sudo mv "$l" "$STATE_DIR/nginx-broken-links/"; done <<< "$broken"
    fi
  fi
  if run "nginx -t" sudo nginx -t; then
    run "啟動 / 重新載入 nginx" sudo systemctl restart nginx
  else
    sudo nginx -t 2>&1 | tee -a "$CUR_STEP_LOG"; return 1
  fi
}

step_postupgrade() {
  local rc=0
  info "目前版本：$(ubuntu_release) ($(ubuntu_codename))"
  fix_dns            || rc=1
  fix_sources        || rc=1
  check_php_modules  || rc=1
  fix_nginx          || rc=1
  return $rc
}

# =============================================================================
#  步驟：gpu
# =============================================================================
step_gpu() {
  local rc=0
  [ -e /dev/dxg ] || { err "/dev/dxg 不存在，無法啟用 GPU。請更新 Windows 顯示卡驅動並在 PowerShell 執行 wsl --update"; return 1; }
  for f in /usr/lib/wsl/lib/*d3d12* /usr/lib/wsl/lib/*dxcore*; do [ -e "$f" ] && log "  $f"; done
  run "安裝 mesa-utils、vulkan-tools" sudo apt-get install -y mesa-utils vulkan-tools || rc=1
  [ -n "${DISPLAY:-}" ] || { err "DISPLAY 是空的，WSLg 沒有啟動？"; return 1; }

  info "mesa 版本：$(dpkg-query -W -f='${Version}' libgl1-mesa-dri 2>/dev/null)"
  local out; out="$(GALLIUM_DRIVER=d3d12 glxinfo -B 2>&1)"
  echo "$out" >> "$CUR_STEP_LOG"
  if grep -q "Accelerated: yes" <<< "$out"; then
    ok "D3D12 可用：$(echo "$out" | grep 'renderer string' | sed 's/.*string: //')"
    write_bashrc_block gpu 'export GALLIUM_DRIVER=d3d12'
  else
    err "強制 GALLIUM_DRIVER=d3d12 失敗 —— mesa 太舊或沒有編入 d3d12 驅動（Ubuntu 22.04 就是這種情況，需升級到 24.04）"
    echo "$out" | grep -E "error|Error|renderer" | head -5 | tee -a "$CUR_STEP_LOG"
    record_error gpu "d3d12 not available" 1
    rc=1
  fi

  # Vulkan（herdr-app / GPUI 使用）
  if compgen -G "/usr/share/vulkan/icd.d/dzn*" >/dev/null; then
    ok "有 Dozen（dzn）Vulkan 驅動"
  else
    warn "沒有 Dozen（dzn）Vulkan 驅動：Vulkan 程式（herdr-app）會用 llvmpipe（CPU）繪圖，這是 Ubuntu mesa 的限制"
  fi
  vulkaninfo --summary 2>/dev/null | grep -E "deviceName|driverName" | tee -a "$CUR_STEP_LOG"
  return $rc
}

# =============================================================================
#  步驟：herdr（Windows 版 herdr-app + WSL 整合）
# =============================================================================
find_win_herdr_app() {
  local p
  p="$(command -v herdr-app.exe 2>/dev/null)" && { echo "$p"; return 0; }
  for p in /mnt/c/Users/*/AppData/Local/Programs/herdr-app/herdr-app.exe; do
    [ -e "$p" ] && { echo "$p"; return 0; }
  done
  return 1
}

step_herdr() {
  local rc=0 core win
  # 1) WSL 裡的 Linux 版 herdr-core
  core="$(command -v herdr-core 2>/dev/null || true)"
  [ -z "$core" ] && [ -x "$HOME/.local/bin/herdr-core" ] && core="$HOME/.local/bin/herdr-core"
  if [ -n "$core" ] && grep -q ELF <<< "$(file -L "$core" 2>/dev/null)"; then
    ok "Linux 版 herdr-core：$core（$("$core" --version 2>/dev/null | head -1)）"
  else
    warn "WSL 裡找不到 Linux 版 herdr-core。Windows 版 App 的 Setup 會提示在 WSL 裡安裝（Windows 版 herdr-core 不能當 WSL 核心）"
  fi
  if command -v hc >/dev/null; then
    info "hc ls："; hc ls 2>&1 | tee -a "$CUR_STEP_LOG"
  fi

  # 2) Windows 版 herdr-app
  if win="$(find_win_herdr_app)"; then
    ok "找到 Windows 版 herdr-app：$win"
    info "版本：$("$win" --version 2>/dev/null | tr -d '\r' | head -1)"
  else
    warn "找不到 Windows 版 herdr-app.exe。請在 PowerShell 安裝：irm https://releases.herdr.dev/app/install.ps1 | iex"
    rc=1
  fi

  # 3) 關閉 WSL 版 herdr-app（終端機留在 herdr-core 裡）
  if pgrep -x herdr-app >/dev/null; then
    if confirm "要關閉 WSL 版 herdr-app 嗎？（終端機與 agent 不會中斷）"; then
      run "關閉 WSL 版 herdr-app" pkill -x herdr-app
    fi
  else
    ok "WSL 版 herdr-app 沒有在執行"
  fi

  cat <<'MSG' | tee -a "$CUR_STEP_LOG"
------------------------------------------------------------------
 在 Windows 版 herdr-app 設定 WSL 整合：
   1. 從開始選單開啟 herdr-app
   2. Settings → Machines → This computer → 選 WSL → Ubuntu
   3. 按 Restart（或執行 app.restart）才會生效
 在 App 裡開終端機確認：
   uname -r   → 含 microsoft-standard-WSL2
   pwd        → /home/<使用者>/...
   hc ls      → 看得到原本的工作階段
 然後用 Windows 嘸蝦米直接打中文（不需要 fcitx5）
 官方說明：herdr-app --skill | Select-String -Pattern "wsl" -Context 2,5
------------------------------------------------------------------
MSG
  return $rc
}

# =============================================================================
#  步驟：ime（fcitx5 + 嘸蝦米）
# =============================================================================
install_boshiamy_manual() {
  info "套件庫沒有 fcitx5-table-boshiamy，改從 fcitx5-table-extra 原始碼手動建置"
  local tmp; tmp="$(mktemp -d)"
  run "安裝 libime-bin、wget" sudo apt-get install -y libime-bin wget || return 1
  run "下載 boshiamy.txt" wget -q -O "$tmp/boshiamy.txt" \
    https://raw.githubusercontent.com/fcitx/fcitx5-table-extra/master/tables/boshiamy.txt || return 1
  run "下載 boshiamy.conf.in" wget -q -O "$tmp/boshiamy.conf.in" \
    https://raw.githubusercontent.com/fcitx/fcitx5-table-extra/master/tables/boshiamy.conf.in || return 1
  run "轉換字碼表 (libime_tabledict)" libime_tabledict "$tmp/boshiamy.txt" "$tmp/boshiamy.main.dict" || return 1
  run "安裝字碼表" sudo install -Dm644 "$tmp/boshiamy.main.dict" /usr/share/fcitx5/table/boshiamy.main.dict || return 1
  run "安裝輸入法設定" sudo install -Dm644 "$tmp/boshiamy.conf.in" /usr/share/fcitx5/inputmethod/boshiamy.conf || return 1
  rm -rf "$tmp"
}

# 寫入 fcitx5 profile：鍵盤(us) + 嘸蝦米
write_fcitx_profile() {
  local p="${HOME}/.config/fcitx5/profile"
  if grep -q "Name=boshiamy" "$p" 2>/dev/null; then ok "fcitx5 profile 已包含嘸蝦米"; return 0; fi
  # fcitx5 結束時會覆寫 profile，所以先停掉
  pkill -x fcitx5 2>/dev/null; sleep 1
  mkdir -p "$(dirname "$p")"
  [ -f "$p" ] && cp "$p" "${p}.bak.${TS}"
  cat > "$p" <<'EOF'
[Groups/0]
Name=Default
Default Layout=us
DefaultIM=boshiamy

[Groups/0/Items/0]
Name=keyboard-us
Layout=

[Groups/0/Items/1]
Name=boshiamy
Layout=

[GroupOrder]
0=Default
EOF
  ok "已寫入 fcitx5 profile（keyboard-us + boshiamy）"
}

step_ime() {
  local rc=0
  run "安裝 fcitx5、中文字型、游標主題" sudo apt-get install -y \
    fcitx5 fcitx5-chinese-addons fcitx5-table fcitx5-frontend-gtk3 fcitx5-config-qt \
    fonts-noto-cjk fontconfig adwaita-icon-theme dbus-x11 || rc=1

  if apt-cache show fcitx5-table-boshiamy >/dev/null 2>&1; then
    run "安裝 fcitx5-table-boshiamy" sudo apt-get install -y fcitx5-table-boshiamy || rc=1
  else
    install_boshiamy_manual || rc=1
  fi
  run "更新字型快取" fc-cache -f || true
  info "中文字型：$(fc-match 'sans-serif:lang=zh-tw')"

  # DBus session bus
  if [ -S "/run/user/$(id -u)/bus" ]; then ok "DBus session bus 存在"
  else warn "/run/user/$(id -u)/bus 不存在：請確認 /etc/wsl.conf 有 [boot] systemd=true"; fi

  write_fcitx_profile

  write_bashrc_block ime "$(cat <<'EOF'
# fcitx5 輸入法（WSLg 只走 X11：WSLg 的 Weston 不接受第三方輸入法，Wayland 模組會讓 fcitx5 自行結束）
export GTK_IM_MODULE=fcitx
export QT_IM_MODULE=fcitx
export XMODIFIERS=@im=fcitx
if [ -z "${DBUS_SESSION_BUS_ADDRESS:-}" ] && [ -S "/run/user/$(id -u)/bus" ]; then
  export DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$(id -u)/bus"
fi
if ! pgrep -x fcitx5 >/dev/null; then
  fcitx5 --disable=wayland,waylandim -d >/dev/null 2>&1
fi
# herdr-app 改用 X11（XWayland）開啟，才能接上 fcitx5
alias herdr-app='WAYLAND_DISPLAY= command herdr-app'
EOF
)"

  # 立即在背景啟動 fcitx5
  export XMODIFIERS=@im=fcitx GTK_IM_MODULE=fcitx QT_IM_MODULE=fcitx
  fcitx5 --disable=wayland,waylandim --replace -d >>"$CUR_STEP_LOG" 2>&1
  sleep 2
  if pgrep -x fcitx5 >/dev/null; then ok "fcitx5 執行中（PID $(pgrep -x fcitx5)）"
  else err "fcitx5 沒有留下來，看 log：fcitx5 --disable=wayland,waylandim --replace --verbose='*=5'"; rc=1; fi

  cat <<'EOF' | tee -a "$CUR_STEP_LOG"
------------------------------------------------------------------
 接下來：
   1. 開一個新的 WSL 終端機（讓 .bashrc 生效）
   2. pkill herdr-app; herdr-app &      （alias 會用 X11 模式開啟）
   3. Windows 輸入法切成「英數」
   4. 在 herdr-app 裡按 Ctrl+Space 切到嘸蝦米
      若 Ctrl+Space 被 Windows 吃掉：fcitx5-remote -s boshiamy
      或到 fcitx5-configtool → Global Options 改觸發鍵
------------------------------------------------------------------
EOF
  return $rc
}

# =============================================================================
#  步驟：cleanup
# =============================================================================
step_cleanup() {
  local list
  list="$(LANG=C apt-get -s autoremove 2>/dev/null | awk '/^Remv /{print $2}')"
  if [ -z "$list" ]; then ok "沒有可清除的套件"; return 0; fi
  info "可清除的套件："; echo "$list" | tee -a "$CUR_STEP_LOG"
  local danger; danger="$(echo "$list" | grep -E '^(php|nginx|fcitx5|redis|mysql|dotnet|docker|python3\.[0-9]+$)' || true)"
  if [ -n "$danger" ]; then
    warn "清單中有可能仍在使用的套件，請人工確認後再執行 sudo apt autoremove："
    echo "$danger" | tee -a "$CUR_STEP_LOG"; return 1
  fi
  if command -v php >/dev/null; then
    local gd; gd="$(php -r 'echo ini_get("extension_dir");' 2>/dev/null)/gd.so"
    if [ -f "$gd" ]; then
      info "PHP GD 連結的圖片函式庫："; ldd "$gd" | grep -E "avif|tiff|dav1d|webp" | tee -a "$CUR_STEP_LOG"
    fi
  fi
  confirm "執行 sudo apt autoremove？" || { warn "已略過"; return 0; }
  run "apt autoremove" sudo apt-get -y autoremove
}

# =============================================================================
#  步驟：check（全面檢查）
# =============================================================================
step_check() {
  N_PASS=0; N_WARN=0; N_FAIL=0
  local codename; codename="$(ubuntu_codename)"

  log "--- 系統 ---"
  grep -qi microsoft /proc/version && c_pass "WSL 核心：$(uname -r)" || c_fail "不是 WSL"
  case "$(ubuntu_release)" in
    24.04*|24.10*|25.*|26.*) c_pass "Ubuntu $(ubuntu_release) ($codename)" ;;
    *) c_warn "Ubuntu $(ubuntu_release)：仍是舊版（GPU d3d12 與嘸蝦米官方套件需 24.04）" ;;
  esac
  grep -q "systemd=true" /etc/wsl.conf 2>/dev/null && c_pass "/etc/wsl.conf：systemd=true" || c_warn "/etc/wsl.conf 沒有 systemd=true"

  log "--- 網路 / APT ---"
  getent hosts archive.ubuntu.com >/dev/null && c_pass "DNS 正常（resolv.conf → $(readlink -f /etc/resolv.conf)）" \
    || c_fail "DNS 失敗：執行 ./$SCRIPT_NAME postupgrade"
  local left; left="$(ls /etc/apt/sources.list.d/*.distUpgrade 2>/dev/null)"
  [ -z "$left" ] && c_pass "沒有殘留的 .distUpgrade 來源" || c_warn "仍有 .distUpgrade：$left"
  local jam; jam="$(ls /etc/apt/sources.list.d/*jammy* 2>/dev/null)"
  if [ "$codename" != jammy ] && [ -n "$jam" ]; then c_warn "仍有 jammy 來源：$jam"; fi
  [ -z "$(dpkg -C 2>/dev/null)" ] && c_pass "dpkg 沒有未完成的套件" || c_fail "dpkg -C 有未完成的套件：sudo dpkg --configure -a"

  log "--- PHP / nginx ---"
  if command -v php >/dev/null; then
    c_pass "$(php -v | head -1)"
    if [ -f "$STATE_DIR/php-modules-before.txt" ]; then
      diff -q "$STATE_DIR/php-modules-before.txt" <(php -m 2>&1) >/dev/null \
        && c_pass "PHP 擴充與升級前一致" || c_warn "PHP 擴充與升級前不同（diff 兩個檔案確認）"
    fi
  fi
  if command -v nginx >/dev/null; then
    local broken; broken="$(find /etc/nginx/sites-enabled -xtype l 2>/dev/null)"
    if [ -n "$broken" ]; then
      c_fail "nginx 壞掉的 symlink：$broken"
      [ "$AUTO_FIX" -eq 1 ] && fix_nginx
    fi
    sudo nginx -t >/dev/null 2>&1 && c_pass "nginx -t 通過" || c_fail "nginx -t 失敗：sudo nginx -t"
    systemctl is-active --quiet nginx && c_pass "nginx 執行中" || c_warn "nginx 沒有在執行"
  fi

  log "--- GPU ---"
  [ -e /dev/dxg ] && c_pass "/dev/dxg 存在" || c_fail "/dev/dxg 不存在"
  ls /usr/lib/wsl/lib/libd3d12.so >/dev/null 2>&1 && c_pass "WSL D3D12 函式庫存在" || c_fail "找不到 /usr/lib/wsl/lib/libd3d12.so"
  local g; g="$(bash -ic 'echo $GALLIUM_DRIVER' 2>/dev/null | tail -1)"
  [ "$g" = "d3d12" ] && c_pass "新 shell 裡 GALLIUM_DRIVER=d3d12" || c_warn "新 shell 裡 GALLIUM_DRIVER 不是 d3d12（執行 ./$SCRIPT_NAME gpu）"
  if command -v glxinfo >/dev/null && [ -n "${DISPLAY:-}" ]; then
    local r; r="$(GALLIUM_DRIVER=d3d12 glxinfo -B 2>/dev/null)"
    grep -q "Accelerated: yes" <<< "$r" \
      && c_pass "OpenGL：$(echo "$r" | grep 'renderer string' | sed 's/.*string: //')" \
      || c_fail "OpenGL 沒有 GPU 加速（llvmpipe）"
  else
    c_warn "沒有 glxinfo 或 DISPLAY，略過 OpenGL 檢查"
  fi
  if command -v vulkaninfo >/dev/null; then
    local v; v="$(vulkaninfo --summary 2>/dev/null | awk -F'= ' '/driverName/{print $2; exit}')"
    case "$v" in
      *llvmpipe*|"") c_warn "Vulkan：${v:-無} → herdr-app 用 CPU 繪圖（Ubuntu mesa 沒有 Dozen，屬已知限制）" ;;
      *) c_pass "Vulkan：$v" ;;
    esac
  fi

  log "--- 輸入法（fcitx5，備案；只用 Windows 版 herdr-app 可忽略）---"
  pgrep -x fcitx5 >/dev/null && c_pass "fcitx5 執行中：$(pgrep -a fcitx5 | head -1)" || c_fail "fcitx5 沒有執行"
  grep -q "disable=wayland" <<< "$(pgrep -a fcitx5 2>/dev/null)" && c_pass "fcitx5 已停用 Wayland 模組" \
    || c_warn "fcitx5 不是用 --disable=wayland,waylandim 啟動（WSLg 上可能自行結束）"
  local xm; xm="$(bash -ic 'echo $XMODIFIERS' 2>/dev/null | tail -1)"
  [ "$xm" = "@im=fcitx" ] && c_pass "新 shell 裡 XMODIFIERS=@im=fcitx" || c_fail "新 shell 裡 XMODIFIERS=${xm:-空}"
  [ -f /usr/share/fcitx5/table/boshiamy.main.dict ] && c_pass "嘸蝦米字碼表存在" || c_fail "找不到 boshiamy.main.dict"
  grep -q "Name=boshiamy" "$HOME/.config/fcitx5/profile" 2>/dev/null && c_pass "fcitx5 profile 已加入嘸蝦米" \
    || c_warn "profile 沒有嘸蝦米（fcitx5-configtool 加入，或 ./$SCRIPT_NAME ime）"
  command -v fcitx5-remote >/dev/null && info "目前輸入法：$(fcitx5-remote -n 2>/dev/null)"
  local fm; fm="$(fc-match 'sans-serif:lang=zh-tw' 2>/dev/null)"
  grep -qi "CJK\|Hei\|Ming\|Kai" <<< "$fm" && c_pass "中文字型：$fm" || c_fail "中文字型缺少（候選字會變方框）：$fm"
  [ -S "/run/user/$(id -u)/bus" ] && c_pass "DBus session bus 存在" || c_warn "DBus session bus 不存在"
  bash -ic 'alias herdr-app' >/dev/null 2>&1 && c_pass "herdr-app alias（X11 模式）已設定" || c_warn "沒有 herdr-app alias"

  log "--- herdr-app（Windows 版 + WSL 整合）---"
  if [ -x "$HOME/.local/bin/herdr-core" ] || command -v herdr-core >/dev/null; then
    c_pass "WSL 裡有 Linux 版 herdr-core"
  else
    c_warn "WSL 裡沒有 herdr-core（Windows 版 App 的 Setup 可安裝）"
  fi
  local w; if w="$(find_win_herdr_app)"; then c_pass "Windows 版 herdr-app：$w"
  else c_warn "找不到 Windows 版 herdr-app.exe"; fi
  if pgrep -x herdr-app >/dev/null; then c_warn "WSL 版 herdr-app 仍在執行（建議只用 Windows 版）"; fi

  log ""
  log "結果：${C_GRN}PASS ${N_PASS}${C_RST} / ${C_YLW}WARN ${N_WARN}${C_RST} / ${C_RED}FAIL ${N_FAIL}${C_RST}"
  [ "$N_FAIL" -eq 0 ]
}

# =============================================================================
#  主程式
# =============================================================================
usage() { awk 'NR>1 && /^#/ { sub(/^# ?/, ""); print; next } NR>1 { exit }' "$0"; }

main() {
  local cmd="${1:-}"; shift || true
  while [ $# -gt 0 ]; do
    case "$1" in
      -y|--yes) ASSUME_YES=1 ;;
      --fix)    AUTO_FIX=1 ;;
      --with-ime) WITH_IME=1 ;;
      -h|--help) usage; exit 0 ;;
      *) echo "未知選項：$1"; usage; exit 2 ;;
    esac
    shift
  done
  [ -z "$cmd" ] || [ "$cmd" = "-h" ] || [ "$cmd" = "--help" ] && { usage; exit 0; }

  mkdir -p "$LOG_DIR" "$STATE_DIR"
  : > "$ERR_LOG"; : > "$SUMMARY_LOG"
  echo "log 目錄：$LOG_DIR"

  local rc=0
  case "$cmd" in
    preflight)   run_step preflight   step_preflight   || rc=1 ;;
    preupgrade)  run_step preflight   step_preflight   && run_step preupgrade step_preupgrade || rc=1 ;;
    upgrade)     run_step upgrade     step_upgrade     || rc=1 ;;
    postupgrade) run_step postupgrade step_postupgrade || rc=1 ;;
    gpu)         run_step gpu         step_gpu         || rc=1 ;;
    herdr)       run_step herdr       step_herdr       || rc=1 ;;
    ime)         run_step ime         step_ime         || rc=1 ;;
    cleanup)     run_step cleanup     step_cleanup     || rc=1 ;;
    check)       run_step check       step_check       || rc=1 ;;
    all-post)
      run_step postupgrade step_postupgrade || rc=1
      run_step gpu         step_gpu         || rc=1
      run_step herdr       step_herdr       || rc=1
      if [ "$WITH_IME" -eq 1 ]; then run_step ime step_ime || rc=1; fi
      run_step cleanup     step_cleanup     || rc=1
      run_step check       step_check       || rc=1 ;;
    *) echo "未知指令：$cmd"; usage; exit 2 ;;
  esac

  echo
  echo "========== 摘要 =========="
  cat "$SUMMARY_LOG"
  if [ -s "$ERR_LOG" ]; then
    echo "${C_RED}有錯誤，詳見：$ERR_LOG${C_RST}"
    cat "$ERR_LOG"
  else
    echo "${C_GRN}沒有錯誤紀錄${C_RST}"
  fi
  echo "完整 log：$LOG_DIR"
  return $rc
}

main "$@"
