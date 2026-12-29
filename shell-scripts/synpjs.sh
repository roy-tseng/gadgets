#!/usr/bin/env bash
# ==============================================================================
# GitHub Repositories 同步工具 (支援併行加速、Bash 3.2+、Bash 4+ 與 macOS zsh)
# ==============================================================================
#
# 【前置需求】
#   1. 安裝 GitHub CLI (gh) 並完成登入：
#      - macOS (Homebrew):
#          brew install gh
#      - Ubuntu / Debian / WSL:
#          sudo apt update && sudo apt install gh
#      - Windows (PowerShell / winget):
#          winget install --id GitHub.cli
#      - 登入授權（需具備 repo 與 read:org 權限）：
#          gh auth login
#
#   （不需要另外安裝 jq，JSON 由 gh 內建的 --jq 處理）
#
# 【使用方式】
#   1. 給予執行權限：
#      chmod +x synpjs.sh
#
#   2. 模式 A：指定專案同步（支援併行）
#      ./synpjs.sh ./org_repos/MyOrg/pos ./org_repos/MyOrg/scm-*
#      或是由腳本目錄的 repos.txt 自動載入路徑後併行同步。
#
#   3. 模式 B：組織批量同步（支援併行）
#      ./synpjs.sh
#
#   4. 模式 C：列出最近 N 天內有更新 (push) 的儲存庫（預設 3 天）
#      涵蓋自己擁有、協作者身分，以及所屬組織的 public / private 儲存庫
#      ./synpjs.sh -u            # 最近 3 天
#      ./synpjs.sh -u 7          # 最近 7 天
#      ./synpjs.sh --updated=14  # 最近 14 天
#      加上 sw 會將對應的本機專案切換至最近推送的分支並更新：
#      ./synpjs.sh -u sw         # 最近 3 天，並切換分支
#      ./synpjs.sh -u 7 sw       # 最近 7 天，並切換分支
#
#   5. 顯示說明：
#      ./synpjs.sh -h
#
#   6. 以軟連結在任何目錄執行（設定檔仍讀取腳本真正所在的目錄）：
#      ln -s "$(pwd)/synpjs.sh" ~/.local/bin/synpjs
#
# ==============================================================================

set -eu

