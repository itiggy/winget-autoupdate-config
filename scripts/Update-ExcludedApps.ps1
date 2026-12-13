#requires -Version 5.1

<#
.SYNOPSIS
    Generates an excluded_apps.txt file for Winget-AutoUpdate based on a 5-day maturity rule and custom rules.

.DESCRIPTION
    This script builds a combined list of excluded apps for Winget-AutoUpdate using 3 layers:
    1. Remote default exclusions from WAU (with local cached fallback).
    2. User-defined custom exclusions from user_excluded_apps.txt.
    3. Package IDs updated in the microsoft/winget-pkgs repository within the last N days (5-day rule).

    Additionally, it synchronizes official WAU default mods, generates mods/index.html,
    updates stats in index.html, tracks a rolling 30-day change history (list/history.json),
    and optionally stages the full static site into -SiteOutputDir for GitHub Pages deployment.

.PARAMETER DaysThreshold
    Number of days to check for recent package updates in winget-pkgs. Default is 5.

.PARAMETER GitHubToken
    Optional GitHub token to increase API rate limits. Automatically checks $env:GITHUB_TOKEN if omitted.

.PARAMETER OutputPath
    Target file path for the generated excluded_apps.txt list (ignored when -SiteOutputDir is specified).

.PARAMETER UserExcludedAppsPath
    File path to user_excluded_apps.txt containing custom app exclusions.

.PARAMETER CachePath
    File path to the local cached default_excluded_apps.txt.

.PARAMETER SiteOutputDir
    Optional staging directory for building the full publishable GitHub Pages site without mutating tracked files.

.PARAMETER PreviousListPath
    Optional path to the previously published excluded_apps.txt for diff calculation.

.PARAMETER PreviousHistoryPath
    Optional path to the previously published history.json for rolling retention.

.PARAMETER HistoryOutputPath
    Optional target path for history.json (defaults to <OutputDir>/history.json).

.PARAMETER HistoryRetentionDays
    Number of days to retain entries in history.json. Default is 30.

.PARAMETER TriggerSource
    Event/trigger name recorded in history.json (e.g. schedule, push, workflow_dispatch, local).

.PARAMETER JobStartEpoch
    Optional Unix epoch timestamp (seconds) recorded at workflow job start to compute total build job duration.

.PARAMETER SummaryOutputPath
    Optional path for writing a Markdown summary (defaults to $env:GITHUB_STEP_SUMMARY).

.PARAMETER SyncFallbacksToRepo
    When specified with -SiteOutputDir, mirrors downloaded Romanitho upstream fallback files
    (config/default_excluded_apps.txt, mods/_*, mods/README.md) back into the repository working tree.

.EXAMPLE
    .\Update-ExcludedApps.ps1 -DaysThreshold 5
#>
[CmdletBinding()]
param (
    [int]$DaysThreshold = 5,

    [string]$GitHubToken = $env:GITHUB_TOKEN,

    [string]$OutputPath = (Join-Path -Path (Split-Path -Path $PSScriptRoot -Parent) `
        -ChildPath "list\excluded_apps.txt"),

    [string]$UserExcludedAppsPath = (Join-Path -Path (Split-Path -Path $PSScriptRoot -Parent) -ChildPath "config\user_excluded_apps.txt"),

    [string]$CachePath = (Join-Path -Path (Split-Path -Path $PSScriptRoot -Parent) -ChildPath "config\default_excluded_apps.txt"),

    [string]$SiteOutputDir,

    [string]$PreviousListPath,

    [string]$PreviousHistoryPath,

    [string]$HistoryOutputPath,

    [int]$HistoryRetentionDays = 30,

    [string]$TriggerSource = "local",

    [double]$JobStartEpoch = 0,

    [string]$SummaryOutputPath = $env:GITHUB_STEP_SUMMARY,

    [switch]$SyncFallbacksToRepo
)

$ErrorActionPreference = 'Stop'

#region Functions

function Get-WauDefaultExclusions {
    <#
    .SYNOPSIS
        Downloads official WAU default exclusions with local cache fallback.
    #>
    [CmdletBinding()]
    param (
        [string]$RemoteUrl = "https://raw.githubusercontent.com/Romanitho/Winget-AutoUpdate/refs/heads/main/Sources/Winget-AutoUpdate/config/default_excluded_apps.txt",
        [string]$LocalCachePath,
        [switch]$ReadOnlyCache
    )

    $exclusions = @()

    try {
        Write-Verbose "Downloading default exclusions from $RemoteUrl"
        $remoteContent = Invoke-RestMethod -Uri $RemoteUrl -Method Get -TimeoutSec 15 -ErrorAction Stop
        if ($remoteContent) {
            $exclusions = $remoteContent -split "`r?\n"
            if ($LocalCachePath -and -not $ReadOnlyCache) {
                $cacheDir = Split-Path -Path $LocalCachePath -Parent
                if (-not (Test-Path -Path $cacheDir)) {
                    $null = New-Item -Path $cacheDir -ItemType Directory -Force -ErrorAction Stop
                }
                $cacheText = (($exclusions | Where-Object { $_ -ne $null }) -join "`r`n").TrimEnd() + "`r`n"
                $utf8NoBom = [System.Text.UTF8Encoding]::new($false)
                [System.IO.File]::WriteAllText($LocalCachePath, $cacheText, $utf8NoBom)
            }
        }
    } catch {
        $lastError = $_
        Write-Warning "Failed to download remote default exclusions: $($lastError.Exception.Message)"
        if ($LocalCachePath -and (Test-Path -Path $LocalCachePath)) {
            Write-Verbose "Loading fallback exclusions from local cache: $LocalCachePath"
            $exclusions = Get-Content -Path $LocalCachePath -ErrorAction Stop
        }
    }

    return $exclusions
}


