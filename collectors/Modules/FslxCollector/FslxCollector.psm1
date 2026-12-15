#Requires -Version 7.4
<#
    FslxCollector — shared helpers for the FSLogix Admin Portal collectors.
    No Az modules: everything is plain REST with managed-identity tokens, which keeps
    cold starts fast on Flex Consumption and keeps the code readable for the team.

    All functions are READ-ONLY against FSLogix storage. Nothing here can write,
    delete or close handles.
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
        try {
            $params = @{ Uri = $Uri; Method = $Method; Headers = $Headers; ContentType = $ContentType; ErrorAction = 'Stop' }
            if ($null -ne $Body) { $params.Body = $Body }
            return Invoke-RestMethod @params
        }
        catch {
            $status = $null
            if ($_.Exception.Response) { $status = [int]$_.Exception.Response.StatusCode }
            $retryable = $status -in 408, 429, 500, 502, 503, 504
            if (-not $retryable -or $attempt -ge $MaxRetries) { throw }
            $delay = [math]::Min(30, [math]::Pow(2, $attempt + 1))
            Write-Warning "HTTP $status on $Method $Uri — retry $($attempt + 1)/$MaxRetries in ${delay}s"
            Start-Sleep -Seconds $delay
        }
    }
}

# ---------------------------------------------------------------------------
# Configuration
# ---------------------------------------------------------------------------
function Get-FslxStorageTarget {
    <# .SYNOPSIS Returns the storage account/share list from FSLX_STORAGE_TARGETS (set by Terraform). #>
    [CmdletBinding()]
    param()
    if (-not $env:FSLX_STORAGE_TARGETS) { throw 'FSLX_STORAGE_TARGETS is not set' }
    $targets = $env:FSLX_STORAGE_TARGETS | ConvertFrom-Json
    $targets | Where-Object { $_.account -notmatch '^<' -and $_.share -notmatch '^<' }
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
        $uri = "https://$Account.file.core.windows.net/$Share/?comp=listhandles&maxresults=5000"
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
                    SessionId         = [string]$h.SessionId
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
    $base = "https://$Account.file.core.windows.net/$Share"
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
# Resource Graph: VDA private IP -> VM name
# ---------------------------------------------------------------------------
function Get-FslxIpToHostMap {
    [CmdletBinding()]
    param()
    $query = @'
resources
| where type =~ 'microsoft.network/networkinterfaces'
| where isnotempty(properties.virtualMachine.id)
| mv-expand ipconfig = properties.ipConfigurations
| project ip = tostring(ipconfig.properties.privateIPAddress),
          vm = tolower(tostring(split(tostring(properties.virtualMachine.id), '/')[8]))
| where isnotempty(ip)
'@
    $map = @{}
    $skipToken = $null
    do {
        $body = @{ query = $query; options = @{ '$top' = 1000 } }
        if ($skipToken) { $body.options['$skipToken'] = $skipToken }
        $resp = Invoke-FslxRest -Method Post `
            -Uri 'https://management.azure.com/providers/Microsoft.ResourceGraph/resources?api-version=2022-10-01' `
            -Headers @{ Authorization = "Bearer $(Get-FslxToken -Resource 'https://management.azure.com')" } `
            -Body ($body | ConvertTo-Json -Depth 5)
        foreach ($row in $resp.data) { $map[$row.ip] = $row.vm }
        $skipToken = if ($resp.PSObject.Properties['$skipToken']) { $resp.'$skipToken' } else { $null }
    } while ($skipToken)
    $map
}

# ---------------------------------------------------------------------------
# Log Analytics: ingestion + query
# ---------------------------------------------------------------------------
function Send-FslxLog {
    <#
    .SYNOPSIS  Uploads records to a custom stream via the Logs Ingestion API in ~900 KB batches.
    .PARAMETER Stream  e.g. Custom-FSLx_Handles
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Stream,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Records
    )
    if ($Records.Count -eq 0) { Write-Information "No records for $Stream"; return }

    $uri = '{0}/dataCollectionRules/{1}/streams/{2}?api-version=2023-01-01' -f `
        $env:FSLX_DCE_ENDPOINT.TrimEnd('/'), $env:FSLX_DCR_IMMUTABLE_ID, $Stream
    $maxBytes = 900KB

    # Build batches first, then send each one
    $batches = [System.Collections.Generic.List[object]]::new()
    $current = [System.Collections.Generic.List[object]]::new()
    $currentBytes = 0
    foreach ($r in $Records) {
        $size = [Text.Encoding]::UTF8.GetByteCount((ConvertTo-Json -InputObject $r -Depth 5 -Compress)) + 1
        if ($current.Count -gt 0 -and ($currentBytes + $size) -gt $maxBytes) {
            $batches.Add($current.ToArray())
            $current = [System.Collections.Generic.List[object]]::new()
            $currentBytes = 0
        }
        $current.Add($r)
        $currentBytes += $size
    }
    if ($current.Count -gt 0) { $batches.Add($current.ToArray()) }

    foreach ($b in $batches) {
        $json = ConvertTo-Json -InputObject @($b) -Depth 5 -Compress
        $null = Invoke-FslxRest -Method Post -Uri $uri -Body ([Text.Encoding]::UTF8.GetBytes($json)) `
            -Headers @{ Authorization = "Bearer $(Get-FslxToken -Resource 'https://monitor.azure.com')" }
    }
    Write-Information ("Sent {0} records to {1} in {2} batch(es)" -f $Records.Count, $Stream, $batches.Count)
}

function Invoke-FslxLawQuery {
    <# .SYNOPSIS Runs a KQL query against the portal workspace and returns objects. #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Query, [string]$Timespan = 'P2D')

    $resp = Invoke-FslxRest -Method Post `
        -Uri "https://api.loganalytics.io/v1/workspaces/$($env:FSLX_LAW_WORKSPACE_ID)/query" `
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
# Key Vault
# ---------------------------------------------------------------------------
function Get-FslxSecret {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Name)
    $vault = $env:FSLX_KEYVAULT_URI.TrimEnd('/')
    $uri = "$vault/secrets/$Name`?api-version=7.4"
    (Invoke-FslxRest -Uri $uri -Headers @{ Authorization = "Bearer $(Get-FslxToken -Resource 'https://vault.azure.net')" }).value
}

function ConvertTo-FslxUtc {
    param($Value)
    if ([string]::IsNullOrWhiteSpace([string]$Value)) { return $null }
    try { ([datetime]::Parse([string]$Value, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal -bor [Globalization.DateTimeStyles]::AssumeUniversal)).ToString('o') }
    catch { $null }
}

Export-ModuleMember -Function Get-FslxToken, Invoke-FslxRest, Get-FslxStorageTarget, New-FslxRunId,
    ConvertFrom-FslxFolderName, Get-FslxShareHandle, Get-FslxDirectoryListing, Get-FslxIpToHostMap,
    Send-FslxLog, Invoke-FslxLawQuery, Get-FslxSecret, ConvertTo-FslxUtc
