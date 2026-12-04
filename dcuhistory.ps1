Clear-Host

<#
 .AUTHORS
  Skip Braun / Matt Harrington

 .SYNOPSIS
    Collect Dell Command | Update history from the local WMI, write that data to the registry, then send it to Azure Log Analytics.

 .DESCRIPTION
    1. Collects DCU history from WMI + catalog and writes it to:
       HKLM:\SOFTWARE\DELL\UpdateService\UpdateHistory
    2. Reads that registry data and sends it to Azure Log Analytics
       via the Logs Ingestion API (DCE + DCR).

 .NOTES
    DIY script – not supported by Dell. Use at your own risk.
    Rotate the client secret; it is currently hardcoded.

    ALWAYS TEST FIRST !!!!
#>

# =============================================================================
# FUNCTION: Write-Log
# Writes a timestamped message to a log file and creates the log directory if needed.
# =============================================================================
function Write-Log {
    param (
        [string]$Message,
        [ValidateSet("INFO", "WARNING", "ERROR")]
        [string]$LogType = "INFO",
        [string]$LogFilePath = "C:\Logs\DCUREGWMILAW.log"
    )

    $logDirectory = [System.IO.Path]::GetDirectoryName($LogFilePath)
    if (!(Test-Path -Path $logDirectory)) {
        New-Item -ItemType Directory -Path $logDirectory -Force | Out-Null
    }

    $timestamp = Get-Date -Format "MM/dd/yyyy HH:mm:ss"
    $logEntry = "$timestamp [$LogType] - $Message"
    Add-Content -Path $LogFilePath -Value $logEntry
}

# =============================================================================
# SECTION: Dell Command | Update installation check
# Verifies that Dell Command | Update is installed before continuing.
# Exits cleanly if it is not found.
# =============================================================================
$DcuPaths = @(
    'C:\Program Files\Dell\CommandUpdate\dcu-cli.exe',
    'C:\Program Files (x86)\Dell\CommandUpdate\dcu-cli.exe',
    'C:\Program Files\Dell\CommandUpdate\dcu.exe'
)

$DcuInstalled = $false
$FoundPath = $null

foreach ($path in $DcuPaths) {
    if (Test-Path -LiteralPath $path -PathType Leaf) {
        $DcuInstalled = $true
        $FoundPath = $path
        break
    }
}

if ($DcuInstalled) {
    Write-Host "Dell Command | Update found: $FoundPath" -ForegroundColor Green
    Write-Log -LogType "INFO" -Message "Dell Command | Update is installed: $FoundPath"
}
else {
    Write-Host "Dell Command | Update is not installed. Exiting." -ForegroundColor Yellow
    Write-Log -LogType "WARNING" -Message "Dell Command | Update is not installed. Exiting script."
    exit 0
}


Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# =============================================================================
# =============================================================================
# SECTION: Log Analytics configuration
# Azure AD app credentials and Data Collection Endpoint / Rule settings.
# =============================================================================

# -----------------------------------------------------------------------------
# Tenant ID
# How to get it:
# 1. Go to https://portal.azure.com
# 2. Search for "Microsoft Entra ID" (or "Azure Active Directory")
# 3. On the Overview page, copy the "Tenant ID"
# -----------------------------------------------------------------------------
$TenantId        = ""

# -----------------------------------------------------------------------------
# Client ID (Application ID)
# How to get it:
# 1. In Azure portal, go to Microsoft Entra ID → App registrations
# 2. Create a new registration (or open an existing one)
# 3. On the Overview page, copy the "Application (client) ID"
# Note: This app must have the "Monitoring Metrics Publisher" role on the
#       Data Collection Rule (or on the resource group / subscription).
# -----------------------------------------------------------------------------
$ClientId        = ""

# -----------------------------------------------------------------------------
# Client Secret
# How to get it:
# 1. In the same App registration, go to Certificates & secrets
# 2. Click "New client secret"
# 3. Add a description and choose an expiration
# 4. Click Add, then immediately copy the secret VALUE (you can only see it once)
# Important: Rotate this secret regularly. Do not commit it to source control.
# -----------------------------------------------------------------------------
$ClientSecret    = ""

# -----------------------------------------------------------------------------
# Data Collection Endpoint (DCE) URI
# How to get it:
# 1. In Azure portal, search for "Data collection endpoints"
# 2. Open your DCE (or create one if you don't have one)
# 3. On the Overview page, copy the "Logs Ingestion" endpoint URI
#    Example: https://your-dce-name.region.ingest.monitor.azure.com
# -----------------------------------------------------------------------------
$DceUri          = ""

