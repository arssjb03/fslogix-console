<#
    Lock classification. Pure functions: no network, no clock, so every rule can be tested.
    Requirements: F1.2 (list every lock), F1.3 (dead VDA, needs no agent), F1.12 (hung VDA, needs the agent).

    Two kinds of proof, because the agent reaches the machine catalogs one by one:
      storage : the Azure handle list and the VM power state are enough. Never held back by late agent data.
      agent   : needs what the VDAs report. Held back when a region's agent data is late or incomplete.
#>

function Get-FslxRegionGate {
    <#
    .SYNOPSIS Can this region's agent data be trusted enough to open or close exceptions?
    .PARAMETER Running   Running VDAs in catalogs that have the agent. Catalogs without it do not count.
    .PARAMETER MinSilent Low coverage counts only from this many silent VDAs. In a small region one hung VDA
                         would otherwise stop the check and hide its own lock.
    #>
    param([int]$Running, [int]$Fresh, [double[]]$HeartbeatAgesMin, [double]$MinCoveragePct = 90, [double]$MaxAgeMin = 10, [int]$MinSilent = 2)
    $coverage = if ($Running -gt 0) { [math]::Round(100.0 * $Fresh / $Running, 1) } else { 0 }
    $sorted = @($HeartbeatAgesMin | Sort-Object)
    $median = if ($sorted.Count) { $sorted[[int][math]::Floor(($sorted.Count - 1) / 2)] } else { [double]::MaxValue }
    $covered = $coverage -ge $MinCoveragePct -or ($Running - $Fresh) -lt $MinSilent
    [pscustomobject]@{
        Coverage = $coverage
        MedianAgeMin = $median
        Locks = ($Running -gt 0 -and $covered -and $median -le $MaxAgeMin)
        # With half the region silent the pipeline is broken, not the hosts: do not raise one exception per VDA.
        Hosts = ($Running -gt 0 -and $coverage -ge 50)
    }
}