function Get-UserExclusions {
    <#
    .SYNOPSIS
        Reads user-defined custom exclusions from a local text file.
    #>
    [CmdletBinding()]
    param (
        [string]$FilePath
    )

    $exclusions = @()

    if (Test-Path -Path $FilePath) {
        $lines = Get-Content -Path $FilePath -ErrorAction Stop
        foreach ($line in $lines) {
            $trimmed = $line.Trim()
            if ($trimmed -and -not $trimmed.StartsWith("#")) {
                $exclusions += $trimmed
            }
        }
    }

    return $exclusions
}


function Get-RecentWingetPkgsUpdates {
    <#
    .SYNOPSIS
        Queries GitHub API for winget-pkgs commits within the specified days threshold.
    #>
    [CmdletBinding()]
    param (
        [int]$Days,
        [string]$Token
    )

    $packageIds = [System.Collections.Generic.HashSet[string]]::new(
        [System.StringComparer]::OrdinalIgnoreCase
    )

    $cutoffDate = (Get-Date).AddDays(-$Days).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")
    $baseUrl = "https://api.github.com/repos/microsoft/winget-pkgs/commits"

    $headers = @{
        "User-Agent" = "Winget-AutoUpdate-Rules-Bot"
    }
    if ($Token) {
        $headers["Authorization"] = "Bearer $Token"
    }

    $page = 1
    $maxPages = 100
    $hasMore = $true

    while ($hasMore -and ($page -le $maxPages)) {
        $uri = "${baseUrl}?since=${cutoffDate}&per_page=100&page=${page}"
        try {
            Write-Verbose "Fetching commits page $page from winget-pkgs"
            $commits = Invoke-RestMethod -Uri $uri -Headers $headers -Method Get -TimeoutSec 30 -ErrorAction Stop
            if (-not $commits -or $commits.Count -eq 0) {
                $hasMore = $false
                break
            }

            foreach ($item in $commits) {
                $msg = ($item.commit.message -split "`n")[0].Trim()

                # 1. Clear Ignore Rules: Skip locale/translation updates and version deletions/removals
                if ($msg -match '^(?:Added|Removed|Updated?)\s+locale' -or
                    $msg -match '^(?:Remove\s+version:|Removing\s+version:|Automatic\s+deletion\s+of|Delete\s+version:)') {
                    continue
                }

                $pkgId = $null

                # 2. Fast-Path (Top standard title patterns):
                if ($msg -match '^(?:New version:|Update version:|Update:|New package:|Add version:|Automatic update of:?)\s*([A-Za-z0-9_\-\.]+\.[A-Za-z0-9_\-\.]+)(?:\s+version|\s+[\d\.\-\+a-zA-Z]+|\s*$)') {
                    $candidate = $Matches[1].Trim()
                    if ($candidate -match '^[A-Za-z0-9_\-]+\.[A-Za-z0-9_\-\.]+$') {
                        $pkgId = $candidate
                    }
                } elseif ($msg -match '^([A-Za-z0-9_\-]+\.[A-Za-z0-9_\-\.]+)\s+version\s+') {
                    $candidate = $Matches[1].Trim()
                    if ($candidate -match '^[A-Za-z0-9_\-]+\.[A-Za-z0-9_\-\.]+$') {
                        $pkgId = $candidate
                    }
                }

                # 3. Diff-Fallback (For ALL other titles, Reverts, custom PR titles, and uncaptured formats):
                if (-not $pkgId -and $item.url) {
                    try {
                        $commitDetail = Invoke-RestMethod -Uri $item.url -Headers $headers -Method Get -TimeoutSec 15 -ErrorAction SilentlyContinue
                        if ($commitDetail -and $commitDetail.files) {
                            foreach ($file in $commitDetail.files) {
                                # Skip deleted files and locale files; extract full multi-segment Package ID from manifest filename
                                if ($file.status -ne "removed" -and $file.filename -match '^manifests/[a-z0-9]/' -and $file.filename -notmatch '\.locale\.[^/]+\.yaml$') {
                                    if ($file.filename -match '/([^/]+?)(?:\.installer)?\.yaml$') {
                                        $candidate = $Matches[1].Trim()
                                        if ($candidate -match '^[A-Za-z0-9_\-]+\.[A-Za-z0-9_\-\.]+$') {
                                            $pkgId = $candidate
                                            break
                                        }
                                    }
                                }
                            }
                        }
                    } catch {}
                }

                if ($pkgId) {
                    $null = $packageIds.Add($pkgId)
                }
            }

            if ($commits.Count -lt 100) {
                $hasMore = $false
            } else {
                $page++
            }
        } catch {
            $lastError = $_
            Write-Warning "Error fetching commits from GitHub API on page ${page}: $($lastError.Exception.Message)"
            $hasMore = $false
        }
    }

    return $packageIds
}