# -----------------------------------------------------------------------------
# Data Collection Rule (DCR) Immutable ID
# How to get it:
# 1. In Azure portal, search for "Data collection rules"
# 2. Open your DCR
# 3. On the Overview page, copy the "Immutable Id" (starts with "dcr-")
# Note: The DCR must be linked to the DCE above, and it must have a stream
#       declaration for "Custom-DCUHistory_CL" with the expected columns.
# -----------------------------------------------------------------------------
$DcrImmutableId  = ""


# Stream name (do not change — this must match the stream defined in your DCR)
$StreamName      = "Custom-DCUHistory_CL"
# =============================================================================

OR you can define all of the above in this section  


<#
$TenantId        = ""
$ClientId        = ""
$ClientSecret    = ""    
$DceUri          = ""
$DcrImmutableId  = ""
$StreamName      = "Custom-DCUHistory_CL"


#>


# =============================================================================
# SECTION: DCU / Registry paths and lookup tables
# Paths used by Skip’s collection logic and human-readable mappings for codes.
# =============================================================================
$Source        = 'C:\ProgramData\Dell\updateservice\temp*'
$Destination   = 'C:\ProgramData\Dell\UpdateHistory'
$DirectoryPath = 'C:\ProgramData\Dell\UpdateHistory\Temp'
$Namespace     = 'root\Dell\PlatformUpdateEvents'
$RegistryPath  = 'HKLM:\SOFTWARE\DELL\UpdateService\UpdateHistory'

$ComponentTypes = @{
    1 = 'BIOS'
    2 = 'Driver'
    3 = 'Firmware'
    4 = 'Applications'
    5 = 'Utilities'
}

$EventTypes = @{
    0 = 'Update Completed'
    1 = 'Update Failed'
    2 = 'BIOS Updated'
}

$ReturnCodes = @{
     0 = 'SUCCESS'
     1 = 'ERROR'
     2 = 'REBOOT_REQUIRED'
     3 = 'DEP_SOFT_ERROR'
     4 = 'DEP_HARD_ERROR'
     5 = 'PLATFORM_UNSUPPORTED'
     6 = 'REBOOTING_SYSTEM'
     7 = 'PASSWORD_REQUIRED'
     8 = 'NO_DOWNGRADE'
     9 = 'REBOOT_UPDATE_PENDING'
    10 = 'INVALID_CMDLINE_SPEC'
    11 = 'UNKNOWN_OPTION'
    12 = 'AUTHORIZATION_LEVEL'
}

# =============================================================================
# FUNCTION: Copy-UpdateServiceFiles
# Copies Dell’s temporary update service files to a working directory so the
# catalog XML files can be parsed.
# =============================================================================
function Copy-UpdateServiceFiles {
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)][string]$Source,
        [Parameter(Mandatory)][string]$Destination
    )
    if (-not (Test-Path -LiteralPath 'C:\ProgramData\Dell\updateservice')) {
        throw 'Dell UpdateService source directory does not exist.'
    }
    if (-not (Test-Path -LiteralPath $Destination -PathType Container)) {
        New-Item -Path $Destination -ItemType Directory -Force | Out-Null
    }
    Copy-Item -Path $Source -Destination $Destination -Recurse -Force -ErrorAction Stop
}

# =============================================================================
# FUNCTION: Get-DellManifestPath
# Opens the Dell CatalogIndexPC.xml and finds the correct catalog manifest
# path for the local computer’s model.
# =============================================================================
function Get-DellManifestPath {
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)][string]$Model,
        [Parameter(Mandatory)][string]$XmlPath
    )
    if (-not (Test-Path -LiteralPath $XmlPath -PathType Leaf)) {
        throw "Catalog index was not found: $XmlPath"
    }
    $Xml = New-Object System.Xml.XmlDocument
    $Xml.Load($XmlPath)
    $NamespaceManager = New-Object System.Xml.XmlNamespaceManager($Xml.NameTable)
    $NamespaceManager.AddNamespace('d', 'openmanage/cm/dm')
    $Manifests = $Xml.SelectNodes('//d:ManifestInformation', $NamespaceManager)
    foreach ($Manifest in $Manifests) {
        $Display = $Manifest.SelectSingleNode('d:Display', $NamespaceManager)
        if ($Display -and $Display.InnerText.Trim().IndexOf($Model, [System.StringComparison]::OrdinalIgnoreCase) -ge 0) {
            return $Manifest.GetAttribute('path')
        }
    }
    throw "No Dell catalog manifest was found for model: $Model"
}

