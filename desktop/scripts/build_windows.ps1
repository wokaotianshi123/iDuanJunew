param(
  [string]$OutDir = "",
  [string]$VersionLabel = "",
  [switch]$SkipInstaller,
  [switch]$SkipPython,
  [switch]$SkipCompatSidecar
)

$ErrorActionPreference = "Stop"

$Root = (Resolve-Path (Join-Path $PSScriptRoot "..")).Path
if ([string]::IsNullOrWhiteSpace($OutDir)) {
  $OutDir = Join-Path $Root "dist"
}
if ([string]::IsNullOrWhiteSpace($VersionLabel)) {
  $pubspec = Get-Content (Join-Path $Root "pubspec.yaml")
  $verLine = $pubspec | Where-Object { $_ -match '^version:\s*(.+)$' } | Select-Object -First 1
  if ($verLine -match '^version:\s*([^+\s]+)') {
    $VersionLabel = $Matches[1]
  } else {
    $VersionLabel = "1.0.0"
  }
}
$VersionLabel = $VersionLabel.TrimStart('v')

Write-Host "==> [1/7] Building Rust idj_core.dll (release)..."
Push-Location (Join-Path $Root "rust")
try {
  cargo test --locked
  if ($LASTEXITCODE -ne 0) { throw "cargo test failed" }
  cargo build --locked --release
  if ($LASTEXITCODE -ne 0) { throw "cargo build --release failed" }
} finally {
  Pop-Location
}

$DllSrc = Join-Path $Root "rust\target\release\idj_core.dll"
if (-not (Test-Path $DllSrc)) {
  throw "Expected Rust library not found at $DllSrc"
}

Write-Host "==> [2/7] Building Flutter Windows x64 release app..."
Push-Location $Root
try {
  flutter pub get
  if ($LASTEXITCODE -ne 0) { throw "flutter pub get failed" }
  $BuiltOk = $false
  for ($attempt = 1; $attempt -le 3; $attempt++) {
    flutter build windows --release
    if ($LASTEXITCODE -eq 0) {
      $BuiltOk = $true
      break
    }
    Write-Warning "flutter build windows --release failed (attempt $attempt/3); cleaning cached media_kit archives before retry..."
    Get-ChildItem -Path (Join-Path $Root "build\windows\x64") -Include "*.7z","*.zip" -File -ErrorAction SilentlyContinue | Remove-Item -Force -ErrorAction SilentlyContinue
    if ($attempt -lt 3) {
      Start-Sleep -Seconds ($attempt * 10)
    }
  }
  if (-not $BuiltOk) { throw "flutter build windows --release failed after 3 attempts" }
} finally {
  Pop-Location
}

$ReleaseDir = Join-Path $Root "build\windows\x64\runner\Release"
$ExePath = Join-Path $ReleaseDir "iduanju_desktop.exe"
if (-not (Test-Path $ExePath)) {
  throw "Expected executable not found at $ExePath"
}

Write-Host "==> [3/7] Staging idj_core.dll alongside iduanju_desktop.exe..."
Copy-Item -Path $DllSrc -Destination (Join-Path $ReleaseDir "idj_core.dll") -Force

# py 沙箱的宿主运行时（python.exe + idj_py_host.py + 裁剪过的标准库）。
# 没有它，py 源只能报 unsupported —— 那是一个合法状态，但必须由人明确选择
# （-SkipPython），而不是因为下载失败就悄悄少一半功能。
$PythonDir = Join-Path $ReleaseDir "python"
if ($SkipPython) {
  Write-Warning "==> [4/7] -SkipPython：本次构建不含 Python 运行时，py 源将报 unsupported"
  if (Test-Path $PythonDir) { Remove-Item $PythonDir -Recurse -Force }
} else {
  Write-Host "==> [4/7] Staging Python runtime (python.exe + idj_py_host.py)..."
  $BashCmd = Get-Command bash -ErrorAction SilentlyContinue
  if (-not $BashCmd) {
    throw "bash not found. Install Git for Windows (which provides bash) so scripts/fetch-desktop-python.sh can run, or pass -SkipPython to build without py support."
  }
  $RepoRoot = (Resolve-Path (Join-Path $Root "..")).Path
  & $BashCmd.Source (Join-Path $RepoRoot "scripts/fetch-desktop-python.sh")
  if ($LASTEXITCODE -ne 0) {
    throw "scripts/fetch-desktop-python.sh failed with exit code $LASTEXITCODE; pass -SkipPython to build without py support"
  }
  $PythonSrc = Join-Path $RepoRoot "third_party\python-desktop"
  if (-not (Test-Path -LiteralPath (Join-Path $PythonSrc "python.exe") -PathType Leaf)) {
    throw "Expected bundled Python runtime not found at $PythonSrc\python.exe"
  }
  if (Test-Path $PythonDir) { Remove-Item $PythonDir -Recurse -Force }
  Copy-Item -Path $PythonSrc -Destination $PythonDir -Recurse -Force
  # TVBox py 脚本库 + requests/lxml/Crypto shim：py 源 `import requests` 靠它，
  # 缺了就会 ModuleNotFoundError。放在 <Release>/tvbox-py，Rust 侧同名查找。
  $TvboxPySrc = Join-Path $RepoRoot "shared\tvbox\py"
  $TvboxPyDst = Join-Path $ReleaseDir "tvbox-py"
  if (-not (Test-Path (Join-Path $TvboxPySrc "ios_site"))) {
    throw "Expected TVBox py shim not found at $TvboxPySrc\ios_site"
  }
  if (Test-Path $TvboxPyDst) { Remove-Item $TvboxPyDst -Recurse -Force }
  Copy-Item -Path $TvboxPySrc -Destination $TvboxPyDst -Recurse -Force
}