function Initialize-SiteStagingDirectory {
    <#
    .SYNOPSIS
        Copies tracked static site assets and custom mods into a clean staging directory for GitHub Pages.
    #>
    [CmdletBinding()]
    param (
        [string]$RepoRoot,
        [string]$DestinationDir
    )

    if (Test-Path -Path $DestinationDir) {
        Remove-Item -Path $DestinationDir -Recurse -Force -ErrorAction Stop
    }
    $null = New-Item -Path $DestinationDir -ItemType Directory -Force -ErrorAction Stop

    # Root static files
    foreach ($fileName in @(".nojekyll", "index.html")) {
        $srcFile = Join-Path -Path $RepoRoot -ChildPath $fileName
        if (Test-Path -Path $srcFile) {
            Copy-Item -Path $srcFile -Destination (Join-Path -Path $DestinationDir -ChildPath $fileName) -Force -ErrorAction Stop
        }
    }

    # Install directory
    $srcInstallDir = Join-Path -Path $RepoRoot -ChildPath "install"
    if (Test-Path -Path $srcInstallDir) {
        Copy-Item -Path $srcInstallDir -Destination (Join-Path -Path $DestinationDir -ChildPath "install") -Recurse -Force -ErrorAction Stop
    }

    # Copy all tracked mods (custom mods + tracked _* fallback templates/functions; exclude generated index.html)
    $srcModsDir = Join-Path -Path $RepoRoot -ChildPath "mods"
    $destModsDir = Join-Path -Path $DestinationDir -ChildPath "mods"
    $null = New-Item -Path $destModsDir -ItemType Directory -Force -ErrorAction Stop

    if (Test-Path -Path $srcModsDir) {
        $modFiles = Get-ChildItem -Path $srcModsDir -File | Where-Object {
            $_.Name -ne "index.html"
        }
        foreach ($modFile in $modFiles) {
            Copy-Item -Path $modFile.FullName -Destination (Join-Path -Path $destModsDir -ChildPath $modFile.Name) -Force -ErrorAction Stop
        }
    }

    # Ensure list output directory exists
    $destListDir = Join-Path -Path $DestinationDir -ChildPath "list"
    $null = New-Item -Path $destListDir -ItemType Directory -Force -ErrorAction Stop
}


