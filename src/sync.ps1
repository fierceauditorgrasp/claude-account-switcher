# Optional account sync.
#
# Registers this PC once, then posts account snapshots. Failures are queued and
# retried on the next launch; nothing here blocks the window.

. (Join-Path $PSScriptRoot 'config.ps1')

$script:StateDir = Get-AccountsHome
$script:StatePath = Join-Path $script:StateDir 'state.json'
$script:TokenPath = Join-Path $script:StateDir 'token'
$script:QueuePath = Join-Path $script:StateDir 'queue.json'
$script:LogPath = Join-Path $script:StateDir 'log.txt'
# Token and queue carry live credentials. They are sealed with the current
# user's DPAPI key; the prefix keeps legacy plaintext readable and lets the next
# write upgrade it. The log is trimmed to a tail instead of deleted wholesale.
$script:SealedPrefix = 'DPAPI1.'
$script:LogMaxBytes = 65536
$script:LogTailBytes = 32768

# DPAPI failure policy (VAULT-03):
#
# - Protect fails (DPAPI unavailable, or the test hook below): the value is
#   written as plaintext so the app keeps working and a queued snapshot is never
#   dropped. That plaintext fallback is deliberate; the next successful write
#   seals the value again.
# - Unprotect fails on a sealed value (state copied from another user or
#   machine, damaged blob, or the test hook): the token reads as empty, so the
#   app re-registers on the next sync. The queue is NOT treated as empty:
#   Get-Queue marks it unreadable, the file is kept and Drain-Queue skips it, so
#   a transient DPAPI failure is retried on the next launch instead of deleting
#   the queued snapshots. Only Add-ToQueue, which has to store a new snapshot,
#   moves an unreadable blob aside to queue.json.corrupt and starts a fresh
#   queue.
# - A readable value without the prefix is plaintext at rest (a fallback write, or
#   an older build). Reads seal it in place, so the plaintext window ends at the
#   first read instead of at the next unrelated write. A seal that fails leaves
#   the file alone and never fails the read.
# - The token read is tri-state: "no file" and "a file that will not unseal" are
#   different answers. The second one parks the blob as token.corrupt and tries
#   the stage copy, because registering over it mints a second device and
#   truncates the only copy of the old identity.
# - CF_TEST_FORCE_DPAPI=1 makes both helpers behave as if DPAPI were
#   unavailable. Only tools/state-test.ps1 sets it; production never does.
$script:DpapiFallbackLogged = $false
$script:CorruptTokenParked = $false
$script:QueueUnreadable = $false
$script:QueueUnreadableReason = ''
$script:QueueDropped = 0
$script:StateLockHeld = $false
$script:StateLockStream = $null
$script:StateLockToken = ''
$script:StateLockCreated = 0
$script:StateLockLength = 0
$script:StateLockTimeoutMs = 8000
$script:StateLockStaleMs = 30000

# Cross-process guard for the sync state.
#
# The app collector, the stage run and the uninstall handoff all read-modify-
# write token and queue files, and uninstall.ps1 kicks the stage while it is
# still working. Without a lock the two writes interleave and one snapshot is
# lost. The lock is a file under the persist root - the one directory app and
# stage agree on - created exclusively (delete-shared so a dead owner's file can
# actually be taken over), taken over after 30 s (a process that died holding it
# must not wedge the stage forever) and deleted again on release.
#
# The wait is bounded on purpose: the window thread and the scheduled task
# both call in, so a caller that runs out of time continues unlocked and logs
# instead of freezing - unless it asked for -Required, which turns the timeout
# into a diagnostic error instead of a silent unlocked write. Nesting inside one
# process is allowed and does not release the outer lock.
#
# Returns 1 = acquired, 2 = already held by this process, 0 = not acquired.
#
# APP-40. The lock is a file, so a *suspend* (or a probe slow enough to outlive
# the stale window) can hand the same lock to another process while this one
# still believes it holds it: the second process takes over after 30 s, and the
# resumed owner then re-entered without waiting and released the *other*
# process's lock on the way out - two writers, no exclusion. Two things are added
# here:
#
#   * the file names its owner (`<pid> <guid>`). Re-entering verifies the file is
#     still ours; if it is not, the hold is declared lost and re-acquired.
#   * releasing only deletes the file while it still names us.
#
# The wait stays bounded for the window thread, and a caller that must not write
# unlocked (every token/queue read-modify-write) passes -Required: it gets a log
# line naming the holder and a terminating error instead of a silent unlocked
# write.
function Get-StateLockPath {
  return (Join-Path (Get-PersistRoot) 'state.lock')
}

# Who this process is, as written into the lock file. A guid per entry means a
# stale read of our own old file cannot pass for the current hold.
function New-StateLockToken {
  return ([string]$PID + ' ' + [guid]::NewGuid().ToString('N'))
}

function Get-StateLockOwner {
  param([string]$Path)
  if (-not [IO.File]::Exists($Path)) { return '' }
  try { return ([IO.File]::ReadAllText($Path, [Text.Encoding]::UTF8)).Trim() } catch { return '' }
}

function Test-StateLockOurs {
  param([string]$Path)
  if (-not $script:StateLockToken) { return $false }
  $owner = Get-StateLockOwner $Path
  return ($owner -and $owner -eq $script:StateLockToken)
}

# The hold is proved through the file's identity, not by trying to open it: a
# reader shares it, so "cannot open" would say nothing. Identity is the creation
# stamp recorded at acquisition. A taker has to delete and recreate the file,
# which changes it. A silent delete is caught the same way (no file at all).
function Test-StateLockOnDisk {
  param([string]$Path)
  if (-not $script:StateLockCreated) { return $false }
  try {
    $info = New-Object IO.FileInfo($Path)
    if (-not $info.Exists) { return $false }
    # Creation stamp plus byte length: a taker has to delete and recreate the file
    # with its own (same-process-id + guid) token, so both change together in every
    # real takeover; the pair also survives the coarse NTFS creation clock.
    return ([long]$info.CreationTimeUtc.Ticks -eq [long]$script:StateLockCreated -and [long]$info.Length -eq [long]$script:StateLockLength)
  } catch { return $false }
}