# ==============================================================================
# 設定區
# ==============================================================================
# 腳本真正所在的目錄（逐層追完軟連結；macOS 的 readlink 沒有 -f，所以自行處理）
SCRIPT_SOURCE="${BASH_SOURCE[0]}"
while [ -L "$SCRIPT_SOURCE" ]; do
    LINK_DIR=$(cd -P "$(dirname "$SCRIPT_SOURCE")" && pwd)
    SCRIPT_SOURCE=$(readlink "$SCRIPT_SOURCE")
    case "$SCRIPT_SOURCE" in
        /*) ;;
        *) SCRIPT_SOURCE="$LINK_DIR/$SCRIPT_SOURCE" ;;
    esac
done
SCRIPT_DIR=$(cd -P "$(dirname "$SCRIPT_SOURCE")" && pwd)

MAX_JOBS=6
REPOS_FILE="$SCRIPT_DIR/repos.txt"
ORGS_FILE="$SCRIPT_DIR/orgs.txt"
DEFAULT_ROOT_DIR="${DEFAULT_ROOT_DIR:-$HOME/projects/orgs}"

# 用於跨子行程彙整 Summary 的臨時檔
SUMMARY_LOG=$(mktemp /tmp/synpjs_summary.XXXXXX)
trap 'rm -f "$SUMMARY_LOG"' EXIT

# ==============================================================================
# 輔助函式：併行工作節流控制器
# ==============================================================================
wait_for_job_slot() {
    while [ "$(jobs -p | wc -l)" -ge "$MAX_JOBS" ]; do
        sleep 0.2
    done
}

# ==============================================================================
# 輔助函式：自外部檔案讀取非空白且非註解的項目
# ==============================================================================
read_valid_lines() {
    local file_path="$1"

    if [ -f "$file_path" ]; then
        while IFS= read -r line || [ -n "$line" ]; do
            line=$(echo "$line" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')
            if [ -n "$line" ] && [[ ! "$line" =~ ^# ]]; then
                echo "$line"
            fi
        done < "$file_path"
    fi
}

# ==============================================================================
# 輔助函式：取得目錄的完整絕對路徑 (Full Path)
# ==============================================================================
get_full_path() {
    local target_dir="$1"
    if [ -d "$target_dir" ]; then
        (cd "$target_dir" && pwd -P)
    else
        echo "$target_dir"
    fi
}

# ==============================================================================
# 輔助函式：記錄結果至 Summary 檔案
# ==============================================================================
record_summary() {
    local org="$1"
    local repo="$2"
    local path="$3"

    local branch="-"
    local full_path
    full_path=$(get_full_path "$path")

    if [ -d "$path/.git" ]; then
        branch=$(git -C "$path" branch --show-current 2>/dev/null || echo "DETACHED")
        [ -z "$branch" ] && branch="DETACHED"
    fi

    # 寫入格式：Org|Repo|Branch|FullPath
    echo "${org}|${repo}|${branch}|${full_path}" >> "$SUMMARY_LOG"
}

# ==============================================================================
# 輔助函式：同步單一專案 (Pull)
# ==============================================================================
sync_single_repo() {
    local target_path="$1"
    local org="-"
    local repo_name

    repo_name=$(basename "$target_path")

    # 目錄不存在或為空目錄時，依路徑結構 <組織>/<repo> 以 SSH 自動 clone
    if [ ! -d "$target_path" ] || [ -z "$(ls -A "$target_path" 2>/dev/null)" ]; then
        local parent_dir clone_org clone_url clone_err
        parent_dir=$(dirname "$target_path")
        clone_org=$(basename "$parent_dir")
        clone_url="git@github.com:${clone_org}/${repo_name}.git"

        echo "--> [CLONE] 目錄不存在或為空，下載 ${clone_org}/${repo_name} 至 $target_path..."
        mkdir -p "$parent_dir"
        if clone_err=$(git clone "$clone_url" "$target_path" 2>&1); then
            echo "✅ [完成] ${clone_org}/${repo_name} 下載完成。"
            record_summary "$clone_org" "$repo_name" "$target_path"
            return 0
        fi

        echo "❌ [失敗] ${clone_org}/${repo_name} clone 失敗（請確認路徑格式為 <組織>/<repo>，且具備存取權限）"
        # 優先顯示 ERROR: / fatal: 開頭的訊息，沒有的話顯示最後一行
        local reason
        reason=$(echo "$clone_err" | grep -E '^(ERROR|fatal):' | head -n 1)
        [ -z "$reason" ] && reason=$(echo "$clone_err" | grep -v '^Cloning into' | grep . | tail -n 1)
        echo "          $reason"
        return 1
    fi

    if [ ! -d "$target_path/.git" ]; then
        echo "⚠️  [跳過] 目錄不是有效的 Git 儲存庫: $target_path"
        return 0
    fi

    # 嘗試從 Git remote URL 解析組織名稱
    local remote_url
    remote_url=$(git -C "$target_path" remote get-url origin 2>/dev/null || true)
    if [[ "$remote_url" =~ [:|/]([^/]+)/[^/]+(\.git)?$ ]]; then
        org="${BASH_REMATCH[1]}"
    fi

    echo "--> [PULL] 更新專案: $target_path..."
    if ! git -C "$target_path" pull --ff-only >/dev/null 2>&1; then
        echo "⚠️  [警告] $target_path pull 失敗（可能存在分支分歧或未提交改動），略過。"
    else
        echo "✅ [完成] $target_path 更新完畢。"
    fi

    record_summary "$org" "$repo_name" "$target_path"
}

# ==============================================================================
# 輔助函式：處理單一儲存庫 Clone 或 Pull
# ==============================================================================
process_repo() {
    local org_name="$1"
    local repo_name="$2"
    local repo_url="$3"
    local repo_path="$4"

    if [ -d "$repo_path/.git" ]; then
        echo "--> [PULL] 更新專案: $org_name/$repo_name..."
        if ! git -C "$repo_path" pull --ff-only >/dev/null 2>&1; then
            echo "⚠️  [警告] $org_name/$repo_name pull 失敗，略過。"
        else
            echo "✅ [完成] $org_name/$repo_name 更新完畢。"
        fi
    else
        echo "--> [CLONE] 下載 $org_name/$repo_name..."
        if git clone "$repo_url" "$repo_path" >/dev/null 2>&1; then
            echo "✅ [完成] $org_name/$repo_name 下載完成。"
        else
            echo "❌ [失敗] $org_name/$repo_name clone 失敗。"
            return 1
        fi
    fi

    record_summary "$org_name" "$repo_name" "$repo_path"
}

# ==============================================================================
# 輔助函式：列印 Summary 表格
# ==============================================================================
print_summary_table() {
    echo ""
    echo "================================================================================================================"
    echo "                                            同步結果總覽 (SUMMARY)                                              "
    echo "================================================================================================================"

    if [ ! -s "$SUMMARY_LOG" ]; then
        echo "沒有可顯示的同步紀錄。"
        return 0
    fi

    # 輸出對齊格式的表格
    awk -F'|' '
    BEGIN {
        printf "%-18s | %-22s | %-16s | %s\n", "組織 (Organization)", "專案名 (Repository)", "分支 (Branch)", "完整路徑 (Full Path)"
        print "----------------------------------------------------------------------------------------------------------------"
    }
    {
        printf "%-18s | %-22s | %-16s | %s\n", $1, $2, $3, $4
    }
    ' "$SUMMARY_LOG"

    echo "================================================================================================================"
}

# ==============================================================================
# 輔助函式：顯示使用說明
# ==============================================================================
print_usage() {
    cat <<EOF
用法:
  $(basename "$0") [專案路徑 ...]          指定專案同步（未給路徑時讀取 $REPOS_FILE）
  $(basename "$0")                         組織批量同步（讀取 $ORGS_FILE 或自動取得所屬組織）
  $(basename "$0") -u|--updated [天數]     列出最近 N 天內有更新的儲存庫（預設 $DEFAULT_UPDATED_DAYS 天）
  $(basename "$0") -u|--updated [天數] sw  同上，並將本機專案切換至最近推送的分支
  $(basename "$0") -h|--help               顯示此說明
EOF
}

# ==============================================================================
# 輔助函式：檢查 gh token 是否能存取組織（僅印出警告，不中斷流程）
#   1. fine-grained PAT (github_pat_ 開頭) 只能存取單一 Resource owner，
#      通常看不到組織的 repo。
#   2. user/orgs 回傳空清單，代表 token 缺少 read:org 或組織未核准此 token。
# ==============================================================================
check_gh_token_access() {
    local token orgs_count

    token=$(gh auth token 2>/dev/null || true)
    if [ -z "$token" ]; then
        echo "⚠️  [警告] 無法取得 gh token，請先執行: gh auth login"
        return 0
    fi

    if [[ "$token" == github_pat_* ]]; then
        echo "⚠️  [警告] 目前 gh 使用的是 fine-grained PAT (github_pat_...)。"
        echo "           此類 token 只能存取單一 Resource owner，組織的 repo 可能完全看不到。"
        echo "           建議改用瀏覽器登入: gh auth login --hostname github.com --web"
        echo "           或使用勾選 repo 與 read:org 的 classic PAT。"
    fi

    orgs_count=$(gh api user/orgs --paginate -q '.[].login' 2>/dev/null | grep -c . || true)
    if [ "${orgs_count:-0}" -eq 0 ]; then
        echo "⚠️  [警告] user/orgs 回傳空清單：token 可能缺少 read:org 權限，"
        echo "           或組織啟用了存取限制尚未核准此 token（若您確實未加入任何組織可忽略）。"
    fi
}

# ==============================================================================
# 輔助函式：取得儲存庫最近一次推送的分支（略過刪除分支的紀錄，查不到時輸出 -）
# ==============================================================================
get_last_pushed_branch() {
    local owner="$1"
    local repo="$2"
    local branch

    # gh api 失敗時仍會把錯誤 JSON 輸出至 stdout，所以必須以結束代碼判斷
    branch=$(gh api "repos/$owner/$repo/activity?per_page=30" \
        --jq '[.[] | select(.activity_type != "branch_deletion")][0].ref // "" | sub("^refs/heads/"; "")' \
        2>/dev/null </dev/null) || branch=""
    echo "${branch:--}"
}

# ==============================================================================
# 模式 C：列出最近 N 天內有更新 (push) 的儲存庫
#   使用 user/repos API，affiliation 涵蓋 owner / collaborator / organization_member，
#   visibility=all 同時包含 public 與 private。
#   分支欄為最近一次推送的分支（不一定是預設分支），逐一併行查詢 activity API。
# ==============================================================================
list_updated_repos() {
    local days="$1"
    UPDATED_REPOS=""
    local result pushed visibility owner name url

    check_gh_token_access
    echo "==> 查詢最近 ${days} 天內有更新的儲存庫（個人 / 協作 / 組織，public + private）..."

    # 以 pushed 排序（新到舊），在 gh 內建的 jq 中以 epoch 秒比較，避免 GNU/BSD date 差異
    result=$(gh api --paginate \
        "user/repos?affiliation=owner,collaborator,organization_member&visibility=all&sort=pushed&direction=desc&per_page=100" \
        --jq ".[]
              | select(.pushed_at != null)
              | select((.pushed_at | fromdateiso8601) >= (now - ${days} * 86400))
              | [ (.pushed_at | fromdateiso8601 | strflocaltime(\"%Y-%m-%d %H:%M\")),
                  (if .private then \"private\" else \"public\" end) + (if .archived then \"(arch)\" else \"\" end),
                  .owner.login,
                  .name,
                  .html_url ]
              | join(\"|\")") || {
        echo "❌ [錯誤] 無法取得儲存庫清單，請確認 gh 已登入且具備 repo 與 read:org 權限。"
        return 1
    }

    echo ""
    echo "================================================================================================================"
    echo "                                  最近 ${days} 天內更新的儲存庫 (UPDATED REPOS)                                    "
    echo "================================================================================================================"

    if [ -z "$result" ]; then
        echo "最近 ${days} 天內沒有任何儲存庫更新。"
        return 0
    fi

    # 先去除重複（同一 repo 可能因多重 affiliation 出現），再併行查詢各儲存庫最近推送的分支
    while IFS='|' read -r pushed visibility owner name url; do
        wait_for_job_slot
        ( echo "${pushed}|${visibility}|${owner}|${name}|${url}|$(get_last_pushed_branch "$owner" "$name")" >> "$SUMMARY_LOG" ) &
    done <<< "$(echo "$result" | sort -u)"
    wait

    # 依擁有者名稱字母排序（不分大小寫），同一擁有者內依推送時間由新到舊
    UPDATED_REPOS=$(sort -t'|' -k3,3f -k1,1r "$SUMMARY_LOG")
    echo "$UPDATED_REPOS" | awk -F'|' '
    BEGIN {
        printf "%-16s | %-14s | %-18s | %-28s | %-22s | %s\n", "最後推送 (Pushed)", "可見性", "擁有者 (Owner)", "專案名 (Repository)", "分支 (Branch)", "網址 (URL)"
        print "----------------------------------------------------------------------------------------------------------------"
    }
    {
        printf "%-16s | %-14s | %-18s | %-28s | %-22s | %s\n", $1, $2, $3, $4, $6, $5
        count++
    }
    END {
        print "----------------------------------------------------------------------------------------------------------------"
        printf "共 %d 個儲存庫\n", count
    }'
    echo "================================================================================================================"
}

# ==============================================================================
# 輔助函式：收集 sw 要比對的本機專案路徑，每行輸出一個
#   依序為 repos.txt > orgs.txt > DEFAULT_ROOT_DIR，只使用第一個有內容的來源
# ==============================================================================
collect_local_paths() {
    local items item path

    items=$(read_valid_lines "$REPOS_FILE")
    if [ -n "$items" ]; then
        echo "==> 專案來源: $REPOS_FILE" >&2
        while IFS= read -r item; do
            # 檔案內的相對路徑以腳本目錄為準
            case "$item" in
                /*|\\*|[A-Za-z]:*) ;;
                *) item="$SCRIPT_DIR/$item" ;;
            esac
            case "$item" in
                *[*?[]*)
                    # 只展開萬用字元，不以空白切割路徑
                    local IFS=
                    for path in $item; do echo "$path"; done
                    ;;
                *) echo "$item" ;;
            esac
        done <<< "$items"
        return 0
    fi

    if [ ! -d "$DEFAULT_ROOT_DIR" ]; then
        echo "❌ [錯誤] 找不到專案根目錄: $DEFAULT_ROOT_DIR（可用環境變數 DEFAULT_ROOT_DIR 指定）" >&2
        return 1
    fi

    items=$(read_valid_lines "$ORGS_FILE")
    if [ -n "$items" ]; then
        echo "==> 專案來源: $ORGS_FILE（根目錄 $DEFAULT_ROOT_DIR）" >&2
        while IFS= read -r item; do
            for path in "$DEFAULT_ROOT_DIR/$item"/*; do echo "$path"; done
        done <<< "$items"
    else
        echo "==> 專案來源: $DEFAULT_ROOT_DIR" >&2
        for path in "$DEFAULT_ROOT_DIR"/*/*; do echo "$path"; done
    fi
}

