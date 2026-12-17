# End-to-end test: the real collector scripts, a real SQL Server, real KQL, mocked Azure REST. Started by run-tests.sh.
$ErrorActionPreference = 'Stop'; $InformationPreference = 'SilentlyContinue'; $WarningPreference = 'SilentlyContinue'
Import-Module /repo/collectors/Modules/FslxCollector/FslxCollector.psm1 -Force
$script:fail = 0
function Check($name, $ok) { if ($ok) { "PASS $name" } else { $script:fail++; "FAIL $name" } }
function Job($n) { & "/repo/collectors/$n/run.ps1" -Timer $null 2>&1 | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] } | ForEach-Object { "  ERROR $n`: $_" } }
function Mock($p) { $null = Invoke-RestMethod "$($env:MOCK)/$p" }
function Sql($q) { @(Invoke-FslxSql $q) }
function LockOf($user, $state = 'Open') { (Sql "SELECT Class FROM inv.Exception e JOIN inv.Container c ON c.ContainerId=e.ContainerId WHERE c.UserSid LIKE '%-$(1000+$user)' AND e.Source IN ('reconcile','storage') AND e.State='$state'").Class -join ',' }

Sql "INSERT cfg.StorageShare(Region,StorageAccount,ShareName,ContainerType) VALUES('westeurope','stweu','profiles','Profile'),('westeurope','stweu','odfc','ODFC')"
Mock 'seed?shift=0'

# Rules that need no data at all
Check 'gate: one silent VDA in a small region does not stop the check' ((Get-FslxRegionGate -Running 9 -Fresh 8 -HeartbeatAgesMin (,3 * 8 + 40)).Locks)
Check 'gate: two silent VDAs below 90% do' (-not (Get-FslxRegionGate -Running 9 -Fresh 7 -HeartbeatAgesMin (,3 * 7 + 40, 40)).Locks)
Check 'gate: no catalog has the agent yet' (-not (Get-FslxRegionGate -Running 0 -Fresh 0 -HeartbeatAgesMin @()).Locks)
$bare = @{ Vdas = @([pscustomobject]@{ host = 'v1'; power = 'running'; catalog = 'C'; ips = '10.1.1.1' }, [pscustomobject]@{ host = 'v2'; power = 'deallocated'; catalog = 'C'; ips = '10.1.1.2' }, [pscustomobject]@{ host = 'v3'; power = 'starting'; catalog = 'C'; ips = '10.1.1.3' }); Now = [datetime]::UtcNow }
$h = { param($ip) [pscustomobject]@{ RelPath = 's-1-5-21-1-2-3-4_a/profile_a.vhdx'; ClientIp = $ip; OpenTime = [datetime]::UtcNow.AddHours(-1) } }
Check 'no agent anywhere: running VDA is not verified, never an exception' ((Get-FslxLock @bare -Handles (& $h '10.1.1.1')).Health -eq 'NOT_VERIFIED' -and -not (Get-FslxLockFinding -Locks (Get-FslxLock @bare -Handles (& $h '10.1.1.1'))))
Check 'no agent anywhere: powered-off VDA is dead' ((Get-FslxLock @bare -Handles (& $h '10.1.1.2')).Health -eq 'ORPHAN_HOST_GONE')
Check 'no agent anywhere: starting VDA is left alone' ((Get-FslxLock @bare -Handles (& $h '10.1.1.3')).Health -eq 'NOT_VERIFIED')
Check 'allowed client is ignored' ((Get-FslxLock @bare -Handles (& $h '10.1.1.2') -AllowedIps '10.1.1.2').Health -eq 'IGNORED')
# Two VDAs that no longer exist. .60 was there until ten minutes ago, .61 until three days ago.
Sql "INSERT inv.Host(HostName,Region,Catalog,PowerState,Ips,LastExpectedUtc) VALUES('old60','westeurope','CAT-2','running','10.0.2.60',DATEADD(minute,-10,SYSUTCDATETIME())),('old61','westeurope','CAT-2','running','10.0.2.61',DATEADD(day,-3,SYSUTCDATETIME()))"

Job fn-inventory
Check 'inventory saves every VHD, skips quarantine and other files' ((Sql "SELECT COUNT(*) n FROM inv.Container WHERE ShareId=1").n -eq 19)
Check 'inventory run is Ok' ((Sql "SELECT TOP 1 Status FROM inv.JobRun WHERE Job='fn-inventory' AND ShareId=1").Status -eq 'Ok')
Job fn-identity
Check 'owner enabled' ((Sql "SELECT Status FROM inv.Owner WHERE UserSid LIKE '%-1001'").Status -eq 'Enabled')
Check 'owner disabled' ((Sql "SELECT Status FROM inv.Owner WHERE UserSid LIKE '%-1002'").Status -eq 'Disabled')
Check 'owner not found in a synced domain' ((Sql "SELECT Status FROM inv.Owner WHERE UserSid LIKE '%-1003'").Status -eq 'NotFound')
Check 'failed lookup is Unknown, not NotFound' ((Sql "SELECT Status FROM inv.Owner WHERE UserSid LIKE '%-1004'").Status -eq 'Unknown')
Check 'domain not synced to Entra is Unknown' ((Sql "SELECT Status FROM inv.Owner WHERE UserSid LIKE '%-1090'").Status -eq 'Unknown')
$inv = (Sql "SELECT Class, COUNT(*) n FROM inv.Exception WHERE Source='inventory' AND State='Open' GROUP BY Class ORDER BY Class" | ForEach-Object { "$($_.Class)=$($_.n)" }) -join ' '
Check "inventory findings ($inv)" ($inv -eq 'DUPLICATE_VHD=2 OVERSIZED=1 OWNER_DISABLED=1 OWNER_NOT_FOUND=1 STALE=1')

