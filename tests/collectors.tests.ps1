# End-to-end test: the real collector scripts, a real SQL Server, real KQL, mocked Azure REST. Started by run-tests.sh.
$ErrorActionPreference = 'Stop'; $InformationPreference = 'SilentlyContinue'; $WarningPreference = 'SilentlyContinue'
Import-Module /repo/collectors/Modules/FslxCollector/FslxCollector.psm1 -Force
$script:fail = 0
function Check($name, $ok) { if ($ok) { "PASS $name" } else { $script:fail++; "FAIL $name" } }
function Job($n) { & "/repo/collectors/$n/run.ps1" -Timer $null 2>&1 | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] } | ForEach-Object { "  ERROR $n`: $_" } }
function Mock($p) { $null = Invoke-RestMethod "$($env:MOCK)/$p" }
function Sql($q) { @(Invoke-FslxSql $q) }
function LockOf($user, $state = 'Open') { (Sql "SELECT Class FROM inv.Exception e JOIN inv.Container c ON c.ContainerId=e.ContainerId WHERE c.UserSid LIKE '%-$(1000+$user)' AND e.Source='reconcile' AND e.State='$state'").Class -join ',' }

Sql "INSERT cfg.StorageShare(Region,StorageAccount,ShareName,ContainerType) VALUES('westeurope','stweu','profiles','Profile'),('westeurope','stweu','odfc','ODFC')"
Mock 'seed?shift=0'

Job fn-inventory
Check 'inventory saves every VHD, skips quarantine and other files' ((Sql "SELECT COUNT(*) n FROM inv.Container WHERE ShareId=1").n -eq 15)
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
Check 'first run opens no lock exception' ((Sql "SELECT COUNT(*) n FROM inv.Exception WHERE Source='reconcile' AND State='Open'").n -eq 0)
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
Check 'claim without handle' ((LockOf 11) -eq 'CLAIM_NO_HANDLE')
$ag = (Sql "SELECT Class, COUNT(*) n FROM inv.Exception WHERE Source='agent' AND State='Open' GROUP BY Class ORDER BY Class" | ForEach-Object { "$($_.Class)=$($_.n)" }) -join ' '
Check "agent findings ($ag)" ($ag -eq 'FSLOGIX_ERROR=1 LOW_FREE_SPACE=1 SESSION_NO_CONTAINER=2')
$cov = (Sql "SELECT HostName FROM inv.Exception WHERE Class='COVERAGE_GAP' AND State='Open' ORDER BY HostName").HostName -join ','
Check "coverage gaps ($cov)" ($cov -eq 'vda2,vda3')
Check 'hosts saved, stopped VM left out' ((Sql 'SELECT COUNT(*) n FROM inv.Host').n -eq 23)
Job fn-reconcile
Check 'third run adds no duplicates' ((Sql "SELECT COUNT(*) n FROM inv.Exception WHERE Source='reconcile'").n -eq 9)

$before = (Sql "SELECT COUNT(*) n FROM inv.Exception WHERE State='Open'").n
Mock 'seed?shift=30'                                    # the whole region's data is 30 minutes late
Job fn-reconcile; Job fn-reconcile; Job fn-reconcile
Check 'late data opens and closes nothing' ((Sql "SELECT COUNT(*) n FROM inv.Exception WHERE State='Open'").n -eq $before)
Check 'late data is recorded as Indeterminate' ((Sql "SELECT TOP 1 Status FROM inv.JobRun WHERE Job='fn-reconcile' ORDER BY StartedUtc DESC").Status -eq 'Indeterminate')

Mock 'drop?user=12'; Mock 'fail?user=1'
Job fn-inventory; Job fn-inventory
Check 'a failed folder: run is Partial, nothing marked Gone' ((Sql "SELECT COUNT(*) n FROM inv.Container WHERE State='Gone'").n -eq 0 -and (Sql "SELECT TOP 1 Status FROM inv.JobRun WHERE Job='fn-inventory' AND ShareId=1 ORDER BY StartedUtc DESC").Status -eq 'Partial')
Mock 'fail'
Job fn-inventory; Job fn-inventory
Check 'missing in two complete runs: Gone' ((Sql "SELECT UserSid FROM inv.Container WHERE State='Gone'").UserSid -like '*-1012')
Job fn-purge
Check 'purge logs itself' ((Sql "SELECT COUNT(*) n FROM ops.AuditEvent WHERE EventType='Purge'").n -eq 1)
"failed: $script:fail"; exit $script:fail
