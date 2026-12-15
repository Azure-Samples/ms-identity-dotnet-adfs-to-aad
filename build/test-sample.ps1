param([Parameter(Mandatory)][ValidateSet('adfs','entra','oidc')][string]$Scenario)
$ErrorActionPreference = 'Stop'
$dirs = Import-PowerShellDataFile "$PSScriptRoot\scenarios.psd1"
$root = Split-Path $PSScriptRoot
$dir = Join-Path $root $dirs[$Scenario]
$resultDir = Join-Path $root "artifacts\$Scenario"
$null = New-Item $resultDir -ItemType Directory -Force
$result = [ordered]@{ scenario=$Scenario; target='net472'; build='NOT RUN'; mock='NOT RUN'; live='NOT RUN'; passed=0 }
try {
    $result.build = 'FAIL'
    $vs = & "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe" -latest -products '*' -requires Microsoft.Component.MSBuild -property installationPath
    if (!$vs) { throw 'Install Visual Studio Web build tools and .NET Framework 4.7.2 targeting pack.' }
    $sln = @(Get-ChildItem "$dir\*.sln")
    if ($sln.Count -ne 1) { throw "Expected one solution for $Scenario" }
    & "$vs\MSBuild\Current\Bin\MSBuild.exe" $sln[0].FullName -restore -p:RestorePackagesConfig=true '-p:RestoreSources=https://api.nuget.org/v3/index.json' -p:Configuration=Release -verbosity:quiet -nologo
    if ($LASTEXITCODE) { throw "MSBuild failed: $LASTEXITCODE" }
    $result.build = 'PASS'
    $result.mock = 'FAIL'
    $bin = Join-Path $dir bin
    $exe = Join-Path $bin Fixture.exe
    $oidc = $Scenario -eq 'oidc'
    $protocol = if ($oidc) {'OpenIdConnect'} else {'WsFederation'}
    $sample = if ($oidc) {'WebApp_SAML_to_OIDC'} else {'WebApp_SAML'}
    $handler = if ($oidc) {'System.IdentityModel.Tokens.Jwt'} else {'Microsoft.IdentityModel.Tokens.Saml'}
    $refs = 'Owin','Microsoft.Owin','Microsoft.Owin.Security',"Microsoft.Owin.Security.$protocol",'Microsoft.IdentityModel.Tokens',$handler,$sample | ForEach-Object { "/r:$bin\$_.dll" }
    $define = if ($oidc) {'/define:OIDC'} else {'/define:WSFED'}
    & "$vs\MSBuild\Current\Bin\Roslyn\csc.exe" /nologo $define "/out:$exe" $refs /r:System.Web.dll /r:System.Net.Http.dll "$PSScriptRoot\AuthFixture.cs"
    if ($LASTEXITCODE) { throw 'Fixture compile failed' }
    $cfg = [xml](Get-Content "$dir\Web.config" -Raw)
    foreach ($s in $cfg.configuration.appSettings.add) {
        switch ($s.key) {
            'ida:ADFSMetadata' { $s.value = "https://$Scenario.invalid/metadata" }
            'ida:Wtrealm' { $s.value = "urn:fixture:$Scenario" }
            'ida:ClientId' { $s.value = 'fixture-client' }
            'ida:TenantId' { $s.value = 'fixture-tenant' }
        }
    }
    $testCfg = [xml]("<configuration>"+$cfg.configuration.appSettings.OuterXml+$cfg.configuration.runtime.OuterXml+"</configuration>")
    $testCfg.Save("$exe.config")
    $output = @(& $exe $Scenario)
    $output | Write-Host
    $result.passed = @($output | Where-Object { $_ -clike 'PASS *' }).Count
    if ($LASTEXITCODE -or ($output -join ',') -cne 'PASS challenge,PASS signed-callback,PASS callback-rejection') { throw 'Missing or failed required protocol tests' }
    $result.mock = 'PASS'
} finally {
    $result | ConvertTo-Json | Set-Content "$resultDir\result.json"
}