# ==============================================================================
# 輔助函式：從本機專案的 origin 網址取得 <owner>/<repo>（轉為小寫，無法解析時不輸出）
# ==============================================================================
get_origin_slug() {
    local url
    url=$(git -C "$1" config --get remote.origin.url 2>/dev/null || true)
    url="${url%/}"
    url="${url%.git}"
    if [[ "$url" =~ [:/]([^/:]+)/([^/:]+)$ ]]; then
        echo "${BASH_REMATCH[1]}/${BASH_REMATCH[2]}" | tr '[:upper:]' '[:lower:]'
    fi
}

# ==============================================================================
# 輔助函式：將單一本機專案切換至指定分支並快轉更新
#   只做安全的操作：不 stash、不 reset、不強制切換
# ==============================================================================
switch_repo_branch() {
    local index="$1" label="$2" branch="$3" path="$4"
    local git_dir="$path/.git"
    local old="-" new="-" result="已跳過" reason="" changes state rc

    old=$(git -C "$path" symbolic-ref --short -q HEAD || true)
    for state in rebase-merge rebase-apply MERGE_HEAD CHERRY_PICK_HEAD REVERT_HEAD BISECT_LOG; do
        [ -e "$git_dir/$state" ] && reason="有進行中的 rebase / merge 等操作"
    done
    if [ -n "$reason" ]; then
        :
    elif [ -z "$old" ]; then
        reason="目前為 detached HEAD"
    elif [[ "$branch" == -* ]]; then
        reason="查不到最近推送的分支"
    elif ! changes=$(git -C "$path" status --porcelain 2>/dev/null); then
        reason="無法讀取 git 狀態"
    elif [ -n "$changes" ]; then
        reason="有未提交的改動"
    fi
    [ -z "$old" ] && old="DETACHED"
    new="$old"

    if [ -z "$reason" ]; then
        echo "--> [SWITCH] $label: $old -> $branch..."
        if ! git -C "$path" fetch origin "+refs/heads/$branch:refs/remotes/origin/$branch" >/dev/null 2>&1 </dev/null; then
            # ls-remote --exit-code 回傳 2 代表連線正常但遠端沒有該分支
            rc=0
            git -C "$path" ls-remote --exit-code origin "refs/heads/$branch" >/dev/null 2>&1 </dev/null || rc=$?
            if [ "$rc" -eq 2 ]; then
                reason="遠端已沒有分支 $branch"
            else
                result="已失敗"
                reason="fetch 失敗，請確認網路與存取權限"
            fi
        elif [ "$old" != "$branch" ]; then
            rc=0
            if git -C "$path" show-ref --verify --quiet "refs/heads/$branch"; then
                git -C "$path" checkout -q "$branch" -- >/dev/null 2>&1 || rc=$?
            else
                git -C "$path" checkout -q -b "$branch" --track "origin/$branch" >/dev/null 2>&1 || rc=$?
            fi
            # 以實際所在分支判斷（post-checkout hook 失敗時分支仍可能已切換）
            new=$(git -C "$path" symbolic-ref --short -q HEAD || echo "DETACHED")
            if [ "$new" != "$branch" ]; then
                result="已失敗"
                reason="無法切換至分支 $branch"
            fi
        fi
    fi

    if [ -z "$reason" ]; then
        if ! git -C "$path" merge --ff-only "refs/remotes/origin/$branch" >/dev/null 2>&1; then
            result="未更新"
            reason="已在分支 $branch，但無法快轉更新（可能存在分支分歧）"
        elif [ "$old" = "$branch" ]; then
            result="已更新"
        else
            result="已切換"
        fi
    fi

    case "$result" in
        已跳過) echo "⚠️  [跳過] $label: $reason" ;;
        已失敗) echo "❌ [失敗] $label: $reason" ;;
        未更新) echo "⚠️  [警告] $label: $reason" ;;
        *)      echo "✅ [完成] $label: $result ($new)" ;;
    esac
    echo "${index}|${label}|${old}|${new}|${result}|${path}" >> "$SUMMARY_LOG"
}

