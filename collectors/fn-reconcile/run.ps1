param($Timer)
<#
    fn-reconcile - every 15 minutes. Read-only on storage.
    1. Lists the open locks on each share and saves them all (inv.Lock).
    2. Checks them against the VM power state. This works for every VDA, with or without the agent.
    3. Where a machine catalog has the agent, also compares them with what the VDAs report.
    The database opens an exception after two runs in a row and closes it after two runs without it.
#>
$runId = New-FslxRunId
$now = [DateTime]::UtcNow
$job = 'fn-reconcile'
$set = Get-FslxSetting
$shares = @(Get-FslxShare)
$allowed = @($env:FSLX_ALLOWED_CLIENT_IPS -split '[,; ]+' | Where-Object { $_ })

# --- what the VDAs say -------------------------------------------------------
$hosts = @(Invoke-FslxLawQuery -Timespan 'P7D' -Query @'
FSLx_AgentHeartbeat_CL
| where TimeGenerated > ago(7d)
| extend Host = tolower(tostring(split(HostFqdn, '.')[0]))
| summarize arg_max(TimeGenerated, RunId, HostIps, BootTime, AgentVersion, ImageVersion) by Host
| project Host, LastHb = TimeGenerated, RunId, HostIps, BootTime, AgentVersion, ImageVersion
'@ | ForEach-Object {
    $hb = ([datetime]$_.LastHb).ToUniversalTime()
    [pscustomobject]@{
        Host = $_.Host; Ips = @([string]$_.HostIps -split ';' | Where-Object { $_ }); BootTime = ([datetime]$_.BootTime).ToUniversalTime()
        LastHb = $hb; AgeMin = ($now - $hb).TotalMinutes; Agent = $_.AgentVersion; Image = $_.ImageVersion
    }
})