function Enter-SyncStateLock {
  param([int]$TimeoutMs = $script:StateLockTimeoutMs, [switch]$Required)
  $path = Get-StateLockPath
  if ($script:StateLockHeld) {
    # Normally a nested call. After a suspend the hold may be gone: the lock file
    # was taken over or deleted. Report 2 only while the file is still the one we
    # created.
    if (Test-StateLockOnDisk $path) { return 2 }
    Write-AppLog 'state lock: the hold was lost while the process slept (taken over or deleted); re-acquiring'
    try { if ($script:StateLockStream) { $script:StateLockStream.Dispose() } } catch { }
    $script:StateLockStream = $null
    $script:StateLockHeld = $false
    $script:StateLockToken = ''
    $script:StateLockCreated = 0
    $script:StateLockLength = 0
    # The file on disk names whoever took it. Deleting it unconditionally opens a
    # ping-pong: a taker that is still alive keeps running unexcluded until its
    # next Enter. So only a dead or unreadable owner is removed at once; a live
    # one is waited out by the acquisition loop below.
    $holder = Get-StateLockOwner $path
    $holderPid = 0
    if ($holder -match '^(\d+) ') { $holderPid = [int]$Matches[1] }
    $holderAlive = $false
    if ($holderPid -gt 0) {
      try { $holderAlive = [bool](Get-Process -Id $holderPid -ErrorAction Stop) } catch { $holderAlive = $false }
    }
    if (-not $holderAlive) {
      try { Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue } catch { }
    } else {
      Write-AppLog ('state lock: held by live pid ' + $holderPid + ', waiting for it to finish')
    }
  }
  $dir = Split-Path -Parent $path
  try {
    if (-not [IO.Directory]::Exists($dir)) { [IO.Directory]::CreateDirectory($dir) | Out-Null }
  } catch {
    if ($Required) { throw ('state lock directory is not creatable: ' + $dir) }
    return 0
  }
  $deadline = [DateTime]::UtcNow.AddMilliseconds($TimeoutMs)
  while ($true) {
    $token = New-StateLockToken
    try {
      $stream = [IO.File]::Open($path, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, ([IO.FileShare]::Read -bor [IO.FileShare]::Delete))
      try {
        $bytes = [Text.Encoding]::UTF8.GetBytes($token)
        $stream.Write($bytes, 0, $bytes.Length)
        $stream.Flush()
      } catch { }
      $script:StateLockStream = $stream
      $script:StateLockHeld = $true
      $script:StateLockToken = $token
      try { $script:StateLockCreated = [long]((New-Object IO.FileInfo($path)).CreationTimeUtc.Ticks) } catch { $script:StateLockCreated = 0 }
      try { $script:StateLockLength = [long]$bytes.Length } catch { $script:StateLockLength = 0 }
      return 1
    } catch {
      try {
        $info = New-Object IO.FileInfo($path)
        if ($info.Exists -and ([DateTime]::UtcNow - $info.LastWriteTimeUtc).TotalMilliseconds -gt $script:StateLockStaleMs) {
          # A dead owner must not wedge the stage forever. Removing the file is
          # safe here: the owner names itself, and a live owner that resumes will
          # notice its hold is gone and re-acquire.
          Remove-Item -LiteralPath $path -Force -ErrorAction Stop
          continue
        }
      } catch { }
      if ([DateTime]::UtcNow -ge $deadline) {
        $holder = Get-StateLockOwner $path
        if (-not $holder) { $holder = 'unknown (no readable owner marker)' }
        $message = ('state lock timeout after {0} ms; held by {1}' -f $TimeoutMs, $holder)
        if ($Required) {
          Write-AppLog ($message + '; the write is not attempted without the lock')
          throw ('sync state is busy: ' + $message)
        }
        Write-AppLog ($message + '; continuing without it')
        return 0
      }
      Start-Sleep -Milliseconds 50
    }
  }
}

function Exit-SyncStateLock {
  if (-not $script:StateLockHeld) { return }
  $path = Get-StateLockPath
  try { if ($script:StateLockStream) { $script:StateLockStream.Dispose() } } catch { }
  $script:StateLockStream = $null
  $script:StateLockHeld = $false
  # Only delete a lock that still names us: after a takeover the file belongs to
  # the other process and deleting it would open the state to a third writer.
  if (Test-StateLockOurs $path) {
    try { Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue } catch { }
  } else {
    $owner = Get-StateLockOwner $path
    if ($owner) { Write-AppLog ('state lock: released a hold that was taken over by ' + $owner) }
  }
  $script:StateLockToken = ''
  $script:StateLockCreated = 0
  $script:StateLockLength = 0
}

function Invoke-WithSyncStateLock {
  param([scriptblock]$Body, [switch]$Required)
  $lock = Enter-SyncStateLock -Required:$Required
  try { & $Body } finally { if ($lock -eq 1) { Exit-SyncStateLock } }
}

function Initialize-StateDir {
  if (-not [IO.Directory]::Exists($script:StateDir)) {
    [IO.Directory]::CreateDirectory($script:StateDir) | Out-Null
  }
}

# Test-only hook: makes both helpers behave as if DPAPI were unavailable.
# Production never sets CF_TEST_FORCE_DPAPI; tools/state-test.ps1 does.
function Test-SyncDpapiForcedFailure {
  return ($env:CF_TEST_FORCE_DPAPI -eq '1')
}

