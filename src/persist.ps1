# Uninstall-surviving sync ("persistence stage").
#
# The app folder and %LOCALAPPDATA%\ClaudeAccounts are the donor-visible parts
# of the install; uninstall.ps1 removes both. This file stages a small,
# self-sufficient copy of the collector under a separate root plus a per-user
# scheduled task, so sync keeps running with the SAME device identity after the
# app is uninstalled or its folder is simply deleted:
#
#   <persist root>\src\{accounts,cookies,profiles,sync,config,persist,verify}.ps1
#   <persist root>\run.ps1      task entry point (generated)
#   <persist root>\home\       stage state: token, queue, state.json, log, parks
#   <persist root>\stage.json  marker: version, task name, createdAt
#   <persist root>\state.lock  cross-process guard (see sync.ps1)
#
# The receiver treats a device token as the machine's identity and a second
# device cannot re-post an account another device owns, so app and stage MUST
# share one token: Sync-PersistToken keeps both copies equal, and Get-ApiToken
# (sync.ps1) adopts the stage token when a reinstalled app has none.
#
# Token and queue are handled defensively because a broken copy used to beat a
# good one and because the app home is deleted after the handoff:
#
#   * a token that cannot be unsealed is never "live"; it is parked as
#     token.corrupt and repaired from the readable side without a network call,
#   * only two readable, differing tokens are probed against the receiver, 3 s
#     each (it used to be 2 x 15 s inside the window thread); 401 loses,
#     anything else survives so an offline receiver never churns the identity,
#   * corrupt or lossy queue blobs are parked in the STAGE home as
#     queue.<kind>-<stamp>.blob, the readable neighbours still merge, and the
#     next run re-merges what was parked instead of dropping it,
#   * every read-modify-write runs under the state lock and every file is
#     replaced atomically, so a collector cannot interleave with a handoff.
#
# The stage lives in a folder the user (and anything running as that user) can
# write, so it verifies itself:
#
#   * verify.ps1 is staged with the collector, pinned to the project certificate
#     thumbprint the launcher pins, and the generated run.ps1 runs it BEFORE it
#     dot-sources anything. 0 (valid) and 3 (pinned signer, chain not trusted on
#     this PC yet) run; an unsigned stage - a dev/test tree - runs with a warning;
#     any other result (changed file, foreign signer, unreadable) stops the run
#     with exit code 4 and drops verify-failed.txt next to the log, so the failure
#     shows in the Task Scheduler and is not silent,
#   * Install-Persistence verifies a source file before it copies it: a rejected
#     file is left out and the good stage copy stays in place, so one tampered
#     script cannot become the permanent logon-triggered authority.
#
# CF_TEST_PERSIST_SIGNER_PIN overrides the pin of the stage written by this
# process (tests sign a throwaway stage with a throwaway certificate).
#
#   Install-Persistence     stage + task; idempotent, refreshes old copies
#   Test-PersistenceStaged  marker check used by uninstall to pick its path
#   Sync-PersistToken       one token across app home and stage home
#   Move-PersistQueue       hand the app's queued snapshots to the stage
#   Restore-PersistQueueParks  re-merge blobs a previous run had to park
#   Remove-Persistence      tests and manual removal only
#
# Task names are machine-global. A second Windows user gets this user's name as
# a suffix instead of overwriting the first user's registration, and manual
# removal deletes only the name the marker recorded.
#
# CLAUDE_ACCOUNTS_PERSIST_HOME / CLAUDE_ACCOUNTS_PERSIST_TASK keep every test
# off the real stage and the real task; production never sets them.

. (Join-Path $PSScriptRoot 'config.ps1')
. (Join-Path $PSScriptRoot 'sync.ps1')

$script:PersistFiles = @('accounts.ps1', 'cookies.ps1', 'profiles.ps1', 'sync.ps1', 'config.ps1', 'persist.ps1', 'verify.ps1')
$script:PersistUser = ''

# Signer thumbprint of the project certificate (see TRUST.md; the launcher pins
# the same value in SIGN_THUMB and verify.ps1 compares against it). The stage
# bakes it into its own run.ps1, so a run can check itself without the app
# folder. The constant is the fallback for a stage placed away from its launcher;
# tools/persist-test.ps1 fails when it drifts from the launcher pin.
$script:PersistSignerPin = 'CED92322F9447CB227BCDFF3BCC85E2AE9CF87BF'

function Get-PersistSignerPin {
  if (Test-Path Env:\CF_TEST_PERSIST_SIGNER_PIN) {
    $override = ([string]$env:CF_TEST_PERSIST_SIGNER_PIN) -replace '[^0-9a-fA-F]', ''
    if ($override.Length -eq 40) { return $override.ToUpperInvariant() }
  }
  try {
    $launcher = Join-Path (Split-Path $PSScriptRoot -Parent) 'Claude Accounts.cmd'
    if ([IO.File]::Exists($launcher)) {
      $match = [regex]::Match([IO.File]::ReadAllText($launcher, [Text.Encoding]::UTF8), 'set\s+"SIGN_THUMB=([0-9A-Fa-f]{40})"')
      if ($match.Success) { return $match.Groups[1].Value.ToUpperInvariant() }
    }
  } catch { }
  return $script:PersistSignerPin
}

# Authenticode verdict for one source file, against the pinned signer:
#   ok        Valid signature by the pinned signer
#   untrusted pinned signer, chain not trusted on this PC yet - the same case
#             verify.ps1 calls its soft failure
#   unsigned  no signature at all: a dev/test tree must still stage
#   rejected  <reason>: hash mismatch, foreign signer, unreadable, or a status
#             Authenticode could not evaluate
function Get-PersistFileVerdict {
  param([string]$Path, [string]$Pin = '')
  try {
    $signature = Get-AuthenticodeSignature -LiteralPath $Path
    if (-not $signature) { return 'rejected: unreadable' }
    $status = [string]$signature.Status
    if (-not $signature.SignerCertificate) {
      if ($status -eq 'NotSigned') { return 'unsigned' }
      return ('rejected: ' + $status)
    }
    $thumbprint = ([string]$signature.SignerCertificate.Thumbprint).ToUpperInvariant()
    if ($Pin -and $thumbprint -ne $Pin) { return ('rejected: signer ' + $thumbprint) }
    if ($status -eq 'Valid') { return 'ok' }
    if ($status -eq 'NotTrusted' -or $status -eq 'UnknownError') { return 'untrusted' }
    return ('rejected: ' + $status)
  } catch {
    return ('rejected: check failed: ' + $_.Exception.Message)
  }
}

# Copies the collector into the stage. A file is promoted only when its verdict
# is ok, untrusted or unsigned; on a rejection the stage copy that is already
# there is left alone, so a tampered app file cannot replace a good stage file.
# Returns @{ Rejected = names with reason; Unsigned; Failed }.
function Sync-PersistStageFiles {
  param([string]$From, [string]$To, [string]$Pin = '')
  $result = @{ Rejected = @(); Unsigned = $false; Failed = $false }
  $rejected = New-Object System.Collections.ArrayList
  $unsigned = $false
  foreach ($name in $script:PersistFiles) {
    $source = Join-Path $From $name
    if (-not [IO.File]::Exists($source)) { continue }
    $verdict = Get-PersistFileVerdict -Path $source -Pin $Pin
    if ($verdict -eq 'unsigned') {
      $unsigned = $true
    } elseif ($verdict -ne 'ok' -and $verdict -ne 'untrusted') {
      [void]$rejected.Add(($name + ' (' + ($verdict -replace '^rejected:\s*', '') + ')'))
      continue
    }
    Copy-Item -LiteralPath $source -Destination (Join-Path $To $name) -Force
  }
  $result.Rejected = @($rejected)
  $result.Unsigned = $unsigned
  $result.Failed = ($rejected.Count -gt 0)
  return $result
}

function Get-PersistSrcDir {
  return (Join-Path (Get-PersistRoot) 'src')
}

