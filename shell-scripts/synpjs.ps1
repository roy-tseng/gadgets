#Requires -Version 7.0
# ==============================================================================
# GitHub Repositories 同步工具 (PowerShell 7+ 版本，支援併行加速)
# ==============================================================================
#
# 【前置需求】
#   1. PowerShell 7+ (pwsh)：
#      - Windows: winget install --id Microsoft.PowerShell
#      - macOS:   brew install powershell
#
#   2. 安裝 GitHub CLI (gh) 並完成登入：
#      - Windows (winget):  winget install --id GitHub.cli
#      - macOS (Homebrew):  brew install gh
#      - Ubuntu / Debian:   sudo apt update && sudo apt install gh
#      - 登入授權（需具備 repo 與 read:org 權限）：
#          gh auth login
#
#   （不需要 jq，JSON 由 PowerShell 的 ConvertFrom-Json 解析）
#
# 【使用方式】
#   1. 模式 A：指定專案同步（支援併行，路徑支援萬用字元）
#      ./synpjs.ps1 ./org_repos/MyOrg/pos ./org_repos/MyOrg/scm-*
#      或是由腳本目錄的 repos.txt 自動載入路徑後併行同步。
#
#   2. 模式 B：組織批量同步（支援併行）
#      ./synpjs.ps1
#
#   3. 模式 C：列出最近 N 天內有更新 (push) 的儲存庫（預設 3 天）
#      涵蓋自己擁有、協作者身分，以及所屬組織的 public / private 儲存庫
#      ./synpjs.ps1 -u            # 最近 3 天
#      ./synpjs.ps1 -u 7          # 最近 7 天
#      ./synpjs.ps1 --updated=14  # 最近 14 天
#
#   4. 顯示說明：
#      ./synpjs.ps1 -h
#
#   5. 以軟連結在任何目錄執行（設定檔仍讀取腳本真正所在的目錄；Windows 建立軟連結需系統管理員或開發人員模式）：
#      New-Item -ItemType SymbolicLink -Path <PATH 內的目錄>/synpjs.ps1 -Target "$PWD/synpjs.ps1"
#
# ==============================================================================

param(
    [Parameter(ValueFromRemainingArguments = $true)]
    [string[]]$Paths
)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

# ==============================================================================
# 設定區
# ==============================================================================
# 腳本真正所在的目錄（逐層追完軟連結；ResolveLinkTarget 需 7.2+，所以自行處理）
$scriptItem = Get-Item -LiteralPath $PSCommandPath -Force
while ($scriptItem.LinkType -eq 'SymbolicLink') {
    $linkTarget = @($scriptItem.Target)[0]
    if (-not [System.IO.Path]::IsPathRooted($linkTarget)) { $linkTarget = Join-Path $scriptItem.DirectoryName $linkTarget }
    $scriptItem = Get-Item -LiteralPath $linkTarget -Force
}
$ScriptDir = $scriptItem.DirectoryName

$MaxJobs = 6
$ReposFile = Join-Path $ScriptDir "repos.txt"
$OrgsFile = Join-Path $ScriptDir "orgs.txt"
$DefaultRootDir = if ($env:DEFAULT_ROOT_DIR) { $env:DEFAULT_ROOT_DIR } else { "C:/dev/projects/orgs" }

# ==============================================================================
# 輔助函式：自外部檔案讀取非空白且非註解的項目
# ==============================================================================
function Read-ValidLines {
    param([string]$FilePath)

    if (Test-Path -LiteralPath $FilePath -PathType Leaf) {
        Get-Content -LiteralPath $FilePath | ForEach-Object {
            $line = $_.Trim()
            if ($line -and -not $line.StartsWith('#')) { $line }
        }
    }
}

# ==============================================================================
# 輔助函式：取得完整絕對路徑 (不要求路徑已存在)
# ==============================================================================
function Get-FullPath {
    param([string]$Path)
    $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
}

# ==============================================================================
# 輔助函式：建立 Summary 紀錄 (Org / Repo / Branch / FullPath)
# ==============================================================================
function New-SummaryRecord {
    param([string]$Org, [string]$Repo, [string]$Path)

    $branch = '-'
    if (Test-Path -LiteralPath (Join-Path $Path '.git')) {
        $branch = (git -C $Path branch --show-current 2>$null)
        if (-not $branch) { $branch = 'DETACHED' }
    }

    [pscustomobject]@{
        Org      = $Org
        Repo     = $Repo
        Branch   = "$branch".Trim()
        FullPath = $Path
    }
}

