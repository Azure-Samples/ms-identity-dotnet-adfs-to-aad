param([Parameter(Mandatory)]$Scenario, [Parameter(Mandatory)]$Plan)
. "$PSScriptRoot\maintenance.ps1"
$dir = $samples[$Scenario].Replace('\','/')
$project = (Get-Sample $Scenario).Project.Name
$files = @(git diff HEAD --name-only)
if ($LASTEXITCODE -or "$dir/packages.config" -notin $files -or "$dir/$project" -notin $files) { throw 'Required candidate edits missing' }
foreach ($file in $files) {
    if ($file -notin "$dir/packages.config","$dir/$project","$dir/Web.config") { throw "Unapproved change: $file" }
    $before = [xml](((git show "HEAD:$file") -join "`n").TrimStart([char]0xfeff))
    if ($LASTEXITCODE) { throw 'Cannot read base tree' }
    $after = [xml](Get-Content -Raw -LiteralPath $file)
    foreach ($e in $Plan.Entries) {
        if ($e.Current -eq $e.Latest) { continue }
        # Undo only the authorized XML value changes, then compare the entire document.
        if ($file.EndsWith('/packages.config')) {
            $node = $after.SelectSingleNode("/packages/package[@id='$($e.Id)']")
            if ($node.version -cne $e.Latest) { throw 'Candidate version mismatch' }
            $node.version = $e.Current
        } elseif ($file.EndsWith('.csproj')) {
            $path = "packages\$($e.Id).$($e.Latest)\$($e.Asset.Replace('/','\'))"
            $node = $after.SelectSingleNode("//*[local-name()='HintPath' and text()='$path']")
            if (!$node) { throw 'Candidate asset mismatch' }
            $node.InnerText = $path.Replace(".$($e.Latest)\",".$($e.Current)\")
            $old = $before.SelectSingleNode("//*[local-name()='HintPath' and text()='$($node.InnerText)']")
            if ($node.ParentNode.Include -cne ($old.ParentNode.Include -replace '(?<=, Version=)[\d.]+',$e.Assembly)) { throw 'Candidate assembly mismatch' }
            $node.ParentNode.Include = $old.ParentNode.Include
        } else {
            $xpath = "//*[local-name()='assemblyIdentity' and @name='$($e.Id)']/../*[local-name()='bindingRedirect']"
            $old = $before.SelectNodes($xpath)
            $new = $after.SelectNodes($xpath)
            if ($old.Count -ne $new.Count) { throw 'Unexpected redirect count' }
            for ($i=0; $i -lt $old.Count; $i++) {
                if ($new[$i].newVersion -cne $e.Assembly -or $new[$i].oldVersion -cne "0.0.0.0-$($e.Assembly)") { throw 'Unexpected binding range' }
                $new[$i].oldVersion = $old[$i].oldVersion
                $new[$i].newVersion = $old[$i].newVersion
            }
        }
    }
    if ($after.DocumentElement.OuterXml -cne $before.DocumentElement.OuterXml) { throw "Unexpected XML edit in $file" }
}
