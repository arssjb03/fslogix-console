<#
.SYNOPSIS
    Builds and deploys the FSLogix Admin Portal (infra + collectors + web app).
.NOTES
    Both the web app and the Function App have public network access disabled, so run this from a
    machine on the corporate network / VNet (jump box or self-hosted agent) with Azure CLI and the
    .NET 8 SDK installed, signed in with `az login` as someone who can deploy to the resource group.
#>
[CmdletBinding()]
param(
    [switch]$SkipInfra,
    [switch]$SkipCollectors,
    [switch]$SkipWeb
)
$ErrorActionPreference = 'Stop'
$root = $PSScriptRoot

if (-not $SkipInfra) {
    Push-Location "$root/infra"
    terraform init
    terraform apply
    Pop-Location
}

$tf = (& { Push-Location "$root/infra"; terraform output -json; Pop-Location }) | ConvertFrom-Json
$rg = $tf.resource_group.value

if (-not $SkipCollectors) {
    $zip = Join-Path ([IO.Path]::GetTempPath()) 'fslx-collectors.zip'
    if (Test-Path $zip) { Remove-Item $zip }
    Compress-Archive -Path "$root/collectors/*" -DestinationPath $zip -Force
    az functionapp deployment source config-zip --resource-group $rg --name $tf.function_app_name.value --src $zip
}

if (-not $SkipWeb) {
    $pub = Join-Path $root 'webapp/publish'
    dotnet publish "$root/webapp/FslxPortal.csproj" -c Release -o $pub
    $zip = Join-Path ([IO.Path]::GetTempPath()) 'fslx-web.zip'
    if (Test-Path $zip) { Remove-Item $zip }
    Compress-Archive -Path "$pub/*" -DestinationPath $zip -Force
    az webapp deploy --resource-group $rg --name $tf.web_app_name.value --src-path $zip --type zip
}

Write-Host "Done. Portal (internal): $($tf.web_app_internal_url.value)"