# ==============================================================================
# 模式 C 的 sw：將更新清單中的本機專案切換至最近推送的分支
# ==============================================================================
switch_updated_repos() {
    local paths path slug local_map="" seen=$'\n'
    local pushed visibility owner name url branch matches index=0 unmatched=0

    [ -z "$UPDATED_REPOS" ] && return 0

    echo ""
    paths=$(collect_local_paths) || return 1

    # 建立「<owner>/<repo>|完整路徑」對照表，重複的路徑只處理一次
    while IFS= read -r path; do
        [ -d "$path/.git" ] || continue
        path=$(get_full_path "$path")
        case "$seen" in *$'\n'"$path"$'\n'*) continue ;; esac
        seen="${seen}${path}"$'\n'
        slug=$(get_origin_slug "$path")
        [ -n "$slug" ] && local_map="${local_map}${slug}|${path}"$'\n'
    done <<< "$paths"

    : > "$SUMMARY_LOG"
    while IFS='|' read -r pushed visibility owner name url branch; do
        slug=$(echo "$owner/$name" | tr '[:upper:]' '[:lower:]')
        matches=$(printf '%s' "$local_map" | awk -v s="$slug|" 'index($0, s) == 1 { print substr($0, length(s) + 1) }')
        # 不在來源範圍內的儲存庫只計數，不逐一顯示
        if [ -z "$matches" ]; then
            unmatched=$((unmatched + 1))
            continue
        fi
        # 同一儲存庫有多份本機目錄時逐一處理
        while IFS= read -r path; do
            index=$((index + 1))
            wait_for_job_slot
            ( switch_repo_branch "$index" "$owner/$name" "$branch" "$path" ) &
        done <<< "$matches"
    done <<< "$UPDATED_REPOS"
    wait

    if [ "$index" -gt 0 ]; then
        echo ""
        echo "================================================================================================================"
        echo "                                        分支切換結果 (SWITCH RESULT)"
        echo "================================================================================================================"
        echo "專案 (Repository)                        | 原分支 (From)                | 新分支 (To)                  | 結果   | 完整路徑 (Full Path)"
        echo "----------------------------------------------------------------------------------------------------------------"
        sort -t'|' -k1,1n "$SUMMARY_LOG" | awk -F'|' '{ printf "%-40s | %-28s | %-28s | %s | %s\n", $2, $3, $4, $5, $6 }'
        echo "================================================================================================================"
    fi
    if [ "$unmatched" -gt 0 ]; then
        echo "另有 $unmatched 個儲存庫不在來源範圍內，未處理"
    fi
}

