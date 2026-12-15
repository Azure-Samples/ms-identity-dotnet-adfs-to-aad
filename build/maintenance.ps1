# Dot-sourced by the trusted workflow and its offline tests. All paths originate
# in the checked-in inventory, never in PR titles, comments or workflow inputs.
$ErrorActionPreference = 'Stop'
$samples = Import-PowerShellDataFile "$PSScriptRoot\scenarios.psd1"
$katana = @('Microsoft.Owin','Microsoft.Owin.Host.SystemWeb','Microsoft.Owin.Security',
    'Microsoft.Owin.Security.Cookies','Microsoft.Owin.Security.OpenIdConnect','Microsoft.Owin.Security.WsFederation')

function Get-Sample($name) {
    if (!$samples.ContainsKey($name)) { throw "Unknown scenario: $name" }
    $dir = Join-Path (Split-Path $PSScriptRoot) $samples[$name]
    $project = @(Get-ChildItem "$dir\*.csproj")
    if ($project.Count -ne 1) { throw 'Expected one project' }
    $xml = [xml](Get-Content $project[0].FullName -Raw)
    if (@($xml.Project.PropertyGroup.TargetFrameworkVersion | Where-Object { $_ }) -join ',' -cne 'v4.7.2') {
        throw 'BLOCKED: net472 target changed; migration review required'
    }
    $packages = @(([xml](Get-Content "$dir\packages.config" -Raw)).packages.package)
    $direct = @($packages | Where-Object { $_.id -in $katana })
    $protocol = if ($name -eq 'oidc') {'OpenIdConnect'} else {'WsFederation'}
    if ("Microsoft.Owin.Security.$protocol" -notin $direct.id -or
        @($packages | Where-Object { $_.id -like 'Microsoft.Owin*' -and $_.id -notin $katana }).Count) {
        throw 'BLOCKED: unrecognized protocol dependency inventory'
    }
    @{ Dir=$dir; Project=$project[0]; Xml=$xml; Packages=$packages; Direct=$direct }
}

function Get-Stable($versions) {
    $stable = @($versions | Where-Object { $_ -match '^\d+\.\d+\.\d+(?:\.\d+)?$' } | Sort-Object { [version]$_ } -Descending)
    if (!$stable.Count) { throw 'BLOCKED: missing stable NuGet version evidence' }
    $stable[0]
}

function Invoke-GhJson([string[]]$Arguments) {
    $json = & gh @Arguments
    if ($LASTEXITCODE) { throw 'BLOCKED: GitHub evidence lookup failed' }
    ConvertFrom-Json ($json -join "`n")
}

function Test-Overlap($paths, $name) {
    $prefix = $samples[$name].Replace('\','/') + '/'
    foreach ($path in $paths) { if ($path.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)) { return $true } }
    return $false
}

function Test-OpenPR($repo, $name) {
    $prs = @(Invoke-GhJson @('api',"repos/$repo/pulls?state=open&per_page=100"))
    if ($prs.Count -ge 100) { throw 'BLOCKED: PR inventory exceeds review bound' }
    foreach ($pr in $prs) {
        $files = @(Invoke-GhJson @('api',"repos/$repo/pulls/$($pr.number)/files?per_page=100"))
        if ($files.Count -ge 100) { throw 'BLOCKED: PR file inventory exceeds review bound' }
        if (Test-Overlap $files.filename $name) { return $true }
    }
    return $false
}

function Get-Decision($entries, [bool]$overlap) {
    if ($overlap) { return 'overlap' }
    if (!$entries.Count) { throw 'BLOCKED: empty candidate' }
    foreach ($item in $entries) {
        if (!$item.Release -or !$item.Source -or !$item.Asset -or
            [version]$item.Latest -lt [version]$item.Current -or
            (([version]$item.Latest).Major -ne ([version]$item.Current).Major -and
             !($item.Id -eq 'Newtonsoft.Json' -and ([version]$item.Current).Major -eq 12 -and ([version]$item.Latest).Major -eq 13))) {
            throw 'BLOCKED: incomplete evidence, downgrade or major-version migration'
        }
    }
    if (@($entries | Where-Object { $_.Latest -ne $_.Current }).Count) { return 'ready' }
    'current'
}

