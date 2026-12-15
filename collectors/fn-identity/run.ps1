param($Timer)
<#
    fn-identity - daily at 03:30 UTC. Resolves container owners (SIDs) in Microsoft Graph.
    Enabled / Disabled : found in Entra.
    NotFound           : not in Entra, although other accounts of the same domain are.
    Unknown            : the lookup failed, or no account of that domain is in Entra (the domain is not synced).
#>
$runId = New-FslxRunId
$started = [DateTime]::UtcNow
$sids = @(Invoke-FslxSql "SELECT DISTINCT UserSid FROM inv.Container WHERE State = 'Active' AND UserSid IS NOT NULL" | ForEach-Object UserSid)
Write-Information "Resolving $($sids.Count) SIDs"
if ($sids.Count -eq 0) { return }

$domainOf = { param($sid) $sid.Substring(0, $sid.LastIndexOf('-')) }
$out = [System.Collections.Generic.List[object]]::new()
$synced = [System.Collections.Generic.HashSet[string]]::new()
$failures = 0

for ($i = 0; $i -lt $sids.Count; $i += 20) {
    $chunk = @($sids[$i..([math]::Min($i + 19, $sids.Count - 1))])
    $answer = @{}
    try {
        $requests = for ($j = 0; $j -lt $chunk.Count; $j++) {
            @{ id = "$j"; method = 'GET'; url = "/users?`$filter=onPremisesSecurityIdentifier eq '$($chunk[$j])'&`$select=userPrincipalName,displayName,accountEnabled,onPremisesSamAccountName,onPremisesDomainName" }
        }
        $resp = Invoke-FslxRest -Method Post -Uri "$(Get-FslxEndpoint Graph)/v1.0/`$batch" -Body (@{ requests = @($requests) } | ConvertTo-Json -Depth 5) `
            -Headers @{ Authorization = "Bearer $(Get-FslxToken -Resource 'https://graph.microsoft.com')" }
        foreach ($r in $resp.responses) { $answer[[int]$r.id] = $r }
    }
    catch { Write-Warning "Graph batch at $i failed: $($_.Exception.Message)" }

    for ($j = 0; $j -lt $chunk.Count; $j++) {
        $r = $answer[$j]; $u = $null; $status = 'Unknown'
        if ($r -and $r.status -eq 200) {
            $u = @($r.body.value) | Select-Object -First 1
            if ($u) { $status = if ($u.accountEnabled) { 'Enabled' } else { 'Disabled' }; $null = $synced.Add((& $domainOf $chunk[$j])) } else { $status = 'NotFound' }
        }
        else { $failures++ }
        $out.Add([pscustomobject]@{ sid = $chunk[$j]; domain = $u.onPremisesDomainName; sam = $u.onPremisesSamAccountName; upn = $u.userPrincipalName; name = $u.displayName; status = $status })
    }
}
foreach ($o in $out) { if ($o.status -eq 'NotFound' -and -not $synced.Contains((& $domainOf $o.sid))) { $o.status = 'Unknown' } }

Invoke-FslxSql -Procedure inv.SaveOwners -Parameters @{ Rows = ConvertTo-FslxJson $out.ToArray() }
foreach ($s in Get-FslxShare) { Invoke-FslxSql -Procedure inv.RefreshInventoryFindings -Parameters @{ ShareId = $s.ShareId } }
Save-FslxJobRun -RunId $runId -Job 'fn-identity' -Started $started -Status $(if ($failures) { 'Partial' } else { 'Ok' }) -Metrics @{ sids = $sids.Count; failedLookups = $failures; unknown = @($out | Where-Object status -eq 'Unknown').Count }