# ==============================================================================
# 參數解析：選項需在路徑參數之前處理
# ==============================================================================
DEFAULT_UPDATED_DAYS=3

case "${1:-}" in
    -h|--help)
        print_usage
        exit 0
        ;;
    -u|--updated|--updated=*)
        UPDATED_DAYS="$DEFAULT_UPDATED_DAYS"
        SWITCH_BRANCH=0
        if [[ "$1" == --updated=* ]]; then
            UPDATED_DAYS="${1#--updated=}"
        elif [ "$#" -gt 1 ] && [ "$2" != "sw" ]; then
            UPDATED_DAYS="${2:-$DEFAULT_UPDATED_DAYS}"
            shift
        fi
        shift
        if [ "${1:-}" = "sw" ]; then
            SWITCH_BRANCH=1
            shift
        fi

        if ! [[ "$UPDATED_DAYS" =~ ^[0-9]+$ ]] || [ "$UPDATED_DAYS" -le 0 ]; then
            echo "❌ [錯誤] 天數必須為正整數: $UPDATED_DAYS"
            print_usage
            exit 1
        fi

        if [ "$#" -gt 0 ]; then
            echo "❌ [錯誤] 無法識別的參數: $*"
            print_usage
            exit 1
        fi

        list_updated_repos "$UPDATED_DAYS"
        if [ "$SWITCH_BRANCH" -eq 1 ]; then
            switch_updated_repos
        fi
        exit 0
        ;;
    -*)
        echo "❌ [錯誤] 未知的選項: $1"
        print_usage
        exit 1
        ;;
