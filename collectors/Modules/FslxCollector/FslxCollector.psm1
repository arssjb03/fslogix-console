#Requires -Version 7.6
<#
    FslxCollector - shared helpers for the FSLogix Console collectors (design v1.0).
    No Az modules: everything is plain REST with managed-identity tokens, which keeps
    cold starts fast on Flex Consumption and keeps the code readable for the team.

    All functions are READ-ONLY against FSLogix storage. Nothing here can write,
    delete or close handles. Results go to Azure SQL, agent data comes from Log Analytics.
#>

Set-StrictMode -Version Latest

$script:TokenCache = @{}
$script:FileApiVersion = '2025-05-05'

# ---------------------------------------------------------------------------
# Auth
# ---------------------------------------------------------------------------
function Get-FslxToken {
    <#
    .SYNOPSIS  Gets an Entra token for the collector's user-assigned managed identity.
    .PARAMETER Resource  e.g. https://storage.azure.com, https://monitor.azure.com
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Resource)

    $cached = $script:TokenCache[$Resource]
    if ($cached -and $cached.ExpiresOn -gt (Get-Date).ToUniversalTime().AddMinutes(5)) {
        return $cached.Token
    }

    if ($env:IDENTITY_ENDPOINT) {
        $uri = "{0}?resource={1}&api-version=2019-08-01&client_id={2}" -f $env:IDENTITY_ENDPOINT, [uri]::EscapeDataString($Resource), $env:FSLX_MI_CLIENT_ID
        $resp = Invoke-RestMethod -Method Get -Uri $uri -Headers @{ 'X-IDENTITY-HEADER' = $env:IDENTITY_HEADER }
        $token = $resp.access_token
        $expires = [DateTimeOffset]::FromUnixTimeSeconds([long]$resp.expires_on).UtcDateTime
    }
    else {
        # Local development: use the signed-in Azure CLI account
        $raw = az account get-access-token --resource $Resource --output json | ConvertFrom-Json
        if (-not $raw) { throw "No managed identity endpoint and 'az account get-access-token' failed for $Resource" }
        $token = $raw.accessToken
        $expires = ([datetime]$raw.expiresOn).ToUniversalTime()
    }

    $script:TokenCache[$Resource] = @{ Token = $token; ExpiresOn = $expires }
    return $token
}

function Invoke-FslxRest {
    <# .SYNOPSIS Invoke-RestMethod with retry on throttling / transient errors. #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Uri,
        [string]$Method = 'Get',
        [hashtable]$Headers = @{},
        $Body,
        [string]$ContentType = 'application/json',
        [int]$MaxRetries = 4
    )
    for ($attempt = 0; ; $attempt++) {
        $status = $null
        try {
            $params = @{ Uri = $Uri; Method = $Method; Headers = $Headers; ContentType = $ContentType; ErrorAction = 'Stop' }
            if ($null -ne $Body) { $params.Body = $Body }
            return Invoke-RestMethod @params
        }
        catch {
            # No response at all (DNS, reset connection) counts as transient too
            $resp = if ($_.Exception.PSObject.Properties['Response']) { $_.Exception.Response }
            $status = if ($resp) { [int]$resp.StatusCode } else { 0 }
            $retryable = $status -in 0, 408, 429, 500, 502, 503, 504
            if (-not $retryable -or $attempt -ge $MaxRetries) { throw }
            $delay = [math]::Min(30, [math]::Pow(2, $attempt + 1))
            Write-Warning "HTTP $status on $Method $Uri — retry $($attempt + 1)/$MaxRetries in ${delay}s"
            Start-Sleep -Seconds $delay
        }
    }
}

