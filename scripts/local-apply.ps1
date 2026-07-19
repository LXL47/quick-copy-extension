[CmdletBinding(DefaultParameterSetName = 'Check')]
param(
  [Parameter(Mandatory = $true, ParameterSetName = 'Check')]
  [switch]$Check,
  [Parameter(Mandatory = $true, ParameterSetName = 'Apply')]
  [switch]$Apply,
  [Parameter(Mandatory = $true)]
  [switch]$Json
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

function Write-Result {
  param(
    [bool]$OK,
    [string]$AppliedCommit,
    [bool]$Changed,
    [string]$State,
    [string[]]$RequiredActions = @(),
    [hashtable]$AIContext = @{}
  )
  [ordered]@{
    ok = $OK
    appliedCommit = $AppliedCommit
    changed = $Changed
    state = $State
    requiredActions = @($RequiredActions)
    needsAI = $false
    aiContext = $AIContext
  } | ConvertTo-Json -Compress -Depth 6
}

function Get-Commit([string]$Root) {
  $commit = $env:DEPLOY_WORKSPACE_COMMIT
  if ([string]::IsNullOrWhiteSpace($commit)) {
    $commit = (& git -C $Root rev-parse HEAD).Trim()
  }
  if ($commit -notmatch '^[0-9a-f]{40}$') {
    throw 'Invalid Git commit'
  }
  return $commit
}

function Get-Paths {
  if ([string]::IsNullOrWhiteSpace($env:LOCALAPPDATA)) {
    throw 'LOCALAPPDATA is not set'
  }
  $root = Join-Path $env:LOCALAPPDATA 'DeployWebhook\workspace-manager\projects\quick-copy-extension'
  [pscustomobject]@{
    Root = $root
    StateFile = Join-Path $root 'adapter-state.json'
    Releases = Join-Path $root 'releases'
    Extension = Join-Path $root 'extension'
  }
}

function Get-TreeHash([string]$Root) {
  if (-not (Test-Path -LiteralPath $Root -PathType Container)) {
    return ''
  }
  $lines = @()
  foreach ($file in @(Get-ChildItem -LiteralPath $Root -Recurse -File | Sort-Object FullName)) {
    $relative = $file.FullName.Substring($Root.TrimEnd('\').Length + 1).Replace('\', '/')
    $hash = (Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash.ToLowerInvariant()
    $lines += "$relative`0$hash"
  }
  $algorithm = [Security.Cryptography.SHA256]::Create()
  try {
    $bytes = [Text.Encoding]::UTF8.GetBytes(($lines -join "`n"))
    return ([BitConverter]::ToString($algorithm.ComputeHash($bytes))).Replace('-', '').ToLowerInvariant()
  } finally {
    $algorithm.Dispose()
  }
}

function Read-State([string]$Path) {
  if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
    return $null
  }
  try {
    $state = Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json
    if ($state.schemaVersion -ne 1 -or $state.project -ne 'quick-copy-extension' -or
      $state.appliedCommit -notmatch '^[0-9a-f]{40}$' -or $state.extensionTreeSHA256 -notmatch '^[0-9a-f]{64}$') {
      return $null
    }
    return $state
  } catch {
    return $null
  }
}

function Get-Actions([object]$State) {
  if ($null -eq $State -or $null -eq $State.requiredActions) {
    return @()
  }
  $result = @()
  foreach ($action in @($State.requiredActions)) {
    $value = [string]$action
    if ($value -match '^[a-z][a-z0-9_.-]{0,127}$' -and $result -notcontains $value) {
      $result += $value
    }
  }
  return $result
}

function Add-Action([string[]]$Actions, [string]$Action) {
  if ($Actions -notcontains $Action) {
    return @($Actions) + $Action
  }
  return @($Actions)
}

function Test-Extension([string]$Root) {
  $manifestPath = Join-Path $Root 'manifest.json'
  $backgroundPath = Join-Path $Root 'background.js'
  if (-not (Test-Path -LiteralPath $manifestPath -PathType Leaf) -or
    -not (Test-Path -LiteralPath $backgroundPath -PathType Leaf)) {
    throw 'Extension manifest or background script is missing'
  }
  $manifest = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json
  if ($manifest.manifest_version -ne 3 -or [string]$manifest.background.service_worker -ne 'background.js') {
    throw 'Extension manifest contract is invalid'
  }
  $icons = @()
  $topLevelIcons = $manifest.PSObject.Properties['icons']
  if ($null -ne $topLevelIcons -and $null -ne $topLevelIcons.Value) {
    $icons += @($topLevelIcons.Value.PSObject.Properties.Value)
  }
  $action = $manifest.PSObject.Properties['action']
  if ($null -ne $action -and $null -ne $action.Value) {
    $defaultIcons = $action.Value.PSObject.Properties['default_icon']
    if ($null -ne $defaultIcons -and $null -ne $defaultIcons.Value) {
      $icons += @($defaultIcons.Value.PSObject.Properties.Value)
    }
  }
  if ($icons.Count -eq 0) {
    throw 'Extension icon declarations are missing'
  }
  foreach ($icon in $icons) {
    if (-not (Test-Path -LiteralPath (Join-Path $Root ([string]$icon)) -PathType Leaf)) {
      throw "Extension icon is missing: $icon"
    }
  }
  return $true
}

function Test-Release([string]$Release, [string]$Commit) {
  try {
    $metadata = Get-Content -LiteralPath (Join-Path $Release 'release.json') -Raw | ConvertFrom-Json
    [void](Test-Extension (Join-Path $Release 'extension'))
    if ($metadata.schemaVersion -ne 1 -or $metadata.commit -ne $Commit -or
      $metadata.extensionTreeSHA256 -ne (Get-TreeHash (Join-Path $Release 'extension'))) {
      return $null
    }
    return $metadata
  } catch {
    return $null
  }
}

function Get-Release([string]$ProjectRoot, [object]$Paths, [string]$Commit) {
  New-Item -ItemType Directory -Force -Path $Paths.Releases | Out-Null
  $release = Join-Path $Paths.Releases $Commit
  $existing = Test-Release $release $Commit
  if ($null -ne $existing) {
    return [pscustomobject]@{ Root = $release; Metadata = $existing }
  }
  if (Test-Path -LiteralPath $release) {
    throw "Existing release failed validation: $release"
  }
  [void](Test-Extension $ProjectRoot)
  $candidate = Join-Path $Paths.Releases (".candidate-$Commit-$([guid]::NewGuid().ToString('N'))")
  $extension = Join-Path $candidate 'extension'
  New-Item -ItemType Directory -Path $extension -Force | Out-Null
  Copy-Item -LiteralPath (Join-Path $ProjectRoot 'manifest.json') -Destination $extension
  Copy-Item -LiteralPath (Join-Path $ProjectRoot 'background.js') -Destination $extension
  Copy-Item -LiteralPath (Join-Path $ProjectRoot 'icons') -Destination (Join-Path $extension 'icons') -Recurse
  [void](Test-Extension $extension)
  $metadata = [ordered]@{
    schemaVersion = 1
    commit = $Commit
    extensionTreeSHA256 = Get-TreeHash $extension
    createdAt = (Get-Date).ToUniversalTime().ToString('o')
  }
  $metadata | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $candidate 'release.json') -Encoding ascii
  Move-Item -LiteralPath $candidate -Destination $release
  return [pscustomobject]@{ Root = $release; Metadata = ($metadata | ConvertTo-Json | ConvertFrom-Json) }
}

function Switch-Extension([object]$Paths, [string]$Source, [string]$PreviousCommit) {
  $candidate = Join-Path $Paths.Root (".extension-candidate-$([guid]::NewGuid().ToString('N'))")
  Copy-Item -LiteralPath $Source -Destination $candidate -Recurse
  $backup = ''
  if (Test-Path -LiteralPath $Paths.Extension -PathType Container) {
    $label = if ($PreviousCommit -match '^[0-9a-f]{40}$') { $PreviousCommit } else { 'unmanaged' }
    $backup = Join-Path $Paths.Root ("extension-rollback-$label-$([guid]::NewGuid().ToString('N'))")
    Move-Item -LiteralPath $Paths.Extension -Destination $backup
  }
  try {
    Move-Item -LiteralPath $candidate -Destination $Paths.Extension
  } catch {
    if ($backup -and (Test-Path -LiteralPath $backup) -and -not (Test-Path -LiteralPath $Paths.Extension)) {
      Move-Item -LiteralPath $backup -Destination $Paths.Extension
    }
    throw
  }
  return $backup
}

function Write-State([object]$Paths, [string]$Commit, [string]$TreeHash, [string[]]$Actions) {
  $temporary = "$($Paths.StateFile).tmp"
  [ordered]@{
    schemaVersion = 1
    project = 'quick-copy-extension'
    appliedCommit = $Commit
    extensionTreeSHA256 = $TreeHash
    requiredActions = @($Actions)
    appliedAt = (Get-Date).ToUniversalTime().ToString('o')
  } | ConvertTo-Json | Set-Content -LiteralPath $temporary -Encoding ascii
  Move-Item -LiteralPath $temporary -Destination $Paths.StateFile -Force
}

function Move-Failed([object]$Paths, [string]$Path, [string]$Label) {
  if (-not (Test-Path -LiteralPath $Path)) {
    return
  }
  $failedRoot = Join-Path $Paths.Root 'failed-artifacts'
  New-Item -ItemType Directory -Force -Path $failedRoot | Out-Null
  Move-Item -LiteralPath $Path -Destination (Join-Path $failedRoot ("$Label-$([guid]::NewGuid().ToString('N'))"))
}

$projectRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$commit = Get-Commit $projectRoot
$paths = Get-Paths
$state = Read-State $paths.StateFile
$actions = @(Get-Actions $state)
$context = @{
  extensionPath = $paths.Extension
  manifestPath = (Join-Path $paths.Extension 'manifest.json')
  guide = 'docs/codex-local-maintenance.md'
}

try {
  [void](Test-Extension $projectRoot)
  $release = Test-Release (Join-Path $paths.Releases $commit) $commit
  $ready = $null -ne $state -and $state.appliedCommit -eq $commit -and $null -ne $release -and
    (Get-TreeHash $paths.Extension) -eq $state.extensionTreeSHA256
  if ($Check -or $ready) {
    Write-Result -OK $true -AppliedCommit $(if ($state) { $state.appliedCommit } else { '' }) -Changed (-not $ready) `
      -State 'ready' -RequiredActions $actions -AIContext $context
    exit 0
  }

  $managedRelease = Get-Release -ProjectRoot $projectRoot -Paths $paths -Commit $commit
  if ($null -eq $state) {
    $actions = Add-Action $actions 'load_browser_extension'
  } elseif ($state.appliedCommit -ne $commit) {
    & git -C $projectRoot cat-file -e "$($state.appliedCommit)^{commit}" 2>$null
    if ($LASTEXITCODE -ne 0) {
      $actions = Add-Action $actions 'reload_browser_extension'
    } else {
      & git -C $projectRoot diff --quiet $state.appliedCommit $commit -- manifest.json background.js icons
      if ($LASTEXITCODE -eq 1) {
        $actions = Add-Action $actions 'reload_browser_extension'
      } elseif ($LASTEXITCODE -gt 1) {
        throw 'Unable to compare extension revisions'
      }
    }
  }
  $previousStateExisted = Test-Path -LiteralPath $paths.StateFile -PathType Leaf
  $previousStateRaw = if ($previousStateExisted) { Get-Content -LiteralPath $paths.StateFile -Raw } else { '' }
  $previousExtensionExisted = Test-Path -LiteralPath $paths.Extension -PathType Container
  $backup = Switch-Extension -Paths $paths -Source (Join-Path $managedRelease.Root 'extension') `
    -PreviousCommit $(if ($state) { $state.appliedCommit } else { '' })
  try {
    Write-State -Paths $paths -Commit $commit -TreeHash $managedRelease.Metadata.extensionTreeSHA256 -Actions $actions
  } catch {
    Move-Failed -Paths $paths -Path $paths.Extension -Label 'extension'
    if ($backup -and (Test-Path -LiteralPath $backup)) {
      Move-Item -LiteralPath $backup -Destination $paths.Extension
    } elseif (-not $previousExtensionExisted) {
      Move-Failed -Paths $paths -Path $paths.Extension -Label 'extension'
    }
    if ($previousStateExisted) {
      [IO.File]::WriteAllText($paths.StateFile, $previousStateRaw, (New-Object Text.UTF8Encoding($false)))
    } else {
      Move-Failed -Paths $paths -Path $paths.StateFile -Label 'adapter-state'
    }
    throw
  }
  Write-Result -OK $true -AppliedCommit $commit -Changed $true -State 'ready' -RequiredActions $actions -AIContext $context
} catch {
  [Console]::Error.WriteLine("quick-copy adapter failed: $($_.Exception.GetType().Name)")
  Write-Result -OK $false -AppliedCommit $(if ($state) { $state.appliedCommit } else { '' }) -Changed $false -State 'failed'
}
