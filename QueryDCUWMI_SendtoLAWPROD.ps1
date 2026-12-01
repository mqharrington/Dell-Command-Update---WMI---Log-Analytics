Clear-Host

<#
    .AUTHOR
    Matt Harrington

    .SYNOPSIS
        Collect history data from Dell Command | Update via WMI

    .DESCRIPTION
        Queries the local WMI (Get-CimClass -Namespace root\Dell\PlatformUpdateEvents) for Dell Commaqnd Update historical information.
        Then it gets the readable display name for each update from the local DCU .cab files
        Once that is complete it uploads all data to Log Analytics in Azure.

    .NOTES
        This script is provided solely as an illustrative example and is not an officially supported Dell production script. It has not been validated, tested, or approved
        for production use. You assume full responsibility for reviewing, testing, adapting, and validating this script in a non-production environment before deployment.
        Use in production is at your own risk. No warranty or support is provided.

    .Version
    4.2.2


#>



$WorkspaceId  = "c233fa17-e78a-4d91-9f9b-c26b60f965a4"
$SharedKey    = "YuO3J3N310Xe9tDmLn61QDznDqC8VBJsb2SiNbnsfmnyUxHlLUuDSRVOIcXb5qlfbXH1kv7cFBoulrCMT2e2PA=="
$LogType      = "DellDCUActivityLog"

$ActivityLogPath = "C:\ProgramData\Dell\UpdateService\Log\Activity.log"

# Set to a number (e.g. 7) to keep the last X days, or $null for most recent run only
$DaysBack = 1

function Send-LogAnalyticsData {
    param($WorkspaceId, $SharedKey, $LogType, $JsonBody)
    $method = "POST"; $contentType = "application/json"; $resource = "/api/logs"
    $rfc1123date = [DateTime]::UtcNow.ToString("r")
    $contentLength = $JsonBody.Length
    $stringToHash = "$method`n$contentLength`n$contentType`nx-ms-date:$rfc1123date`n$resource"
    $bytesToHash = [Text.Encoding]::UTF8.GetBytes($stringToHash)
    $keyBytes = [Convert]::FromBase64String($SharedKey)
    $hmac = New-Object System.Security.Cryptography.HMACSHA256
    $hmac.Key = $keyBytes
    $encodedHash = [Convert]::ToBase64String($hmac.ComputeHash($bytesToHash))
    $authorization = "SharedKey ${WorkspaceId}:${encodedHash}"
    $uri = "https://${WorkspaceId}.ods.opinsights.azure.com${resource}?api-version=2016-04-01"
    $headers = @{
        "Authorization"        = $authorization
        "Log-Type"             = $LogType
        "x-ms-date"            = $rfc1123date
        "time-generated-field" = "RecordedAt"
    }
    (Invoke-WebRequest -Uri $uri -Method $method -ContentType $contentType -Headers $headers -Body $JsonBody -UseBasicParsing).StatusCode
}

# --- Parse Activity.log ---
if (-not (Test-Path $ActivityLogPath)) {
    Write-Error "Activity.log not found at $ActivityLogPath"
    exit 1
}

[xml]$log = Get-Content -Path $ActivityLogPath -Raw -ErrorAction Stop
$entries = $log.SelectNodes("//LogEntry")

if (-not $entries -or $entries.Count -eq 0) {
    Write-Host "No LogEntry nodes found." -ForegroundColor Yellow
    exit 0
}

$parsed = foreach ($entry in $entries) {
    $tsText = $entry.timestamp
    if (-not $tsText) { continue }

    try {
        $dt = [DateTimeOffset]::Parse($tsText).UtcDateTime
    }
    catch { continue }

    [PSCustomObject]@{
        Timestamp = $dt
        Level     = $entry.level
        Source    = $entry.source
        Message   = $entry.message
        Data      = $entry.data
        Trace     = $entry.trace
    }
}

$parsed = $parsed | Where-Object { $_ } | Sort-Object Timestamp

if (-not $parsed) {
    Write-Host "No parseable entries found." -ForegroundColor Yellow
    exit 0
}

# --- Filter to most recent run or last X days ---
if ($DaysBack) {
    $cutoff = (Get-Date).ToUniversalTime().AddDays(-$DaysBack)
    $filtered = $parsed | Where-Object { $_.Timestamp -ge $cutoff }
    Write-Host "Keeping entries from the last $DaysBack days" -ForegroundColor Cyan
}
else {
    # Most recent continuous run (stop at a gap > 30 minutes)
    $newest = ($parsed | Select-Object -Last 1).Timestamp
    $filtered = [System.Collections.Generic.List[object]]::new()
    $current = $newest

    for ($i = $parsed.Count - 1; $i -ge 0; $i--) {
        $entry = $parsed[$i]
        $gap = ($current - $entry.Timestamp).TotalMinutes
        if ($gap -gt 30 -and $filtered.Count -gt 0) { break }
        $filtered.Insert(0, $entry)
        $current = $entry.Timestamp
    }
    Write-Host "Keeping entries from the most recent DCU run (ending $($newest.ToString('u')))" -ForegroundColor Cyan
}

if (-not $filtered -or $filtered.Count -eq 0) {
    Write-Host "No entries matched the filter." -ForegroundColor Yellow
    exit 0
}

$ServiceTag = (Get-CimInstance -ClassName Win32_BIOS -ErrorAction SilentlyContinue).SerialNumber

$records = foreach ($item in $filtered) {
    [PSCustomObject]@{
        ComputerName = $env:COMPUTERNAME
        ServiceTag   = $ServiceTag
        Timestamp    = $item.Timestamp.ToString("o")
        Level        = $item.Level
        Source       = $item.Source
        Message      = $item.Message
        Data         = $item.Data
        RecordedAt   = (Get-Date).ToUniversalTime().ToString("o")
    }
}

if ($records) {
    $json = $records | ConvertTo-Json -Depth 5 -Compress
    $status = Send-LogAnalyticsData -WorkspaceId $WorkspaceId -SharedKey $SharedKey -LogType $LogType -JsonBody $json
    Write-Host "Sent $($records.Count) activity record(s). HTTP status: $status" -ForegroundColor Green
    Write-Host "Table name: ${LogType}_CL" -ForegroundColor Cyan
}