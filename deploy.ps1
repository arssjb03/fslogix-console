<#
.SYNOPSIS
    Deploys the FSLogix Console: infrastructure, database, collectors and web app.
.NOTES
    Public access is off on the web app, the Function App and the database, so run this from a machine inside the
    network, with PowerShell 7, Terraform, Azure CLI and the .NET 8 SDK. Sign in with `az login` as a member of the
    database admin group who can also deploy to the resource group.

    The web app is deployed only with -IncludeWeb: it still has to be moved to the new data sources (see README, Status).
#>
[CmdletBinding()]
param([switch]$SkipInfra, [switch]$SkipDatabase, [switch]$SkipCollectors, [switch]$IncludeWeb)
$ErrorActionPreference = 'Stop'
$root = $PSScriptRoot
function Assert-Exit($what) { if ($LASTEXITCODE -ne 0) { throw "$what failed ($LASTEXITCODE)" } }

Push-Location "$root/infra"
try {
    if (-not $SkipInfra) { terraform init; Assert-Exit 'terraform init'; terraform apply; Assert-Exit 'terraform apply' }
    $tf = terraform output -json | ConvertFrom-Json; Assert-Exit 'terraform output'
}
finally { Pop-Location }
$rg = $tf.resource_group.value

if (-not $SkipDatabase) {
    $token = az account get-access-token --resource https://database.windows.net/ --query accessToken -o tsv; Assert-Exit 'az login'
    $cn = [System.Data.SqlClient.SqlConnection]::new("Server=tcp:$($tf.sql_server.value),1433;Database=$($tf.sql_database.value);Encrypt=True")
    $cn.AccessToken = $token; $cn.Open()
    function Invoke-Sql($text, $p = @{}) {
        $c = $cn.CreateCommand(); $c.CommandText = $text; $c.CommandTimeout = 300
        foreach ($k in $p.Keys) { $null = $c.Parameters.AddWithValue("@$k", $p[$k]) }
        $c.ExecuteScalar()
    }
    try {
        if ((Invoke-Sql "SELECT COUNT(*) FROM sys.schemas WHERE name = 'ops'") -eq 0) {
            Write-Host 'Creating the database schema'
            foreach ($batch in (Get-Content "$root/sql/01-schema.sql" -Raw) -split '(?m)^\s*GO\s*$') { if ($batch.Trim()) { $null = Invoke-Sql $batch } }
        }
        else { Write-Host 'Schema exists, left as it is' }

        # Users are created from the client ID, so the SQL server needs no permission to read Entra.
        foreach ($u in $tf.database_users.value.PSObject.Properties) {
            $name = $u.Name.Replace(']', ']]'); $sid = '0x' + [Convert]::ToHexString(([guid]$u.Value.client_id).ToByteArray())
            $null = Invoke-Sql "IF DATABASE_PRINCIPAL_ID(N'$($u.Name.Replace("'", "''"))') IS NULL CREATE USER [$name] WITH SID = $sid, TYPE = E"
            foreach ($role in $u.Value.roles) { $null = Invoke-Sql "ALTER ROLE [$role] ADD MEMBER [$name]" }
        }
        foreach ($s in $tf.storage_shares.value) {
            $null = Invoke-Sql 'IF NOT EXISTS (SELECT 1 FROM cfg.StorageShare WHERE StorageAccount = @a AND ShareName = @s) INSERT cfg.StorageShare (Region, StorageAccount, ShareName, ContainerType) VALUES (@r, @a, @s, @t)' `
                @{ r = $s.region; a = $s.account.ToLower(); s = $s.share.ToLower(); t = $s.type }
        }
    }
    finally { $cn.Dispose() }
}

if (-not $SkipCollectors) {
    $zip = Join-Path ([IO.Path]::GetTempPath()) 'fslx-collectors.zip'
    Compress-Archive -Path "$root/collectors/*" -DestinationPath $zip -Force
    az functionapp deployment source config-zip --resource-group $rg --name $tf.function_app_name.value --src $zip; Assert-Exit 'Collector deployment'
}

if ($IncludeWeb) {
    # The sign-in secret goes straight to Key Vault: not in Terraform state, not on screen.
    $kv = $tf.key_vault_name.value
    if (-not (az keyvault secret list --vault-name $kv --query "[?name=='easyauth-client-secret'].name" -o tsv)) {
        $secret = az ad app credential reset --id $tf.entra_app_id.value --append --display-name easyauth --years 1 --query password -o tsv; Assert-Exit 'Client secret'
        $null = az keyvault secret set --vault-name $kv --name easyauth-client-secret --value $secret; Assert-Exit 'Key Vault'
    }
    $pub = Join-Path $root 'webapp/publish'
    dotnet publish "$root/webapp/FslxPortal.csproj" -c Release -o $pub; Assert-Exit 'dotnet publish'
    $zip = Join-Path ([IO.Path]::GetTempPath()) 'fslx-web.zip'
    Compress-Archive -Path "$pub/*" -DestinationPath $zip -Force
    az webapp deploy --resource-group $rg --name $tf.web_app_name.value --src-path $zip --type zip; Assert-Exit 'Web app deployment'
}
Write-Host "Done. Console (internal): $($tf.web_app_internal_url.value)"
