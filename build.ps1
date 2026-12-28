$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $MyInvocation.MyCommand.Path
$dist = Join-Path $root 'dist'
New-Item -ItemType Directory -Force -Path $dist | Out-Null

$lfTargets = Get-ChildItem -Path $root -Recurse -File | Where-Object {
  $rel = $_.FullName.Substring($root.Length + 1)
  -not ($rel -like 'dist\*' -or $rel -like '.git\*' -or $rel -in @('.gitignore', '.gitattributes')) -and
  $_.Extension -in @('.sh', '.prop', '.conf', '.json', '.md', '.html', '.css', '.js')
}
$utf8NoBom = New-Object System.Text.UTF8Encoding($false)
foreach ($f in $lfTargets) {
  $text = [System.IO.File]::ReadAllText($f.FullName)
  $fixed = $text.Replace("`r`n", "`n").Replace("`r", "`n")
  if ($text -ne $fixed -or ([System.IO.File]::ReadAllBytes($f.FullName) | Select-Object -First 3) -join ',' -eq '239,187,191') {
    [System.IO.File]::WriteAllText($f.FullName, $fixed, $utf8NoBom)
    Write-Output "LF normalized: $($f.FullName.Substring($root.Length + 1))"
  }
}

foreach ($f in $lfTargets) {
  $bytes = [System.IO.File]::ReadAllBytes($f.FullName)
  if ($bytes -contains 13) {
    throw "CRLF detected in $($f.FullName)"
  }
}
Write-Output "LF check passed ($($lfTargets.Count) text files)."

$modProp = Get-Content (Join-Path $root 'module.prop') -Encoding UTF8
$verLine = $modProp | Where-Object { $_ -like 'version=*' } | Select-Object -First 1
if (-not $verLine) { throw 'Missing version= in module.prop' }
$ver = $verLine.Substring(8).Trim()
$zipName = "$ver.zip"
$zipPath = Join-Path $dist $zipName
if (Test-Path $zipPath) { Remove-Item -Force $zipPath }

Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.IO.Compression.FileSystem
$fs = [System.IO.File]::Open($zipPath, [System.IO.FileMode]::Create)
$zip = New-Object System.IO.Compression.ZipArchive($fs, [System.IO.Compression.ZipArchiveMode]::Create)
try {
  $include = Get-ChildItem -Path $root -Recurse -File | Where-Object {
    $rel = $_.FullName.Substring($root.Length + 1)
    -not ($rel -like 'dist\*' -or $rel -like '.git\*' -or $rel -in @('build.ps1', '.gitignore', '.gitattributes'))
  }
  foreach ($f in $include) {
    $rel = $f.FullName.Substring($root.Length + 1).Replace('\', '/')
    $entry = $zip.CreateEntry($rel, [System.IO.Compression.CompressionLevel]::Optimal)
    $es = $entry.Open()
    $src = [System.IO.File]::OpenRead($f.FullName)
    try {
      $src.CopyTo($es)
    } finally {
      $src.Dispose()
      $es.Dispose()
    }
  }
} finally {
  $zip.Dispose()
  $fs.Dispose()
}

$hash = (Get-FileHash -Algorithm SHA256 -Path $zipPath).Hash.ToLower()
[System.IO.File]::WriteAllText("$zipPath.sha256", "$hash  $zipName", $utf8NoBom)
$sz = (Get-Item $zipPath).Length
Write-Output "Built: $zipPath ($sz bytes)"
Write-Output "SHA256: $hash"
