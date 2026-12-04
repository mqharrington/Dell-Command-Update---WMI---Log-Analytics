

clear-host

$Namespace = 'root\Dell\PlatformUpdateEvents'

try { $Events = Get-CimInstance -Namespace $Namespace -ClassName 'UpdateEvents' -ErrorAction Stop

if (-not $Events) {
    Write-Host "No update events found." -ForegroundColor Yellow
}
else {
    Write-Host "Found $($Events.Count) update event(s):" -ForegroundColor Green
    $Events | Format-List *
    # Or:
    # $Events | Format-Table -AutoSize
}
} catch { Write-Host "Failed to query WMI: $($_.Exception.Message)" -ForegroundColor Red Write-Host "Make sure Dell Command | Update is installed and you're running as Administrator." -ForegroundColor Yellow }



