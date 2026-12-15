param($Timer)
<#
    fn-identity — daily at 03:30 UTC (after inventory).
    Resolves container owner SIDs to Entra users via Microsoft Graph
    (onPremisesSecurityIdentifier). Unresolved SIDs are recorded with Found = false:
    either the account is deleted, or it lives in a domain that is not synced to Entra.
#>
$runId = New-FslxRunId
$now = [DateTime]::UtcNow.ToString('o')

$sids = @(Invoke-FslxLawQuery -Timespan 'P2D' -Query @'
FSLx_Inventory_CL
| where TimeGenerated > ago(2d) and isnotempty(UserSid)
| distinct UserSid
'@ | ForEach-Object UserSid)

Write-Information "Resolving $($sids.Count) SIDs"
if ($sids.Count -eq 0) { return }

$graphToken = Get-FslxToken -Resource 'https://graph.microsoft.com'
$records = [System.Collections.Generic.List[object]]::new()

# Graph JSON batching: 20 requests per call
for ($i = 0; $i -lt $sids.Count; $i += 20) {
    $chunk = $sids[$i..([math]::Min($i + 19, $sids.Count - 1))]
    $requests = for ($j = 0; $j -lt $chunk.Count; $j++) {
        @{
            id     = "$j"
            method = 'GET'
            url    = "/users?`$filter=onPremisesSecurityIdentifier eq '$($chunk[$j])'&`$select=userPrincipalName,displayName,accountEnabled,onPremisesSamAccountName"
        }
    }
    try {
        $resp = Invoke-FslxRest -Method Post -Uri 'https://graph.microsoft.com/v1.0/$batch' `
            -Headers @{ Authorization = "Bearer $graphToken" } `
            -Body (@{ requests = @($requests) } | ConvertTo-Json -Depth 5)

        foreach ($r in $resp.responses) {
            $sid = $chunk[[int]$r.id]
            $u = if ($r.status -eq 200) { @($r.body.value)[0] } else { $null }
            $records.Add([ordered]@{
                TimeGenerated     = $now
                UserSid           = $sid
                Found             = [bool]$u
                UserPrincipalName = $u.userPrincipalName
                DisplayName       = $u.displayName
                SamAccountName    = $u.onPremisesSamAccountName
                AccountEnabled    = if ($u) { [bool]$u.accountEnabled } else { $null }
                Source            = 'EntraGraph'
                RunId             = $runId
            })
            if ($r.status -ne 200) { Write-Warning "Graph lookup for $sid returned $($r.status)" }
        }
    }
    catch { Write-Error "Graph batch starting at $i failed: $($_.Exception.Message)" -ErrorAction Continue }
}

Send-FslxLog -Stream 'Custom-FSLx_Identity' -Records $records.ToArray()
