param($Timer)
<#
    fn-purge - daily at 02:30 UTC. Deletes what is past its retention (cfg.Retention) and logs the run.
    All rules are in the database: see ops.PurgeExpired.
#>
$started = [DateTime]::UtcNow
Invoke-FslxSql -Procedure ops.PurgeExpired
Save-FslxJobRun -RunId (New-FslxRunId) -Job 'fn-purge' -Started $started -Status Ok