# =============================================================================
# FUNCTION: Import-ComponentLookup
# Parses a Dell catalog XML file and builds a hashtable of release IDs
# to display name, vendor version, and release date.
# =============================================================================
function Import-ComponentLookup {
    [CmdletBinding()]
    param ([Parameter(Mandatory)][string]$XmlPath)
    if (-not (Test-Path -LiteralPath $XmlPath -PathType Leaf)) {
        throw "Catalog XML was not found: $XmlPath"
    }
    [xml]$Xml = Get-Content -LiteralPath $XmlPath -Raw -ErrorAction Stop
    $Lookup = @{}
    $Components = $Xml.SelectNodes("//*[local-name()='SoftwareComponent']")
    foreach ($Component in $Components) {
        $ReleaseId = $Component.GetAttribute('releaseID')
        if ([string]::IsNullOrWhiteSpace($ReleaseId)) { continue }
        $NameNode = $Component.SelectSingleNode("./*[local-name()='Name']")
        $Display = if ($NameNode) { $NameNode.InnerText.Trim() } else { $Component.GetAttribute('Name') }
        $Lookup[$ReleaseId] = [PSCustomObject]@{
            Display       = $Display
            VendorVersion = $Component.GetAttribute('vendorVersion')
            releaseDate   = $Component.GetAttribute('releaseDate')
        }
    }
    return $Lookup
}

# =============================================================================
# FUNCTION: Remove-Folder
# Safely deletes a folder and all of its contents (used for cleanup).
# =============================================================================
function Remove-Folder {
    [CmdletBinding()]
    param ([Parameter(Mandatory)][string]$FolderPath)
    if (-not (Test-Path -LiteralPath $FolderPath -PathType Container)) { return $true }
    Remove-Item -LiteralPath $FolderPath -Recurse -Force -ErrorAction Stop
    return $true
}

# =============================================================================
# FUNCTION: ConvertTo-SafeRegistryName
# Removes characters that are illegal in registry key names so a release ID
# can be used as a subkey name.
# =============================================================================
function ConvertTo-SafeRegistryName {
    param ([AllowNull()][string]$Value)
    if ([string]::IsNullOrWhiteSpace($Value)) { return 'UnknownUpdate' }
    return ($Value -replace '[\/:*?"<>|]', '_')
}

# =============================================================================
# FUNCTION: Write-RegistryProperties
# Creates a registry key (if needed) and writes a set of name/value pairs
# to it. Uses DWord for boolean-style values and String for everything else.
# =============================================================================
function Write-RegistryProperties {
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][hashtable]$Properties
    )
    if (-not (Test-Path -LiteralPath $Path -PathType Container)) {
        New-Item -Path $Path -ItemType Directory -Force | Out-Null
    }

    Write-Host "`nWriting to registry key: $Path" -ForegroundColor Cyan
    foreach ($Property in $Properties.GetEnumerator()) {
        $PropertyType = if ($Property.Name -in @('Successful', 'RebootRequired')) { 'DWord' } else { 'String' }
        New-ItemProperty -Path $Path -Name $Property.Name -Value $Property.Value -PropertyType $PropertyType -Force | Out-Null
        Write-Host "  $($Property.Name) = $($Property.Value)" -ForegroundColor Gray
    }
}