esac

# ==============================================================================
# 模式 A：指定專案同步（檢查 CLI 參數或 REPOS_FILE）
# ==============================================================================
TARGET_REPOS=()

if [ "$#" -gt 0 ]; then
    TARGET_REPOS=("$@")
elif [ -f "$REPOS_FILE" ]; then
    while IFS= read -r repo_item; do
        # 檔案內的相對路徑以腳本目錄為準（命令列給的路徑則以目前目錄為準）
        case "$repo_item" in
            /*|\\*|[A-Za-z]:*) ;;
            *) repo_item="$SCRIPT_DIR/$repo_item" ;;
        esac
        TARGET_REPOS+=("$repo_item")
    done < <(read_valid_lines "$REPOS_FILE")
fi

if [ ${#TARGET_REPOS[@]} -gt 0 ]; then
    echo "=================================================="
    echo "檢測到指定專案清單，以併行方式 (最大 ${MAX_JOBS} 個) 進行同步"
    echo "=================================================="

    # 以完整路徑去除重複，避免同一儲存庫被併行 pull 而互相搶 git lock
    # （Bash 3.2 無關聯陣列，改用換行分隔字串比對）
    SEEN_PATHS=$'\n'

    for repo_arg in "${TARGET_REPOS[@]}"; do
        # 去除所有結尾的 / 與 \（保留單獨的根目錄 /）
        repo_clean="$repo_arg"
        while [ "${#repo_clean}" -gt 1 ] && { [ "${repo_clean%/}" != "$repo_clean" ] || [ "${repo_clean%\\}" != "$repo_clean" ]; }; do
            repo_clean="${repo_clean%/}"
            repo_clean="${repo_clean%\\}"
        done

        repo_key=$(get_full_path "$repo_clean")
        case "$SEEN_PATHS" in
            *$'\n'"$repo_key"$'\n'*) continue ;;
        esac
        SEEN_PATHS="${SEEN_PATHS}${repo_key}"$'\n'

        wait_for_job_slot
        ( sync_single_repo "$repo_clean" ) &
    done

    wait
    print_summary_table
    exit 0
fi

# ==============================================================================
# 模式 B：組織批量同步
# ==============================================================================
check_gh_token_access

TARGET_DIR="$DEFAULT_ROOT_DIR"
mkdir -p "$TARGET_DIR"

ORGS=()

if [ -f "$ORGS_FILE" ]; then
    while IFS= read -r org_item; do
        [ -n "$org_item" ] && ORGS+=("$org_item")
    done < <(read_valid_lines "$ORGS_FILE")
fi

if [ ${#ORGS[@]} -eq 0 ]; then
    echo "==> 未指定專案且 $ORGS_FILE 為空或不存在，自動獲取所屬的所有 GitHub 組織..."
    while IFS= read -r org_line; do
        [ -n "$org_line" ] && ORGS+=("$org_line")
    done < <(gh api user/orgs --paginate -q '.[].login' 2>/dev/null || true)
else
    echo "==> 自 $ORGS_FILE 載入指定組織清單..."
fi

if [ ${#ORGS[@]} -eq 0 ]; then
    echo "未找到任何組織或權限不足。"
    exit 0
fi

for ORG in "${ORGS[@]}"; do
    [ -z "$ORG" ] && continue

    echo "=================================================="
    echo "正在處理組織: $ORG (併行數上限: $MAX_JOBS)"
    echo "=================================================="

    ORG_DIR="$TARGET_DIR/$ORG"
    mkdir -p "$ORG_DIR"

    REPOS=$(gh repo list "$ORG" --limit 1000 --json name,sshUrl,isArchived \
        --jq '.[] | select(.isArchived == false) | "\(.name) \(.sshUrl)"' 2>/dev/null || true)

    if [ -z "$REPOS" ]; then
        echo "[$ORG] 沒有活躍的儲存庫或無權限存取。"
        continue
    fi

    while IFS=' ' read -r REPO_NAME REPO_URL; do
        [ -z "$REPO_NAME" ] && continue
        REPO_PATH="$ORG_DIR/$REPO_NAME"

        wait_for_job_slot
        ( process_repo "$ORG" "$REPO_NAME" "$REPO_URL" "$REPO_PATH" ) &
    done <<< "$REPOS"

    wait
done

print_summary_table