# ---------------------------------------------------------------------------
# Endpoints (the defaults are Azure public cloud; overridden only by the tests)
# ---------------------------------------------------------------------------
function Get-FslxEndpoint {
    param([Parameter(Mandatory)][ValidateSet('Files', 'Arm', 'Logs', 'Graph')][string]$Name, [string]$Account)
    $default = @{
        Files = 'https://{0}.file.core.windows.net'; Arm = 'https://management.azure.com'
        Logs  = 'https://api.loganalytics.io';       Graph = 'https://graph.microsoft.com'
    }[$Name]
    $custom = [Environment]::GetEnvironmentVariable("FSLX_ENDPOINT_$($Name.ToUpper())")
    $value = if ($custom) { $custom } else { $default }
    $value -f $Account
}

# ---------------------------------------------------------------------------
# Configuration
# ---------------------------------------------------------------------------
function Get-FslxShare {
    <# .SYNOPSIS Shares in scope, from cfg.StorageShare. #>
    Invoke-FslxSql 'SELECT ShareId, Region, StorageAccount, ShareName, ContainerType FROM cfg.StorageShare WHERE InScope = 1 ORDER BY ShareId'
}

function Get-FslxSetting {
    <# .SYNOPSIS Thresholds from cfg.Setting as a hashtable of numbers. Every value in that table is a number. #>
    $h = @{}
    foreach ($r in Invoke-FslxSql 'SELECT Name, Value FROM cfg.Setting') { $h[$r.Name] = [double]$r.Value }
    $h
}

function New-FslxRunId { [guid]::NewGuid().ToString() }

# ---------------------------------------------------------------------------
# FSLogix naming
# ---------------------------------------------------------------------------
function ConvertFrom-FslxFolderName {
    <#
    .SYNOPSIS  Splits an FSLogix user folder name into SID and sAMAccountName.
    .DESCRIPTION Handles the default %sid%_%username% layout and the FlipFlop
                 %username%_%sid% layout. Returns $null parts when no SID is found.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Name)

    $sidPattern = 'S-1-5-21-\d+-\d+-\d+-\d+'
    if ($Name -match "^(?<sid>$sidPattern)_(?<sam>.+)$") {
        return [pscustomobject]@{ Sid = $Matches.sid; Sam = $Matches.sam }
    }
    if ($Name -match "^(?<sam>.+)_(?<sid>$sidPattern)$") {
        return [pscustomobject]@{ Sid = $Matches.sid; Sam = $Matches.sam }
    }
    if ($Name -match "(?<sid>$sidPattern)") {
        return [pscustomobject]@{ Sid = $Matches.sid; Sam = $null }
    }
    [pscustomobject]@{ Sid = $null; Sam = $null }
}

# ---------------------------------------------------------------------------
# Azure Files (OAuth + backup intent, read-only)
# ---------------------------------------------------------------------------
function Get-FslxFileHeaders {
    param()
    @{
        Authorization              = "Bearer $(Get-FslxToken -Resource 'https://storage.azure.com')"
        'x-ms-version'             = $script:FileApiVersion
        'x-ms-file-request-intent' = 'backup'
        'x-ms-date'                = [DateTime]::UtcNow.ToString('R')
    }
}

function ConvertTo-FslxXml {
    param([Parameter(Mandatory)]$Response)
    if ($Response -is [xml]) { return $Response }
    $text = [string]$Response
    # Strip UTF-8 BOM if present
    if ($text.Length -gt 0 -and [int]$text[0] -eq 0xFEFF) { $text = $text.Substring(1) }
    [xml]$text
}