function Sync-WauDefaultMods {
    <#
    .SYNOPSIS
        Synchronizes official default WAU mod templates and functions into the mods directory.
    #>
    [CmdletBinding()]
    param (
        [string]$ModsDirectory,
        [string]$Token,
        [string]$FallbackMirrorDir
    )

    try {
        $apiUrl = "https://api.github.com/repos/Romanitho/Winget-AutoUpdate/contents/Sources/Winget-AutoUpdate/mods"
        $headers = @{ "User-Agent" = "PowerShell" }
        if ($Token) {
            $headers["Authorization"] = "Bearer $Token"
        }

        $items = Invoke-RestMethod -Uri $apiUrl -Headers $headers -ErrorAction Stop
        foreach ($item in $items) {
            if ($item.type -eq 'file') {
                $targetPath = Join-Path -Path $ModsDirectory -ChildPath $item.name
                Invoke-WebRequest -Uri $item.download_url -OutFile $targetPath -ErrorAction Stop

                $rawText = [System.IO.File]::ReadAllText($targetPath)
                $normalized = ($rawText -replace "\r?\n", "`n").TrimEnd() + "`n"

                $isPs1 = $targetPath.EndsWith(".ps1", [System.StringComparison]::OrdinalIgnoreCase)
                $isMd  = $targetPath.EndsWith(".md",  [System.StringComparison]::OrdinalIgnoreCase)

                if (-not $isMd) {
                    $normalized = $normalized -replace "`n", "`r`n"
                }

                $useBom = $isPs1
                $encoding = [System.Text.UTF8Encoding]::new($useBom)
                [System.IO.File]::WriteAllText($targetPath, $normalized, $encoding)

                if (-not [string]::IsNullOrWhiteSpace($FallbackMirrorDir)) {
                    $mirrorPath = Join-Path -Path $FallbackMirrorDir -ChildPath $item.name
                    [System.IO.File]::WriteAllText($mirrorPath, $normalized, $encoding)
                }

                Write-Verbose "Synced default WAU mod file: $($item.name)"
            }
        }
    } catch {
        $lastError = $_
        Write-Warning "Failed to sync remote default WAU mods: $($lastError.Exception.Message)"
    }
}


function Update-WauModsIndex {
    <#
    .SYNOPSIS
        Generates an index.html directory listing file inside the mods directory.
    #>
    [CmdletBinding()]
    param (
        [string]$ModsDirectory
    )

    if (Test-Path -Path $ModsDirectory) {
        $modFiles = Get-ChildItem -Path $ModsDirectory -File |
        Where-Object { $_.Name -ne "index.html" -and $_.Name -ne "README.md" } |
        Sort-Object Name

        $htmlLines = @(
            "<!DOCTYPE html>",
            "<html>",
            "<head><title>WAU Mods Index</title></head>",
            "<body>",
            "<ul>"
        )
        foreach ($file in $modFiles) {
            $htmlLines += "  <li><a href=`"$($file.Name)`">$($file.Name)</a></li>"
        }
        $htmlLines += "</ul>", "</body>", "</html>"

        $indexPath = Join-Path -Path $ModsDirectory -ChildPath "index.html"
        $htmlText = ($htmlLines -join "`n").TrimEnd() + "`n"
        $utf8NoBom = [System.Text.UTF8Encoding]::new($false)
        [System.IO.File]::WriteAllText($indexPath, $htmlText, $utf8NoBom)
        Write-Verbose "Updated $indexPath with $($modFiles.Count) mod entries."
    }
}


function Update-WauSiteIndex {
    <#
    .SYNOPSIS
        Updates dynamic stats (rule count, mod count, last sync timestamp) in root index.html.
    #>
    [CmdletBinding()]
    param (
        [string]$IndexPath,
        [int]$RuleCount,
        [int]$ModCount
    )

    if (Test-Path -Path $IndexPath) {
        try {
            $content = Get-Content -Path $IndexPath -Raw -Encoding UTF8
            $formattedRuleCount = "{0:N0}" -f $RuleCount
            $nowUtc = (Get-Date).ToUniversalTime().ToString("yyyy-MM-dd HH:mm") + " UTC"

            $content = $content -replace 'id="stat-rules">[^<]+<', "id=`"stat-rules`">$formattedRuleCount<"
            $content = $content -replace 'id="stat-mods">[^<]+<', "id=`"stat-mods`">$ModCount<"
            $content = $content -replace 'id="last-sync">[^<]+<', "id=`"last-sync`">$nowUtc<"

            # Trim trailing newlines and write exactly one single trailing newline (LF)
            $trimmedContent = $content.TrimEnd() + "`n"
            $utf8NoBom = [System.Text.UTF8Encoding]::new($false)
            [System.IO.File]::WriteAllText($IndexPath, $trimmedContent, $utf8NoBom)

            Write-Verbose "Updated $IndexPath with $formattedRuleCount rules and $ModCount mods."
        } catch {
            $lastError = $_
            Write-Warning "Failed to update $IndexPath stats: $($lastError.Exception.Message)"
        }
    }
}