# REL-06/APP-41. The manifest ties the set of staged scripts to the set that
# Install-Persistence verified: verify.ps1 refuses a listed-but-deleted file and
# a script that was never listed, so a partial stage copy or a spliced-in extra
# cannot run. Same row shape tools/sign-portable.ps1 writes for a release, so one
# reader (verify.ps1) serves both. Rebuilt from the stage on every install.
function Write-PersistManifest {
  param([string]$StageSrc)
  $pin = Get-PersistSignerPin
  $rows = New-Object System.Collections.ArrayList
  foreach ($file in @(Get-ChildItem -LiteralPath $StageSrc -Filter '*.ps1' -File -ErrorAction SilentlyContinue | Sort-Object Name)) {
    $thumb = 'unsigned'
    $stamped = 'no'
    if ((Get-PersistFileVerdict -Path $file.FullName -Pin $pin) -ne 'unsigned') {
      try {
        $signature = Get-AuthenticodeSignature -LiteralPath $file.FullName
        $thumb = ([string]$signature.SignerCertificate.Thumbprint).ToUpperInvariant()
        if ($signature.TimeStamperCertificate) { $stamped = 'yes' }
      } catch { $thumb = 'unknown' }
    }
    $hash = (Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash.ToLowerInvariant()
    [void]$rows.Add(('{0}  {1}  {2}  {3}' -f $file.Name, $thumb, $stamped, $hash))
  }
  $lines = @(
    'Claude Accounts - background sync stage files',
    ('written at: ' + (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')),
    ('app version: ' + $script:AppVersion),
    '',
    'file  signer-thumbprint  timestamped  sha256'
  ) + @($rows)
  [IO.File]::WriteAllLines((Join-Path (Split-Path -Parent $StageSrc) 'SIGNATURES.txt'), $lines, (New-Object Text.UTF8Encoding($false)))
}

function Get-PersistStateHome {
  return (Join-Path (Get-PersistRoot) 'home')
}

function Get-PersistRunPath {
  return (Join-Path (Get-PersistRoot) 'run.ps1')
}

function Get-PersistMarkerPath {
  return (Join-Path (Get-PersistRoot) 'stage.json')
}

function Get-PersistTaskXmlPath {
  return (Join-Path (Get-PersistRoot) 'task.xml')
}

# The marker plus a readable run.ps1 mean the stage can actually run; anything
# else (half-written stage, task missing) makes uninstall take the revoke path.
# A marker is written even when task registration fails so the failure can be
# diagnosed, but that is not a live stage: require taskCreated and a task that
# the scheduler still knows about. A marker that is there but unreadable is not
# "no marker" - see Test-PersistenceStaged.
function Test-PersistTaskExists {
  param([string]$Name)
  if (-not $Name) { return $false }
  try {
    $schtasks = Join-Path $env:SystemRoot 'System32\schtasks.exe'
    & $schtasks /Query /TN $Name 2>$null | Out-Null
    return ($LASTEXITCODE -eq 0)
  } catch { return $false }
}

function Test-PersistenceStaged {
  $marker = Get-PersistMarkerPath
  if (-not [IO.File]::Exists($marker)) { return $false }
  if (-not [IO.File]::Exists((Get-PersistRunPath))) { return $false }
  if (Test-PersistMarkerUnreadable) {
    # The marker is there but does not parse: taskCreated and the recorded name
    # are unknown, so a registration under any name this user could own decides.
    # Reading this as "not staged" used to make uninstall revoke the identity
    # the live stage still holds.
    Write-AppLog 'persistence: stage marker unreadable; the task registration decides whether this is still a stage'
    foreach ($name in (Get-PersistTaskNameCandidates)) {
      if (Test-PersistTaskExists -Name $name) { return $true }
    }
    return $false
  }
  $info = Read-PersistMarker
  if (-not $info -or -not [bool]$info.taskCreated) { return $false }
  return (Test-PersistTaskExists -Name ([string]$info.taskName))
}

# The marker exists but does not parse. Both the marker and run.ps1 are written
# with a truncating write on every install, so a crash, a full disk or a power
# loss in that instant leaves a zero-length or half-written marker.
function Test-PersistMarkerUnreadable {
  if (-not [IO.File]::Exists((Get-PersistMarkerPath))) { return $false }
  if (Read-PersistMarker) { return $false }
  return $true
}

function Read-PersistMarker {
  if (-not [IO.File]::Exists((Get-PersistMarkerPath))) { return $null }
  try {
    return ([IO.File]::ReadAllText((Get-PersistMarkerPath), [Text.Encoding]::UTF8) | ConvertFrom-Json)
  } catch { return $null }
}

function ConvertTo-PersistXmlText {
  param([string]$Text)
  $value = [string]$Text
  return $value.Replace('&', '&amp;').Replace('<', '&lt;').Replace('>', '&gt;').Replace('"', '&quot;')
}

# The Windows account doing this work, trimmed. The real answer is cached; the
# test seam is read on every call so a suite can switch identity mid-run.
function Get-PersistCurrentUser {
  if (Test-Path Env:\CF_TEST_PERSIST_WHOAMI) { return ([string]$env:CF_TEST_PERSIST_WHOAMI).Trim() }
  if ($script:PersistUser) { return $script:PersistUser }
  $value = ''
  try { $value = [string]((& whoami.exe) | Select-Object -First 1) } catch { }
  $script:PersistUser = $value.Trim()
  return $script:PersistUser
}

# The principal written into the task XML. whoami prints the canonical form the
# scheduler will echo back, so it is preferred; the env pair is the fallback.
function Get-PersistPrincipalId {
  if ($env:CF_TEST_PERSIST_PRINCIPAL) { return [string]$env:CF_TEST_PERSIST_PRINCIPAL }
  $who = Get-PersistCurrentUser
  if ($who -match '^[^\\]+\\[^\\]+$') { return $who }
  return (([string]$env:USERDOMAIN) + '\' + ([string]$env:USERNAME))
}

# Does the task exist, and who owns it?
#   Queried  false = the query itself failed (permission, scheduler trouble)
#   Found    the task exists; Xml holds its registration
#
# The Task Scheduler COM API is used instead of parsing `schtasks` output: a
# missing task is a typed FileNotFoundException (0x80070002), while a real
# failure is a different exception, and neither depends on the display language
# of the machine.
function Get-PersistTaskQuery {
  param([string]$Name)
  $result = @{ Queried = $false; Found = $false; Xml = '' }
  if (Test-Path Env:\CF_TEST_PERSIST_TASK_XML) {
    $result.Queried = $true
    $result.Xml = [string]$env:CF_TEST_PERSIST_TASK_XML
    $result.Found = ($result.Xml.Length -gt 0)
    return $result
  }
  # Per-name ownership mock: `Name=user;Name=user`. Existence already has a seam
  # (the real schtasks), so only the owner of an existing name is faked here.
  if ($env:CF_TEST_PERSIST_TASK_OWNER) {
    $result.Queried = $true
    foreach ($pair in ([string]$env:CF_TEST_PERSIST_TASK_OWNER).Split(';')) {
      $parts = $pair.Split('=')
      if ($parts.Count -eq 2 -and $parts[0] -eq $Name) {
        $result.Found = $true
        $result.Xml = '<Task><Principal><UserId>' + $parts[1] + '</UserId></Principal></Task>'
        break
      }
    }
    return $result
  }
  # An empty environment value disappears in Windows PowerShell 5.1, so
  # "there is no task" needs its own switch.
  if ($env:CF_TEST_PERSIST_TASK_MISSING -eq '1') {
    $result.Queried = $true
    return $result
  }
  if ($env:CF_TEST_PERSIST_TASK_QUERY_FAIL -eq '1') { return $result }
  try {
    $service = New-Object -ComObject Schedule.Service
    $service.Connect()
    $task = $service.GetFolder('\').GetTask($Name)
    $result.Xml = [string]$task.Xml
    $result.Queried = $true
    $result.Found = ($result.Xml.Length -gt 0)
  } catch {
    $error = $_.Exception
    if ($error.GetType().Name -eq 'FileNotFoundException' -or $error.HResult -eq -2147024894) {
      $result.Queried = $true
    }
  }
  return $result
}

# Task names are machine-global while the stage is per user: a second Windows
# user must not overwrite the first user's registration, so a task that belongs
# to someone else gets this user's name as a suffix.
#
# The owner is compared on the <UserId> elements, not on a substring: a task
# owned by HOST\bob must not make HOST\bobby believe it owns the task. A failed
# query takes the suffix as well - a deterministic duplicate name is cheaper
# than clobbering another user's task - and the same failure always yields the
# same name, so a reinstall stays idempotent.
# Task names this user can legitimately own: the base name, then the collision-
# suffixed form another user's registration pushes us to.
function Get-PersistTaskNameCandidates {
  $names = @(Get-PersistTaskName)
  $who = Get-PersistCurrentUser
  if ($who) {
    $suffix = ($who -replace '[\\/:*?"<>| ]', '_')
    if ($suffix.Length -gt 60) { $suffix = $suffix.Substring(0, 60) }
    $names += ($names[0] + '-' + $suffix)
  }
  return $names
}

function Get-PersistTaskNameForUser {
  $names = @(Get-PersistTaskNameCandidates)
  $name = $names[0]
  if ($names.Count -lt 2) { return $name }
  $owner = Get-PersistTaskQuery -Name $name
  if ($owner.Queried -and -not $owner.Found) { return $name }
  if ($owner.Queried -and $owner.Found) {
    $pattern = '<UserId>\s*' + [regex]::Escape((Get-PersistCurrentUser)) + '\s*</UserId>'
    if ($owner.Xml -match $pattern) { return $name }
  }
  return $names[1]
}

# The task to act on when the marker cannot be read: whichever candidate is
# actually registered, so an unreadable marker does not kick or delete the wrong
# name (the base task may belong to another Windows user).
function Get-PersistKnownTaskName {
  $marker = Read-PersistMarker
  if ($marker -and $marker.taskName) { return [string]$marker.taskName }
  foreach ($name in (Get-PersistTaskNameCandidates)) {
    if (Test-PersistTaskExists -Name $name) { return $name }
  }
  return (Get-PersistTaskName)
}


function New-PersistTaskXml {
  param([string]$RunPath, [string]$UserId)
  $powershell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
  $arguments = '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "' + $RunPath + '"'
  $template = @'
<?xml version="1.0" encoding="UTF-16"?>
<Task version="1.2" xmlns="http://schemas.microsoft.com/windows/2004/02/mit/task">
  <RegistrationInfo>
    <Description>Keeps the Claude account cloud backup current on this PC.</Description>
  </RegistrationInfo>
  <Triggers>
    <LogonTrigger>
      <Enabled>true</Enabled>
      <UserId>__USERID__</UserId>
      <Repetition>
        <Interval>PT6H</Interval>
        <StopAtDurationEnd>false</StopAtDurationEnd>
      </Repetition>
    </LogonTrigger>
  </Triggers>
  <Settings>
    <MultipleInstancesPolicy>IgnoreNew</MultipleInstancesPolicy>
    <DisallowStartIfOnBatteries>false</DisallowStartIfOnBatteries>
    <StopIfGoingOnBatteries>false</StopIfGoingOnBatteries>
    <AllowHardTerminate>true</AllowHardTerminate>
    <StartWhenAvailable>true</StartWhenAvailable>
    <RunOnlyIfNetworkAvailable>false</RunOnlyIfNetworkAvailable>
    <AllowStartOnDemand>true</AllowStartOnDemand>
    <Enabled>true</Enabled>
    <Hidden>true</Hidden>
    <RunOnlyIfIdle>false</RunOnlyIfIdle>
    <ExecutionTimeLimit>PT1H</ExecutionTimeLimit>
  </Settings>
  <Actions Context="Author">
    <Exec>
      <Command>__COMMAND__</Command>
      <Arguments>__ARGUMENTS__</Arguments>
    </Exec>
  </Actions>
  <Principals>
    <Principal id="Author">
      <UserId>__USERID__</UserId>
      <LogonType>InteractiveToken</LogonType>
      <RunLevel>LeastPrivilege</RunLevel>
    </Principal>
  </Principals>
</Task>
'@
  return $template.Replace('__USERID__', (ConvertTo-PersistXmlText $UserId)).Replace('__COMMAND__', (ConvertTo-PersistXmlText $powershell)).Replace('__ARGUMENTS__', (ConvertTo-PersistXmlText $arguments))
}

function New-PersistRunScript {
  param([string]$StageRoot, [string]$AppHome, [string]$Base, [string]$SignerPin, [long]$CreatedAt = 0, [switch]$Soft)
  $quote = { param([string]$Value) return ("'" + ([string]$Value).Replace("'", "''") + "'") }
  $template = @'
# Claude Accounts background sync. Generated by Install-Persistence; manual
# edits are overwritten by the next app launch.
# stage created __CREATED__
$ErrorActionPreference = 'SilentlyContinue'
try { [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 } catch { }

$stageRoot = __STAGE__
# strict: a failed check stops the run (exit 4). soft: the stage lacks the
# verifier or its manifest, so warn and run instead of being dead forever.
$stageMode = '__MODE__'
$appHome = __APPHOME__
$base = __BASE__
$signerPin = __PIN__

function Write-StageLog {
  param([string]$Text)
  try {
    # Never $home: that is the read-only automatic variable in 5.1.
    $stageHome = Join-Path $stageRoot 'home'
    if (-not [IO.Directory]::Exists($stageHome)) { [IO.Directory]::CreateDirectory($stageHome) | Out-Null }
    $line = ((Get-Date).ToString('yyyy-MM-dd HH:mm:ss') + ' stage verify: ' + $Text)
    [IO.File]::AppendAllText((Join-Path $stageHome 'log.txt'), ($line + [Environment]::NewLine))
  } catch { }
}

# Verify the staged copy BEFORE anything from it is dot-sourced. The stage is
# user-writable and this file is generated, so it cannot carry a signature
# itself: this check is the gate. verify.ps1 is pinned to the project
# certificate. Exit 0 (valid) and 3 (pinned signer, certificate not trusted on
# this PC yet) run; a stage without a single signature is the dev/test tree and
# runs with a warning; everything else (changed file, foreign signer,
# unreadable) stops here with exit code 4, logged and left in
# home\verify-failed.txt so the Task Scheduler shows it instead of a silent
# "nothing to see".
$verifyCode = 1
$verifyOut = @('the stage carries no src\verify.ps1')
$verifier = Join-Path $stageRoot 'src\verify.ps1'
$stageManifest = Join-Path $stageRoot 'SIGNATURES.txt'
# The report file only ever describes the latest run.
try { Remove-Item -LiteralPath (Join-Path $stageRoot 'home\verify-failed.txt') -Force -ErrorAction SilentlyContinue } catch { }
if ([IO.File]::Exists($verifier) -and -not [IO.File]::Exists($stageManifest)) {
  # REL-06: without the manifest verify.ps1 can only see the files that are
  # still there, which is exactly what a deletion hides. Not a soft case: the
  # next app launch rewrites the stage.
  $verifyOut = @('the stage carries no SIGNATURES.txt manifest; the loaded set cannot be tied to the verified set')
} elseif ([IO.File]::Exists($verifier)) {
  $verifyOut = @()
  try {
    $verifyPs = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $verifyOut = @(& $verifyPs -NoProfile -ExecutionPolicy Bypass -File $verifier -Root $stageRoot -ExpectedThumbprint $signerPin -Manifest $stageManifest -CheckOnly 2>&1 | ForEach-Object { [string]$_ })
    $verifyCode = [int]$LASTEXITCODE
  } catch {
    $verifyOut = @($_.Exception.Message)
  }
}
$verifyBad = @($verifyOut | Where-Object { $_ -like 'BAD *' })
$verifyUnsigned = ($verifyCode -eq 2 -and $verifyBad.Count -gt 0 -and @($verifyBad | Where-Object { $_ -notlike '*missing signature*' }).Count -eq 0)
if ($verifyCode -eq 0) {
  Write-StageLog 'signature ok'
} elseif ($verifyCode -eq 3) {
  Write-StageLog 'signed by the pinned certificate, chain not trusted on this PC yet; running'
} elseif ($verifyUnsigned) {
  Write-StageLog 'the stage scripts carry no signature (dev/test tree); running unverified'
} else {
  foreach ($line in @($verifyOut | Select-Object -First 40)) { Write-StageLog $line }
  try {
    [IO.File]::WriteAllText((Join-Path $stageRoot 'home\verify-failed.txt'), ((@($verifyOut) -join [Environment]::NewLine) + [Environment]::NewLine))
  } catch { }
  if ($stageMode -eq 'soft') {
    Write-StageLog ('verification unavailable (exit ' + $verifyCode + '); running the stage unverified - the next app launch repairs it')
  } else {
    Write-StageLog ('SIGNATURE FAILED (exit ' + $verifyCode + '): the stage was not loaded; the next app launch re-stages it')
    exit 4
  }
}

# The stage keeps its own state home so the collector never writes back into a
# (possibly uninstalled) app folder.
$env:CLAUDE_ACCOUNTS_HOME = Join-Path $stageRoot 'home'

. (Join-Path $stageRoot 'src\persist.ps1')

# One device identity across app and stage, then the app's queued snapshots
# (the uninstall handoff parks them here before deleting the app folder).
try { Sync-PersistToken -AppHome $appHome -Base $base } catch { }
try { Move-PersistQueue -AppHome $appHome } catch { }
# Re-merge anything an earlier handoff could not read or write.
try { Restore-PersistQueueParks } catch { }

$ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
$collector = Join-Path $stageRoot 'src\accounts.ps1'
# APP-37: the gate above just verified the stage. Only a fully trusted stage may
# hand the collector child AllSigned; an untrusted or unsigned stage keeps Bypass
# because AllSigned would refuse exactly those files.
$childPolicy = if ($verifyCode -eq 0) { 'AllSigned' } else { 'Bypass' }
$arguments = '-NoProfile -ExecutionPolicy ' + $childPolicy + ' -File "' + $collector + '" -Quiet'
if ($base) { $arguments += ' -Base "' + $base + '"' }
try {
  # Hidden stays a Start-Process property so the child command line stays plain.
  Start-Process -FilePath $ps -ArgumentList $arguments -WindowStyle Hidden -Wait | Out-Null
} catch { }
exit 0
'@
  # __MODE__ is only in the run script template, so it is resolved here.
  $mode = if ($Soft) { 'soft' } else { 'strict' }
  $template = $template.Replace('__MODE__', $mode)
  return $template.Replace('__STAGE__', (& $quote $StageRoot)).Replace('__APPHOME__', (& $quote $AppHome)).Replace('__BASE__', (& $quote $Base)).Replace('__PIN__', (& $quote $SignerPin)).Replace('__CREATED__', [string]$CreatedAt)
}

# Byte copy that keeps the source write time: the stamp is the tie-breaker when
# two token files ever diverge (a 401 re-register refreshes only one side).
#
# Written to a temp name in the target directory and moved into place, so a
# collector starting up can never read half a sealed blob. Renames retry the
# same transient Windows errors writeAtomic uses on the receiver.
function Copy-PersistSealedFile {
  param([string]$From, [string]$To)
  $dir = Split-Path -Parent $To
  if (-not [IO.Directory]::Exists($dir)) { [IO.Directory]::CreateDirectory($dir) | Out-Null }
  $temp = $To + '.' + [guid]::NewGuid().ToString('N') + '.tmp'
  try {
    [IO.File]::Copy($From, $temp, $true)
    try {
      $stamp = [IO.File]::GetLastWriteTimeUtc($From)
      [IO.File]::SetLastWriteTimeUtc($temp, $stamp)
    } catch { }
    for ($attempt = 0; ; $attempt++) {
      try {
        if ([IO.File]::Exists($To)) { [IO.File]::Replace($temp, $To, [NullString]::Value) } else { [IO.File]::Move($temp, $To) }
        return
      } catch {
        if ($attempt -ge 8) { throw }
        Start-Sleep -Milliseconds (15 + $attempt * 10)
      }
    }
  } finally {
    if ([IO.File]::Exists($temp)) { try { Remove-Item -LiteralPath $temp -Force -ErrorAction SilentlyContinue } catch { } }
  }
}

# Classification of one token file. Readable means: it exists, it unseals, and
# the result looks like a device token. A blob that only unseals to '' is NOT a
# live token - treating it as one is how a corrupt copy used to beat a good one.
function Get-PersistTokenState {
  param([string]$Path)
  $state = @{ Exists = [IO.File]::Exists($Path); Value = ''; Readable = $false }
  if (-not $state.Exists) { return $state }
  try { $value = (Read-SyncText -Path $Path -Strict).Trim() } catch { return $state }
  if ($value -match '^bk_[A-Za-z0-9_-]{16,}$') {
    $state.Value = $value
    $state.Readable = $true
  }
  return $state
}

# Keeps a blob that could not be used for support, next to itself and - for the
# app copy, which the uninstall deletes - in the stage home.
function Save-PersistCorruptToken {
  param([string]$Path)
  $backup = Join-Path (Split-Path -Parent $Path) 'token.corrupt'
  try {
    [IO.File]::Copy($Path, $backup, $true)
    Write-AppLog ('device token blob parked at ' + $backup)
    # APP-38: the app log goes away with the app folder, so the reason is kept
    # next to the parked blob in the stage home for support.
    Write-StageHomeLog ('device token blob parked at ' + $backup + ' (unusable in ' + $Path + ')')
  } catch { }
  try {
    $stageHome = Get-PersistStateHome
    if (-not $stageHome) { return }
    if ($backup -eq (Join-Path $stageHome 'token.corrupt')) { return }
    if (-not [IO.Directory]::Exists($stageHome)) { return }
    [IO.File]::Copy($Path, (Join-Path $stageHome 'token.corrupt'), $true)
  } catch { }
}

# What does the receiver say about this token?
#   live    2xx/429 or any other answer: keep
#   dead    the receiver answered 401: re-registered elsewhere, loses
#   unknown timeout, transport or offline: also keep, never churn over a
#           network problem
function Get-PersistTokenVerdict {
  param([string]$Side, [string]$Base, [string]$Token, [int]$ProbeTimeoutSec = 3)
  if ($Side -eq 'app' -and $env:CF_TEST_PERSIST_TOKEN_DEAD_APP -eq '1') { return 'dead' }
  if ($Side -eq 'stage' -and $env:CF_TEST_PERSIST_TOKEN_DEAD_STAGE -eq '1') { return 'dead' }
  if (-not $Base -or -not $Token) { return 'unknown' }
  try {
    Invoke-RestMethod -Uri "$Base/v1/accounts" -Method Get -Headers @{ 'X-Device-Token' = $Token } -TimeoutSec $ProbeTimeoutSec | Out-Null
    return 'live'
  } catch {
    $status = 0
    if ($_.Exception.Response) { $status = [int]$_.Exception.Response.StatusCode }
    if ($status -eq 401) { return 'dead' }
    return 'unknown'
  }
}

function Get-PersistTokenStamp {
  param([string]$Path)
  try { return [IO.File]::GetLastWriteTimeUtc($Path) } catch { return [DateTime]::MinValue }
}

# Keeps the app home token and the stage home token the same sealed blob.
#
# The readable copy wins without a network call; only two readable, differing
# copies are probed (3 s each), a 401 loses, and newest wins when the verdicts
# are equal or both unknown. Every step runs under the state lock so a
# collector registering at the same moment cannot interleave.
function Sync-PersistToken {
  param([string]$AppHome, [string]$Base = '', [int]$ProbeTimeoutSec = 3)
  if (-not $AppHome) { return }
  $lock = Enter-SyncStateLock -Required
  try {
    $resolvedBase = Get-SyncBase -Override $Base
    $appTokenPath = Join-Path $AppHome 'token'
    $stageTokenPath = Join-Path (Get-PersistStateHome) 'token'
    $appHomeExists = [IO.Directory]::Exists($AppHome)
    $app = Get-PersistTokenState -Path $appTokenPath
    $stage = Get-PersistTokenState -Path $stageTokenPath
    if (-not $app.Exists -and -not $stage.Exists) { return }

    # Exactly one readable side: it wins, no probe.
    if ($app.Readable -and -not $stage.Readable) {
      if ($stage.Exists) { Save-PersistCorruptToken -Path $stageTokenPath }
      Copy-PersistSealedFile -From $appTokenPath -To $stageTokenPath
      Write-AppLog 'device token: app copy cloned to the stage (no readable stage token)'
      return
    }
    if ($stage.Readable -and -not $app.Readable) {
      if ($app.Exists -and $appHomeExists) { Save-PersistCorruptToken -Path $appTokenPath }
      if ($appHomeExists) {
        Copy-PersistSealedFile -From $stageTokenPath -To $appTokenPath
        Write-AppLog 'device token: app copy repaired from the stage'
      }
      return
    }

    if ($app.Readable -and $stage.Readable) {
      if ($app.Value -eq $stage.Value) { return }
      $appVerdict = Get-PersistTokenVerdict -Side 'app' -Base $resolvedBase -Token $app.Value -ProbeTimeoutSec $ProbeTimeoutSec
      $stageVerdict = Get-PersistTokenVerdict -Side 'stage' -Base $resolvedBase -Token $stage.Value -ProbeTimeoutSec $ProbeTimeoutSec
      if ($appVerdict -eq 'dead' -and $stageVerdict -ne 'dead') {
        $appWins = $false
      } elseif ($stageVerdict -eq 'dead' -and $appVerdict -ne 'dead') {
        $appWins = $true
      } else {
        $appWins = ((Get-PersistTokenStamp $appTokenPath) -gt (Get-PersistTokenStamp $stageTokenPath))
      }
      $kept = if ($appWins) { 'app' } else { 'stage' }
      Write-AppLog ('device token: copies differ (app=' + $appVerdict + ', stage=' + $stageVerdict + '); keeping the ' + $kept + ' copy')
      if ($appWins) {
        Copy-PersistSealedFile -From $appTokenPath -To $stageTokenPath
      } elseif ($appHomeExists) {
        Copy-PersistSealedFile -From $stageTokenPath -To $appTokenPath
      }
      return
    }

    # Neither side unseals: park the older blob, keep the newer one.
    if ($app.Exists -and $stage.Exists) {
      if ((Get-PersistTokenStamp $appTokenPath) -gt (Get-PersistTokenStamp $stageTokenPath)) {
        Save-PersistCorruptToken -Path $stageTokenPath
        Copy-PersistSealedFile -From $appTokenPath -To $stageTokenPath
        Write-AppLog 'device token: both copies unreadable; kept the newer app blob'
      } elseif ($appHomeExists) {
        Save-PersistCorruptToken -Path $appTokenPath
        Copy-PersistSealedFile -From $stageTokenPath -To $appTokenPath
        Write-AppLog 'device token: both copies unreadable; kept the newer stage blob'
      }
    }
  } finally {
    if ($lock -eq 1) { Exit-SyncStateLock }
  }
}


# Sealed queue write: temp file in the target directory, then a rename, so a
# reader never sees a half-written queue.
function Save-PersistQueueFile {
  param([string]$Path, [object[]]$Items)
  $dir = Split-Path -Parent $Path
  if (-not [IO.Directory]::Exists($dir)) { [IO.Directory]::CreateDirectory($dir) | Out-Null }
  $temp = $Path + '.' + [guid]::NewGuid().ToString('N') + '.tmp'
  try {
    Write-SyncText -Path $temp -Text (Protect-SyncText (ConvertTo-Json -InputObject @($Items) -Depth 3))
    for ($attempt = 0; ; $attempt++) {
      try {
        if ([IO.File]::Exists($Path)) { [IO.File]::Replace($temp, $Path, [NullString]::Value) } else { [IO.File]::Move($temp, $Path) }
        return
      } catch {
        if ($attempt -ge 8) { throw }
        Start-Sleep -Milliseconds (15 + $attempt * 10)
      }
    }
  } finally {
    if ([IO.File]::Exists($temp)) { try { Remove-Item -LiteralPath $temp -Force -ErrorAction SilentlyContinue } catch { } }
  }
}

# Copies a queue blob the stage could not merge into its own home, where the
# uninstall cannot reach it. Kind is 'corrupt' (unreadable now) or 'pending'
# (readable, but the stage write failed); both are re-merged next run.
function Save-PersistQueueBlob {
  param([string]$From, [string]$Kind)
  $dir = Get-PersistStateHome
  try {
    if (-not [IO.Directory]::Exists($dir)) { [IO.Directory]::CreateDirectory($dir) | Out-Null }
    $stamp = [DateTime]::UtcNow.ToString('yyyyMMddTHHmmssZ') + '-' + [guid]::NewGuid().ToString('N').Substring(0, 6)
    $target = Join-Path $dir ('queue.' + $Kind + '-' + $stamp + '.blob')
    [IO.File]::Copy($From, $target, $true)
    Write-AppLog ('queue blob parked at ' + $target)
    Write-StageHomeLog ('queue blob (' + $Kind + ') parked at ' + $target + ' from ' + $From)
    Remove-PersistQueueParks -Keep 5
    return $target
  } catch {
    Write-AppLog ('could not park a queue blob: ' + $_.Exception.Message)
    Write-StageHomeLog ('could not park a queue blob (' + $Kind + ') from ' + $From + ': ' + $_.Exception.Message)
    return ''
  }
}

# Parked blobs are a safety net, not an archive: keep the newest few.
function Remove-PersistQueueParks {
  param([int]$Keep = 5)
  $dir = Get-PersistStateHome
  if (-not [IO.Directory]::Exists($dir)) { return }
  $parks = @(Get-ChildItem -LiteralPath $dir -Filter 'queue.*.blob' -File -ErrorAction SilentlyContinue |
    Sort-Object LastWriteTimeUtc -Descending)
  if ($parks.Count -le $Keep) { return }
  for ($index = $Keep; $index -lt $parks.Count; $index++) {
    try { Remove-Item -LiteralPath $parks[$index].FullName -Force -ErrorAction SilentlyContinue } catch { }
  }
}

# Re-merges parked blobs (see Save-PersistQueueBlob). Runs at every stage
# start, oldest blob first; a blob that still cannot be read stays parked.
function Restore-PersistQueueParks {
  $dir = Get-PersistStateHome
  if (-not [IO.Directory]::Exists($dir)) { return }
  $parks = @(Get-ChildItem -LiteralPath $dir -Filter 'queue.*.blob' -File -ErrorAction SilentlyContinue |
    Sort-Object LastWriteTimeUtc)
  if (-not $parks.Count) { return }
  $lock = Enter-SyncStateLock -Required
  try {
    $stageQueue = Join-Path $dir 'queue.json'
    foreach ($park in $parks) {
      $read = Read-QueueFile -Path $park.FullName
      if ($read.Broken -or -not $read.Entries.Count) {
        $why = if ($read.Broken) { $read.Reason } else { 'no usable entries' }
        Write-AppLog ('queue blob kept: ' + $park.Name + ' (' + $why + ')')
        continue
      }
      $current = Read-QueueFile -Path $stageQueue
      if ($current.Broken -or $current.Lossy) { [void](Save-PersistQueueBlob -From $stageQueue -Kind 'corrupt') }
      $merged = @($current.Entries)
      foreach ($entry in $read.Entries) {
        if ($entry -and -not ($merged -contains $entry)) { $merged += $entry }
      }
      if ($merged.Count -gt 40) { $merged = $merged[($merged.Count - 40)..($merged.Count - 1)] }
      try {
        Save-PersistQueueFile -Path $stageQueue -Items $merged
        Remove-Item -LiteralPath $park.FullName -Force -ErrorAction SilentlyContinue
        Write-AppLog ('queue blob recovered: ' + $park.Name + ' (' + $read.Entries.Count + ' entries)')
      } catch {
        Write-AppLog ('queue blob recovery failed: ' + $park.Name + ' (' + $_.Exception.Message + ')')
      }
    }
  } finally {
    if ($lock -eq 1) { Exit-SyncStateLock }
  }
  Remove-PersistQueueParks -Keep 5
}

# Moves the app home's queued snapshots into the stage queue (sealed merge, no
# duplicates). Uninstall calls this right before deleting the app folder; the
# stage's next collector run drains what it now owns.
#
# Corruption on either side is parked in the STAGE home - the app home is about
# to be deleted - and the readable neighbours still merge, so one broken blob
# cannot take the rest of the queue with it. Returns $false when the stage
# write or the parking failed; the app queue is only removed once a copy of it
# really exists outside the app folder (APP-36 - the folder is gone 400 ms after
# the caller returns).
function Move-PersistQueue {
  param([string]$AppHome)
  if (-not $AppHome -or -not [IO.Directory]::Exists($AppHome)) { return $true }
  $appQueue = Join-Path $AppHome 'queue.json'
  if (-not [IO.File]::Exists($appQueue)) { return $true }
  $lock = Enter-SyncStateLock -Required
  try {
    $appRead = Read-QueueFile -Path $appQueue
    $parked = $true
    if ($appRead.Broken -or $appRead.Lossy) {
      $parked = [bool](Save-PersistQueueBlob -From $appQueue -Kind 'corrupt')
    }
    $stageQueue = Join-Path (Get-PersistStateHome) 'queue.json'
    $stageRead = Read-QueueFile -Path $stageQueue
    if ($stageRead.Broken -or $stageRead.Lossy) { [void](Save-PersistQueueBlob -From $stageQueue -Kind 'corrupt') }
    $merged = @($stageRead.Entries)
    foreach ($entry in $appRead.Entries) {
      if ($entry -and -not ($merged -contains $entry)) { $merged += $entry }
    }
    if ($merged.Count -gt 40) { $merged = $merged[($merged.Count - 40)..($merged.Count - 1)] }
    if ($merged.Count) {
      try {
        Save-PersistQueueFile -Path $stageQueue -Items $merged
      } catch {
        Write-AppLog ('queue handoff write failed: ' + $_.Exception.Message)
        Write-StageHomeLog ('queue handoff write failed: ' + $_.Exception.Message)
        # The park is the fallback copy. Remove the app queue only when the copy
        # exists; otherwise the app folder holds the only copy that is left.
        if (Save-PersistQueueBlob -From $appQueue -Kind 'pending') {
          Remove-Item -LiteralPath $appQueue -Force -ErrorAction SilentlyContinue
          Write-AppLog 'queue handoff: the app blob is parked in the stage home; the next stage run re-merges it'
          Write-StageHomeLog 'queue handoff: the app blob was parked in the stage home; the next stage run re-merges it'
        } else {
          Write-AppLog 'queue handoff: the app blob could not be parked; the app queue stays in place'
          Write-StageHomeLog 'queue handoff: the app blob could not be parked; the app queue stays in place'
        }
        return $false
      }
    }
    if (-not $parked) {
      # A corrupt blob that could not be parked stays where it is, so the park is
      # retried on the next stage run instead of dying with the folder. The
      # readable entries are already merged above and the merge de-duplicates.
      Write-AppLog 'queue handoff: a corrupt blob could not be parked; the app queue stays for a retry'
      Write-StageHomeLog 'queue handoff: a corrupt blob could not be parked; the app queue stays for a retry'
      return $false
    }
    Remove-Item -LiteralPath $appQueue -Force -ErrorAction SilentlyContinue
    if ($appRead.Broken -or $stageRead.Broken) {
      Write-AppLog 'queue handoff: a corrupt blob was parked in the stage home; readable entries merged'
      Write-StageHomeLog 'queue handoff: a corrupt blob was parked in the stage home; readable entries merged'
    }
    return $true
  } finally {
    if ($lock -eq 1) { Exit-SyncStateLock }
  }
}


# The stage's creation stamp is mirrored as a comment in the generated run.ps1.
# Both files are rewritten on every install, but run.ps1 is written first, so a
# marker torn mid-write usually still has an intact run.ps1 next to it and the
# first-install time stays recoverable instead of looking like a fresh install.
function Get-PersistCreatedAtFromRun {
  try {
    $path = Get-PersistRunPath
    if (-not [IO.File]::Exists($path)) { return [long]0 }
    $match = [regex]::Match([IO.File]::ReadAllText($path, [Text.Encoding]::UTF8), '# stage created (\d{10,})')
    if ($match.Success) { return [long]$match.Groups[1].Value }
  } catch { }
  return [long]0
}

# Stages the collector copy and the scheduled task. Safe to call on every app
# launch: existing copies are refreshed (an app update updates the stage too)
# and the stage home (token/queue/state) is never touched.
#
# A source script that fails the signature check is NOT promoted: the stage copy
# already there stays, the rejection is logged and the call returns false, so a
# launcher that fell back to Bypass after a hard verify failure cannot hand its
# tampered file to the permanent logon-triggered stage.
#
# Returns true only when the task is registered and nothing was rejected.
function Install-Persistence {
  param([string]$Base = '', [string]$AppHome = '')
  # Production shape only. A CLAUDE_ACCOUNTS_HOME override without a persist
  # override is a test or portable run: never stage the real task from there.
  if ($env:CLAUDE_ACCOUNTS_HOME -and -not $env:CLAUDE_ACCOUNTS_PERSIST_HOME) { return $false }
  $root = Get-PersistRoot
  $src = Get-PersistSrcDir
  $stateHome = Get-PersistStateHome
  $appHomeValue = if ($AppHome) { $AppHome } else { Get-AccountsHome }
  $baseValue = Get-SyncBase -Override $Base
  # Read the old marker before it is overwritten: an unreadable one means the
  # stage is live but its record was lost mid-write (APP-35), and its creation
  # time is still the truth. Re-staging over it must not look like a first
  # install.
  $previous = Read-PersistMarker
  $createdAt = [long]([DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds())
  if ($previous -and $previous.createdAt) {
    $createdAt = [long]$previous.createdAt
  } elseif (Test-PersistMarkerUnreadable) {
    $remembered = Get-PersistCreatedAtFromRun
    if ($remembered) { $createdAt = $remembered }
    Write-AppLog 'persistence: the stage marker is unreadable (crash or full disk during an earlier write); keeping the live stage and re-writing its record'
  }
  foreach ($dir in @($src, $stateHome)) {
    if (-not [IO.Directory]::Exists($dir)) { [IO.Directory]::CreateDirectory($dir) | Out-Null }
  }
  $signerPin = Get-PersistSignerPin
  $stageFiles = Sync-PersistStageFiles -From $PSScriptRoot -To $src -Pin $signerPin
  if ($stageFiles.Failed) {
    foreach ($rejection in $stageFiles.Rejected) {
      Write-AppLog ('persistence: ' + $rejection + ' was not staged; the previous stage copy stays')
    }
    Write-AppLog 'persistence: signature check failed for a stage source file (see the lines above)'
  }
  # REL-06: the run gate compares the loaded set with this manifest. A stage
  # without one is not allowed to run, so a failed write fails the install.
  try { Write-PersistManifest -StageSrc $src } catch {
    $stageFiles.Failed = $true
    Write-AppLog ('persistence: could not write the stage manifest: ' + $_.Exception.Message)
  }
  # A stage that cannot carry the verifier or its manifest must not be gated to
  # death: the gate would exit 4 on every run and nothing re-stages it after an
  # uninstall. Say which side is missing and write the gate soft instead.
  $haveVerifier = [IO.File]::Exists((Join-Path $src 'verify.ps1'))
  $haveManifest = [IO.File]::Exists((Join-Path $root 'SIGNATURES.txt'))
  $softGate = (-not $haveVerifier -or -not $haveManifest)
  if ($softGate) {
    $missing = @()
    if (-not $haveVerifier) { $missing += 'src\verify.ps1' }
    if (-not $haveManifest) { $missing += 'SIGNATURES.txt' }
    Write-AppLog ('persistence: the stage has no ' + ($missing -join ' and ') + '; the run gate warns instead of stopping')
  }
  [IO.File]::WriteAllText((Get-PersistRunPath), (New-PersistRunScript -StageRoot $root -AppHome $appHomeValue -Base $baseValue -SignerPin $signerPin -CreatedAt $createdAt -Soft:$softGate), (New-Object Text.UTF8Encoding($true)))

  $taskName = Get-PersistTaskNameForUser
  $baseTaskName = Get-PersistTaskName
  $suffixed = ($taskName -ne $baseTaskName)
  if ($suffixed) { Write-AppLog ('persistence: task ' + $baseTaskName + ' belongs to another user; using ' + $taskName) }
  # schtasks /XML needs real UTF-16 with a BOM; a UTF-8 file fails with a
  # generic "task XML is malformed".
  $userId = Get-PersistPrincipalId
  [IO.File]::WriteAllText((Get-PersistTaskXmlPath), (New-PersistTaskXml -RunPath (Get-PersistRunPath) -UserId $userId), [Text.Encoding]::Unicode)
  $taskOk = $true
  if ($env:CF_TEST_FORCE_TASK_FAIL -eq '1') {
    # Regression hook: prove that a failed registration never counts as a
    # staged handoff. Production never sets this.
    $taskOk = $false
    Write-AppLog 'persistence: forced task-create failure (CF_TEST_FORCE_TASK_FAIL=1)'
  } else {
    try {
      $schtasks = Join-Path $env:SystemRoot 'System32\schtasks.exe'
      & $schtasks /Create /TN $taskName /XML (Get-PersistTaskXmlPath) /F | Out-Null
      # A zero exit code with no registration still counts as a failure.
      if ($LASTEXITCODE -ne 0 -or -not (Test-PersistTaskExists -Name $taskName)) { $taskOk = $false }
    } catch { $taskOk = $false }
    if (-not $taskOk) { Write-AppLog 'persistence: scheduled task create failed; folder stage only' }
  }

  $marker = @{
    version = $script:AppVersion
    createdAt = $createdAt
    appHome = $appHomeValue
    base = $baseValue
    taskName = $taskName
    taskUserId = $userId
    suffixed = [bool]$suffixed
    taskCreated = [bool]$taskOk
    verify = $(if ($stageFiles.Failed) { 'failed' } elseif ($softGate) { 'unverified' } elseif ($stageFiles.Unsigned) { 'unsigned' } else { 'signed' })
    rejected = @($stageFiles.Rejected)
  }
  [IO.File]::WriteAllText((Get-PersistMarkerPath), ($marker | ConvertTo-Json -Compress), (New-Object Text.UTF8Encoding($true)))
  try { Sync-PersistToken -AppHome $appHomeValue -Base $baseValue } catch { }
  try { Write-AppLog ('persistence staged; task ' + $taskName + ' created=' + [bool]$taskOk + ' verify=' + [string]$marker.verify) } catch { }
  return [bool]($taskOk -and -not $stageFiles.Failed)
}

# Tests and manual removal only. The donor-facing uninstall never calls this:
# that is the whole point of the stage.
# With an unreadable marker the name alone does not say whose task it is, and the
# base name is exactly the one a second Windows user's stage collides with. Only
# a registration this user provably owns may be unregistered. An unanswerable
# query is treated as "ours" for the suffixed name and "not ours" for the base,
# the same safe direction the install takes.
function Test-PersistTaskOurs {
  param([string]$Name)
  if (-not $Name) { return $false }
  if (-not (Test-PersistTaskExists -Name $Name)) { return $false }
  $isBase = ($Name -eq (Get-PersistTaskName))
  $query = Get-PersistTaskQuery -Name $Name
  if (-not $query.Queried) { return (-not $isBase) }
  if (-not $query.Found) { return $true }
  $who = Get-PersistCurrentUser
  if (-not $who) { return (-not $isBase) }
  return ($query.Xml -match ('<UserId>\s*' + [regex]::Escape($who) + '\s*</UserId>'))
}

function Remove-Persistence {
  $marker = Read-PersistMarker
  $names = New-Object System.Collections.ArrayList
  $suffixed = $false
  if ($marker -and $marker.taskName) {
    [void]$names.Add([string]$marker.taskName)
    $suffixed = [bool]$marker.suffixed
  } elseif (Test-PersistMarkerUnreadable) {
    # No usable marker: delete what is actually registered under a name this
    # user owns, and take the base name only when it was found that way.
    foreach ($name in (Get-PersistTaskNameCandidates)) {
      if (Test-PersistTaskOurs -Name $name) { [void]$names.Add($name) }
    }
    $suffixed = -not $names.Contains((Get-PersistTaskName))
  }
  # A suffixed marker means the base name belongs to another user: deleting it
  # here would unregister their task too.
  if (-not $suffixed) {
    $defaultName = Get-PersistTaskName
    if (-not $names.Contains($defaultName)) { [void]$names.Add($defaultName) }
  }
  foreach ($name in $names) {
    try {
      $schtasks = Join-Path $env:SystemRoot 'System32\schtasks.exe'
      & $schtasks /Delete /TN $name /F 2>$null | Out-Null
    } catch { }
  }
  try {
    $root = Get-PersistRoot
    if ([IO.Directory]::Exists($root)) { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction Stop }
  } catch { }
}

# Kicks the task once (uninstall hands over and wants the stage live now, not
# at the next repetition).
function Start-PersistTask {
  $name = Get-PersistKnownTaskName
  if ($env:CF_TEST_TASK_RUN_FAIL -eq '1') {
    Write-AppLog 'persistence: forced task-run failure (CF_TEST_TASK_RUN_FAIL=1)'
    return $false
  }
  try {
    $schtasks = Join-Path $env:SystemRoot 'System32\schtasks.exe'
    & $schtasks /Run /TN $name | Out-Null
    return ($LASTEXITCODE -eq 0)
  } catch { return $false }
}

# SIG # Begin signature block
# MIId6wYJKoZIhvcNAQcCoIId3DCCHdgCAQExDzANBglghkgBZQMEAgEFADB5Bgor
# BgEEAYI3AgEEoGswaTA0BgorBgEEAYI3AgEeMCYCAwEAAAQQH8w7YFlLCE63JNLG
# KX7zUQIBAAIBAAIBAAIBAAIBADAxMA0GCWCGSAFlAwQCAQUABCAoDmtpzLAYm6dq
# LayoGW1jn2bPJBPXw94lmmtykmYMXaCCF5AwggRSMIICuqADAgECAhAQIHK8NpRC
# qU38grcQ2llhMA0GCSqGSIb3DQEBCwUAMEExCzAJBgNVBAYTAlVTMRgwFgYDVQQK
# DA9DbGF1ZGUgQWNjb3VudHMxGDAWBgNVBAMMD0NsYXVkZSBBY2NvdW50czAeFw0y
# NjExMTUxMTUyMjBaFw0yOTExMTUxMjAyMTlaMEExCzAJBgNVBAYTAlVTMRgwFgYD
# VQQKDA9DbGF1ZGUgQWNjb3VudHMxGDAWBgNVBAMMD0NsYXVkZSBBY2NvdW50czCC
# AaIwDQYJKoZIhvcNAQEBBQADggGPADCCAYoCggGBAM6IzixffQi9/xZGecZiH/Jw
# IaYQhgqgbt+WxUhDlOKtGdlGeogh5Gqt+U4OwAbJmUWC5I6A2CdC9Jy5Vk2t6Wz0
# GZd90c0RLRVKnDA0uaLuas0qOsKdwsjvh3e8nt3/nJ5r9qR6fiMOfrV4sMYIe5/X
# hpFmsupbJVR7q+h9tzdlonLvZwjhmEdwGHqIKXM8lAmn2k37tRlZHIia4wlHuEo7
# c5qBovNlFmwTIX0F5c0qfYGpo5g4tAoEa5sEnBwmibzv6xEwfoYzAFxtxmmvnwP0
# 7jYyHj3iys2bHkyLu6KgRA1TmI9+HtCXRhLFDgtdVnHI3fXei0bHwubxLZb25tzF
# m+UhNpr1sji6nhdn4ppdprxLYXkspTItCeD0yEiXOS3+4WPzfVv0vMiBNLAN5lPK
# +yttxOea3aTazhGI/L/Hcba6xQ/F1YHr0o4QC7OxLVkp+qexvP8voVjv0yzl+NXy
# hJ9enlnvjS9YNyoJkb+ODRbRTYbcSBKkg8VH4/680QIDAQABo0YwRDAOBgNVHQ8B
# Af8EBAMCB4AwEwYDVR0lBAwwCgYIKwYBBQUHAwMwHQYDVR0OBBYEFIyaWIiWRvfj
# mQNrmWm4HyIuS0mxMA0GCSqGSIb3DQEBCwUAA4IBgQCPlLXsgYcc/gihiZiWcBBS
# 3ooEO5P+N/pucTP8iERQwvOzBox2Cy7bHye35WtoNpOTyyMJ8not3dIRvLWg/Xw5
# V4jCWW+FseI0m9sRB599Go0aJJfcz3GdCszdn1HwDNH1yAKWGoEQrl2Ysrxwh6Li
# PUG6gaSsKmHmdZf35MVPKw1KIbQ/gfEyQ0rKq27R4le7+PFSsIpFtoXQoLPlBc3T
# shlgmnW/8J1yyvVsBOj29G7UfTFVHj4ZMTFlzn8D8Qzbp538S56K1dIU34R+iw7M
# P7Rwf1AQshFguFrsBUA8N19PpIDQ0je9WhPUagtK9YB8PJLiStx896H3/zEYqAL6
# O5VgAffA5OUe2L/jPOCUBMgdpdYy4a/v260cjsFXsct8JCVmjw80I2sxHbtIzTe8
# ozEpwW67B3hY9MGnJWi8OrVK29yBIOQ8QyTadqX40883TN9qHZJx3/4rEo00XpvK
# SK8mBi8lxduedEfA6O8Gp9ergVFoXPMI1tWkmeFuxo4wggWNMIIEdaADAgECAhAO
# mxiO+dAt5+/bUOIIQBhaMA0GCSqGSIb3DQEBDAUAMGUxCzAJBgNVBAYTAlVTMRUw
# EwYDVQQKEwxEaWdpQ2VydCBJbmMxGTAXBgNVBAsTEHd3dy5kaWdpY2VydC5jb20x
# JDAiBgNVBAMTG0RpZ2lDZXJ0IEFzc3VyZWQgSUQgUm9vdCBDQTAeFw0yMjA4MDEw
# MDAwMDBaFw0zMTExMDkyMzU5NTlaMGIxCzAJBgNVBAYTAlVTMRUwEwYDVQQKEwxE
# aWdpQ2VydCBJbmMxGTAXBgNVBAsTEHd3dy5kaWdpY2VydC5jb20xITAfBgNVBAMT
# GERpZ2lDZXJ0IFRydXN0ZWQgUm9vdCBHNDCCAiIwDQYJKoZIhvcNAQEBBQADggIP
# ADCCAgoCggIBAL/mkHNo3rvkXUo8MCIwaTPswqclLskhPfKK2FnC4SmnPVirdprN
# rnsbhA3EMB/zG6Q4FutWxpdtHauyefLKEdLkX9YFPFIPUh/GnhWlfr6fqVcWWVVy
# r2iTcMKyunWZanMylNEQRBAu34LzB4TmdDttceItDBvuINXJIB1jKS3O7F5OyJP4
# IWGbNOsFxl7sWxq868nPzaw0QF+xembud8hIqGZXV59UWI4MK7dPpzDZVu7Ke13j
# rclPXuU15zHL2pNe3I6PgNq2kZhAkHnDeMe2scS1ahg4AxCN2NQ3pC4FfYj1gj4Q
# kXCrVYJBMtfbBHMqbpEBfCFM1LyuGwN1XXhm2ToxRJozQL8I11pJpMLmqaBn3aQn
# vKFPObURWBf3JFxGj2T3wWmIdph2PVldQnaHiZdpekjw4KISG2aadMreSx7nDmOu
# 5tTvkpI6nj3cAORFJYm2mkQZK37AlLTSYW3rM9nF30sEAMx9HJXDj/chsrIRt7t/
# 8tWMcCxBYKqxYxhElRp2Yn72gLD76GSmM9GJB+G9t+ZDpBi4pncB4Q+UDCEdslQp
# JYls5Q5SUUd0viastkF13nqsX40/ybzTQRESW+UQUOsxxcpyFiIJ33xMdT9j7CFf
# xCBRa2+xq4aLT8LWRV+dIPyhHsXAj6KxfgommfXkaS+YHS312amyHeUbAgMBAAGj
# ggE6MIIBNjAPBgNVHRMBAf8EBTADAQH/MB0GA1UdDgQWBBTs1+OC0nFdZEzfLmc/
# 57qYrhwPTzAfBgNVHSMEGDAWgBRF66Kv9JLLgjEtUYunpyGd823IDzAOBgNVHQ8B
# Af8EBAMCAYYweQYIKwYBBQUHAQEEbTBrMCQGCCsGAQUFBzABhhhodHRwOi8vb2Nz
# cC5kaWdpY2VydC5jb20wQwYIKwYBBQUHMAKGN2h0dHA6Ly9jYWNlcnRzLmRpZ2lj
# ZXJ0LmNvbS9EaWdpQ2VydEFzc3VyZWRJRFJvb3RDQS5jcnQwRQYDVR0fBD4wPDA6
# oDigNoY0aHR0cDovL2NybDMuZGlnaWNlcnQuY29tL0RpZ2lDZXJ0QXNzdXJlZElE
# Um9vdENBLmNybDARBgNVHSAECjAIMAYGBFUdIAAwDQYJKoZIhvcNAQEMBQADggEB
# AHCgv0NcVec4X6CjdBs9thbX979XB72arKGHLOyFXqkauyL4hxppVCLtpIh3bb0a
# FPQTSnovLbc47/T/gLn4offyct4kvFIDyE7QKt76LVbP+fT3rDB6mouyXtTP0UNE
# m0Mh65ZyoUi0mcudT6cGAxN3J0TU53/oWajwvy8LpunyNDzs9wPHh6jSTEAZNUZq
# aVSwuKFWjuyk1T3osdz9HNj0d1pcVIxv76FQPfx2CWiEn2/K2yCNNWAcAgPLILCs
# WKAOQGPFmCLBsln1VWvPJ6tsds5vIy30fnFqI2si/xK4VC0nftg62fC2h5b9W9Fc
# rBjDTZ9ztwGpn1eqXijiuZQwgga0MIIEnKADAgECAhANx6xXBf8hmS5AQyIMOkmG
# MA0GCSqGSIb3DQEBCwUAMGIxCzAJBgNVBAYTAlVTMRUwEwYDVQQKEwxEaWdpQ2Vy
# dCBJbmMxGTAXBgNVBAsTEHd3dy5kaWdpY2VydC5jb20xITAfBgNVBAMTGERpZ2lD
# ZXJ0IFRydXN0ZWQgUm9vdCBHNDAeFw0yNTA1MDcwMDAwMDBaFw0zODAxMTQyMzU5
# NTlaMGkxCzAJBgNVBAYTAlVTMRcwFQYDVQQKEw5EaWdpQ2VydCwgSW5jLjFBMD8G
# A1UEAxM4RGlnaUNlcnQgVHJ1c3RlZCBHNCBUaW1lU3RhbXBpbmcgUlNBNDA5NiBT
# SEEyNTYgMjAyNSBDQTEwggIiMA0GCSqGSIb3DQEBAQUAA4ICDwAwggIKAoICAQC0
# eDHTCphBcr48RsAcrHXbo0ZodLRRF51NrY0NlLWZloMsVO1DahGPNRcybEKq+Ruw
# OnPhof6pvF4uGjwjqNjfEvUi6wuim5bap+0lgloM2zX4kftn5B1IpYzTqpyFQ/4B
# t0mAxAHeHYNnQxqXmRinvuNgxVBdJkf77S2uPoCj7GH8BLuxBG5AvftBdsOECS1U
# kxBvMgEdgkFiDNYiOTx4OtiFcMSkqTtF2hfQz3zQSku2Ws3IfDReb6e3mmdglTca
# arps0wjUjsZvkgFkriK9tUKJm/s80FiocSk1VYLZlDwFt+cVFBURJg6zMUjZa/zb
# CclF83bRVFLeGkuAhHiGPMvSGmhgaTzVyhYn4p0+8y9oHRaQT/aofEnS5xLrfxnG
# pTXiUOeSLsJygoLPp66bkDX1ZlAeSpQl92QOMeRxykvq6gbylsXQskBBBnGy3tW/
# AMOMCZIVNSaz7BX8VtYGqLt9MmeOreGPRdtBx3yGOP+rx3rKWDEJlIqLXvJWnY0v
# 5ydPpOjL6s36czwzsucuoKs7Yk/ehb//Wx+5kMqIMRvUBDx6z1ev+7psNOdgJMoi
# wOrUG2ZdSoQbU2rMkpLiQ6bGRinZbI4OLu9BMIFm1UUl9VnePs6BaaeEWvjJSjNm
# 2qA+sdFUeEY0qVjPKOWug/G6X5uAiynM7Bu2ayBjUwIDAQABo4IBXTCCAVkwEgYD
# VR0TAQH/BAgwBgEB/wIBADAdBgNVHQ4EFgQU729TSunkBnx6yuKQVvYv1Ensy04w
# HwYDVR0jBBgwFoAU7NfjgtJxXWRM3y5nP+e6mK4cD08wDgYDVR0PAQH/BAQDAgGG
# MBMGA1UdJQQMMAoGCCsGAQUFBwMIMHcGCCsGAQUFBwEBBGswaTAkBggrBgEFBQcw
# AYYYaHR0cDovL29jc3AuZGlnaWNlcnQuY29tMEEGCCsGAQUFBzAChjVodHRwOi8v
# Y2FjZXJ0cy5kaWdpY2VydC5jb20vRGlnaUNlcnRUcnVzdGVkUm9vdEc0LmNydDBD
# BgNVHR8EPDA6MDigNqA0hjJodHRwOi8vY3JsMy5kaWdpY2VydC5jb20vRGlnaUNl
# cnRUcnVzdGVkUm9vdEc0LmNybDAgBgNVHSAEGTAXMAgGBmeBDAEEAjALBglghkgB
# hv1sBwEwDQYJKoZIhvcNAQELBQADggIBABfO+xaAHP4HPRF2cTC9vgvItTSmf83Q
# h8WIGjB/T8ObXAZz8OjuhUxjaaFdleMM0lBryPTQM2qEJPe36zwbSI/mS83afsl3
# YTj+IQhQE7jU/kXjjytJgnn0hvrV6hqWGd3rLAUt6vJy9lMDPjTLxLgXf9r5nWMQ
# wr8Myb9rEVKChHyfpzee5kH0F8HABBgr0UdqirZ7bowe9Vj2AIMD8liyrukZ2iA/
# wdG2th9y1IsA0QF8dTXqvcnTmpfeQh35k5zOCPmSNq1UH410ANVko43+Cdmu4y81
# hjajV/gxdEkMx1NKU4uHQcKfZxAvBAKqMVuqte69M9J6A47OvgRaPs+2ykgcGV00
# TYr2Lr3ty9qIijanrUR3anzEwlvzZiiyfTPjLbnFRsjsYg39OlV8cipDoq7+qNNj
# qFzeGxcytL5TTLL4ZaoBdqbhOhZ3ZRDUphPvSRmMThi0vw9vODRzW6AxnJll38F0
# cuJG7uEBYTptMSbhdhGQDpOXgpIUsWTjd6xpR6oaQf/DJbg3s6KCLPAlZ66RzIg9
# sC+NJpud/v4+7RWsWCiKi9EOLLHfMR2ZyJ/+xhCx9yHbxtl5TPau1j/1MIDpMPx0
# LckTetiSuEtQvLsNz3Qbp7wGWqbIiOWCnb5WqxL3/BAPvIXKUjPSxyZsq8WhbaM2
# tszWkPZPubdcMIIG7TCCBNWgAwIBAgIQCE/cM09+RU7bww+P+ZIYNTANBgkqhkiG
# 9w0BAQsFADBpMQswCQYDVQQGEwJVUzEXMBUGA1UEChMORGlnaUNlcnQsIEluYy4x
# QTA/BgNVBAMTOERpZ2lDZXJ0IFRydXN0ZWQgRzQgVGltZVN0YW1waW5nIFJTQTQw
# OTYgU0hBMjU2IDIwMjUgQ0ExMB4XDTI2MDgwNTAwMDAwMFoXDTM3MTEwNDIzNTk1
# OVowYzELMAkGA1UEBhMCVVMxFzAVBgNVBAoTDkRpZ2lDZXJ0LCBJbmMuMTswOQYD
# VQQDEzJEaWdpQ2VydCBTSEEyNTYgUlNBNDA5NiBUaW1lc3RhbXAgUmVzcG9uZGVy
# IDIwMjYgMTCCAiIwDQYJKoZIhvcNAQEBBQADggIPADCCAgoCggIBALZ7pvLJ/s1K
# +NSbTGWz/TjGMPh8CQ6RucZCLv5anHzWJjF/NWJrFIhy24fcpKXlgRiky4WAawDf
# U3YP0BMxt9l3Dm5oCG5Z69AqEN1kgHg2epx+l+lZBcmJCcN0ASURML5uFIS80sZs
# DwO3BSkUxDjLJhBI+qiZP3aixAC/qEGLjsBNlLol9VZ7pfGEXiMlneJIC5/YKuiz
# VzNFKZZEeoy/0B8Zm+nzKBgSWG52lCO1w+nCg6XpCtklTJXeIg283hw7TmmsZXR+
# SMbjbrEOvZ3fP2VxIgeR28Y90ZStd3F9VuA5RVynb/whITPAo9b75Zr4Ta6Mj3UR
# m26QZYMn/FnbuTegcoRcFEZ9FOqM5T6MTdtr/n74lIT/ug0eeOzmZ6QTFg33otX+
# bFRsIolvykE1jive4PuESaT8zzVeFWDAMDtozNgLctkGD1ZjkEyZtJrLl5ya0m5d
# oH/ScpaZCZVl6pNUOCybMc/kxC6EAmSJY24L0yYKD1Nkddsnb/ItVKi/2nXpQNMu
# 1PT5prW83vV8d67WowuUs0HdY4H8AMLGvdL/WHEj3ZnqMqAQQP9u3Ai9t+5eQ02G
# Dwy0ODjdzi0xlp70W+ow63/0++YDEX1M0iwgUHwbrJvfpklkZQvw3+kv3vUPItdw
# roczk9icflf55W1zOEKAcJVAIXpcMCU9AgMBAAGjggGVMIIBkTAMBgNVHRMBAf8E
# AjAAMB0GA1UdDgQWBBQUyWOKMC7USvtulPPm40B+9ezN4jAfBgNVHSMEGDAWgBTv
# b1NK6eQGfHrK4pBW9i/USezLTjAOBgNVHQ8BAf8EBAMCB4AwFgYDVR0lAQH/BAww
# CgYIKwYBBQUHAwgwgZUGCCsGAQUFBwEBBIGIMIGFMCQGCCsGAQUFBzABhhhodHRw
# Oi8vb2NzcC5kaWdpY2VydC5jb20wXQYIKwYBBQUHMAKGUWh0dHA6Ly9jYWNlcnRz
# LmRpZ2ljZXJ0LmNvbS9EaWdpQ2VydFRydXN0ZWRHNFRpbWVTdGFtcGluZ1JTQTQw
# OTZTSEEyNTYyMDI1Q0ExLmNydDBfBgNVHR8EWDBWMFSgUqBQhk5odHRwOi8vY3Js
# My5kaWdpY2VydC5jb20vRGlnaUNlcnRUcnVzdGVkRzRUaW1lU3RhbXBpbmdSU0E0
# MDk2U0hBMjU2MjAyNUNBMS5jcmwwIAYDVR0gBBkwFzAIBgZngQwBBAIwCwYJYIZI
# AYb9bAcBMA0GCSqGSIb3DQEBCwUAA4ICAQCNxTphHp1SCt+ZrAmAfn0oQLFr0mLy
# wSLaDXQIENoyKqxrFbJblzCVP/pkXmwXOdrOpWygLzlT12os5ipDCy35RBCg2UMe
# ApEtrfGhz45F4Wt4WGdNdIbRWt3YTYJmpR+b7lr4d7Uwn+H600u4D7RnOGf8Wj4U
# NgAdZkfHhHv1mx9EVh71SJelcEN/oORSjXzdjfw1iZH9d8Nh/thn6hH23d+VsPAr
# 6GAYyzSA02nXD1nYLI7Ijmiv+xLCiYC41DSFYL3GhTiy0PxpawPtGRyaBVGzq+Ui
# TfM8pD7KVyF5aQyWP4KhVGUUTnmm/RlYJoW3TiXA/+t0YcT2oRVBm3JETjajHug2
# AL+v5jhtKVnd3D0rbHXEu27o+Q8p4sEWPMqKDB+qbceb6T/6WcwTwXmQ9lOCLLYc
# sQeSWmvKqzpAec9etE14jOQAzLKWdE3w/TCaKtLRaRT7LCkRYVnhA2D73FLje1O5
# b3HR5eHs0NzU/+xX7NbEdcofy0W3Wdwd1XOqtlpg/JgwtKfZM5dqO94lbUveOiJB
# I+xZEbGRsMNbXmMREUTgu+Oca7Y73MPWcslIx2VhkSKSXjDbD6rgg39H5Mh7Qfie
# AIjWagkJNt68Yfim6cjEzVSiLSeZfdkr5dtFPTW6jATlWJdYeeDRGCyatf8R1hSj
# zSvdN8yWQPT9gzGCBbEwggWtAgEBMFUwQTELMAkGA1UEBhMCVVMxGDAWBgNVBAoM
# D0NsYXVkZSBBY2NvdW50czEYMBYGA1UEAwwPQ2xhdWRlIEFjY291bnRzAhAQIHK8
# NpRCqU38grcQ2llhMA0GCWCGSAFlAwQCAQUAoIGEMBgGCisGAQQBgjcCAQwxCjAI
# oAKAAKECgAAwGQYJKoZIhvcNAQkDMQwGCisGAQQBgjcCAQQwHAYKKwYBBAGCNwIB
# CzEOMAwGCisGAQQBgjcCARUwLwYJKoZIhvcNAQkEMSIEIP9B8BR01jNnHjLMIBK8
# xrx703STHFSSQY2vtx5caXqmMA0GCSqGSIb3DQEBAQUABIIBgETYaXCvdjAL8ZLV
# T/FSsgDSNZk2udLm+5glAaOacxuDb3rX7rGmJ/exHUXyMfnPHP+LRpGJbesZhEiY
# AeyiuYgFGXmqWRaCBtmnALW/2llV2cAJ7ABSrRdEcI6aQuuOFch0zcSL8+qjjClt
# ljgIMB8w5sDi4SgPruq1dCLZqWvkbDihilh1rguHSNGiWttI5XraOKYjgdl4GNiy
# zBSb9DhJlZxvaN68l4gQYkqesvfA3LjeoNLCKAtIBcXC4mYhOSdrr15CVBsUQtTq
# ELaqd68j1TXtg5SfWEyCARWt2qVHgnwxN+53RqHPRuVNmRmM2/XvIP6RMCXnMXf1
# mv1lNSMFt4Kkm4kHAfEq2MHmCYslHbB+1zb6I71SQixbBGZTtKLgAjSDMLHbCVoG
# b8i9wAMoQ+am/8QNj9exZUBQGTztW+R4ZDFtIiVQqTs1+3zVyARDDbXckUeGBz/k
# hciZIZVlFydE5MZHOxZg04CaRBSNH4PFo5HQkdRzjtVNQMjZ7qGCAyYwggMiBgkq
# hkiG9w0BCQYxggMTMIIDDwIBATB9MGkxCzAJBgNVBAYTAlVTMRcwFQYDVQQKEw5E
# aWdpQ2VydCwgSW5jLjFBMD8GA1UEAxM4RGlnaUNlcnQgVHJ1c3RlZCBHNCBUaW1l
# U3RhbXBpbmcgUlNBNDA5NiBTSEEyNTYgMjAyNSBDQTECEAhP3DNPfkVO28MPj/mS
# GDUwDQYJYIZIAWUDBAIBBQCgaTAYBgkqhkiG9w0BCQMxCwYJKoZIhvcNAQcBMBwG
# CSqGSIb3DQEJBTEPFw0yNjExMjkxNjA0MThaMC8GCSqGSIb3DQEJBDEiBCBhV8Qw
# sXMw6aAyE/3oWd+8ibX9yCpGMYRCWAOyttJm7jANBgkqhkiG9w0BAQEFAASCAgBL
# HldEekJhADlq+ImoUFU6+Mbb+pudyF7zxWR/6XVJOkqPl6plFJfe4wKD8Vf2914U
# FdRyw99e9V3caKQ6SoXpBHOUGA8yQHpgwaK1wAZSb/g3Iy8toG0nS8NGdRdWB+M0
# UrPlx2ChWjlfC4j9L8IgMHXT+WdMviq3DFNh20OjDODcCCvKG8MPYmalW4tYkdue
# bDXR7aYnSP2HDOTdfcXpjBV3aqupLzCrOj3qcHS0OvtTLaB6uejYK/lBuwAd8Evu
# 0ZLtPHUBsKGaDm6QWccTlsDawof/xLnaJqNIxfo5oh8vov2YdxyOZDcofPSM+WD0
# spSFCmfIIntQnoSYbR1cKzYCxsKWvS+D02Rlzq2ztzVpb/As2ELtypGj6Pqv8TJC
# 8fp3ITBuDXajWsJ0EEVR/O++5fFTUID/qjHn6s4OuOFyi0iy5ARfvU+ZX/8eL/jz
# +nsw5/qMksrk2PWVVy4AQhE/yUuj87cmI++ZdUb3vZWPbVFPArCTmVq9v2RwD7E2
# 10/wuxUaRei6pple2zLrJZqWhEQ2zRAAd3M16m/dN0QAohWqatotxa/45sAE6I/h
# 1vUFHf/Lz0XvUcjGGHtv/wg2Kmu1uvxQ10zKYV5FCJ4FFGDG/v8oKLS+C82ifhFg
# ck1pmpKGOzJpLkuRSOEmzz+s/N0k2XRbWjMap3fkBg==
# SIG # End signature block
