# Static analysis of every PowerShell file in the repository. Errors and warnings fail the run.
$ErrorActionPreference = 'Stop'
if (-not (Get-Module -ListAvailable PSScriptAnalyzer)) { Install-PSResource PSScriptAnalyzer -TrustRepository -Quiet }
$skip = @(
    'PSAvoidUsingWriteHost'                      # deploy.ps1 talks to the person running it
    'PSUseSingularNouns'
    'PSUseShouldProcessForStateChangingFunctions' # the jobs run unattended
    'PSReviewUnusedParameter'                    # the Timer parameter is required by Azure Functions
    'PSUseDeclaredVarsMoreThanAssignments'       # false alarms on values used inside -Parallel blocks
    'PSAvoidUsingPositionalParameters'
    'PSUseBOMForUnicodeEncodedFile'
    'PSMissingModuleManifestField'               # requirements.psd1 is an Azure Functions file, not a module manifest
)
$found = Invoke-ScriptAnalyzer -Path "$PSScriptRoot/.." -Recurse -Severity Error, Warning -ExcludeRule $skip | Where-Object ScriptName -notlike '*.tests.ps1'
$found | Format-Table Severity, ScriptName, Line, RuleName, Message -AutoSize -Wrap
if ($found) { exit 1 }
'No findings.'