# ==============================================================================
# 輔助函式：同步單一專案 (Pull)
# ==============================================================================
function Sync-SingleRepo {
    param([string]$TargetPath)

    $org = '-'
    $repoName = Split-Path -Leaf $TargetPath

    # 目錄不存在或為空目錄時，依路徑結構 <組織>/<repo> 以 SSH 自動 clone
    $isMissing = -not (Test-Path -LiteralPath $TargetPath -PathType Container)
    $isEmpty = (-not $isMissing) -and -not (Get-ChildItem -LiteralPath $TargetPath -Force | Select-Object -First 1)
    if ($isMissing -or $isEmpty) {
        $parentDir = Split-Path -Parent $TargetPath
        $cloneOrg = Split-Path -Leaf $parentDir
        $cloneUrl = "git@github.com:$cloneOrg/$repoName.git"

        Write-Host "--> [CLONE] 目錄不存在或為空，下載 $cloneOrg/$repoName 至 $TargetPath..."
        New-Item -ItemType Directory -Force -Path $parentDir | Out-Null
        $cloneErr = git clone $cloneUrl $TargetPath 2>&1
        if ($LASTEXITCODE -eq 0) {
            Write-Host "✅ [完成] $cloneOrg/$repoName 下載完成。"
            return (New-SummaryRecord -Org $cloneOrg -Repo $repoName -Path $TargetPath)
        }

        # 優先顯示 ERROR: / fatal: 開頭的訊息，沒有的話顯示最後一行
        $errLines = @($cloneErr | ForEach-Object { "$_".Trim() } | Where-Object { $_ -and $_ -notlike 'Cloning into*' })
        $lastErr = ($errLines | Where-Object { $_ -match '^(ERROR|fatal):' } | Select-Object -First 1) ?? ($errLines | Select-Object -Last 1)
        Write-Host "❌ [失敗] $cloneOrg/$repoName clone 失敗（請確認路徑格式為 <組織>/<repo>，且具備存取權限）"
        Write-Host "          $lastErr"
        return
    }

    if (-not (Test-Path -LiteralPath (Join-Path $TargetPath '.git'))) {
        Write-Host "⚠️  [跳過] 目錄不是有效的 Git 儲存庫: $TargetPath"
        return
    }

    # 嘗試從 Git remote URL 解析組織名稱
    $remoteUrl = git -C $TargetPath remote get-url origin 2>$null
    if ($remoteUrl -and ("$remoteUrl" -match '[:/]([^/:]+)/[^/]+?(\.git)?$')) {
        $org = $Matches[1]
    }

    Write-Host "--> [PULL] 更新專案: $TargetPath..."
    git -C $TargetPath pull --ff-only *> $null
    if ($LASTEXITCODE -ne 0) {
        Write-Host "⚠️  [警告] $TargetPath pull 失敗（可能存在分支分歧或未提交改動），略過。"
    } else {
        Write-Host "✅ [完成] $TargetPath 更新完畢。"
    }

    New-SummaryRecord -Org $org -Repo $repoName -Path $TargetPath
}

# ==============================================================================
# 輔助函式：處理單一儲存庫 Clone 或 Pull
# ==============================================================================
function Invoke-ProcessRepo {
    param([string]$OrgName, [string]$RepoName, [string]$RepoUrl, [string]$RepoPath)

    if (Test-Path -LiteralPath (Join-Path $RepoPath '.git')) {
        Write-Host "--> [PULL] 更新專案: $OrgName/$RepoName..."
        git -C $RepoPath pull --ff-only *> $null
        if ($LASTEXITCODE -ne 0) {
            Write-Host "⚠️  [警告] $OrgName/$RepoName pull 失敗，略過。"
        } else {
            Write-Host "✅ [完成] $OrgName/$RepoName 更新完畢。"
        }
    } else {
        Write-Host "--> [CLONE] 下載 $OrgName/$RepoName..."
        git clone $RepoUrl $RepoPath *> $null
        if ($LASTEXITCODE -eq 0) {
            Write-Host "✅ [完成] $OrgName/$RepoName 下載完成。"
        } else {
            Write-Host "❌ [失敗] $OrgName/$RepoName clone 失敗。"
            return
        }
    }

    New-SummaryRecord -Org $OrgName -Repo $RepoName -Path $RepoPath
}