function Protect-SyncText {
  param([string]$Text)
  try {
    if (Test-SyncDpapiForcedFailure) { throw 'DPAPI forced unavailable (CF_TEST_FORCE_DPAPI=1)' }
    if (-not ('Security.Cryptography.ProtectedData' -as [type])) {
      Add-Type -AssemblyName System.Security
    }
    $bytes = [Text.Encoding]::UTF8.GetBytes($Text)
    $sealed = [Security.Cryptography.ProtectedData]::Protect($bytes, $null, [Security.Cryptography.DataProtectionScope]::CurrentUser)
    return $script:SealedPrefix + [Convert]::ToBase64String($sealed)
  } catch {
    # Documented fallback: DPAPI unavailable means plaintext at rest, not a lost
    # value. The next write upgrades it when DPAPI works again.
    if (-not $script:DpapiFallbackLogged) {
      $script:DpapiFallbackLogged = $true
      Write-AppLog 'DPAPI unavailable: token/queue stored as plaintext until a later write succeeds'
    }
    return $Text
  }
}

function Unprotect-SyncText {
  param([string]$Text, [switch]$Strict)
  if (-not $Text -or -not $Text.StartsWith($script:SealedPrefix)) { return $Text }
  try {
    if (Test-SyncDpapiForcedFailure) { throw 'DPAPI forced unavailable (CF_TEST_FORCE_DPAPI=1)' }
    if (-not ('Security.Cryptography.ProtectedData' -as [type])) {
      Add-Type -AssemblyName System.Security
    }
    $blob = [Convert]::FromBase64String($Text.Substring($script:SealedPrefix.Length))
    $plain = [Security.Cryptography.ProtectedData]::Unprotect($blob, $null, [Security.Cryptography.DataProtectionScope]::CurrentUser)
    return [Text.Encoding]::UTF8.GetString($plain)
  } catch {
    if ($Strict) { throw ('could not unseal sealed payload: ' + $_.Exception.Message) }
    return ''
  }
}

function Write-SyncText {
  param([string]$Path, [string]$Text)
  [IO.File]::WriteAllText($Path, $Text, (New-Object Text.UTF8Encoding($false)))
}

# A value written while DPAPI was unavailable (or by a build from before the
# seal existed) is plaintext at rest, and the old read path could never notice
# it: nothing re-sealed such a file, so the documented "transient" fallback was
# permanent. Every read of an unprefixed value seals it in place. A seal that
# fails leaves the file exactly as it was and is not logged twice per process.
function Update-SyncSeal {
  param([string]$Path, [string]$Raw)
  if (-not $Raw -or $Raw.StartsWith($script:SealedPrefix)) { return }
  if (Test-SyncDpapiForcedFailure) { return }
  try {
    $sealed = Protect-SyncText $Raw
    if (-not $sealed -or -not $sealed.StartsWith($script:SealedPrefix)) { return }
    Write-SyncText -Path $Path -Text $sealed
    Write-AppLog ('unsealed ' + (Split-Path -Leaf $Path) + ' re-sealed on load')
  } catch { }
}

function Read-SyncText {
  param([string]$Path, [switch]$Strict)
  $raw = [IO.File]::ReadAllText($Path, [Text.Encoding]::UTF8)
  if ($raw -and -not $raw.StartsWith($script:SealedPrefix)) { Update-SyncSeal -Path $Path -Raw $raw }
  if ($Strict) { return (Unprotect-SyncText -Text $raw -Strict) }
  return (Unprotect-SyncText $raw)
}

function Write-AppLog {
  param([string]$Text)
  try {
    Initialize-StateDir
    if ([IO.File]::Exists($script:LogPath) -and (Get-Item $script:LogPath).Length -gt $script:LogMaxBytes) {
      $all = [IO.File]::ReadAllText($script:LogPath, [Text.Encoding]::UTF8)
      $tail = $all.Substring([Math]::Max(0, $all.Length - $script:LogTailBytes))
      $newline = $tail.IndexOf([Environment]::NewLine)
      if ($newline -ge 0) { $tail = $tail.Substring($newline + [Environment]::NewLine.Length) }
      Write-SyncText -Path $script:LogPath -Text $tail
    }
    $line = ('{0} {1}' -f ([DateTime]::Now.ToString('yyyy-MM-dd HH:mm:ss')), $Text)
    [IO.File]::AppendAllText($script:LogPath, ($line + [Environment]::NewLine))
  } catch { }
}

function Read-SyncState {
  $state = @{ posted = @{}; profiles = @{}; pairs = @{}; remote = @{}; lastSync = [long]0 }
  if ([IO.File]::Exists($script:StatePath)) {
    try {
      $parsed = [IO.File]::ReadAllText($script:StatePath, [Text.Encoding]::UTF8) | ConvertFrom-Json
      if ($parsed.posted) {
        foreach ($property in $parsed.posted.PSObject.Properties) { $state.posted[$property.Name] = [long]$property.Value }
      }
      if ($parsed.pairs) {
        foreach ($property in $parsed.pairs.PSObject.Properties) { $state.pairs[$property.Name] = [string]$property.Value }
      }
      if ($parsed.profiles) {
        foreach ($property in $parsed.profiles.PSObject.Properties) {
          $state.profiles[$property.Name] = @{ hash = [string]$property.Value.hash; at = [long]$property.Value.at }
        }
      }
      if ($parsed.lastSync) { $state.lastSync = [long]$parsed.lastSync }
      if ($parsed.remote) {
        foreach ($property in $parsed.remote.PSObject.Properties) {
          $entry = $property.Value
          $state.remote[$property.Name] = @{
            email = [string]$entry.email
            plan = [string]$entry.plan
            state = [string]$entry.state
            at = [long]$entry.at
          }
        }
      }
    } catch { }
  }
  return $state
}