# =============================================================================
# FUNCTION: Get-BearerToken
# Requests an OAuth2 bearer token from Azure AD using client credentials
# for the Logs Ingestion API.
# =============================================================================
function Get-BearerToken {
    param($TenantId, $ClientId, $ClientSecret)
    $body = @{
        client_id     = $ClientId
        scope         = "https://monitor.azure.com/.default"
        client_secret = $ClientSecret
        grant_type    = "client_credentials"
    }
    $tokenResponse = Invoke-RestMethod -Method Post `
        -Uri "https://login.microsoftonline.com/$TenantId/oauth2/v2.0/token" `
        -Body $body `
        -ContentType "application/x-www-form-urlencoded"
    return $tokenResponse.access_token
}

# =============================================================================
# FUNCTION: Send-LogAnalyticsData
# Posts a JSON payload to the Azure Logs Ingestion API using the supplied
# Data Collection Endpoint, DCR, and stream name.
# =============================================================================
function Send-LogAnalyticsData {
    param($DceUri, $DcrImmutableId, $StreamName, $JsonBody, $BearerToken)
    $uri = "$DceUri/dataCollectionRules/$DcrImmutableId/streams/${StreamName}?api-version=2023-01-01"
    $headers = @{
        "Authorization" = "Bearer $BearerToken"
        "Content-Type"  = "application/json"
    }
    try {
        $response = Invoke-WebRequest -Uri $uri -Method Post -Body $JsonBody -Headers $headers -UseBasicParsing
        return $response.StatusCode
    }
    catch {
        $statusCode = $_.Exception.Response.StatusCode.value__
        Write-Host "Status: $statusCode" -ForegroundColor Red
        $errorBody = $_.ErrorDetails.Message
        if (-not $errorBody -and $_.Exception.Response) {
            $errorBody = $_.Exception.Response.Content.ReadAsStringAsync().Result
        }
        Write-Host "Response body:" -ForegroundColor Yellow
        Write-Host $errorBody
        return $null
    }
}

# =============================================================================
# FUNCTION: Get-SafeProp
# Safely retrieves a property from an object. Returns $null if the object
# or property does not exist (avoids errors on missing registry values).
# =============================================================================
function Get-SafeProp {
    param($Props, [string]$Name)
    if ($null -eq $Props) { return $null }
    if ($Props.PSObject.Properties.Name -contains $Name) {
        return $Props.$Name
    }
    return $null
}

# =============================================================================
# PART 1: WMI + Catalog XML → Registry
# Skip’s collection logic. Reads update events from WMI, enriches them with
# catalog data, and writes one registry subkey per update.
# =============================================================================
Write-Host "=== Collecting Dell Command Update history from WMI ===" -ForegroundColor Cyan
Write-Log -LogType "INFO" -Message "Starting WMI collection and registry write"

try {
    Copy-UpdateServiceFiles -Source $Source -Destination $Destination

    $ComputerInfo = Get-CimInstance -ClassName Win32_ComputerSystem -ErrorAction Stop
    $BiosInfo     = Get-CimInstance -ClassName Win32_BIOS -ErrorAction Stop

    $LocalPCModel = [string]$ComputerInfo.Model
    $ServiceTag   = [string]$BiosInfo.SerialNumber

    $CatalogIndexPath = Join-Path -Path $DirectoryPath -ChildPath 'CatalogIndexPC.xml'
    $ManifestPath = Get-DellManifestPath -Model $LocalPCModel -XmlPath $CatalogIndexPath

    if ([string]::IsNullOrWhiteSpace($ManifestPath)) {
        throw "Manifest path is empty for model: $LocalPCModel"
    }

    $CatalogFile = [System.IO.Path]::GetFileNameWithoutExtension($ManifestPath) + '.xml'
    $CatalogPath = Join-Path -Path $DirectoryPath -ChildPath $CatalogFile

    $ComponentLookup = Import-ComponentLookup -XmlPath $CatalogPath

    if (-not (Test-Path -LiteralPath $RegistryPath -PathType Container)) {
        New-Item -Path $RegistryPath -ItemType Directory -Force | Out-Null
    }

    $Events = @(Get-CimInstance -Namespace $Namespace -ClassName 'UpdateEvents' -ErrorAction Stop)

    if ($Events.Count -eq 0) {
        Write-Host 'No update events found.' -ForegroundColor Yellow
        Write-Log -LogType "WARNING" -Message "No update events found in WMI"
    }
    else {
        foreach ($UpdateEvent in $Events) {
            $ReleaseId           = [string]$UpdateEvent.SWBReleaseID
            $ReturnCodeValue     = [int]$UpdateEvent.ExecutionReturnCode
            $ComponentTypeValue  = [int]$UpdateEvent.ComponentType
            $EventTypeValue      = [int]$UpdateEvent.EventType

            $Metadata = $null
            if (-not [string]::IsNullOrWhiteSpace($ReleaseId)) {
                $Metadata = $ComponentLookup[$ReleaseId]
            }

            $Display       = if ($Metadata) { [string]$Metadata.Display } else { '' }
            $VendorVersion = if ($Metadata) { [string]$Metadata.VendorVersion } else { '' }
            $ReleaseDate   = if ($Metadata) { [string]$Metadata.releaseDate } else { '' }

            $Successful     = $ReturnCodeValue -eq 0
            $RebootRequired = $ReturnCodeValue -in @(2, 6, 9)

            $SafeUpdateID = ConvertTo-SafeRegistryName -Value $ReleaseId
            $EventRegistryPath = Join-Path -Path $RegistryPath -ChildPath $SafeUpdateID

            $RegistryProperties = @{
                ComputerName   = $env:COMPUTERNAME
                'Service Tag'  = $ServiceTag
                UpdateID       = $ReleaseId
                Component      = [string]$ComponentTypes[$ComponentTypeValue]
                EventStatus    = [string]$EventTypes[$EventTypeValue]
                ReturnCode     = [string]$ReturnCodes[$ReturnCodeValue]
                Successful     = [int]$Successful
                RebootRequired = [int]$RebootRequired
                RecordedAt     = (Get-Date).ToString('o')
                Display        = $Display
                VendorVersion  = $VendorVersion
                ReleaseDate    = $ReleaseDate
            }

            Write-RegistryProperties -Path $EventRegistryPath -Properties $RegistryProperties
        }
        Write-Host "`nWrote $($Events.Count) update record(s) to registry." -ForegroundColor Green
        Write-Log -LogType "INFO" -Message "Wrote $($Events.Count) update record(s) to registry"
    }
}
catch {
    Write-Error "Unable to process Dell update history: $($_.Exception.Message)"
    Write-Log -LogType "ERROR" -Message "Unable to process Dell update history: $($_.Exception.Message)"
}