function Get-Plan($repo, $name) {
    $sample = Get-Sample $name
    if (Test-OpenPR $repo $name) { return @{ Decision='overlap'; Entries=@() } }
    $entries = @()
    $requirements = @()
    $versions = @{}
    foreach ($pkg in $sample.Packages) { $versions[$pkg.id] = $pkg.version }
    $vs = & "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe" -latest -products '*' -property installationPath
    Add-Type -Path "$vs\Common7\IDE\CommonExtensions\Microsoft\NuGet\NuGet.Versioning.dll"
    foreach ($pkg in @($sample.Direct) + @($sample.Packages | Where-Object id -eq 'Newtonsoft.Json')) {
        $id = $pkg.id
        $source = 'aspnet/AspNetKatana'
        if ($id -eq 'Newtonsoft.Json') {
            $need = @($requirements | Where-Object { $_.id -eq $id -and
                ![NuGet.Versioning.VersionRange]::Parse($_.version).Satisfies([NuGet.Versioning.NuGetVersion]::Parse($pkg.version)) })
            if (!$need.Count) { continue }
            $source = 'JamesNK/Newtonsoft.Json'
        }
        $next = "https://www.nuget.org/api/v2/FindPackagesById()?id='$id'&semVerLevel=2.0.0"
        $stable = @()
        do {
            if (!$next.StartsWith('https://www.nuget.org/api/v2/')) { throw 'Unexpected feed pagination URL' }
            $page = [xml](Invoke-WebRequest $next).Content
            $stable += @($page.feed.entry | Where-Object { $_.properties.IsLatestVersion.'#text' -eq 'true' } | ForEach-Object { $_.properties.Version })
            $next = ($page.feed.link | Where-Object rel -eq 'next').href
        } while ($next -and !$stable.Count)
        $latest = Get-Stable $stable
        $tag = if ($source -eq 'aspnet/AspNetKatana') { "v$latest" } else { $latest }
        $release = Invoke-GhJson @('api',"repos/$source/releases/tags/$tag")
        if ($release.tag_name -cne $tag -or $release.draft -or $release.prerelease) { throw "BLOCKED: missing stable release for $id" }
        $commit = (Invoke-GhJson @('api',"repos/$source/commits/$tag")).sha
        if ($commit -cnotmatch '^[0-9a-f]{40}$') { throw 'BLOCKED: missing source commit' }
        $asset = "lib/net45/$id.dll"
        $uri = "https://www.nuget.org/api/v2/package/$id/$latest"
        $tmp = New-TemporaryFile
        try {
            Invoke-WebRequest $uri -OutFile $tmp.FullName
            $zip = [IO.Compression.ZipFile]::OpenRead($tmp.FullName)
            try {
                if (!$zip.GetEntry($asset) -or @($zip.Entries | Where-Object FullName -match '^(build|tools|content|runtimes|analyzers)').Count) {
                    throw "BLOCKED: $id asset layout changed; runtime migration review required"
                }
                $reader = [IO.StreamReader]::new($zip.GetEntry("$id.nuspec").Open())
                try { $spec = ([xml]$reader.ReadToEnd()).package.metadata } finally { $reader.Dispose() }
                if ($spec.id -cne $id -or $spec.version -ne $latest -or $spec.repository.commit -cne $commit -or
                    $spec.repository.url.TrimEnd('/') -notin "https://github.com/$source","https://github.com/$source.git") { throw 'BLOCKED: inconsistent NuGet source evidence' }
                $deps = $spec.dependencies
                if ($deps.group) {
                    $group = @($deps.group | Where-Object targetFramework -in '.NETFramework4.5','net45')
                    if ($group.Count -ne 1) { throw 'BLOCKED: dependency target framework changed' }
                    $deps = $group[0]
                }
                $requirements += @($deps.dependency | Where-Object { $_ })
                $dll = New-TemporaryFile
                try {
                    [IO.Compression.ZipFileExtensions]::ExtractToFile($zip.GetEntry($asset),$dll.FullName,$true)
                    $assembly = [Reflection.AssemblyName]::GetAssemblyName($dll.FullName)
                    if ($assembly.Name -cne $id) { throw 'BLOCKED: unexpected assembly' }
                } finally { Remove-Item -LiteralPath $dll.FullName }
            } finally { $zip.Dispose() }
            $entries += @{ Id=$id; Current=$pkg.version; Latest=$latest; Assembly=$assembly.Version.ToString(); Asset=$asset;
                Package=$uri; Digest=(Get-FileHash $tmp.FullName).Hash; Release=$release.html_url; Source="https://github.com/$source/commit/$commit" }
            $versions[$id] = $latest
        } finally { Remove-Item -LiteralPath $tmp.FullName }
    }
    foreach ($dep in $requirements) {
        if (!$versions.ContainsKey($dep.id) -or
            ![NuGet.Versioning.VersionRange]::Parse($dep.version).Satisfies([NuGet.Versioning.NuGetVersion]::Parse($versions[$dep.id]))) {
            throw "BLOCKED: $($dep.id) dependency change outside selected cohort"
        }
    }
    @{ Decision=(Get-Decision $entries $false); Entries=$entries }
}

function Set-Candidate($name, $plan) {
    if ($plan.Decision -ne 'ready') { throw 'Expected an actionable plan' }
    $sample = Get-Sample $name
    foreach ($file in 'packages.config',$sample.Project.Name,'Web.config') {
        $path = Join-Path $sample.Dir $file
        $doc = [Xml.XmlDocument]::new()
        $doc.PreserveWhitespace = $true
        $doc.Load($path)
        $changed = $false
        foreach ($e in $plan.Entries) {
            if ($e.Current -eq $e.Latest) { continue }
            if ($e.Id -notin ($katana + 'Newtonsoft.Json')) { throw 'Unapproved dependency' }
            if ($file -eq 'packages.config') {
                $node = $doc.SelectSingleNode("/packages/package[@id='$($e.Id)']")
                if ($node.version -cne $e.Current) { throw 'Manifest drift' }
                $node.version = $e.Latest
            } elseif ($file -eq 'Web.config') {
                $nodes = $doc.SelectNodes("//*[local-name()='assemblyIdentity' and @name='$($e.Id)']/../*[local-name()='bindingRedirect']")
                if (!$nodes.Count) { continue }
                foreach ($node in $nodes) {
                    $node.oldVersion = "0.0.0.0-$($e.Assembly)"
                    $node.newVersion = $e.Assembly
                }
            } else {
                $old = "packages\$($e.Id).$($e.Current)\$($e.Asset.Replace('/','\'))"
                $nodes = @($doc.SelectNodes("//*[local-name()='HintPath']") | Where-Object InnerText -ceq $old)
                if ($nodes.Count -ne 1) { throw "BLOCKED: ambiguous or unsupported reference $old" }
                $nodes[0].InnerText = $old.Replace(".$($e.Current)\",".$($e.Latest)\")
                $ref = $nodes[0].ParentNode
                $ref.Include = $ref.Include -replace '(?<=, Version=)[\d.]+',$e.Assembly
            }
            $changed = $true
        }
        if ($changed) { $doc.Save($path) }
    }
}
