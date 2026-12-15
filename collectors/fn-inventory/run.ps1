param($Timer)
<#
    fn-inventory — daily at 02:00 UTC.
    Walks each share two levels deep (user folder -> files) and records every file,
    flagging VHD/VHDX containers. Read-only.
#>
$runId = New-FslxRunId
$now = [DateTime]::UtcNow.ToString('o')
$all = [System.Collections.Generic.List[object]]::new()

foreach ($t in Get-FslxStorageTarget) {
    try {
        $folders = @(Get-FslxDirectoryListing -Account $t.account -Share $t.share | Where-Object Kind -eq 'Directory')
        Write-Information ("{0}/{1}: {2} user folders" -f $t.account, $t.share, $folders.Count)

        # Token is fetched once per run; pass the module path so each runspace can import it.
        $modulePath = (Get-Module FslxCollector).Path
        $target = $t
        $rows = $folders | ForEach-Object -ThrottleLimit 16 -Parallel {
            Import-Module $using:modulePath
            $tgt = $using:target
            $folderName = $_.Name
            $who = ConvertFrom-FslxFolderName -Name $folderName
            try {
                foreach ($f in (Get-FslxDirectoryListing -Account $tgt.account -Share $tgt.share -Directory $folderName | Where-Object Kind -eq 'File')) {
                    [ordered]@{
                        TimeGenerated  = $using:now
                        Region         = $tgt.region
                        StorageAccount = $tgt.account
                        Share          = $tgt.share
                        ContainerType  = $tgt.type
                        UserFolder     = $folderName
                        UserSid        = $who.Sid
                        UserSam        = $who.Sam
                        FileName       = $f.Name
                        IsContainer    = [bool]($f.Name -match '\.vhdx?$')
                        SizeBytes      = $f.SizeBytes
                        CreationTime   = ConvertTo-FslxUtc $f.CreationTime
                        LastWriteTime  = ConvertTo-FslxUtc $f.LastWriteTime
                        RunId          = $using:runId
                    }
                }
            }
            catch { Write-Warning "Folder $folderName failed: $($_.Exception.Message)" }
        }
        foreach ($r in $rows) { $all.Add($r) }
    }
    catch {
        Write-Error "Inventory failed for $($t.account)/$($t.share): $($_.Exception.Message)" -ErrorAction Continue
    }
}

Send-FslxLog -Stream 'Custom-FSLx_Inventory' -Records $all.ToArray()