# Cleanup temporary catalog files
try {
    Remove-Folder -FolderPath $Destination | Out-Null
}
catch {
    Write-Warning "Cleanup failed for '$Destination': $($_.Exception.Message)"
    Write-Log -LogType "WARNING" -Message "Cleanup failed for '$Destination': $($_.Exception.Message)"
}

# Brief pause so the registry writes are fully flushed
Write-Host "`nPausing 2 seconds..." -ForegroundColor DarkGray
Start-Sleep -Seconds 2

# =============================================================================
# PART 2: Registry → Azure Log Analytics
# Reads every subkey under the UpdateHistory registry path and posts the
# data to the Logs Ingestion API. This section does not touch WMI or XML.
# =============================================================================
Write-Host "`n=== Reading registry and sending to Log Analytics ===" -ForegroundColor Cyan
Write-Log -LogType "INFO" -Message "Starting registry-to-Log-Analytics send"

if (-not (Test-Path $RegistryPath)) {
    Write-Host "Registry path not found: $RegistryPath" -ForegroundColor Red
    Write-Log -LogType "ERROR" -Message "Registry path not found: $RegistryPath"
    exit 1
}

$subKeys = Get-ChildItem -Path $RegistryPath -ErrorAction SilentlyContinue

if (-not $subKeys) {
    Write-Host "No update history entries found in the registry." -ForegroundColor Yellow
    Write-Log -LogType "WARNING" -Message "No update history entries found in the registry."
    exit 0
}

$records = foreach ($key in $subKeys) {
    $props = Get-ItemProperty -Path $key.PSPath -ErrorAction SilentlyContinue

    [PSCustomObject]@{
        TimeGenerated  = (Get-Date).ToUniversalTime().ToString("o")
        ComputerName   = Get-SafeProp $props "ComputerName"
        ServiceTag     = Get-SafeProp $props "Service Tag"
        UpdateID       = Get-SafeProp $props "UpdateID"
        Component      = Get-SafeProp $props "Component"
        EventStatus    = Get-SafeProp $props "EventStatus"
        ReturnCode     = Get-SafeProp $props "ReturnCode"
        RebootRequired = if ((Get-SafeProp $props "RebootRequired")) { 1 } else { 0 }
        Display        = Get-SafeProp $props "Display"
        VendorVersion  = Get-SafeProp $props "VendorVersion"
        ReleaseDate    = Get-SafeProp $props "ReleaseDate"
        Successful     = if ((Get-SafeProp $props "Successful")) { 1 } else { 0 }
        RecordedAt     = Get-SafeProp $props "RecordedAt"
    }
}

if ($records) {
    $json = $records | ConvertTo-Json -Depth 4 -Compress

    Write-Host "Getting bearer token..." -ForegroundColor Cyan
    $token = Get-BearerToken -TenantId $TenantId -ClientId $ClientId -ClientSecret $ClientSecret

    Write-Host "Sending $($records.Count) record(s) from registry..." -ForegroundColor Cyan
    $status = Send-LogAnalyticsData -DceUri $DceUri -DcrImmutableId $DcrImmutableId -StreamName $StreamName -JsonBody $json -BearerToken $token

    if ($status -eq 204 -or $status -eq 200) {
        Write-Host "Success. HTTP status: $status" -ForegroundColor Green
        Write-Host "Table: DCUHistory_CL" -ForegroundColor Cyan
        Write-Log -LogType "INFO" -Message "Successfully sent $($records.Count) record(s). Status: $status"
    }
    else {
        Write-Host "Failed. HTTP status: $status" -ForegroundColor Red
        Write-Log -LogType "ERROR" -Message "Failed to send data. Status: $status"
    }
}
else {
    Write-Host "No records to send." -ForegroundColor Yellow
    Write-Log -LogType "WARNING" -Message "No records to send."
}