function Get-ExclusionListDiff {
    <#
    .SYNOPSIS
        Computes sorted added and removed package IDs compared to a previous exclusion list file.
    #>
    [CmdletBinding()]
    param (
        [string[]]$CurrentList,
        [string]$PreviousFilePath
    )

    $added = @()
    $removed = @()

    if ($PreviousFilePath -and (Test-Path -Path $PreviousFilePath)) {
        try {
            $prevSet = [System.Collections.Generic.HashSet[string]]::new(
                [System.StringComparer]::OrdinalIgnoreCase
            )
            foreach ($line in (Get-Content -Path $PreviousFilePath -ErrorAction Stop)) {
                $trimmed = $line.Trim()
                if ($trimmed -and -not $trimmed.StartsWith("#")) {
                    $null = $prevSet.Add($trimmed)
                }
            }

            $currSet = [System.Collections.Generic.HashSet[string]]::new(
                [System.StringComparer]::OrdinalIgnoreCase
            )
            foreach ($item in $CurrentList) {
                $null = $currSet.Add($item)
                if (-not $prevSet.Contains($item)) {
                    $added += $item
                }
            }

            foreach ($oldItem in $prevSet) {
                if (-not $currSet.Contains($oldItem)) {
                    $removed += $oldItem
                }
            }
        } catch {
            $lastError = $_
            Write-Warning "Failed to read previous list at ${PreviousFilePath}: $($lastError.Exception.Message)"
        }
    }

    return [PSCustomObject]@{
        Added   = @($added | Sort-Object)
        Removed = @($removed | Sort-Object)
    }
}


function Update-ChangeHistoryJson {
    <#
    .SYNOPSIS
        Updates the rolling N-day change history JSON file with the latest run entry.
    #>
    [CmdletBinding()]
    param (
        [string]$PreviousHistoryPath,
        [string]$TargetHistoryPath,
        [System.Collections.IDictionary]$NewEntry,
        [int]$RetentionDays = 30
    )

    $cutoffUtc = [DateTimeOffset]::UtcNow.AddDays(-$RetentionDays)
    $entries = [System.Collections.Generic.List[object]]::new()
    $entries.Add($NewEntry)

    if ($PreviousHistoryPath -and (Test-Path -Path $PreviousHistoryPath)) {
        try {
            $rawJson = [System.IO.File]::ReadAllText($PreviousHistoryPath)
            if (-not [string]::IsNullOrWhiteSpace($rawJson)) {
                $parsed = $rawJson | ConvertFrom-Json -ErrorAction Stop
                foreach ($item in @($parsed)) {
                    if ($null -ne $item -and $item.timestamp) {
                        $parsedTime = [DateTimeOffset]::MinValue
                        if ([DateTimeOffset]::TryParse([string]$item.timestamp, [ref]$parsedTime)) {
                            if ($parsedTime.ToUniversalTime() -ge $cutoffUtc) {
                                $entries.Add($item)
                            }
                        }
                    }
                }
            }
        } catch {
            $lastError = $_
            Write-Warning "Failed to parse previous history at ${PreviousHistoryPath}: $($lastError.Exception.Message)"
        }
    }

    $targetDir = Split-Path -Path $TargetHistoryPath -Parent
    if ($targetDir -and -not (Test-Path -Path $targetDir)) {
        $null = New-Item -Path $targetDir -ItemType Directory -Force -ErrorAction Stop
    }

    $entryArray = $entries.ToArray()
    $jsonText = ConvertTo-Json -InputObject $entryArray -Depth 5
    if ($entryArray.Count -eq 1 -and -not $jsonText.TrimStart().StartsWith("[")) {
        $jsonText = "[" + $jsonText + "]"
    }
    $normalizedJson = ($jsonText -replace "\r?\n", "`n").TrimEnd() + "`n"
    $utf8NoBom = [System.Text.UTF8Encoding]::new($false)
    [System.IO.File]::WriteAllText($TargetHistoryPath, $normalizedJson, $utf8NoBom)
    Write-Verbose "Wrote $($entryArray.Count) history entries to $TargetHistoryPath."
}


