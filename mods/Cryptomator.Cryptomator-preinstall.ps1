#requires -Version 5.1

<#
.SYNOPSIS
    Waits for Cryptomator write activity to become idle before stopping it for Winget updates.
#>

$processName = "Cryptomator"
$idleSecondsRequired = 3
$maxWaitSeconds = 60

function Get-CryptomatorWriteBytes {
    $processes = @(Get-CimInstance -ClassName Win32_Process -Filter "Name='Cryptomator.exe'" -ErrorAction SilentlyContinue)
    if ($processes.Count -eq 0) {
        return $null
    }

    [uint64]$totalBytes = 0
    foreach ($proc in $processes) {
        if ($null -ne $proc.WriteTransferCount) {
            $totalBytes += [uint64]$proc.WriteTransferCount
        }
    }
    return $totalBytes
}

Write-Host "Winget preparation: Waiting for Cryptomator write activity to stop..."

$previousBytes = Get-CryptomatorWriteBytes
if ($null -eq $previousBytes) {
    exit 0
}

$stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
$idleTicks = 0

while ($idleTicks -lt $idleSecondsRequired) {
    if ($stopwatch.Elapsed.TotalSeconds -ge $maxWaitSeconds) {
        Write-Host "Timeout ($maxWaitSeconds s) reached while Cryptomator is still actively writing. Skipping update."
        return $false
    }

    Start-Sleep -Seconds 1
    $currentBytes = Get-CryptomatorWriteBytes
    if ($null -eq $currentBytes) {
        break
    }

    if ($currentBytes -eq $previousBytes) {
        $idleTicks++
    } else {
        $idleTicks = 0
        Write-Host "Files are still being encrypted... ($currentBytes bytes)"
    }

    $previousBytes = $currentBytes
}

Write-Host "Stopping $processName for update..."
Stop-Process -Name $processName -Force -ErrorAction SilentlyContinue
Write-Host "Ready for Winget update."
