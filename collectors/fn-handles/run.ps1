param($Timer)
<#
    fn-handles — every 5 minutes.
    Lists open SMB handles on every Profile/ODFC share and records those on VHD(X) files.
    An open handle on a container = that container is attached right now.
#>
$runId = New-FslxRunId
$now = [DateTime]::UtcNow.ToString('o')
$records = [System.Collections.Generic.List[object]]::new()

$ipMap = @{}
try { $ipMap = Get-FslxIpToHostMap }
catch { Write-Warning "IP->host lookup failed, continuing without host names: $($_.Exception.Message)" }

foreach ($t in Get-FslxStorageTarget) {
    try {
        $handles = @(Get-FslxShareHandle -Account $t.account -Share $t.share)
        $containerHandles = $handles | Where-Object { $_.Path -match '\.vhdx?$' }
        foreach ($h in $containerHandles) {
            $folder = ($h.Path -split '[\\/]')[0]
            $who = ConvertFrom-FslxFolderName -Name $folder
            $records.Add([ordered]@{
                TimeGenerated     = $now
                Region            = $t.region
                StorageAccount    = $t.account
                Share             = $t.share
                ContainerType     = $t.type
                Path              = $h.Path
                UserFolder        = $folder
                UserSid           = $who.Sid
                UserSam           = $who.Sam
                HandleId          = $h.HandleId
                SessionId         = $h.SessionId
                ClientIp          = $h.ClientIp
                ClientName        = $h.ClientName
                HostName          = $ipMap[$h.ClientIp]
                OpenTime          = ConvertTo-FslxUtc $h.OpenTime
                LastReconnectTime = ConvertTo-FslxUtc $h.LastReconnectTime
                RunId             = $runId
            })
        }
        Write-Information ("{0}/{1}: {2} handles, {3} on containers" -f $t.account, $t.share, $handles.Count, @($containerHandles).Count)
    }
    catch {
        Write-Error "Handle listing failed for $($t.account)/$($t.share): $($_.Exception.Message)" -ErrorAction Continue
    }
}

Send-FslxLog -Stream 'Custom-FSLx_Handles' -Records $records.ToArray()