function Get-FslxShareHandle {
    <#
    .SYNOPSIS  Lists every open SMB handle on a share (List Handles, recursive).
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Account,
        [Parameter(Mandatory)][string]$Share
    )
    $marker = $null
    do {
        $uri = "$(Get-FslxEndpoint Files $Account)/$Share/?comp=listhandles&maxresults=5000"
        if ($marker) { $uri += "&marker=$([uri]::EscapeDataString($marker))" }
        $headers = Get-FslxFileHeaders
        $headers['x-ms-recursive'] = 'true'
        $xml = ConvertTo-FslxXml (Invoke-FslxRest -Uri $uri -Headers $headers)

        $entries = $xml.EnumerationResults.Entries
        if ($entries -and $entries.PSObject.Properties['Handle']) {
            foreach ($h in @($entries.Handle)) {
                [pscustomobject]@{
                    HandleId          = [string]$h.HandleId
                    Path              = [string]$h.Path
                    ClientIp          = ([string]$h.ClientIp -split ':')[0]
                    ClientName        = if ($h.PSObject.Properties['ClientName']) { [string]$h.ClientName } else { $null }
                    OpenTime          = [string]$h.OpenTime
                    LastReconnectTime = if ($h.PSObject.Properties['LastReconnectTime']) { [string]$h.LastReconnectTime } else { $null }
                }
            }
        }
        $marker = [string]$xml.EnumerationResults.NextMarker
    } while ($marker)
}

function Get-FslxDirectoryListing {
    <#
    .SYNOPSIS  Lists directories and files in one share directory (non-recursive) with timestamps.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Account,
        [Parameter(Mandatory)][string]$Share,
        [string]$Directory = ''
    )
    $marker = $null
    $base = "$(Get-FslxEndpoint Files $Account)/$Share"
    if ($Directory) {
        $encoded = (($Directory -split '/') | ForEach-Object { [uri]::EscapeDataString($_) }) -join '/'
        $base = "$base/$encoded"
    }
    do {
        $uri = "$base`?restype=directory&comp=list&include=Timestamps&maxresults=5000"
        if ($marker) { $uri += "&marker=$([uri]::EscapeDataString($marker))" }
        $xml = ConvertTo-FslxXml (Invoke-FslxRest -Uri $uri -Headers (Get-FslxFileHeaders))
        $entries = $xml.EnumerationResults.Entries
        if ($entries) {
            if ($entries.PSObject.Properties['Directory']) {
                foreach ($d in @($entries.Directory)) {
                    [pscustomobject]@{ Kind = 'Directory'; Name = [string]$d.Name }
                }
            }
            if ($entries.PSObject.Properties['File']) {
                foreach ($f in @($entries.File)) {
                    $p = $f.Properties
                    [pscustomobject]@{
                        Kind          = 'File'
                        Name          = [string]$f.Name
                        SizeBytes     = [long]$p.'Content-Length'
                        CreationTime  = if ($p.PSObject.Properties['CreationTime']) { [string]$p.CreationTime } else { $null }
                        LastWriteTime = if ($p.PSObject.Properties['LastWriteTime']) { [string]$p.LastWriteTime } else { [string]$p.'Last-Modified' }
                    }
                }
            }
        }
        $marker = [string]$xml.EnumerationResults.NextMarker
    } while ($marker)
}

