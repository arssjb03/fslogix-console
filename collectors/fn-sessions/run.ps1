
param($Timer)
<#
    fn-sessions — every 5 minutes.
    Snapshot of ongoing user sessions from Citrix DaaS (Monitor OData) and AVD (ARM).
    Used to match container handles to real sessions and spot orphaned locks.
#>
$runId = New-FslxRunId
$now = [DateTime]::UtcNow.ToString('o')
$records = [System.Collections.Generic.List[object]]::new()

# Citrix Monitor ConnectionState enum -> text
$citrixState = @{
    0 = 'Unknown'; 1 = 'Connected'; 2 = 'Disconnected'; 3 = 'Terminated'; 4 = 'PreparingSession'
    5 = 'Active'; 6 = 'Reconnecting'; 7 = 'NonBrokeredSession'; 8 = 'Other'; 9 = 'Pending'
}

# ---------------------------------------------------------------- Citrix DaaS
if ($env:FSLX_CITRIX_CUSTOMERID -and $env:FSLX_CITRIX_CUSTOMERID -notmatch '^<') {
    try {
        $apiHost = $env:FSLX_CITRIX_API_HOST
        $customer = $env:FSLX_CITRIX_CUSTOMERID
        $secret = Get-FslxSecret -Name 'citrix-client-secret'

        $tok = Invoke-FslxRest -Method Post `
            -Uri "https://$apiHost/cctrustoauth2/$customer/tokens/clients" `
            -ContentType 'application/x-www-form-urlencoded' `
            -Body @{ grant_type = 'client_credentials'; client_id = $env:FSLX_CITRIX_CLIENTID; client_secret = $secret }
        $headers = @{
            Authorization        = "CwsAuth Bearer=$($tok.access_token)"
            'Citrix-CustomerId'  = $customer
            Accept               = 'application/json'
        }

        # Ongoing sessions only (no end date), with user + machine details
        $uri = "https://$apiHost/monitorodata/Sessions?`$filter=EndDate eq null&`$expand=User,Machine&`$select=SessionKey,StartDate,ConnectionState"
        $count = 0
        while ($uri) {
            $page = Invoke-FslxRest -Uri $uri -Headers $headers
            foreach ($s in $page.value) {
                $records.Add([ordered]@{
                    TimeGenerated = $now
                    Broker        = 'CitrixDaaS'
                    SessionKey    = [string]$s.SessionKey
                    SessionState  = $citrixState[[int]$s.ConnectionState]
                    UserSam       = $s.User.UserName
                    UserDomain    = $s.User.Domain
                    UserUpn       = $s.User.Upn
                    UserSid       = $s.User.Sid
                    HostName      = if ($s.Machine.DnsName) { ($s.Machine.DnsName -split '\.')[0].ToLower() } else { [string]$s.Machine.Name }
                    HostIp        = $s.Machine.IPAddress
                    Pool          = [string]$s.Machine.DesktopGroupId
                    StartTime     = ConvertTo-FslxUtc $s.StartDate
                    RunId         = $runId
                })
                $count++
            }
            $uri = $page.'@odata.nextLink'
        }
        Write-Information "Citrix: $count ongoing sessions"
    }
    catch { Write-Error "Citrix session collection failed: $($_.Exception.Message)" -ErrorAction Continue }
}

# ---------------------------------------------------------------- AVD
$hostPools = @()
if ($env:FSLX_AVD_HOSTPOOL_IDS) { $hostPools = @($env:FSLX_AVD_HOSTPOOL_IDS | ConvertFrom-Json) }
foreach ($hp in $hostPools) {
    try {
        $armHeaders = @{ Authorization = "Bearer $(Get-FslxToken -Resource 'https://management.azure.com')" }
        $uri = "https://management.azure.com$hp/userSessions?api-version=2024-04-03"
        $poolName = ($hp -split '/')[-1]
        while ($uri) {
            $page = Invoke-FslxRest -Uri $uri -Headers $armHeaders
            foreach ($s in $page.value) {
                # name = <hostpool>/<sessionhost fqdn>/<sessionId>
                $parts = $s.name -split '/'
                $adUser = [string]$s.properties.activeDirectoryUserName   # DOMAIN\sam
                $records.Add([ordered]@{
                    TimeGenerated = $now
                    Broker        = 'AVD'
                    SessionKey    = $s.name
                    SessionState  = [string]$s.properties.sessionState
                    UserSam       = if ($adUser -match '\\') { ($adUser -split '\\')[1] } else { $adUser }
                    UserDomain    = if ($adUser -match '\\') { ($adUser -split '\\')[0] } else { $null }
                    UserUpn       = [string]$s.properties.userPrincipalName
                    UserSid       = $null
                    HostName      = ($parts[1] -split '\.')[0].ToLower()
                    HostIp        = $null
                    Pool          = $poolName
                    StartTime     = ConvertTo-FslxUtc $s.properties.createTime
                    RunId         = $runId
                })
            }
            $uri = $page.nextLink
        }
    }
    catch { Write-Error "AVD session collection failed for ${hp}: $($_.Exception.Message)" -ErrorAction Continue }
}

Send-FslxLog -Stream 'Custom-FSLx_Sessions' -Records $records.ToArray()