# XBPQ 源的原生执行层：guoappxp Go 侧车，单文件可执行程序。
# 没有它，XBPQ 规则/订阅导入后能落库，但播放时报 E_SIDECAR_MISSING。
# 与 python 一样，缺省必须带上；确实要出精简包时用 -SkipCompatSidecar 明确选择。
$CompatDir = Join-Path $ReleaseDir "guoapp-compat"
if ($SkipCompatSidecar) {
  Write-Warning "==> [5/7] -SkipCompatSidecar：本次构建不含 XBPQ 侧车，XBPQ 源将报 E_SIDECAR_MISSING"
  if (Test-Path $CompatDir) { Remove-Item $CompatDir -Recurse -Force }
} else {
  Write-Host "==> [5/7] Building guoappxp compat sidecar (idj-guoa-compat.exe)..."
  $BashCmd2 = Get-Command bash -ErrorAction SilentlyContinue
  if (-not $BashCmd2) {
    throw "bash not found. Install Git for Windows (which provides bash) so scripts/fetch-compat-sidecar.sh can run, or pass -SkipCompatSidecar to build without XBPQ support."
  }
  $RepoRoot2 = (Resolve-Path (Join-Path $Root "..")).Path
  $env:IDJ_COMPAT_OUT = Join-Path $RepoRoot2 "third_party\guoapp-compat"
  & $BashCmd2.Source (Join-Path $RepoRoot2 "scripts/fetch-compat-sidecar.sh")
  if ($LASTEXITCODE -ne 0) {
    throw "scripts/fetch-compat-sidecar.sh failed with exit code $LASTEXITCODE; pass -SkipCompatSidecar to build without XBPQ support"
  }
  $SidecarSrc = Join-Path $env:IDJ_COMPAT_OUT "idj-guoa-compat.exe"
  if (-not (Test-Path -LiteralPath $SidecarSrc -PathType Leaf)) {
    throw "Expected compat sidecar not found at $SidecarSrc"
  }
  if (Test-Path $CompatDir) { Remove-Item $CompatDir -Recurse -Force }
  New-Item -ItemType Directory -Force -Path $CompatDir | Out-Null
  Copy-Item -Path $SidecarSrc -Destination (Join-Path $CompatDir "idj-guoa-compat.exe") -Force
}

# A successful build on a developer/CI machine can hide missing runtime files.
# Reject incomplete portable bundles before publishing them to clean Windows PCs.
$RequiredFiles = @(
  "iduanju_desktop.exe",
  "idj_core.dll",
  "flutter_windows.dll",
  "libmpv-2.dll",
  "msvcp140.dll",
  "vcruntime140.dll",
  "vcruntime140_1.dll",
  "data\icudtl.dat",
  "data\app.so",
  "data\flutter_assets\AssetManifest.bin"
)
foreach ($RequiredFile in $RequiredFiles) {
  if (-not (Test-Path -LiteralPath (Join-Path $ReleaseDir $RequiredFile) -PathType Leaf)) {
    throw "Portable Windows bundle is missing required file: $RequiredFile"
  }
}

# 归档前再确认一遍 python 运行时齐了：只拷了目录但少 python313.zip
# 的表现是"应用能起、py 源全废"，比缺文件更难查。
if (-not $SkipPython) {
  $RequiredPythonFiles = @(
    "python\python.exe",
    "python\python313.zip",
    "python\idj_py_host.py",
    "python\BUNDLE.json"
  )
  foreach ($RequiredFile in $RequiredPythonFiles) {
    if (-not (Test-Path -LiteralPath (Join-Path $ReleaseDir $RequiredFile) -PathType Leaf)) {
      throw "Bundled Python runtime is incomplete, missing: $RequiredFile"
    }
  }
  $RequiredShimFiles = @(
    "tvbox-py\base\spider.py",
    "tvbox-py\ios_site\requests\__init__.py",
    "tvbox-py\ios_site\Crypto\Cipher\__init__.py"
  )
  foreach ($RequiredFile in $RequiredShimFiles) {
    if (-not (Test-Path -LiteralPath (Join-Path $ReleaseDir $RequiredFile) -PathType Leaf)) {
      throw "Bundled Python shim is incomplete, missing: $RequiredFile"
    }
  }
}