function Write-GitHubStepSummary {
    <#
    .SYNOPSIS
        Writes a Markdown run summary with package diffs to GITHUB_STEP_SUMMARY.
    #>
    [CmdletBinding()]
    param (
        [string]$SummaryPath,
        [System.Collections.IDictionary]$Entry,
        [bool]$HasPreviousBaseline
    )

    if ([string]::IsNullOrWhiteSpace($SummaryPath)) {
        return
    }

    try {
        $lines = [System.Collections.Generic.List[string]]::new()
        $lines.Add("### Winget-AutoUpdate Exclusion List Build")
        $lines.Add("")
        $lines.Add("| Metric | Value |")
        $lines.Add("| --- | --- |")
        $lines.Add("| **Trigger** | ``$($Entry.trigger)`` |")
        $lines.Add("| **Total Excluded Rules** | **$("{0:N0}" -f $Entry.totalRules)** |")
        if ($HasPreviousBaseline) {
            $lines.Add("| **Changes vs. Previous** | **+$($Entry.addedCount)** added / **-$($Entry.removedCount)** removed |")
        } else {
            $lines.Add("| **Changes vs. Previous** | *Initial baseline (no previous list found)* |")
        }
        $lines.Add("| **Active Custom Mods** | $($Entry.activeMods) |")
        $lines.Add("| **Script Runtime** | $($Entry.scriptDurationSec)s (Build job: $($Entry.jobDurationSec)s) |")
        $lines.Add("| **Timestamp (UTC)** | $($Entry.timestamp) |")
        $lines.Add("")

        if ($Entry.addedCount -gt 0) {
            $lines.Add("<details><summary>Added Packages ($($Entry.addedCount))</summary>")
            $lines.Add("")
            foreach ($pkg in $Entry.added) {
                $lines.Add("- ``$pkg``")
            }
            $lines.Add("")
            $lines.Add("</details>")
            $lines.Add("")
        }

        if ($Entry.removedCount -gt 0) {
            $lines.Add("<details><summary>Removed Packages ($($Entry.removedCount))</summary>")
            $lines.Add("")
            foreach ($pkg in $Entry.removed) {
                $lines.Add("- ``$pkg``")
            }
            $lines.Add("")
            $lines.Add("</details>")
            $lines.Add("")
        }

        $summaryDir = Split-Path -Path $SummaryPath -Parent
        if ($summaryDir -and -not (Test-Path -Path $summaryDir)) {
            $null = New-Item -Path $summaryDir -ItemType Directory -Force -ErrorAction Stop
        }

        $markdown = ($lines -join "`n") + "`n"
        $utf8NoBom = [System.Text.UTF8Encoding]::new($false)
        [System.IO.File]::AppendAllText($SummaryPath, $markdown, $utf8NoBom)
    } catch {
        $lastError = $_
        Write-Warning "Failed to write GitHub step summary: $($lastError.Exception.Message)"
    }
}

#endregion Functions

#region Main Execution

$stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
$repoRoot = Split-Path -Path $PSScriptRoot -Parent

Write-Verbose "Starting Winget-AutoUpdate config update."

$isStagedBuild = -not [string]::IsNullOrWhiteSpace($SiteOutputDir)

if ($isStagedBuild) {
    Initialize-SiteStagingDirectory -RepoRoot $repoRoot -DestinationDir $SiteOutputDir
    $effectiveModsDir = Join-Path -Path $SiteOutputDir -ChildPath "mods"
    $effectiveOutputPath = Join-Path -Path $SiteOutputDir -ChildPath "list\excluded_apps.txt"
    $effectiveIndexPath = Join-Path -Path $SiteOutputDir -ChildPath "index.html"
} else {
    $effectiveModsDir = Join-Path -Path $repoRoot -ChildPath "mods"
    $effectiveOutputPath = $OutputPath
    $effectiveIndexPath = Join-Path -Path $repoRoot -ChildPath "index.html"
}

$effectiveHistoryPath = if (-not [string]::IsNullOrWhiteSpace($HistoryOutputPath)) {
    $HistoryOutputPath
} else {
    Join-Path -Path (Split-Path -Path $effectiveOutputPath -Parent) -ChildPath "history.json"
}