# ==============================================================================
# 輔助函式：列印 Summary 表格
# ==============================================================================
function Write-SummaryTable {
    param([object[]]$Records)

    $line = '=' * 112
    Write-Host ""
    Write-Host $line
    Write-Host "                                            同步結果總覽 (SUMMARY)                                              "
    Write-Host $line

    if (-not $Records -or $Records.Count -eq 0) {
        Write-Host "沒有可顯示的同步紀錄。"
        return
    }

    $fmt = "{0,-18} | {1,-22} | {2,-16} | {3}"
    Write-Host ($fmt -f "組織 (Organization)", "專案名 (Repository)", "分支 (Branch)", "完整路徑 (Full Path)")
    Write-Host ('-' * 112)
    foreach ($r in $Records) {
        Write-Host ($fmt -f $r.Org, $r.Repo, $r.Branch, $r.FullPath)
    }
    Write-Host $line
}

# 併行 runspace 中無法直接存取本檔函式，先序列化定義以便於 -Parallel 區塊內重建
$FuncDefs = @{
    Summary = ${function:New-SummaryRecord}.ToString()
    Sync    = ${function:Sync-SingleRepo}.ToString()
    Process = ${function:Invoke-ProcessRepo}.ToString()
}

# ==============================================================================
# 輔助函式：顯示使用說明
# ==============================================================================
$DefaultUpdatedDays = 3

function Write-Usage {
    $name = Split-Path -Leaf $PSCommandPath
    Write-Host @"
用法:
  $name [專案路徑 ...]       指定專案同步（未給路徑時讀取 $ReposFile）
  $name                      組織批量同步（讀取 $OrgsFile 或自動取得所屬組織）
  $name -u|--updated [天數]  列出最近 N 天內有更新的儲存庫（預設 $DefaultUpdatedDays 天）
  $name -h|--help            顯示此說明
"@
}

# ==============================================================================
# 輔助函式：檢查 gh token 是否能存取組織（僅印出警告，不中斷流程）
#   1. fine-grained PAT (github_pat_ 開頭) 只能存取單一 Resource owner，
#      通常看不到組織的 repo。
#   2. user/orgs 回傳空清單，代表 token 缺少 read:org 或組織未核准此 token。
# ==============================================================================
function Test-GhTokenAccess {
    $token = gh auth token 2>$null
    if ($LASTEXITCODE -ne 0 -or -not $token) {
        Write-Host "⚠️  [警告] 無法取得 gh token，請先執行: gh auth login"
        return
    }

    if ("$token".StartsWith('github_pat_')) {
        Write-Host "⚠️  [警告] 目前 gh 使用的是 fine-grained PAT (github_pat_...)。"
        Write-Host "           此類 token 只能存取單一 Resource owner，組織的 repo 可能完全看不到。"
        Write-Host "           建議改用瀏覽器登入: gh auth login --hostname github.com --web"
        Write-Host "           或使用勾選 repo 與 read:org 的 classic PAT。"
    }

    $orgList = @(gh api user/orgs --paginate -q '.[].login' 2>$null | Where-Object { $_ })
    if ($orgList.Count -eq 0) {
        Write-Host "⚠️  [警告] user/orgs 回傳空清單：token 可能缺少 read:org 權限，"
        Write-Host "           或組織啟用了存取限制尚未核准此 token（若您確實未加入任何組織可忽略）。"
    }
}

# ==============================================================================
# 輔助函式：取得儲存庫最近一次推送的分支（略過刪除分支的紀錄，查不到時輸出 -）
# ==============================================================================
function Get-LastPushedBranch {
    param([string]$Owner, [string]$Repo)

    # gh api 失敗時仍會把錯誤 JSON 輸出至 stdout，所以必須以結束代碼判斷
    $json = gh api "repos/$Owner/$Repo/activity?per_page=30" 2>$null
    if ($LASTEXITCODE -ne 0 -or -not $json) { return '-' }

    $last = ($json | Out-String | ConvertFrom-Json) |
        Where-Object { $_.activity_type -ne 'branch_deletion' } | Select-Object -First 1
    if ($last.ref) { $last.ref -creplace '^refs/heads/', '' } else { '-' }
}

