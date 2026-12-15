param($Timer)
<#
    fn-inventory - starts every hour, works only in the hours set in FSLX_INVENTORY_HOURS (UTC), so each region
    is listed in its own night. Walks each share two levels deep (user folder -> files). Read-only.
#>
$hours = $env:FSLX_INVENTORY_HOURS | ConvertFrom-Json -AsHashtable      # {"westeurope":1,"eastus2":7,"southeastasia":18}
$hour = [DateTime]::UtcNow.Hour
$due = @(Get-FslxShare | Where-Object { $env:FSLX_INVENTORY_NOW -eq '1' -or ($hours.ContainsKey($_.Region) -and [int]$hours[$_.Region] -eq $hour) })
if ($due.Count -eq 0) { return }

$runId = New-FslxRunId
foreach ($s in $due) {
    $started = [DateTime]::UtcNow
    try {
        $folders = @(Get-FslxDirectoryListing -Account $s.StorageAccount -Share $s.ShareName | Where-Object { $_.Kind -eq 'Directory' -and $_.Name -ne '_quarantine' })
        $modulePath = (Get-Module FslxCollector).Path
        $result = @($folders | ForEach-Object -ThrottleLimit 16 -Parallel {
            Import-Module $using:modulePath
            $share = $using:s; $folder = $_.Name
            try {
                $vhd = @(Get-FslxDirectoryListing -Account $share.StorageAccount -Share $share.ShareName -Directory $folder | Where-Object { $_.Kind -eq 'File' -and $_.Name -match '\.vhdx?$' })
                $sid = (ConvertFrom-FslxFolderName -Name $folder).Sid
                foreach ($f in $vhd) {
                    [pscustomobject]@{ relPath = ConvertTo-FslxRelPath "$folder/$($f.Name)"; sid = $sid; size = $f.SizeBytes
                                       created = ConvertTo-FslxUtc $f.CreationTime; lastWrite = ConvertTo-FslxUtc $f.LastWriteTime; vhdCount = $vhd.Count }
                }
            }
            catch { [pscustomobject]@{ failed = $folder; message = $_.Exception.Message } }
        })
        $failed = @($result | Where-Object { $_.PSObject.Properties['failed'] })
        $rows = @($result | Where-Object { -not $_.PSObject.Properties['failed'] })
        foreach ($f in ($failed | Select-Object -First 5)) { Write-Warning "Folder $($f.failed): $($f.message)" }

        # With a failed folder the listing is not complete, so nothing may be marked as missing.
        Invoke-FslxSql -Procedure inv.SaveInventory -Parameters @{ RunId = [guid]$runId; ShareId = $s.ShareId; Complete = ($failed.Count -eq 0); Rows = ConvertTo-FslxJson $rows; NowUtc = $started }
        Invoke-FslxSql -Procedure inv.RefreshInventoryFindings -Parameters @{ ShareId = $s.ShareId }
        Save-FslxJobRun -RunId $runId -ShareId $s.ShareId -Job 'fn-inventory' -Started $started -Status $(if ($failed.Count) { 'Partial' } else { 'Ok' }) -Metrics @{ folders = $folders.Count; containers = $rows.Count; failedFolders = $failed.Count }
        Write-Information "$($s.StorageAccount)/$($s.ShareName): $($rows.Count) containers in $($folders.Count) folders, $($failed.Count) failed"
    }
    catch {
        Write-Error "Inventory failed for $($s.StorageAccount)/$($s.ShareName): $($_.Exception.Message)" -ErrorAction Continue
        Save-FslxJobRun -RunId $runId -ShareId $s.ShareId -Job 'fn-inventory' -Started $started -Status Failed -Metrics @{ error = $_.Exception.Message }
    }
}