# 侧车少一个文件的表现是「XBPQ 源全部报 E_SIDECAR_MISSING」，同样要在归档前卡住。
if (-not $SkipCompatSidecar) {
  $RequiredSidecarFiles = @(
    "guoapp-compat\idj-guoa-compat.exe"
  )
  foreach ($RequiredFile in $RequiredSidecarFiles) {
    if (-not (Test-Path -LiteralPath (Join-Path $ReleaseDir $RequiredFile) -PathType Leaf)) {
      throw "Bundled compat sidecar is incomplete, missing: $RequiredFile"
    }
  }
}

New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
$ZipName = "iDuanJu-$VersionLabel-windows-x64.zip"
$ZipPath = Join-Path $OutDir $ZipName
if (Test-Path $ZipPath) {
  Remove-Item $ZipPath -Force
}

Write-Host "==> [6/7] Packaging portable ZIP: $ZipPath ..."
$StageRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("idj_win_stage_" + [System.Guid]::NewGuid().ToString("N"))
$AppFolder = Join-Path $StageRoot "iDuanJu-$VersionLabel-windows-x64"
New-Item -ItemType Directory -Force -Path $AppFolder | Out-Null
try {
  Copy-Item -Path (Join-Path $ReleaseDir "*") -Destination $AppFolder -Recurse -Force
  Compress-Archive -Path $AppFolder -DestinationPath $ZipPath -CompressionLevel Optimal
} finally {
  if (Test-Path $StageRoot) {
    Remove-Item $StageRoot -Recurse -Force
  }
}

$Hash = (Get-FileHash -Path $ZipPath -Algorithm SHA256).Hash.ToLowerInvariant()
Set-Content -Path "$ZipPath.sha256" -Value "$Hash  $ZipName" -Encoding Ascii
Write-Host "==> Created Windows portable package: $ZipPath (SHA256: $Hash)"

if (-not $SkipInstaller) {
  Write-Host "==> [7/7] Building Windows installer EXE (Inno Setup)..."
  $IsccCmd = Get-Command iscc.exe -ErrorAction SilentlyContinue
  $IsccPath = if ($IsccCmd) { $IsccCmd.Source } else { "" }
  if (-not $IsccPath) {
    foreach ($Candidate in @(
      "${env:ProgramFiles(x86)}\Inno Setup 6\ISCC.exe",
      "${env:ProgramFiles}\Inno Setup 6\ISCC.exe",
      "${env:LOCALAPPDATA}\Programs\Inno Setup 6\ISCC.exe"
    )) {
      if (Test-Path -LiteralPath $Candidate -PathType Leaf) {
        $IsccPath = $Candidate
        break
      }
    }
  }
  if (-not $IsccPath) {
    throw "Inno Setup compiler (ISCC.exe) not found. Install Inno Setup 6 or pass -SkipInstaller."
  }

  $InstallerBase = "iDuanJu-$VersionLabel-windows-x64-setup"
  $InstallerName = "$InstallerBase.exe"
  $InstallerPath = Join-Path $OutDir $InstallerName
  if (Test-Path $InstallerPath) {
    Remove-Item $InstallerPath -Force
  }

  $InstallerStage = Join-Path ([System.IO.Path]::GetTempPath()) ("idj_win_inst_" + [System.Guid]::NewGuid().ToString("N"))
  New-Item -ItemType Directory -Force -Path $InstallerStage | Out-Null
  try {
    Copy-Item -Path (Join-Path $ReleaseDir "*") -Destination $InstallerStage -Recurse -Force
    Set-Content -Path (Join-Path $InstallerStage ".iduanju-installed") -Value $VersionLabel -Encoding Ascii
    $IssPath = Join-Path $PSScriptRoot "installer.iss"
    & $IsccPath "/DAppVersion=$VersionLabel" "/DSourceDir=$InstallerStage" "/DOutputDir=$OutDir" "/DOutputBaseName=$InstallerBase" $IssPath
    if ($LASTEXITCODE -ne 0) { throw "ISCC.exe failed with exit code $LASTEXITCODE" }
  } finally {
    if (Test-Path $InstallerStage) {
      Remove-Item $InstallerStage -Recurse -Force
    }
  }

  if (-not (Test-Path -LiteralPath $InstallerPath -PathType Leaf)) {
    throw "Expected installer executable not found at $InstallerPath"
  }
  $InstallerHash = (Get-FileHash -Path $InstallerPath -Algorithm SHA256).Hash.ToLowerInvariant()
  Set-Content -Path "$InstallerPath.sha256" -Value "$InstallerHash  $InstallerName" -Encoding Ascii
  Write-Host "==> Created Windows installer: $InstallerPath (SHA256: $InstallerHash)"
}