Job fn-reconcile
Check 'first run opens no lock exception' ((Sql "SELECT COUNT(*) n FROM inv.Exception WHERE Source IN ('reconcile','storage') AND State='Open'").n -eq 0)
Job fn-reconcile
Check 'claimed and locked by the same host is OK' (-not (LockOf 1))
Check 'blocking: silent host, user stuck elsewhere' ((LockOf 2) -eq 'BLOCKING')
Check 'silent host' ((LockOf 3) -eq 'ORPHAN_HOST_SILENT')
Check 'deleted host' ((LockOf 4) -eq 'ORPHAN_HOST_GONE')
Check 'host without agent' ((LockOf 5) -eq 'UNVERIFIED_NO_AGENT')
Check 'lock on other host' ((LockOf 6) -eq 'LOCK_OTHER_HOST')
Check 'unknown client is unmanaged, never "gone"' ((LockOf 7) -eq 'LOCK_UNMANAGED_HOST')
Check 'live host that does not claim it' ((LockOf 8) -eq 'ORPHAN_ON_LIVE_HOST')
Check 'sign-in in progress is left alone' (-not (LockOf 9))
Check 'handle older than the host boot (IP reused)' ((LockOf 10) -eq 'ORPHAN_HOST_GONE')
Check 'powered-off VDA without the agent' ((LockOf 13) -eq 'ORPHAN_HOST_GONE')
Check 'running VDA in a catalog without the agent raises nothing' (-not (LockOf 14))
Check 'deleted VDA without the agent, known from history' ((LockOf 15) -eq 'ORPHAN_HOST_GONE')
Check 'address reused after the VDA was deleted: unmanaged, never "gone"' ((LockOf 16) -eq 'LOCK_UNMANAGED_HOST')
$lk = (Sql "SELECT CONCAT(CAST(RIGHT(UserSid,4) AS int)-1000,'=',Health,'/',COALESCE(HostName,'?')) x FROM inv.Lock WHERE ShareId=1 AND RIGHT(UserSid,4) IN ('1001','1009','1014') ORDER BY UserSid").x -join ' '
Check "every lock is listed with its health ($lk)" ($lk -eq '1=OK/vda1 9=SIGNING_IN/vda1 14=NOT_VERIFIED/vda50' -and (Sql 'SELECT COUNT(*) n FROM inv.Lock').n -eq 14)
Check 'claim without handle' ((LockOf 11) -eq 'CLAIM_NO_HANDLE')
$ag = (Sql "SELECT Class, COUNT(*) n FROM inv.Exception WHERE Source='agent' AND State='Open' GROUP BY Class ORDER BY Class" | ForEach-Object { "$($_.Class)=$($_.n)" }) -join ' '
Check "agent findings ($ag)" ($ag -eq 'FSLOGIX_ERROR=1 LOW_FREE_SPACE=1 SESSION_NO_CONTAINER=2')
$cov = (Sql "SELECT HostName FROM inv.Exception WHERE Class='COVERAGE_GAP' AND State='Open' ORDER BY HostName").HostName -join ','
Check "coverage gaps ($cov)" ($cov -eq 'vda2,vda3')
Check 'hosts saved, stopped VM left out' ((Sql "SELECT COUNT(*) n FROM inv.Host WHERE HostName NOT LIKE 'old%'").n -eq 24)
Job fn-reconcile
Check 'third run adds no duplicates' ((Sql "SELECT COUNT(*) n FROM inv.Exception WHERE Source IN ('reconcile','storage')").n -eq 12)

$before = (Sql "SELECT COUNT(*) n FROM inv.Exception WHERE State='Open'").n
Mock 'seed?shift=30'                                    # the whole region's data is 30 minutes late
Job fn-reconcile; Job fn-reconcile; Job fn-reconcile
Check 'late data opens and closes nothing' ((Sql "SELECT COUNT(*) n FROM inv.Exception WHERE State='Open'").n -eq $before)
Check 'late data is recorded as Indeterminate' ((Sql "SELECT TOP 1 Status FROM inv.JobRun WHERE Job='fn-reconcile' ORDER BY StartedUtc DESC").Status -eq 'Indeterminate')

Mock 'lock?user=12&ip=10.0.0.99&min=45'
Job fn-reconcile; Job fn-reconcile
Check 'late agent data does not hide a lock on a powered-off VDA' ((LockOf 12) -eq 'ORPHAN_HOST_GONE')

Mock 'drop?user=12'; Mock 'fail?user=1'
Job fn-inventory; Job fn-inventory
Check 'a failed folder: run is Partial, nothing marked Gone' ((Sql "SELECT COUNT(*) n FROM inv.Container WHERE State='Gone'").n -eq 0 -and (Sql "SELECT TOP 1 Status FROM inv.JobRun WHERE Job='fn-inventory' AND ShareId=1 ORDER BY StartedUtc DESC").Status -eq 'Partial')
Mock 'fail'
Job fn-inventory; Job fn-inventory
Check 'missing in two complete runs: Gone' ((Sql "SELECT UserSid FROM inv.Container WHERE State='Gone'").UserSid -like '*-1012')
Job fn-purge
Check 'purge logs itself' ((Sql "SELECT COUNT(*) n FROM ops.AuditEvent WHERE EventType='Purge'").n -eq 1)
"failed: $script:fail"; exit $script:fail
