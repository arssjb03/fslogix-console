<#
    Lock classification. Pure functions: no network, no clock, so every rule can be tested.
    Rules: design v0.4 section 7.1, plus LOCK_UNMANAGED_HOST from v0.5 section 3.
#>

function Get-FslxRegionGate {
    <#
    .SYNOPSIS Can this region's agent data be trusted enough to open or close exceptions?
    #>
    param([int]$Running, [int]$Fresh, [double[]]$HeartbeatAgesMin, [double]$MinCoveragePct = 90, [double]$MaxAgeMin = 10)
    $coverage = if ($Running -gt 0) { [math]::Round(100.0 * $Fresh / $Running, 1) } else { 0 }
    $sorted = @($HeartbeatAgesMin | Sort-Object)
    $median = if ($sorted.Count) { $sorted[[int][math]::Floor(($sorted.Count - 1) / 2)] } else { [double]::MaxValue }
    [pscustomobject]@{
        Coverage = $coverage
        MedianAgeMin = $median
        Locks = ($coverage -ge $MinCoveragePct -and $median -le $MaxAgeMin)
        # With half the region silent the pipeline is broken, not the hosts: do not raise one exception per VDA.
        Hosts = ($coverage -ge 50)
    }
}

function Get-FslxLockFinding {
    <#
    .SYNOPSIS Classifies every locked container on one share. Returns only what is not OK.
    .PARAMETER Handles    Open handles on VHD(X) files: RelPath, ClientIp, OpenTime (utc)
    .PARAMETER Claims     Attached containers reported by fresh hosts: RelPath, Host, UserSid, AttachTime
    .PARAMETER NoContainer Sessions without a container on fresh hosts: UserSid, Host
    .PARAMETER Hosts      Latest heartbeat per host, last 7 days: Host, Ips (array), BootTime, AgeMin
    .PARAMETER Vdas       VMs from Resource Graph: host, power, ips (';' separated)
    #>
    param(
        [object[]]$Handles = @(), [object[]]$Claims = @(), [object[]]$NoContainer = @(), [object[]]$Hosts = @(), [object[]]$Vdas = @(),
        [string[]]$AllowedIps = @(), [datetime]$Now, [int]$FreshMin = 15, [int]$SettleMin = 12, [int]$SkewMin = 2
    )
    $rank = @{ BLOCKING = 0; LOCK_OTHER_HOST = 1; ORPHAN_HOST_SILENT = 2; ORPHAN_HOST_GONE = 3; ORPHAN_ON_LIVE_HOST = 4; LOCK_UNMANAGED_HOST = 5; UNVERIFIED_NO_AGENT = 6 }

    $hostByIp = @{}                                         # newest heartbeat wins when an IP was reused
    foreach ($h in ($Hosts | Sort-Object AgeMin -Descending)) { foreach ($ip in $h.Ips) { $hostByIp[$ip] = $h } }
    $vdaByIp = @{}; $vdaByName = @{}
    foreach ($v in $Vdas) { $vdaByName[$v.host] = $v; foreach ($ip in ([string]$v.ips -split ';')) { if ($ip) { $vdaByIp[$ip] = $v } } }
    $claimsByPath = @{}
    foreach ($c in $Claims) { if (-not $claimsByPath.ContainsKey($c.RelPath)) { $claimsByPath[$c.RelPath] = @() }; $claimsByPath[$c.RelPath] += $c }
    $blockedOn = @{}
    foreach ($n in $NoContainer) { if ($n.UserSid) { $blockedOn[$n.UserSid] = $n.Host } }

    foreach ($g in ($Handles | Group-Object RelPath)) {
        $path = $g.Name
        $claimHosts = @(if ($claimsByPath.ContainsKey($path)) { $claimsByPath[$path] | ForEach-Object Host })
        $sid = (ConvertFrom-FslxFolderName -Name ($path -split '/')[0].ToUpperInvariant()).Sid
        $found = foreach ($ipGroup in ($g.Group | Group-Object ClientIp)) {
            $ip = $ipGroup.Name
            if ($ip -in $AllowedIps) { continue }
            $opened = ($ipGroup.Group | Sort-Object OpenTime | Select-Object -First 1).OpenTime
            $owner = $hostByIp[$ip]; $vda = $vdaByIp[$ip]; $class = $null; $target = $ip

            if ($owner -and $opened -lt $owner.BootTime.AddMinutes(-$SkewMin)) {
                $class = 'ORPHAN_HOST_GONE'                 # opened by whoever had this IP before
            }
            elseif ($owner -and $owner.AgeMin -le $FreshMin) {
                $target = $owner.Host
                if ($owner.Host -in $claimHosts) { continue }                                # OK
                elseif ($claimHosts.Count -gt 0) { $class = 'LOCK_OTHER_HOST' }
                elseif (($Now - $opened).TotalMinutes -gt $SettleMin) { $class = 'ORPHAN_ON_LIVE_HOST' }
                else { continue }                                                            # sign-in in progress
            }
            elseif ($owner) {
                $target = $owner.Host
                $vm = $vdaByName[$owner.Host]
                $class = if ($vm -and $vm.power -eq 'running') { 'ORPHAN_HOST_SILENT' } else { 'ORPHAN_HOST_GONE' }
            }
            elseif ($vda -and $vda.power -eq 'running') { $class = 'UNVERIFIED_NO_AGENT'; $target = $vda.host }
            # Never seen this IP from a VDA: say so. Calling it "gone" could get a working handle closed in Phase 2.
            else { $class = 'LOCK_UNMANAGED_HOST' }

            if ($class -in 'ORPHAN_HOST_SILENT', 'ORPHAN_HOST_GONE' -and $sid -and $blockedOn.ContainsKey($sid)) { $class = 'BLOCKING' }
            [pscustomobject]@{ Class = $class; Target = $target; Ip = $ip; Opened = $opened; Handles = $ipGroup.Count }
        }
        if (-not $found) { continue }
        $top = @($found | Sort-Object { $rank[$_.Class] })[0]
        [ordered]@{
            key       = Get-FslxKey $top.Class $path
            class     = $top.Class
            severity  = if ($top.Class -in 'UNVERIFIED_NO_AGENT', 'LOCK_UNMANAGED_HOST') { 'Medium' } else { 'High' }
            sid       = $sid
            relPath   = $path
            host      = $top.Target
            needsHits = $null
            evidence  = [ordered]@{
                handleIps = @($found | ForEach-Object Ip); openHandles = ($found | Measure-Object Handles -Sum).Sum
                openedUtc = $top.Opened.ToString('s') + 'Z'; claimedBy = $claimHosts
                failedSignInOn = if ($top.Class -eq 'BLOCKING') { $blockedOn[$sid] } else { $null }
            }
        }
    }
}

function Get-FslxKey {
    <# .SYNOPSIS Stable 64-character key, so the same problem stays one exception across runs. #>
    param([Parameter(ValueFromRemainingArguments)][string[]]$Parts)
    $sha = [System.Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes(($Parts -join '|').ToLowerInvariant()))
    [Convert]::ToHexString($sha)
}
