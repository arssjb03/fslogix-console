# Runs on every cold start.
$ErrorActionPreference = 'Stop'
$InformationPreference = 'Continue'
Import-Module "$PSScriptRoot/Modules/FslxCollector/FslxCollector.psm1" -Force