# ---------------------------------------------------------------------------
# Resource Graph: the Citrix VDAs that should be reporting
# ---------------------------------------------------------------------------
function Get-FslxVda {
    <#
    .SYNOPSIS  VMs in the configured VDA scopes with power state, private IPs and machine catalog.
    .DESCRIPTION Scopes come from FSLX_VDA_SCOPES (subscription or resource group IDs). Only Citrix VDAs belong there.
                 The catalog is read from the tag named in FSLX_CATALOG_TAG; without it, the resource group name is used.
    #>
    [CmdletBinding()]
    param()
    $scopes = @($env:FSLX_VDA_SCOPES | ConvertFrom-Json)
    if ($scopes.Count -eq 0) { throw 'FSLX_VDA_SCOPES is empty' }
    $scopeFilter = ($scopes | ForEach-Object { "id startswith '$($_.TrimEnd('/').Replace("'", "''"))/'" }) -join ' or '
    $tag = if ($env:FSLX_CATALOG_TAG) { $env:FSLX_CATALOG_TAG.Replace("'", "''") } else { 'MachineCatalog' }
    $query = @"
resources
| where type =~ 'microsoft.compute/virtualmachines' and ($scopeFilter)
| project vmId = tolower(id), host = tolower(tostring(coalesce(properties.osProfile.computerName, name))), region = location,
          power = tostring(split(tostring(properties.extended.instanceView.powerState.code), '/')[1]),
          catalog = tostring(coalesce(tags['$tag'], resourceGroup))
| join kind=leftouter (
    resources
    | where type =~ 'microsoft.network/networkinterfaces' and isnotempty(properties.virtualMachine.id)
    | mv-expand ipc = properties.ipConfigurations
    | summarize ips = strcat_array(make_set(tostring(ipc.properties.privateIPAddress)), ';') by vmId = tolower(tostring(properties.virtualMachine.id))
  ) on vmId
| project host, region, power, catalog, ips
| order by host asc
"@
    $skipToken = $null
    do {
        $body = @{ query = $query; options = @{ '$top' = 1000; resultFormat = 'objectArray' } }
        if ($skipToken) { $body.options['$skipToken'] = $skipToken }
        $resp = Invoke-FslxRest -Method Post `
            -Uri "$(Get-FslxEndpoint Arm)/providers/Microsoft.ResourceGraph/resources?api-version=2022-10-01" `
            -Headers @{ Authorization = "Bearer $(Get-FslxToken -Resource 'https://management.azure.com')" } `
            -Body ($body | ConvertTo-Json -Depth 5)
        foreach ($row in $resp.data) { $row }
        $skipToken = if ($resp.PSObject.Properties['$skipToken']) { $resp.'$skipToken' } else { $null }
    } while ($skipToken)
}

# ---------------------------------------------------------------------------
# Log Analytics: query only
# ---------------------------------------------------------------------------
function Invoke-FslxLawQuery {
    <# .SYNOPSIS Runs a KQL query against the portal workspace and returns objects. #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Query, [string]$Timespan = 'P2D')

    $resp = Invoke-FslxRest -Method Post `
        -Uri "$(Get-FslxEndpoint Logs)/v1/workspaces/$($env:FSLX_LAW_WORKSPACE_ID)/query" `
        -Headers @{ Authorization = "Bearer $(Get-FslxToken -Resource 'https://api.loganalytics.io')" } `
        -Body (@{ query = $Query; timespan = $Timespan } | ConvertTo-Json)
    $table = $resp.tables[0]
    foreach ($row in $table.rows) {
        $o = [ordered]@{}
        for ($i = 0; $i -lt $table.columns.Count; $i++) { $o[$table.columns[$i].name] = $row[$i] }
        [pscustomobject]$o
    }
}

# ---------------------------------------------------------------------------
# Azure SQL
# ---------------------------------------------------------------------------
function Invoke-FslxSql {
    <#
    .SYNOPSIS  Runs a query or stored procedure with the managed identity and returns rows as objects.
    .EXAMPLE   Invoke-FslxSql -Procedure inv.SaveHosts -Parameters @{ Rows = $json }
    #>
    [CmdletBinding(DefaultParameterSetName = 'Query')]
    param(
        [Parameter(Mandatory, Position = 0, ParameterSetName = 'Query')][string]$Query,
        [Parameter(Mandatory, ParameterSetName = 'Procedure')][string]$Procedure,
        [hashtable]$Parameters = @{},
        [int]$TimeoutSeconds = 300
    )
    for ($attempt = 0; ; $attempt++) {
        $cn = [System.Data.SqlClient.SqlConnection]::new()
        try {
            if ($env:FSLX_SQL_CONNECTION) { $cn.ConnectionString = $env:FSLX_SQL_CONNECTION }   # local tests only
            else {
                $cn.ConnectionString = "Server=tcp:$($env:FSLX_SQL_SERVER),1433;Database=$($env:FSLX_SQL_DATABASE);Encrypt=True;TrustServerCertificate=False;Connect Timeout=30;Application Name=fslx-collector"
                $cn.AccessToken = Get-FslxToken -Resource 'https://database.windows.net/'
            }
            $cn.Open()
            $cmd = $cn.CreateCommand()
            $cmd.CommandTimeout = $TimeoutSeconds
            if ($Procedure) { $cmd.CommandType = 'StoredProcedure'; $cmd.CommandText = $Procedure } else { $cmd.CommandText = $Query }
            foreach ($k in $Parameters.Keys) {
                $v = $Parameters[$k]
                if ($v -is [string]) { $cmd.Parameters.Add("@$k", [System.Data.SqlDbType]::NVarChar, -1).Value = $v }
                else { $null = $cmd.Parameters.AddWithValue("@$k", $(if ($null -eq $v) { [DBNull]::Value } else { $v })) }
            }
            $reader = $cmd.ExecuteReader()
            while ($reader.Read()) {
                $o = [ordered]@{}
                for ($i = 0; $i -lt $reader.FieldCount; $i++) { $o[$reader.GetName($i)] = if ($reader.IsDBNull($i)) { $null } else { $reader.GetValue($i) } }
                [pscustomobject]$o
            }
            $reader.Close()
            return
        }
        catch {
            $ex = $_.Exception; while ($ex -and $ex -isnot [System.Data.SqlClient.SqlException]) { $ex = $ex.InnerException }
            # Deadlock, throttling, failover, timeout. Every procedure is safe to run again.
            if ($ex -and $ex.Number -in -2, 1205, 4060, 10928, 10929, 40197, 40501, 40613, 49918, 49919, 49920 -and $attempt -lt 4) {
                Write-Warning "SQL error $($ex.Number), retry $($attempt + 1)/4"; Start-Sleep -Seconds ([math]::Pow(2, $attempt + 1)); continue
            }
            throw
        }
        finally { $cn.Dispose() }
    }
}

function ConvertTo-FslxJson {
    <# .SYNOPSIS Always a JSON array, also for no rows or one row. #>
    param([AllowNull()][AllowEmptyCollection()][object[]]$Rows)
    if (-not $Rows -or $Rows.Count -eq 0) { return '[]' }
    ConvertTo-Json -InputObject @($Rows) -Depth 6 -Compress
}

function Save-FslxJobRun {
    param([guid]$RunId, [int]$ShareId = 0, [string]$Job, [datetime]$Started, [ValidateSet('Ok', 'Partial', 'Indeterminate', 'Failed')][string]$Status, [hashtable]$Metrics = @{})
    Invoke-FslxSql -Procedure inv.SaveJobRun -Parameters @{ RunId = $RunId; ShareId = $ShareId; Job = $Job; StartedUtc = $Started; Status = $Status; Metrics = ($Metrics | ConvertTo-Json -Compress) }
}

# ---------------------------------------------------------------------------
# Paths
# ---------------------------------------------------------------------------
function ConvertTo-FslxRelPath {
    <# .SYNOPSIS The join key: share-relative, lower case, forward slashes. #>
    param([AllowEmptyString()][string]$Path)
    $Path.Replace('\', '/').Trim('/').ToLowerInvariant()
}

function ConvertTo-FslxUtc {
    param($Value)
    if ([string]::IsNullOrWhiteSpace([string]$Value)) { return $null }
    try { ([datetime]::Parse([string]$Value, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal -bor [Globalization.DateTimeStyles]::AssumeUniversal)).ToString('o') }
    catch { $null }
}

# Lock classification rules
. "$PSScriptRoot/Classify.ps1"

Export-ModuleMember -Function Get-FslxRegionGate, Get-FslxLock, Get-FslxLockFinding, Get-FslxKey, Get-FslxToken, Get-FslxEndpoint, Invoke-FslxRest, Get-FslxShare, Get-FslxSetting, New-FslxRunId,
    ConvertFrom-FslxFolderName, ConvertTo-FslxRelPath, Get-FslxShareHandle, Get-FslxDirectoryListing, Get-FslxVda,
    Invoke-FslxLawQuery, Invoke-FslxSql, ConvertTo-FslxJson, Save-FslxJobRun, ConvertTo-FslxUtc