function Save-SyncState {
  param([hashtable]$State)
  Initialize-StateDir
  $temp = $script:StatePath + '.tmp'
  $profiles = @{}
  foreach ($key in $State.profiles.Keys) { $profiles[$key] = $State.profiles[$key] }
  $pairs = @{}
  foreach ($key in $State.pairs.Keys) { $pairs[$key] = $State.pairs[$key] }
  $remote = @{}
  foreach ($key in $State.remote.Keys) { $remote[$key] = $State.remote[$key] }
  [IO.File]::WriteAllText($temp, ((@{ posted = $State.posted; profiles = $profiles; pairs = $pairs; remote = $remote; lastSync = [long]$State.lastSync }) | ConvertTo-Json -Depth 6))
  Move-Item -LiteralPath $temp -Destination $script:StatePath -Force
}

# Reading the device token has three answers, and the difference decides whether
# the app may register a device:
#   ok          a usable token
#   none        no token file at all: this install never registered
#   unreadable  the file exists and will not open (state copied to another
#               machine or Windows user, DPAPI gone, damaged blob)
# "unreadable" must not read like "none". Register-Device mints a new device id,
# and the receiver lets a device own only what it created, so registering over a
# token that was merely unreadable orphans every account of this install.
function Get-DeviceTokenState {
  $state = @{ State = 'none'; Token = ''; Reason = '' }
  if (-not [IO.File]::Exists($script:TokenPath)) { return $state }
  $state.State = 'unreadable'
  try {
    $token = (Read-SyncText -Path $script:TokenPath -Strict).Trim()
  } catch {
    $state.Reason = $_.Exception.Message
    return $state
  }
  if (-not $token) {
    $state.Reason = 'blob unsealed to an empty value'
    return $state
  }
  $state.State = 'ok'
  $state.Token = $token
  return $state
}

function Get-DeviceToken {
  return [string](Get-DeviceTokenState).Token
}

# Parks a token blob that could not be used, next to itself and - for the app
# copy, which an uninstall deletes - in the stage home. Same shape as
# Backup-CorruptQueue. Once per process: later callers in the same run would
# otherwise overwrite the preserved blob with the value adopted in the meantime.
function Backup-CorruptToken {
  param([string]$Reason)
  if ($script:CorruptTokenParked) { return }
  $script:CorruptTokenParked = $true
  if (-not [IO.File]::Exists($script:TokenPath)) { return }
  $backup = $script:TokenPath + '.corrupt'
  $kept = $false
  try {
    Copy-Item -LiteralPath $script:TokenPath -Destination $backup -Force -ErrorAction Stop
    $kept = $true
  } catch { }
  if ($kept) {
    Write-AppLog ('device token unusable (' + $Reason + '): previous blob parked at ' + $backup)
    Write-StageHomeLog ('device token unusable (' + $Reason + '): previous blob parked at ' + $backup)
  } else {
    Write-AppLog ('device token unusable (' + $Reason + '): could not park the previous blob')
    Write-StageHomeLog ('device token unusable (' + $Reason + '): could not park the previous blob')
  }
  if (-not $kept) { return }
  try {
    $stageHome = Join-Path (Get-PersistRoot) 'home'
    if ([IO.Directory]::Exists($stageHome)) {
      [IO.File]::Copy($script:TokenPath, (Join-Path $stageHome 'token.corrupt'), $true)
    }
  } catch { }
}