# Step 1: Sync WAU Default Mods & Update mods/index.html
$fallbackModsMirrorDir = if ($isStagedBuild -and $SyncFallbacksToRepo) {
    Join-Path -Path $repoRoot -ChildPath "mods"
} else {
    ""
}
Sync-WauDefaultMods -ModsDirectory $effectiveModsDir -Token $GitHubToken -FallbackMirrorDir $fallbackModsMirrorDir
Update-WauModsIndex -ModsDirectory $effectiveModsDir

# Step 2: Build 3-Layer Excluded Apps List
Write-Verbose "Generating excluded_apps.txt list."

$readOnlyCache = $isStagedBuild -and -not $SyncFallbacksToRepo
$layer1 = Get-WauDefaultExclusions -LocalCachePath $CachePath -ReadOnlyCache:$readOnlyCache
$layer2 = Get-UserExclusions -FilePath $UserExcludedAppsPath
$layer3 = Get-RecentWingetPkgsUpdates -Days $DaysThreshold -Token $GitHubToken

$combinedSet = [System.Collections.Generic.HashSet[string]]::new(
    [System.StringComparer]::OrdinalIgnoreCase
)

foreach ($item in $layer1) {
    $trimmed = $item.Trim()
    if ($trimmed -and -not $trimmed.StartsWith("#")) {
        $null = $combinedSet.Add($trimmed)
    }
}

foreach ($item in $layer2) {
    $trimmed = $item.Trim()
    if ($trimmed -and -not $trimmed.StartsWith("#")) {
        $null = $combinedSet.Add($trimmed)
    }
}

foreach ($item in $layer3) {
    $trimmed = $item.Trim()
    if ($trimmed -and -not $trimmed.StartsWith("#")) {
        $null = $combinedSet.Add($trimmed)
    }
}

$sortedList = @($combinedSet | Sort-Object)

$outputDir = Split-Path -Path $effectiveOutputPath -Parent
if (-not (Test-Path -Path $outputDir)) {
    $null = New-Item -Path $outputDir -ItemType Directory -Force -ErrorAction Stop
}

$text = ($sortedList -join "`r`n") + "`r`n"
$utf8NoBom = [System.Text.UTF8Encoding]::new($false)
[System.IO.File]::WriteAllText($effectiveOutputPath, $text, $utf8NoBom)
Write-Verbose "Successfully wrote $($sortedList.Count) excluded app rules to $effectiveOutputPath."

# Step 3: Update Dynamic Stats in index.html (count only custom user mods)
$activeModCount = (Get-ChildItem -Path $effectiveModsDir -File | Where-Object {
    $_.Name -ne "index.html" -and $_.Name -ne "README.md" -and -not $_.Name.StartsWith("_")
}).Count
Update-WauSiteIndex -IndexPath $effectiveIndexPath -RuleCount $sortedList.Count -ModCount $activeModCount

# Step 4: Diff, Runtime Measurement, Rolling 30-Day History & Job Summary
$hasPreviousBaseline = ($PreviousListPath -and (Test-Path -Path $PreviousListPath))
$diff = Get-ExclusionListDiff -CurrentList $sortedList -PreviousFilePath $PreviousListPath

$stopwatch.Stop()
$scriptDurationSec = [Math]::Round($stopwatch.Elapsed.TotalSeconds, 1)
$nowEpoch = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() / 1000.0
$jobDurationSec = if ($JobStartEpoch -gt 0) {
    [Math]::Round([Math]::Max($scriptDurationSec, $nowEpoch - $JobStartEpoch), 1)
} else {
    $scriptDurationSec
}

$historyEntry = [ordered]@{
    timestamp         = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")
    trigger           = $TriggerSource
    scriptDurationSec = $scriptDurationSec
    jobDurationSec    = $jobDurationSec
    totalRules        = $sortedList.Count
    activeMods        = $activeModCount
    addedCount        = $diff.Added.Count
    removedCount      = $diff.Removed.Count
    added             = @($diff.Added)
    removed           = @($diff.Removed)
}

Update-ChangeHistoryJson `
    -PreviousHistoryPath $PreviousHistoryPath `
    -TargetHistoryPath $effectiveHistoryPath `
    -NewEntry $historyEntry `
    -RetentionDays $HistoryRetentionDays

Write-GitHubStepSummary `
    -SummaryPath $SummaryOutputPath `
    -Entry $historyEntry `
    -HasPreviousBaseline $hasPreviousBaseline

#endregion Main Execution
