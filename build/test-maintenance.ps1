$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\maintenance.ps1"
foreach ($name in 'adfs','entra','oidc') {
    $discovered = Get-Sample $name
    if ($discovered.Direct.Count -lt 5 -or $discovered.Project.Extension -ne '.csproj') { throw "Discovery failed: $name" }
}
if ((Get-Stable @('4.0.9','4.0.10','5.0.0-beta.1')) -ne '4.0.10') { throw 'Stable ordering failed' }
$entry = @{ Current='4.0.1'; Latest='4.0.1'; Release='fixture'; Source='fixture'; Asset='fixture' }
if ((Get-Decision @($entry) $false) -ne 'current') { throw 'No-op failed' }
$entry.Latest = '4.2.3'
if ((Get-Decision @($entry) $false) -ne 'ready') { throw 'Candidate not discovered' }
if ((Get-Decision @($entry) (Test-Overlap @('2-AAD-Migration/2-3-From-SAML-to-OIDC/packages.config') 'oidc')) -ne 'overlap' -or
    (Test-Overlap @('2-AAD-Migration/2-1-SAML-WebApp/Web.config') 'oidc')) { throw 'Overlap discrimination failed' }
foreach ($case in @(@{Latest='5.0.0';Source='fixture'},@{Latest='3.9.9';Source='fixture'},@{Latest='4.2.3';Source=''})) {
    $entry.Latest=$case.Latest; $entry.Source=$case.Source
    try { Get-Decision @($entry) $false; throw 'Invalid plan accepted' }
    catch { if ($_.Exception.Message -notlike 'BLOCKED:*') { throw } }
}
Write-Host 'PASS discovery, stable ordering, no-op, overlap, ready, migration, downgrade and missing evidence'