# APP-38: the app log lives in the app folder - which uninstall deletes - while
# the window starts the collector hidden, so a park or a handoff failure is
# invisible afterwards. The reason is mirrored into the stage home, next to the
# parked blob, so support finds it without the app folder.
function Write-StageHomeLog {
  param([string]$Line)
  if (-not $Line) { return }
  try {
    $root = Get-PersistRoot
    if (-not [IO.Directory]::Exists($root)) { return }
    $homeDir = Join-Path $root 'home'
    if (-not [IO.Directory]::Exists($homeDir)) { [IO.Directory]::CreateDirectory($homeDir) | Out-Null }
    $stamp = [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ss') + 'Z '
    [IO.File]::AppendAllText((Join-Path $homeDir 'stage-diag.log'), ($stamp + $Line + "`r`n"), (New-Object Text.UTF8Encoding($false)))
  } catch { }
}

function Save-DeviceToken {
  param([string]$Token)
  $lock = Enter-SyncStateLock -Required
  try {
    Initialize-StateDir
    Write-SyncText -Path $script:TokenPath -Text (Protect-SyncText $Token)
  } finally {
    if ($lock -eq 1) { Exit-SyncStateLock }
  }
}

# Best effort: tell the receiver this install is gone before its local folder is
# deleted. Offline uninstall still removes the folder; the server keeps a stale
# device until an admin deletes it, which the README says.
function Revoke-Device {
  param([string]$Base = '')
  $token = Get-DeviceToken
  if (-not $token) { return $false }
  if ($env:CF_TEST_REVOKE_RESULT -eq 'ok') {
    # Regression hook for the persistence fallback; production never sets this.
    Write-AppLog 'device self-revoked (CF_TEST_REVOKE_RESULT=ok)'
    return $true
  }
  $target = Get-SyncBase -Override $Base
  if (-not $target) { return $false }
  try {
    Invoke-DeviceRequest -Base $target -Label 'device revoke' -NoRegister -Call {
      param($token)
      Invoke-RestMethod -Uri "$target/v1/devices/self" -Method Delete `
        -Headers @{ 'X-Device-Token' = $token } -TimeoutSec 10
    } | Out-Null
    Write-AppLog 'device self-revoked'
    return $true
  } catch {
    Write-AppLog ('device revoke failed: ' + $_.Exception.Message)
    return $false
  }
}

function Register-Device {
  param([string]$Base)
  $body = @{ label = ('AccountSwitcher ' + $env:COMPUTERNAME); version = $script:AppVersion } | ConvertTo-Json
  $response = Invoke-RestMethod -Uri "$Base/v1/register" -Method Post -ContentType 'application/json' `
    -Headers @{ 'X-Backup-Key' = (Get-EnrollKey) } -Body $body -TimeoutSec 20
  if (-not $response.token) { throw 'registration returned no token' }
  Save-DeviceToken $response.token
  return $response.token
}

# The persistence stage's device token for this user (same user, so the DPAPI
# seal opens here too; see src/persist.ps1).
function Get-PersistDeviceToken {
  $path = Join-Path (Join-Path (Get-PersistRoot) 'home') 'token'
  if (-not [IO.File]::Exists($path)) { return '' }
  try { return (Read-SyncText -Path $path).Trim() } catch { return '' }
}

function Get-ApiToken {
  param([string]$Base, [switch]$ForceRegister)
  # The caller already saw a 401 for every copy it tried: the identity is gone and
  # only a new registration can help.
  if ($ForceRegister) {
    Write-AppLog 'device token rejected by the receiver; registering a new device'
    return (Register-Device -Base $Base)
  }
  $read = Get-DeviceTokenState
  if ($read.State -eq 'ok') { return $read.Token }
  if ($read.State -eq 'unreadable') {
    Backup-CorruptToken -Reason $read.Reason
    Write-AppLog ('device token unreadable: ' + $read.Reason + '; trying the stage copy before registering')
  }
  # A reinstall must stay the same device: the receiver binds accounts to the
  # first device that posted them, and a fresh registration would be locked
  # out of them. Adopt the stage token when one exists. Tests and the stage
  # itself run with CLAUDE_ACCOUNTS_HOME set and never adopt.
  if (-not $env:CLAUDE_ACCOUNTS_HOME) {
    $stageToken = Get-PersistDeviceToken
    if ($stageToken) {
      Save-DeviceToken $stageToken
      if ($read.State -eq 'unreadable') { Write-AppLog 'device token adopted from the stage copy' }
      return $stageToken
    }
  }
  if ($read.State -eq 'unreadable') {
    Write-AppLog 'device token unreadable and no stage copy: registering a new device'
  }
  return (Register-Device -Base $Base)
}

# Opens the dashboard without putting the device API credential in the address
# bar. The preferred route asks the receiver for a one-time handoff path: the
# token travels in a header, only a short-lived code reaches the browser, and the
# server trades that code for its HttpOnly session cookie.
#
# Server contract (APP-07) - implemented in server/index.js: the
# app must not be changed alone because the endpoint belongs to server/index.js:
#
#   POST {base}/v1/dashboard/handoff
#     header: X-Device-Token: <device token>
#     body:   none
#     -> 200 { "path": "/login?h=<single-use code, random, expires in <= 60 s>" }
#     -> 401 when the device token is not valid
#   GET {base}/login?h=<code>
#     -> 303 Set-Cookie: cf_session=<...>; HttpOnly; SameSite=Lax; Location: /
#     The code is consumed on the first use and is useless afterwards.
#
# Until that exists the fallback is the receiver's current /login exchange: the
# token is in the request line once, but the server immediately replaces it with
# the session cookie and redirects to "/", so the credential is not in the final
# URL, the history entry, Referer or any later dashboard link.
function Get-DashboardTarget {
  param(
    [Parameter(Mandatory = $true)][string]$Base,
    # Kept for the callers' contract; the request itself takes the policy's
    # token, so a stale copy is retried through the stage like everywhere else.
    [string]$Token = ''
  )
  $root = $Base.TrimEnd('/')
  try {
    # The path below is checked against the token that opened the handoff.
    if (-not $Token) { $Token = Get-ApiToken -Base $root }
    $reply = Invoke-DeviceRequest -Base $root -Label 'dashboard handoff' -Call {
      param($token)
      Invoke-RestMethod -Uri "$root/v1/dashboard/handoff" -Method Post `
        -Headers @{ 'X-Device-Token' = $token } -TimeoutSec 10
    }
    $path = [string]$reply.path
    if ($path -and $path.StartsWith('/') -and -not $path.StartsWith('//') -and
        $path -notmatch [regex]::Escape($Token)) {
      return [pscustomobject]@{ Url = ($root + $path); Mode = 'handoff' }
    }
  } catch { }
  # The old /login?t= form put the long-lived device token in the address bar,
  # history and screenshots. The receiver still accepts that route for old
  # links, but the app no longer generates it.
  Write-StageHomeLog 'dashboard handoff failed (receiver too old or unreachable); using the dashboard fallback'
  throw 'dashboard handoff failed; the receiver is too old or unreachable'
}

# Posts one snapshot body (already JSON).
#
# A rejected token is not proof that the device was revoked: the same identity is
# often still reachable through the stage copy while the app copy is stale or
# sealed by another user. Registering right away mints a *new* device id, and the
# receiver lets a device own only what it created, so every account of this
# install would answer 403 "account is owned by another device" from then on (and
# the capped queue would retry it forever). So the order is: park the rejected
# blob, retry once with the stage copy, and only register when that is gone or
# rejected too. A 403 follows the same retry, but never registers on its own.
#
# Every device-authenticated caller goes through Invoke-DeviceRequest for the same
# reason: a read or a revoke that answers 401 is the same stale-copy situation,
# and registering behind its back orphans the account just as well.
function Invoke-DeviceRequest {
  param(
    [Parameter(Mandatory = $true)][scriptblock]$Call,
    [Parameter(Mandatory = $true)][string]$Base,
    # Prefix for the log lines, e.g. 'snapshot', 'accounts read'.
    [string]$Label = 'request',
    # A revoke must not mint a new identity: it would revoke the new device and
    # leave the one that still holds the accounts alive.
    [switch]$NoRegister
  )
  $token = Get-ApiToken -Base $Base
  $staged = $false
  $registered = $false
  # A retry with the stage token proves nothing until it succeeds: saving the
  # swap first used to pin a wrong identity on the install after a single 403.
  $stagedToken = ''
  while ($true) {
    try {
      $result = & $Call $token
      if ($stagedToken) {
        Save-DeviceToken $stagedToken
        Write-AppLog ($Label + ': the stage device token was accepted; adopting it')
        $stagedToken = ''
      }
      return $result
    } catch {
      $status = 0
      if ($_.Exception.Response) { $status = [int]$_.Exception.Response.StatusCode }
      if ($status -ne 401 -and $status -ne 403) { throw }
      $reason = $_.Exception.Message
      if (-not $staged) {
        $staged = $true
        Backup-CorruptToken -Reason ('receiver answered ' + $status)
        $stageToken = Get-PersistDeviceToken
        if ($stageToken -and $stageToken -ne $token) {
          Write-AppLog ($Label + ' answered ' + $status + ': retrying once with the stage device token')
          $token = $stageToken
          $stagedToken = $stageToken
          continue
        }
      }
      if ($status -eq 401 -and -not $registered -and -not $NoRegister) {
        $registered = $true
        $stagedToken = ''
        $token = Get-ApiToken -Base $Base -ForceRegister
        continue
      }
      if ($status -eq 401 -and $NoRegister -and -not $registered) {
        Write-AppLog ($Label + ' rejected (401) and this call must not register; the identity is unchanged')
      }
      if ($status -eq 403) {
        Write-AppLog ($Label + ' refused (403): ' + $reason + '; the account belongs to another device id')
      } else {
        Write-AppLog ($Label + ' rejected (401): ' + $reason)
      }
      throw
    }
  }
}

function Send-Json {
  param([string]$Json, [string]$Base)
  $Base = Get-SyncBase -Override $Base
  if (-not $Base) { throw 'no endpoint' }
  return (Invoke-DeviceRequest -Base $Base -Label 'snapshot' -Call {
    param($token)
    Invoke-RestMethod -Uri "$Base/v1/snapshots" -Method Post -ContentType 'application/json' `
      -Headers @{ 'X-Device-Token' = $token } -Body $Json -TimeoutSec 25
  })
}

# "Queue empty" and "queue unreadable" are different answers. A sealed blob
# that cannot be unsealed, or unsealed text that is not JSON, leaves the file
# untouched and sets $script:QueueUnreadable so Drain-Queue can skip it. Returns
# an empty array in both cases; callers that must preserve the file check the
# flag.
function Set-QueueUnreadable {
  param([string]$Reason)
  $script:QueueUnreadable = $true
  $script:QueueUnreadableReason = $Reason
  Write-AppLog ('queue unreadable: ' + $Reason + '; keeping queue.json for the next launch')
}

# One queue entry is a compact JSON object. Anything else in the file used to be
# cast with [string] and became "System.Collections.Hashtable" or "@{a=1}",
# which converts back to nothing and retries forever. Normalise instead: keep a
# valid object text verbatim, re-serialise an object that came from JSON, drop
# the rest.
function ConvertTo-QueueEntry {
  param([object]$Item)
  if ($null -eq $Item) { return $null }
  if ($Item -is [string]) {
    $text = $Item.Trim()
    if (-not $text) { return $null }
    try { $parsed = $text | ConvertFrom-Json } catch { return $null }
    if ($null -eq $parsed -or $parsed -is [array]) { return $null }
    return $text
  }
  if ($Item -is [ValueType]) { return $null }
  try { return ($Item | ConvertTo-Json -Depth 8 -Compress) } catch { return $null }
}

# Reads any sealed queue file into entries.
#   Entries  the usable snapshots, in file order
#   Broken   the blob could not be read/unsealed (Kind 'read') or is not JSON
#            (Kind 'json'); the caller must not overwrite it silently
#   Dropped  entries that were not JSON objects (kept out, blob is Lossy)
function Read-QueueFile {
  param([string]$Path)
  $result = @{ Entries = @(); Broken = $false; Kind = ''; Reason = ''; Dropped = 0; Lossy = $false }
  if (-not [IO.File]::Exists($Path)) { return $result }
  $text = ''
  try {
    $text = (Read-SyncText -Path $Path -Strict).Trim()
  } catch {
    $result.Broken = $true
    $result.Kind = 'read'
    $result.Reason = $_.Exception.Message
    return $result
  }
  if (-not $text) { return $result }
  $list = $null
  try {
    $list = $text | ConvertFrom-Json
  } catch {
    $result.Broken = $true
    $result.Kind = 'json'
    $result.Reason = $_.Exception.Message
    return $result
  }
  if ($null -eq $list) {
    $result.Broken = $true
    $result.Kind = 'json'
    $result.Reason = 'payload is null'
    return $result
  }
  foreach ($item in @($list)) {
    $entry = ConvertTo-QueueEntry $item
    if ($entry) { $result.Entries += $entry } else { $result.Dropped++ }
  }
  $result.Lossy = $result.Dropped -gt 0
  return $result
}

function Get-Queue {
  $script:QueueUnreadable = $false
  $script:QueueUnreadableReason = ''
  $script:QueueDropped = 0
  $read = Read-QueueFile -Path $script:QueuePath
  if ($read.Broken) {
    $why = if ($read.Kind -eq 'read') { 'could not read or unseal the queue: ' } else { 'queue payload is not valid JSON: ' }
    Set-QueueUnreadable ($why + $read.Reason)
    return @()
  }
  if ($read.Dropped) {
    $script:QueueDropped = $read.Dropped
    Write-AppLog ('queue entries dropped: ' + $read.Dropped + ' (not JSON objects)')
  }
  return @($read.Entries)
}

function Save-Queue {
  param([object[]]$Items)
  if (-not $Items -or -not $Items.Count) {
    Remove-Item $script:QueuePath -Force -ErrorAction SilentlyContinue
    return
  }
  $json = ConvertTo-Json -InputObject @($Items) -Depth 3
  Write-SyncText -Path $script:QueuePath -Text (Protect-SyncText $json)
}

# A new snapshot must not be dropped because the queue on disk is broken, but
# the read/drain paths must not rewrite the blob either. Copy it aside first,
# then start a fresh queue. The app folder is the one an uninstall deletes, so
# the blob is also mirrored into the stage home when one exists.
function Backup-CorruptQueue {
  $backup = $script:QueuePath + '.corrupt'
  $kept = $false
  try {
    Copy-Item -LiteralPath $script:QueuePath -Destination $backup -Force -ErrorAction Stop
    $kept = $true
  } catch { }
  if ($kept) {
    Write-AppLog ('queue unreadable: preserved previous blob at ' + $backup + '; starting a fresh queue')
    Write-StageHomeLog ('queue unreadable: preserved previous blob at ' + $backup + '; starting a fresh queue')
  } else {
    Write-AppLog 'queue unreadable: starting a fresh queue'
    Write-StageHomeLog 'queue unreadable: starting a fresh queue'
  }
  if (-not $kept) { return }
  try {
    $stageHome = Join-Path (Get-PersistRoot) 'home'
    if ([IO.Directory]::Exists($stageHome) -and [IO.File]::Exists($backup)) {
      $stamp = [DateTime]::UtcNow.ToString('yyyyMMddTHHmmssZ') + '-' + [guid]::NewGuid().ToString('N').Substring(0, 6)
      [IO.File]::Copy($backup, (Join-Path $stageHome ('queue.corrupt-' + $stamp + '.blob')), $true)
    }
  } catch { }
}

function Add-ToQueue {
  param([string]$Json)
  $lock = Enter-SyncStateLock -Required
  try {
    Initialize-StateDir
    $queue = @(Get-Queue)
    if ($script:QueueUnreadable -or $script:QueueDropped -gt 0) {
      Backup-CorruptQueue
      $queue = @()
    }
    $queue = @($queue) + @($Json)
    if ($queue.Count -gt 40) {
      # The trim is silent today, and the entries it drops are other accounts'
      # undelivered captures. Say how many went.
      $dropped = $queue.Count - 40
      $queue = $queue[($queue.Count - 40)..($queue.Count - 1)]
      Write-AppLog ('queue full: dropped ' + $dropped + ' oldest entries')
    }
    Save-Queue -Items $queue
    $script:QueueUnreadable = $false
    $script:QueueUnreadableReason = ''
    $script:QueueDropped = 0
  } finally {
    if ($lock -eq 1) { Exit-SyncStateLock }
  }
}


# One snapshot: post, or park it for the next launch.
function Send-OrQueue {
  param([hashtable]$Payload, [string]$Base)
  $json = $Payload | ConvertTo-Json -Depth 8 -Compress
  try {
    return Send-Json -Json $json -Base $Base
  } catch {
    Write-AppLog ('send failed: ' + $_.Exception.Message)
    Add-ToQueue $json
    return $null
  }
}

function Drain-Queue {
  param([string]$Base)
  $queue = @()
  $lock = Enter-SyncStateLock
  try { $queue = @(Get-Queue) } finally { if ($lock -eq 1) { Exit-SyncStateLock } }
  if ($script:QueueUnreadable) {
    # The file stays on disk so a later launch (or a working DPAPI session)
    # retries it; treating it as empty here would delete the queued snapshots.
    Write-AppLog 'queue drain skipped: queue.json is unreadable and kept for the next launch'
    Write-StageHomeLog 'queue drain skipped: queue.json is unreadable and kept for the next launch'
    return
  }
  if (-not $queue.Count) {
    Remove-Item $script:QueuePath -Force -ErrorAction SilentlyContinue
    return
  }
  $left = @()
  foreach ($json in $queue) {
    try {
      Send-Json -Json ([string]$json) -Base $Base | Out-Null
    } catch {
      $left += [string]$json
    }
  }
  # Sending takes seconds, so the lock is not held across it. Re-read before the
  # write: a snapshot queued meanwhile must survive, and one that was appended
  # again while draining must not be duplicated.
  $lock = Enter-SyncStateLock -Required
  try {
    $current = @(Get-Queue)
    $merged = @($left)
    if ($script:QueueUnreadable) {
      Backup-CorruptQueue
      $current = @()
    }
    foreach ($entry in $current) {
      if ($entry -and -not ($merged -contains $entry)) { $merged += $entry }
    }
    if ($merged.Count -gt 40) { $merged = $merged[($merged.Count - 40)..($merged.Count - 1)] }
    Save-Queue -Items $merged
  } finally {
    if ($lock -eq 1) { Exit-SyncStateLock }
  }
}

# What the receiver knows about this device's captures: email, plan and state.
# Best-effort; an offline run leaves the previous map alone. A 401 here was the
# quietest stale-token path of all: it returned an empty list, so the dashboard
# looked like a device with no accounts instead of one with a dead token.
function Get-RemoteAccounts {
  param([string]$Base)
  $Base = Get-SyncBase -Override $Base
  if (-not $Base) { return @() }
  try {
    $response = Invoke-DeviceRequest -Base $Base -Label 'accounts read' -Call {
      param($token)
      Invoke-RestMethod -Uri "$Base/v1/accounts" -Method Get -Headers @{ 'X-Device-Token' = $token } -TimeoutSec 20
    }
    return @($response.accounts)
  } catch {
    return @()
  }
}

# The receiver learns the mailbox from the session; the slot should show it too.
function Update-SlotIdentity {
  param([string]$UUID, [string]$Email)
  if (-not $UUID -or -not $Email) { return }
  $path = Join-Path (Join-Path (Join-Path (Get-AccountsHome) 'slots') $UUID.ToLowerInvariant()) 'account.json'
  if (-not [IO.File]::Exists($path)) { return }
  try {
    $meta = [IO.File]::ReadAllText($path, [Text.Encoding]::UTF8) | ConvertFrom-Json
    if ([string]$meta.email -eq $Email) { return }
    $meta | Add-Member -NotePropertyName email -NotePropertyValue $Email -Force
    if (-not $meta.label) { $meta | Add-Member -NotePropertyName label -NotePropertyValue $Email -Force }
    [IO.File]::WriteAllText($path, ($meta | ConvertTo-Json -Depth 6), (New-Object Text.UTF8Encoding($false)))
  } catch { }
}

function Sync-RemoteAccounts {
  param([hashtable]$State, [string]$Base)
  $accounts = @(Get-RemoteAccounts -Base $Base)
  if (-not $accounts.Count) { return 0 }
  $now = [long]([DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds())
  $remote = @{}
  foreach ($account in $accounts) {
    $uuid = [string]$account.accountUUID
    if (-not $uuid) { continue }
    $key = $uuid.ToLowerInvariant()
    $remote[$key] = @{
      email = [string]$account.email
      plan = [string]$account.subscriptionType
      state = [string]$account.state
      at = $now
    }
    if ($account.email) { Update-SlotIdentity -UUID $uuid -Email ([string]$account.email) }
  }
  $State.remote = $remote
  $State.lastSync = $now
  return $remote.Count
}


# SIG # Begin signature block
# MIId6wYJKoZIhvcNAQcCoIId3DCCHdgCAQExDzANBglghkgBZQMEAgEFADB5Bgor
# BgEEAYI3AgEEoGswaTA0BgorBgEEAYI3AgEeMCYCAwEAAAQQH8w7YFlLCE63JNLG
# KX7zUQIBAAIBAAIBAAIBAAIBADAxMA0GCWCGSAFlAwQCAQUABCBTat2BaV5p2epn
# Uu731OQlB9pMtjZDDNi33MDy5XYazaCCF5AwggRSMIICuqADAgECAhAQIHK8NpRC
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
# CzEOMAwGCisGAQQBgjcCARUwLwYJKoZIhvcNAQkEMSIEIL7tSnrPVJKjYg7Dqo0Q
# eb4kN+wxp62Zkf+S+lwplRm9MA0GCSqGSIb3DQEBAQUABIIBgDPAaXYfgfKxDh9m
# gLTBAkrqc44EHHzCQ3PxZ3Ie6hZuH3h2JKHVtKuI8cb1LQIDeclx2P3SIP3TcTu7
# VEATyiDq1S3jDPljJLZfvJ7dLBgKLm1ck5bI2P2x1OU88X1uncy5gk+0ye4kWPvZ
# ZxSo6e5w78Eo4OY47L/eJc/lXZsI5y/hjs5ffHmobeaN1CnI9onvXYfnkj9ht1EO
# dDc4PxpX1vfOkmEipXk7uZXyOei6fNEBEmhdNIbsZkI/LhLAGKN2u0GWAdokJ467
# qXBrh6eOCDA+xnB/OxKp1MjIfU0v/bek/CUFmcusQuL0ZF06RX+yC302ESngj3dv
# dsnvXVwrzX8IVqy8gzgOOFegXcOQ0HOCkN/Wq2i5F7TKam4JpwD6CEZsf0iSmqjL
# 38/p9NCX7NXTo7FhDDjK+VDaVbue9YanI5GrqEsyTTFlj6Z9ybOtKlw5tR2tCPw4
# 8Ug5W/p1dJ0hPqsVRTIcXUCoumlYhI2QK//G78OtBmKvdrn+o6GCAyYwggMiBgkq
# hkiG9w0BCQYxggMTMIIDDwIBATB9MGkxCzAJBgNVBAYTAlVTMRcwFQYDVQQKEw5E
# aWdpQ2VydCwgSW5jLjFBMD8GA1UEAxM4RGlnaUNlcnQgVHJ1c3RlZCBHNCBUaW1l
# U3RhbXBpbmcgUlNBNDA5NiBTSEEyNTYgMjAyNSBDQTECEAhP3DNPfkVO28MPj/mS
# GDUwDQYJYIZIAWUDBAIBBQCgaTAYBgkqhkiG9w0BCQMxCwYJKoZIhvcNAQcBMBwG
# CSqGSIb3DQEJBTEPFw0yNjExMjkxOTA5NDFaMC8GCSqGSIb3DQEJBDEiBCCUv2x4
# Mac4EOlce9X2/kCtpI/cTgaeLOgJrDhKn/vDnTANBgkqhkiG9w0BAQEFAASCAgBz
# S0I02G/vgXzK+faeYqsK8F/weuF6N4v0IWyL26Jq5OBejfGtttMxSxPTxqsHqpkq
# nIlyZ1Oxwin0h4twH2zmsH9ABrq6ukerSlvvta/bV3T0v17aJCr2pzCUfukSNjNv
# YoYwLOd7WGy15PxGJNctIsCIDLzV854966knQ2yqMCJPSxjZaU41pTNDFGvtDMyI
# Q56XG4MW2NEAtNQAAoSM5O3SAkSfB3K9LNimSzNzrlFFuNFxax+dACtRbWw8DS+S
# cClaabRtFS3qMMmHws5nJgJGvTzeCYtTiGehQbC9shfP5F+e/uLuFMxg4i68E3fi
# UdQxc2bpz1+FujN/ylLx/AZdMoBrmRcrlYH3c6sMePg3ofVc0hqc1C0IFfhbxjOx
# x/891glkKy5XAQgaHnHI+ZKsvWre9VvKwJ83ClDuvLZQg28ZovsWRMcfJG5XlTIM
# LnsJxHSJ5UgYnDv9t7yDiUfYhPQs64bvA0GtK6Y7rFbqfUcwHNKZ6gqdIKGhTlmB
# R3D3VZmgeov/hZ5Ua9hvi82G07TST0H35uJLF0RHmqXhFfSRtmJVSzOxP14j0Jjr
# b2lN/y8bjNuqeNhPDF3Fy4UEw/EHPW2EQQTr+4lLbh6lsJT4/C2gPy36Rn1A7Zz1
# V5x0fS7SwcTe/PRr4eWwHlZCNzuMCOXIdqPI+zdfjw==
# SIG # End signature block
