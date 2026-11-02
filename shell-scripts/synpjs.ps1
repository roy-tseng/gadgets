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
#      或是由 repos.txt 自動載入路徑後併行同步。
#
#   2. 模式 B：組織批量同步（支援併行）
#      ./synpjs.ps1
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
$MaxJobs = 6
$ReposFile = "repos.txt"
$OrgsFile = "orgs.txt"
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

    if (-not (Test-Path -LiteralPath $TargetPath -PathType Container)) {
        Write-Host "❌ [錯誤] 目錄不存在: $TargetPath"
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
# 模式 A：指定專案同步（檢查 CLI 參數或 REPOS_FILE）
# ==============================================================================
$targetRepos = @()

if ($Paths -and $Paths.Count -gt 0) {
    $targetRepos = $Paths
} elseif (Test-Path -LiteralPath $ReposFile -PathType Leaf) {
    $targetRepos = @(Read-ValidLines $ReposFile)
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