function Get-FslxLock {
    <#
    .SYNOPSIS One row per locked container and client address on one share, with its health.
    .DESCRIPTION Health is OK, SIGNING_IN, NOT_VERIFIED, IGNORED or an exception class.
                 NOT_VERIFIED = the VDA is running, but its machine catalog does not have the agent yet.
    .PARAMETER Handles       Open handles on VHD(X) files: RelPath, ClientIp, OpenTime (utc)
    .PARAMETER Claims        Attached containers reported by fresh hosts: RelPath, Host
    .PARAMETER NoContainer   Sessions without a container on fresh hosts: UserSid, Host
    .PARAMETER Hosts         Latest heartbeat per host, last 7 days: Host, Ips (array), BootTime, AgeMin
    .PARAMETER Vdas          VDAs that exist now (Resource Graph): host, power, catalog, ips (';' separated)
    .PARAMETER PastVdas      VDAs seen in the last 30 days (inv.Host): HostName, Ips (';' separated), LastSeen (utc)
    .PARAMETER AgentCatalogs Machine catalogs where at least one VDA has reported
    #>
    param(
        [object[]]$Handles = @(), [object[]]$Claims = @(), [object[]]$NoContainer = @(), [object[]]$Hosts = @(), [object[]]$Vdas = @(),
        [object[]]$PastVdas = @(), [string[]]$AgentCatalogs = @(), [string[]]$AllowedIps = @(),
        [datetime]$Now, [int]$FreshMin = 15, [int]$SettleMin = 12, [int]$SkewMin = 2
    )
    $dead = 'deallocated', 'stopped'                        # not 'starting' or 'deallocating': wait for the next run

    $hostByIp = @{}                                         # newest heartbeat wins when an address was reused
    foreach ($h in ($Hosts | Sort-Object AgeMin -Descending)) { foreach ($ip in $h.Ips) { $hostByIp[$ip] = $h } }
    $vdaByIp = @{}; $vdaByName = @{}
    foreach ($v in $Vdas) { $vdaByName[$v.host] = $v; foreach ($ip in ([string]$v.ips -split ';')) { if ($ip) { $vdaByIp[$ip] = $v } } }
    $pastByIp = @{}; $pastByName = @{}
    foreach ($p in ($PastVdas | Sort-Object LastSeen)) { $pastByName[$p.HostName] = $p; foreach ($ip in ([string]$p.Ips -split ';')) { if ($ip) { $pastByIp[$ip] = $p } } }
    $claimsByPath = @{}
    foreach ($c in $Claims) { if (-not $claimsByPath.ContainsKey($c.RelPath)) { $claimsByPath[$c.RelPath] = @() }; $claimsByPath[$c.RelPath] += $c.Host }
    $blockedOn = @{}
    foreach ($n in $NoContainer) { if ($n.UserSid) { $blockedOn[$n.UserSid] = $n.Host } }

    foreach ($g in ($Handles | Group-Object RelPath, ClientIp)) {
        $path = $g.Group[0].RelPath; $ip = $g.Group[0].ClientIp
        $opened = ($g.Group | Sort-Object OpenTime | Select-Object -First 1).OpenTime
        $sid = (ConvertFrom-FslxFolderName -Name ($path -split '/')[0].ToUpperInvariant()).Sid
        $claimHosts = @(if ($claimsByPath.ContainsKey($path)) { $claimsByPath[$path] })
        $vda = $vdaByIp[$ip]; $owner = $hostByIp[$ip]
        $name = $null; $power = $null; $proof = 'storage'; $health = $null

        # --- 1. the address belongs to a VDA that has reported ---
        if ($ip -in $AllowedIps) { $health = 'IGNORED' }
        elseif ($owner) {
            $vm = $vdaByName[$owner.Host]; $name = $owner.Host; $power = if ($vm) { $vm.power }
            $moved = -not $vm -or ($vda -and $vda.host -ne $owner.Host)           # VM deleted, or its address now belongs to another VDA
            if ($opened -lt $owner.BootTime.AddMinutes(-$SkewMin)) { $health = 'ORPHAN_HOST_GONE'; $proof = 'agent' }   # opened by whoever had this address before
            elseif ($owner.AgeMin -le $FreshMin) {
                $proof = 'agent'
                $health = if ($owner.Host -in $claimHosts) { 'OK' }
                elseif ($claimHosts.Count -gt 0) { 'LOCK_OTHER_HOST' }
                elseif (($Now - $opened).TotalMinutes -gt $SettleMin) { 'ORPHAN_ON_LIVE_HOST' }
                else { 'SIGNING_IN' }
            }
            elseif ($moved) {
                # Dead only if the handle is from its lifetime. A later handle was opened by the next user of the address: see 2.
                $lastSeen = $Now.AddMinutes(-$owner.AgeMin)
                $past = $pastByName[$owner.Host]; if ($past -and $past.LastSeen -gt $lastSeen) { $lastSeen = $past.LastSeen }
                if ($opened -le $lastSeen.AddMinutes($FreshMin)) { $health = 'ORPHAN_HOST_GONE' } else { $name = $null; $power = $null }
            }
            elseif ($power -eq 'running') { $health = 'ORPHAN_HOST_SILENT'; $proof = 'agent' }
            elseif ($power -in $dead) { $health = 'ORPHAN_HOST_GONE' }
            else { $health = 'NOT_VERIFIED' }
        }

        # --- 2. no agent data for this address: power state and history only ---
        if (-not $health) {
            $past = $pastByIp[$ip]
            if ($vda) {
                $name = $vda.host; $power = $vda.power
                $health = if ($power -in $dead) { 'ORPHAN_HOST_GONE' }
                elseif ($power -eq 'running' -and $vda.catalog -in $AgentCatalogs) { 'UNVERIFIED_NO_AGENT' }              # its catalog has the agent, this VDA does not report
                else { 'NOT_VERIFIED' }
            }
            elseif ($past -and $opened -le $past.LastSeen.AddMinutes($FreshMin)) { $health = 'ORPHAN_HOST_GONE'; $name = $past.HostName }
            # Never a VDA as far as we know: say so. Calling it "gone" could get a working handle closed in Release 2.
            else { $health = 'LOCK_UNMANAGED_HOST' }
        }

        if ($health -in 'ORPHAN_HOST_SILENT', 'ORPHAN_HOST_GONE' -and $sid -and $blockedOn.ContainsKey($sid)) { $health = 'BLOCKING' }
        [pscustomobject]@{
            RelPath = $path; Ip = $ip; Sid = $sid; Host = $name; Power = $power; Opened = $opened; Handles = $g.Count
            Health = $health; Proof = $proof; ClaimHosts = $claimHosts; BlockedOn = if ($health -eq 'BLOCKING') { $blockedOn[$sid] }
        }
    }
}

function Get-FslxLockFinding {
    <#
    .SYNOPSIS Turns the locks that need attention into findings, one per container: the worst one.
    .DESCRIPTION Every finding carries its proof, so the caller can hold back only those that depend on the agent.
    #>
    param([object[]]$Locks = @())
    $rank = @{ BLOCKING = 0; LOCK_OTHER_HOST = 1; ORPHAN_HOST_SILENT = 2; ORPHAN_HOST_GONE = 3; ORPHAN_ON_LIVE_HOST = 4; LOCK_UNMANAGED_HOST = 5; UNVERIFIED_NO_AGENT = 6 }
    foreach ($g in ($Locks | Where-Object { $rank.ContainsKey($_.Health) } | Group-Object RelPath)) {
        $top = @($g.Group | Sort-Object { $rank[$_.Health] })[0]
        [ordered]@{
            key       = Get-FslxKey $top.Health $top.RelPath
            class     = $top.Health
            severity  = if ($top.Health -in 'UNVERIFIED_NO_AGENT', 'LOCK_UNMANAGED_HOST') { 'Medium' } else { 'High' }
            sid       = $top.Sid
            relPath   = $top.RelPath
            host      = if ($top.Host) { $top.Host } else { $top.Ip }
            needsHits = $null
            proof     = $top.Proof
            evidence  = [ordered]@{
                handleIps = @($g.Group | ForEach-Object Ip); openHandles = ($g.Group | Measure-Object Handles -Sum).Sum
                openedUtc = $top.Opened.ToString('s') + 'Z'; powerState = $top.Power; claimedBy = @($top.ClaimHosts); failedSignInOn = $top.BlockedOn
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