# The agent writes a full list of its containers on every run, then the heartbeat. Rows of the latest heartbeat = current state.
$rows = @(Invoke-FslxLawQuery -Timespan 'PT1H' -Query @'
let LatestRun = FSLx_AgentHeartbeat_CL
    | where TimeGenerated > ago(15m)
    | summarize arg_max(TimeGenerated, RunId) by HostFqdn
    | project RunId, Host = tolower(tostring(split(HostFqdn, '.')[0]));
FSLx_AgentContainer_CL
| where TimeGenerated > ago(30m)
| extend LoadMs = column_ifexists('LoadProfileMs', real(null))
| join kind=inner LatestRun on RunId
| summarize arg_max(TimeGenerated, *) by Host, RelPath, WinSessionId, ContainerType
| project Host, ContainerType, StorageAccount = tolower(StorageAccount), Share = tolower(Share), RelPath = tolower(RelPath), UserSid, UserName,
          SessionState, LogonTime, AttachTime, VolumeSizeBytes, VolumeFreeBytes, FslxError, LoadMs
'@)

$errors = @(Invoke-FslxLawQuery -Timespan 'P1D' -Query @'
Event
| where TimeGenerated > ago(24h) and EventLog startswith 'Microsoft-FSLogix' and EventLevelName == 'Error'
| extend Host = tolower(tostring(split(Computer, '.')[0]))
| summarize Count = count(), LastSeen = max(TimeGenerated), Sample = take_any(substring(RenderedDescription, 0, 300)) by Host, EventID
'@)

# --- what should be running --------------------------------------------------
$vdas = @(Get-FslxVda)
$past = @(Invoke-FslxSql "SELECT HostName, Ips, LastExpectedUtc FROM inv.Host WHERE Ips IS NOT NULL" | ForEach-Object {
    [pscustomobject]@{ HostName = $_.HostName; Ips = $_.Ips; LastSeen = [datetime]::SpecifyKind($_.LastExpectedUtc, 'Utc') }
})
$hbByHost = @{}; foreach ($h in $hosts) { $hbByHost[$h.Host] = $h }
# The agent reaches the catalogs one by one. A catalog counts as soon as one of its VDAs has reported.
$agentCatalogs = @($vdas | Where-Object { $hbByHost.ContainsKey($_.host) } | ForEach-Object catalog | Sort-Object -Unique)
Invoke-FslxSql -Procedure inv.SaveHosts -Parameters @{ Rows = ConvertTo-FslxJson @($vdas | Where-Object power -eq 'running' | ForEach-Object {
    $hb = $hbByHost[$_.host]
    [ordered]@{ host = $_.host; region = $_.region; catalog = $_.catalog; power = $_.power; ips = $_.ips; agent = $hb.Agent; image = $hb.Image; lastHb = if ($hb) { $hb.LastHb.ToString('s') } }
}) }

$claims = @($rows | Where-Object ContainerType -ne 'None')
$noContainer = @($rows | Where-Object ContainerType -eq 'None')
$regionOf = @{}; foreach ($v in $vdas) { $regionOf[$v.host] = $v.region }

foreach ($region in ($shares.Region | Sort-Object -Unique)) {
    $running = @($vdas | Where-Object { $_.region -eq $region -and $_.power -eq 'running' -and $_.catalog -in $agentCatalogs })
    $known = @($running | ForEach-Object { $hbByHost[$_.host] } | Where-Object { $_ })
    $fresh = @($known | Where-Object AgeMin -le 15)
    $gate = Get-FslxRegionGate -Running $running.Count -Fresh $fresh.Count -HeartbeatAgesMin @($known.AgeMin) `
        -MinCoveragePct $set.MinCoveragePct -MaxAgeMin $set.MaxHeartbeatAgeMin -MinSilent $set.MinSilentVdas
    Write-Information "$region`: $($running.Count) VDAs in catalogs with the agent, coverage $($gate.Coverage)%, median heartbeat $([math]::Round($gate.MedianAgeMin,1)) min, agent checks $($gate.Locks)"
    $inRegion = { $regionOf[$_.Host] -eq $region }

    # --- locks, share by share ---
    foreach ($s in ($shares | Where-Object Region -eq $region)) {
        $started = [DateTime]::UtcNow
        try {
            $handles = @(Get-FslxShareHandle -Account $s.StorageAccount -Share $s.ShareName | Where-Object { $_.Path -match '\.vhdx?$' } | ForEach-Object {
                [pscustomobject]@{ RelPath = ConvertTo-FslxRelPath $_.Path; ClientIp = $_.ClientIp; OpenTime = ([datetime](ConvertTo-FslxUtc $_.OpenTime)).ToUniversalTime() }
            } | Where-Object RelPath -notlike '_quarantine/*')
            $mine = @($claims | Where-Object { $_.StorageAccount -eq $s.StorageAccount -and $_.Share -eq $s.ShareName })
            $locks = @(Get-FslxLock -Handles $handles -Claims $mine -NoContainer $noContainer -Hosts $hosts -Vdas $vdas -PastVdas $past `
                    -AgentCatalogs $agentCatalogs -AllowedIps $allowed -Now $now)
            Invoke-FslxSql -Procedure inv.SaveLocks -Parameters @{ ShareId = $s.ShareId; NowUtc = $now; Rows = ConvertTo-FslxJson @($locks | ForEach-Object {
                [ordered]@{ relPath = $_.RelPath; ip = $_.Ip; sid = $_.Sid; host = $_.Host; power = $_.Power; opened = $_.Opened.ToString('s'); handles = $_.Handles; health = $_.Health }
            }) }
            $found = @(Get-FslxLockFinding -Locks $locks)

            $locked = [System.Collections.Generic.HashSet[string]]::new([string[]]@($handles.RelPath | Where-Object { $_ }))
            $found += @($mine | Where-Object { -not $locked.Contains($_.RelPath) -and $_.AttachTime -and ($now - ([datetime]$_.AttachTime).ToUniversalTime()).TotalMinutes -gt 12 } | ForEach-Object {
                [ordered]@{ key = Get-FslxKey CLAIM_NO_HANDLE $_.RelPath; class = 'CLAIM_NO_HANDLE'; severity = 'Low'; sid = $_.UserSid; relPath = $_.RelPath; host = $_.Host; needsHits = $null; proof = 'agent'; evidence = @{ attachedUtc = $_.AttachTime } }
            })
            foreach ($f in $found) { $f['shareId'] = $s.ShareId }
            # Late agent data holds back only the findings that depend on it.
            Invoke-FslxSql -Procedure inv.SaveFindings -Parameters @{ Source = 'storage'; Scope = "share:$($s.ShareId)"; GateOpen = $true; Findings = ConvertTo-FslxJson @($found | Where-Object { $_.proof -eq 'storage' }) }
            Invoke-FslxSql -Procedure inv.SaveFindings -Parameters @{ Source = 'reconcile'; Scope = "share:$($s.ShareId)"; GateOpen = [bool]$gate.Locks; Findings = ConvertTo-FslxJson @($found | Where-Object { $_.proof -eq 'agent' }) }
            Save-FslxJobRun -RunId $runId -ShareId $s.ShareId -Job $job -Started $started -Status $(if ($gate.Locks -or $running.Count -eq 0) { 'Ok' } else { 'Indeterminate' }) `
                -Metrics @{ vdasWithAgentCatalog = $running.Count; handles = $handles.Count; lockedFiles = $locked.Count; findings = $found.Count; coveragePct = $gate.Coverage; medianAgeMin = [math]::Round([math]::Min($gate.MedianAgeMin, 99999), 1) }
        }
        catch {
            Write-Error "$($s.StorageAccount)/$($s.ShareName): $($_.Exception.Message)" -ErrorAction Continue
            Save-FslxJobRun -RunId $runId -ShareId $s.ShareId -Job $job -Started $started -Status Failed -Metrics @{ error = $_.Exception.Message }
        }
    }

    # --- findings from the agent alone ---
    $sidsWithProfile = @($claims | Where-Object ContainerType -eq 'Profile' | ForEach-Object UserSid)
    $agent = @(
        $noContainer | Where-Object $inRegion | Where-Object { $_.UserSid -and $_.UserSid -notin $sidsWithProfile } | ForEach-Object {
            [ordered]@{ key = Get-FslxKey SESSION_NO_CONTAINER $_.UserSid $_.Host; class = 'SESSION_NO_CONTAINER'; severity = 'Medium'; sid = $_.UserSid; host = $_.Host; needsHits = $null
                        evidence = @{ user = $_.UserName; session = $_.SessionState; signedInUtc = $_.LogonTime; fslogixError = $_.FslxError } }
        }
        $claims | Where-Object $inRegion | Where-Object { [double]$_.VolumeSizeBytes -gt 0 -and 100.0 * $_.VolumeFreeBytes / $_.VolumeSizeBytes -lt $set.LowFreePct } | ForEach-Object {
            $row = $_; $s = $shares | Where-Object { $_.StorageAccount -eq $row.StorageAccount -and $_.ShareName -eq $row.Share } | Select-Object -First 1
            [ordered]@{ key = Get-FslxKey LOW_FREE_SPACE $_.StorageAccount $_.Share $_.RelPath; class = 'LOW_FREE_SPACE'; severity = 'Medium'; sid = $_.UserSid; shareId = $s.ShareId; relPath = $_.RelPath; host = $_.Host; needsHits = $null
                        evidence = @{ freePct = [math]::Round(100.0 * $_.VolumeFreeBytes / $_.VolumeSizeBytes, 1); volumeBytes = $_.VolumeSizeBytes } }
        }
        $claims | Where-Object $inRegion | Where-Object { $_.LoadMs -and $_.LoadMs -gt 1000 * $set.SlowLoadSeconds } | ForEach-Object {
            [ordered]@{ key = Get-FslxKey SLOW_PROFILE_LOAD $_.UserSid $_.Host $_.LogonTime; class = 'SLOW_PROFILE_LOAD'; severity = 'Medium'; sid = $_.UserSid; host = $_.Host; needsHits = 1
                        evidence = @{ loadSeconds = [math]::Round($_.LoadMs / 1000, 1); signedInUtc = $_.LogonTime } }
        }
        $errors | Where-Object $inRegion | ForEach-Object {
            [ordered]@{ key = Get-FslxKey FSLOGIX_ERROR $_.Host $_.EventID; class = 'FSLOGIX_ERROR'; severity = 'Medium'; host = $_.Host; needsHits = 1
                        evidence = @{ eventId = $_.EventID; count24h = $_.Count; lastSeenUtc = $_.LastSeen; message = $_.Sample } }
        }
    )
    Invoke-FslxSql -Procedure inv.SaveFindings -Parameters @{ Source = 'agent'; Scope = "region:$region"; GateOpen = [bool]$gate.Locks; Findings = ConvertTo-FslxJson $agent }

    $silent = @($running | Where-Object { $h = $hbByHost[$_.host]; -not $h -or $h.AgeMin -gt 15 } | ForEach-Object {
        $h = $hbByHost[$_.host]
        [ordered]@{ key = Get-FslxKey COVERAGE_GAP $_.host; class = 'COVERAGE_GAP'; severity = 'Medium'; host = $_.host; needsHits = $null
                    evidence = @{ catalog = $_.catalog; lastHeartbeatUtc = if ($h) { $h.LastHb.ToString('s') + 'Z' } else { 'never' } } }
    })
    Invoke-FslxSql -Procedure inv.SaveFindings -Parameters @{ Source = 'coverage'; Scope = "region:$region"; GateOpen = [bool]$gate.Hosts; Findings = ConvertTo-FslxJson $silent }
}
