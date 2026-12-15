$ErrorActionPreference = 'Stop'
$result = @{scenario='entra-oidc'; sha=$env:HEAD_SHA; live='FAIL'; passed=0; step='provenance'}
$site = "$env:PIPELINE_WORKSPACE\reviewed-site"
$iis = $null
$state = $env:LAB_IDP_STATE
Remove-Item Env:\LAB_IDP_STATE
try {
    if ((Get-Content "$site\revision.txt") -cne $env:HEAD_SHA) { throw 'Artifact revision mismatch' }
    $result.step = 'configuration'
    $config = [xml](Get-Content "$site\Web.config" -Raw)
    foreach ($s in $config.configuration.appSettings.add) {
        if ($s.key -eq 'ida:ClientId') { $s.value = ([guid]::Parse($env:LAB_CLIENT_ID)).ToString() }
        if ($s.key -eq 'ida:TenantId') { $s.value = ([guid]::Parse($env:LAB_TENANT_ID)).ToString() }
    }
    $config.Save("$site\Web.config")
    # Owner-installed, read-only IIS Express template with an isolated TLS binding.
    $hostConfig = [xml](Get-Content 'C:\MigrationLab\applicationhost.config' -Raw)
    $vdir = $hostConfig.SelectSingleNode("/configuration/system.applicationHost/sites/site[@name='OidcFixture']/application[@path='/']/virtualDirectory[@path='/']")
    $vdir.physicalPath = $site
    $hostFile = "$env:AGENT_TEMPDIRECTORY\oidc-apphost.config"
    $hostConfig.Save($hostFile)
    $result.step = 'hosting'
    if (Get-NetTCPConnection -LocalPort 44347 -State Listen -ErrorAction SilentlyContinue) { throw 'Lab callback port already in use' }
    $iis = Start-Process "${env:ProgramFiles}\IIS Express\iisexpress.exe" -ArgumentList "/config:`"$hostFile`"","/site:OidcFixture" -PassThru -WindowStyle Hidden
    for ($i=0; $i -lt 30; $i++) {
        if ($iis.HasExited) { throw 'IIS Express exited' }
        if (Get-NetTCPConnection -LocalPort 44347 -State Listen -ErrorAction SilentlyContinue) { break }
        Start-Sleep 1
    }
    $result.step = 'browser'
    $env:LAB_IDP_STATE = $state
    & node "$PSScriptRoot\live-oidc.cjs"
    if ($LASTEXITCODE) { throw 'Live OIDC sign-in did not pass' }
    $result.live = 'PASS'
    $result.passed = 1
} finally {
    Remove-Item Env:\LAB_IDP_STATE -ErrorAction SilentlyContinue
    if ($iis -and !$iis.HasExited) { Stop-Process -Id $iis.Id }
    $result | ConvertTo-Json | Set-Content "$env:AGENT_TEMPDIRECTORY\oidc-result.json"
}