# ==============================================================================
# 模式 C：列出最近 N 天內有更新 (push) 的儲存庫
#   使用 user/repos API，affiliation 涵蓋 owner / collaborator / organization_member，
#   visibility=all 同時包含 public 與 private。
#   分支欄為最近一次推送的分支（不一定是預設分支），逐一併行查詢 activity API。
# ==============================================================================
function Show-UpdatedRepos {
    param([int]$Days)

    Test-GhTokenAccess
    Write-Host "==> 查詢最近 $Days 天內有更新的儲存庫（個人 / 協作 / 組織，public + private）..."

    # --paginate 會輸出多個 JSON 陣列，改以 --jq 每行輸出一個物件再逐行解析
    $endpoint = 'user/repos?affiliation=owner,collaborator,organization_member&visibility=all&sort=pushed&direction=desc&per_page=100'
    $lines = gh api --paginate $endpoint `
        --jq '.[] | {name, owner: .owner.login, private, archived, pushed_at, html_url}'
    if ($LASTEXITCODE -ne 0) {
        Write-Host "❌ [錯誤] 無法取得儲存庫清單，請確認 gh 已登入且具備 repo 與 read:org 權限。"
        return 1
    }

    $cutoff = [DateTimeOffset]::UtcNow.AddDays(-$Days)

    # 先去除重複（同一 repo 可能因多重 affiliation 出現），再併行查詢各儲存庫最近推送的分支，
    # 最後依擁有者名稱字母排序（不分大小寫），同一擁有者內依推送時間由新到舊
    $branchFunc = ${function:Get-LastPushedBranch}.ToString()
    $repos = @($lines | Where-Object { $_ } | ForEach-Object {
            # pushed_at 可能被 ConvertFrom-Json 轉成 DateTime(UTC) 或保留字串，兩者皆可轉型
            $r = $_ | ConvertFrom-Json
            if ($r.pushed_at) {
                $pushed = [DateTimeOffset]$r.pushed_at
                if ($pushed -ge $cutoff) {
                    [pscustomobject]@{
                        Pushed     = $pushed
                        Visibility = ($r.private ? 'private' : 'public') + ($r.archived ? '(arch)' : '')
                        Owner      = $r.owner
                        Name       = $r.name
                        Url        = $r.html_url
                    }
                }
            }
        } | Sort-Object Url -Unique | ForEach-Object -ThrottleLimit $MaxJobs -Parallel {
            ${function:Get-LastPushedBranch} = $using:branchFunc
            $_ | Add-Member -NotePropertyName Branch -NotePropertyValue (Get-LastPushedBranch -Owner $_.Owner -Repo $_.Name) -PassThru
        } | Sort-Object Owner, @{ Expression = 'Pushed'; Descending = $true })

    $line = '=' * 112
    Write-Host ""
    Write-Host $line
    Write-Host "                                  最近 $Days 天內更新的儲存庫 (UPDATED REPOS)                                    "
    Write-Host $line

    if ($repos.Count -eq 0) {
        Write-Host "最近 $Days 天內沒有任何儲存庫更新。"
        return 0
    }

    $fmt = "{0,-16} | {1,-14} | {2,-18} | {3,-28} | {4,-22} | {5}"
    Write-Host ($fmt -f "最後推送 (Pushed)", "可見性", "擁有者 (Owner)", "專案名 (Repository)", "分支 (Branch)", "網址 (URL)")
    Write-Host ('-' * 112)
    foreach ($r in $repos) {
        Write-Host ($fmt -f $r.Pushed.LocalDateTime.ToString('yyyy-MM-dd HH:mm'), $r.Visibility, $r.Owner, $r.Name, $r.Branch, $r.Url)
    }
    Write-Host ('-' * 112)
    Write-Host "共 $($repos.Count) 個儲存庫"
    Write-Host $line
    return 0
}

# ==============================================================================
# 參數解析：選項需在路徑參數之前處理
#   （本腳本未使用 CmdletBinding，-u / --updated 等會原樣落入 $Paths）
# ==============================================================================
$firstArg = if ($Paths -and $Paths.Count -gt 0) { $Paths[0] } else { '' }

switch -Regex ($firstArg) {
    '^(-h|--help)$' {
        Write-Usage
        exit 0
    }
    '^(-u|--updated)(=.*)?$' {
        if ($firstArg -like '--updated=*') {
            $daysArg = $firstArg.Substring('--updated='.Length)
        } elseif ($Paths.Count -gt 1) {
            $daysArg = $Paths[1]
        } else {
            $daysArg = "$DefaultUpdatedDays"
        }

        if ($daysArg -notmatch '^\d+$' -or [int]$daysArg -le 0) {
            Write-Host "❌ [錯誤] 天數必須為正整數: $daysArg"
            Write-Usage
            exit 1
        }

        exit (Show-UpdatedRepos -Days ([int]$daysArg))
    }
    '^-' {
        Write-Host "❌ [錯誤] 未知的選項: $firstArg"
        Write-Usage
        exit 1
    }
}

# ==============================================================================
# 模式 A：指定專案同步（檢查 CLI 參數或 REPOS_FILE）
# ==============================================================================
$targetRepos = @()

if ($Paths -and $Paths.Count -gt 0) {
    $targetRepos = $Paths
} elseif (Test-Path -LiteralPath $ReposFile -PathType Leaf) {
    # 檔案內的相對路徑以腳本目錄為準（命令列給的路徑則以目前目錄為準）
    $targetRepos = @(Read-ValidLines $ReposFile | ForEach-Object {
            if ([System.IO.Path]::IsPathRooted($_)) { $_ } else { Join-Path $ScriptDir $_ }
        })
}

if ($targetRepos.Count -gt 0) {
    Write-Host "=================================================="
    Write-Host "檢測到指定專案清單，以併行方式 (最大 $MaxJobs 個) 進行同步"
    Write-Host "=================================================="

    # PowerShell 不會替腳本參數展開萬用字元，這裡自行展開 (如 scm-*)
    $resolved = foreach ($item in $targetRepos) {
        $clean = $item.TrimEnd('/', '\')
        if ([WildcardPattern]::ContainsWildcardCharacters($clean)) {
            $matched = @(Get-Item -Path $clean -ErrorAction SilentlyContinue | Where-Object PSIsContainer)
            if ($matched.Count -gt 0) { $matched.FullName } else { Get-FullPath $clean }
        } else {
            Get-FullPath $clean
        }
    }
    # 去除重複路徑，避免同一儲存庫被併行 pull 而互相搶 git lock
    $resolved = $resolved | Select-Object -Unique

    $results = $resolved | ForEach-Object -ThrottleLimit $MaxJobs -Parallel {
        $defs = $using:FuncDefs
        ${function:New-SummaryRecord} = $defs.Summary
        ${function:Sync-SingleRepo} = $defs.Sync
        Sync-SingleRepo -TargetPath $_
    }

    Write-SummaryTable -Records @($results)
    exit 0
}

# ==============================================================================
# 模式 B：組織批量同步
# ==============================================================================
Test-GhTokenAccess

$targetDir = Get-FullPath $DefaultRootDir
New-Item -ItemType Directory -Force -Path $targetDir | Out-Null

$orgs = @(Read-ValidLines $OrgsFile)

if ($orgs.Count -eq 0) {
    Write-Host "==> 未指定專案且 $OrgsFile 為空或不存在，自動獲取所屬的所有 GitHub 組織..."
    $orgs = @(gh api user/orgs --paginate -q '.[].login' 2>$null | Where-Object { $_ })
} else {
    Write-Host "==> 自 $OrgsFile 載入指定組織清單..."
}

if ($orgs.Count -eq 0) {
    Write-Host "未找到任何組織或權限不足。"
    exit 0
}

$allResults = [System.Collections.Generic.List[object]]::new()

foreach ($org in $orgs) {
    if (-not $org) { continue }

    Write-Host "=================================================="
    Write-Host "正在處理組織: $org (併行數上限: $MaxJobs)"
    Write-Host "=================================================="

    $orgDir = Join-Path $targetDir $org
    New-Item -ItemType Directory -Force -Path $orgDir | Out-Null

    $repos = @()
    $json = gh repo list $org --limit 1000 --json name,sshUrl,isArchived 2>$null
    if ($LASTEXITCODE -eq 0 -and $json) {
        $repos = @(($json | Out-String | ConvertFrom-Json) | Where-Object { -not $_.isArchived })
    }

    if ($repos.Count -eq 0) {
        Write-Host "[$org] 沒有活躍的儲存庫或無權限存取。"
        continue
    }

    $results = $repos | ForEach-Object -ThrottleLimit $MaxJobs -Parallel {
        $defs = $using:FuncDefs
        ${function:New-SummaryRecord} = $defs.Summary
        ${function:Invoke-ProcessRepo} = $defs.Process
        Invoke-ProcessRepo -OrgName $using:org -RepoName $_.name -RepoUrl $_.sshUrl `
            -RepoPath (Join-Path $using:orgDir $_.name)
    }

    foreach ($r in @($results)) { if ($r) { $allResults.Add($r) } }
}

Write-SummaryTable -Records $allResults.ToArray()
