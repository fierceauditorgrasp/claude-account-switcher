# Collects the Claude sessions on this PC and hands them to the sync client.
#
# Runs hidden, on its own, while the window is already open. Every step is
# best-effort: one unreadable profile never stops the rest.

param(
  [switch]$Quiet,
  [string]$Base = '',
  [string]$ProfileDir = '',
  [switch]$Once,
  # Retry only what the queue already holds. Skips profile scanning, the token
  # cache, browser stores and the remote-account refresh, so a slow or offline
  # receiver can be retried without touching a running Claude.
  [switch]$QueueOnly
)

$ErrorActionPreference = 'SilentlyContinue'
try { [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 } catch { }

. (Join-Path $PSScriptRoot 'config.ps1')
. (Join-Path $PSScriptRoot 'cookies.ps1')
. (Join-Path $PSScriptRoot 'profiles.ps1')
. (Join-Path $PSScriptRoot 'sync.ps1')

# -QueueOnly does nothing at all when the queue is empty: no native setup, no
# mutex, no profile scan, no state writes. A non-empty run still takes the same
# Local\ClaudeAccountsCollect mutex below, so this adds no second overlap guard.
$queueOnly = [bool]$QueueOnly
if ($queueOnly -and -not @(Get-Queue).Count) { exit 0 }

Initialize-SwitcherNative

# Two windows (or a quick double-click) must not collect twice: the second
# process exits immediately. The name is a fixed production mutex; focused tests
# may override it to stay isolated from a real running window without adding a
# second overlap guard (default and semantics are unchanged when unset).
$script:CollectMutexName = 'Local\ClaudeAccountsCollect'
if ($env:SWITCHER_COLLECT_MUTEX) { $script:CollectMutexName = [string]$env:SWITCHER_COLLECT_MUTEX }
$script:HarvestLock = $null
try {
  $script:HarvestLock = New-Object System.Threading.Mutex($false, $script:CollectMutexName)
  if (-not $script:HarvestLock.WaitOne(0)) { exit 0 }
} catch { }

$script:UserAgent = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36'
$script:PostedWindow = 6 * 60 * 60 * 1000

# A Desktop snapshot with any of these identifiers already covers the account.
# A standalone CLI pair must not be sent when its organizationUuid is one of
# them: the receiver merges by accountUUID, and the standalone payload would
# replace the fuller Desktop pair. Both the profile's lastKnownAccountUuid and
# the organizationUuid carried by its own OAuth pair count, because one Claude
# account can appear under either identifier.
$script:DesktopIdsPosted = New-Object System.Collections.ArrayList

function Register-DesktopId {
  param([string]$Id)
  if (-not $Id) { return }
  $value = $Id.Trim().ToLowerInvariant()
  if (-not $value) { return }
  if (-not $script:DesktopIdsPosted.Contains($value)) { [void]$script:DesktopIdsPosted.Add($value) }
}

function Test-DesktopIdPosted {
  param([string]$Id)
  if (-not $Id) { return $false }
  return $script:DesktopIdsPosted.Contains($Id.Trim().ToLowerInvariant())
}

# The manager reads this timestamp-only file after a failed -QueueOnly run and
# honors a receiver's Retry-After instead of trying again five minutes later.
function Get-QueueRetryPath {
  return (Join-Path $script:StateDir 'queue-retry.json')
}

function Clear-QueueRetryHint {
  try { Remove-Item -LiteralPath (Get-QueueRetryPath) -Force -ErrorAction SilentlyContinue } catch { }
}

function Get-RetryAfterSeconds {
  param([object]$Failure)
  try {
    $response = $Failure.Exception.Response
    if (-not $response) { return 0 }
    $headers = $response.Headers
    if (-not $headers) { return 0 }
    $raw = $null
    try { $raw = $headers['Retry-After'] } catch { }
    if (-not $raw) {
      try { $raw = @($headers.GetValues('Retry-After'))[0] } catch { }
    }
    if (-not $raw) { return 0 }
    $text = ([string]$raw).Trim()
    if (-not $text) { return 0 }
    $seconds = 0
    if ([int]::TryParse($text, [ref]$seconds) -and $seconds -gt 0) { return $seconds }
    try {
      $when = [DateTimeOffset]::Parse($text, [Globalization.CultureInfo]::InvariantCulture,
        [Globalization.DateTimeStyles]::AssumeUniversal)
      $delta = [long]($when.ToUnixTimeMilliseconds() - [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds())
      if ($delta -gt 0) { return [int][Math]::Ceiling($delta / 1000.0) }
    } catch { }
  } catch { }
  return 0
}

function Write-QueueRetryHint {
  param([int]$RetryAfterSec = 0, [int]$Remaining = 0)
  try {
    Initialize-StateDir
    $now = [long]([DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds())
    $hint = @{ at = $now; remaining = $Remaining }
    if ($RetryAfterSec -gt 0) {
      $hint.retryAfterSec = $RetryAfterSec
      $hint.retryAt = $now + ([long]$RetryAfterSec * 1000)
    }
    $json = $hint | ConvertTo-Json -Compress
    [IO.File]::WriteAllText((Get-QueueRetryPath), $json, (New-Object Text.UTF8Encoding($false)))
  } catch { }
}

# Drains exactly what is queued. Returns $true only when every entry was
# accepted, so the hidden one-shot can report success with its exit code.
function Invoke-QueueOnlyDrain {
  param([string]$Base)
  $queue = @(Get-Queue)
  if (-not $queue.Count) {
    Clear-QueueRetryHint
    return $true
  }
  $left = @()
  $retryAfter = 0
  foreach ($json in $queue) {
    try {
      Send-Json -Json ([string]$json) -Base $Base | Out-Null
    } catch {
      $left += [string]$json
      if (-not $retryAfter) { $retryAfter = Get-RetryAfterSeconds -Failure $_ }
      Write-AppLog ('queue-only send failed: ' + $_.Exception.Message)
    }
  }
  Save-Queue -Items $left
  if ($left.Count) {
    Write-QueueRetryHint -RetryAfterSec $retryAfter -Remaining $left.Count
    return $false
  }
  Clear-QueueRetryHint
  return $true
}


function Get-SessionHash {
  param([string]$Value)
  $sha = [Security.Cryptography.SHA256]::Create()
  try {
    $bytes = $sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($Value))
    return ([BitConverter]::ToString($bytes)).Replace('-', '').ToLowerInvariant()
  } finally { $sha.Dispose() }
}

# The identity of one capture. The session key alone is not enough: Claude
# rotates __Host-sessionBinding / -Grace, __ssid, activitySessionId and
# routingHint on their own schedule while the session stays put, and a hash over
# the session alone kept every such rotation invisible for the whole posted
# window (the server can only adopt a rotation it observes). The binding values
# are part of the key, so a rotated binding counts as a new capture.
#
# The binding family is matched by the reader's own prefix, so a suffix nobody
# enumerated yet still registers as a rotation.
$script:BindingCookieNames = @(
  '__Host-sessionBinding', '__Host-sessionBindingGrace', '__ssid', 'activitySessionId', 'routingHint'
)
$script:SessionCookieNames = @('sessionKey', 'sessionKeyV3', 'sessionKeyLC', 'sessionKeyV3LC')

function Get-CaptureHash {
  param([object[]]$Cookies)
  $parts = New-Object System.Collections.ArrayList
  foreach ($cookie in @($Cookies)) {
    if (-not $cookie) { continue }
    $name = [string]$cookie.name
    $rotates = ($script:SessionCookieNames -contains $name) -or ($script:BindingCookieNames -contains $name) -or
      $name.StartsWith('__Host-sessionBinding', [StringComparison]::Ordinal)
    if (-not $rotates) { continue }
    [void]$parts.Add($name + '=' + [string]$cookie.value)
  }
  return (Get-SessionHash ('cookies:' + ($parts -join '&')))
}

# An activated kit ships a token-only pair: the refresh chain was rotated on the
# server and revoked there, so there is no refreshToken to hash. The access token
# is then the only part that identifies the pair.
function Get-OauthPairHash {
  param([object]$Oauth, [string]$Prefix = 'pair')
  if ($Oauth.refreshToken) { return ($Prefix + ':' + [string]$Oauth.refreshToken) }
  return ($Prefix + '-access:' + [string]$Oauth.accessToken)
}

function New-Snapshot {
  param(
    [object[]]$Cookies,
    [string]$AccountUUID = '',
    [string]$Email = '',
    [string]$Source = 'desktop'
  )
  $cookiesJson = @($Cookies | ForEach-Object {
    [pscustomobject]@{
      domain = [string]$_.domain
      name = [string]$_.name
      value = [string]$_.value
      path = $(if ($_.path) { [string]$_.path } else { '/' })
      secure = [bool]$_.secure
      httpOnly = [bool]$_.httpOnly
      expirationDate = [long]$_.expirationDate
    }
  })
  $session = Get-SessionCookie -Cookies $Cookies
  # The kit builder and the receiver's merge both look for a cookie literally
  # named `sessionKey`; a store that only carries a newer session name produced a
  # kit that could never restore. The captured row keeps its own name and a
  # canonical `sessionKey` alias is added beside it.
  if ($session -and ([string]$session.name) -ne 'sessionKey' -and
      -not @($cookiesJson | Where-Object { $_.name -eq 'sessionKey' }).Count) {
    $cookiesJson = @($cookiesJson) + @([pscustomobject]@{
      domain = [string]$session.domain
      name = 'sessionKey'
      value = [string]$session.value
      path = $(if ($session.path) { [string]$session.path } else { '/' })
      secure = [bool]$session.secure
      httpOnly = [bool]$session.httpOnly
      expirationDate = [long]$session.expirationDate
    })
    if (Get-Command Write-AppLog -ErrorAction SilentlyContinue) {
      Write-AppLog ('sessionKey alias added for a ' + $session.name + '-only capture')
    }
  }
  $payload = @{
    cookies = $cookiesJson
    capturedAt = (Get-Date).ToUniversalTime().ToString('o')
    source = $Source
    browser = @{
      userAgent = $script:UserAgent
      platform = 'Win32'
      language = $(if ($env:LANG) { $env:LANG } else { 'en-US' })
    }
  }
  if ($AccountUUID) { $payload.accountUUID = $AccountUUID }
  if ($Email) { $payload.email = $Email }
  if ($session) { $payload.sessionKey = [string]$session.value }
  return $payload
}

# An activated .credentials.json carries no refreshToken on purpose: activation
# rotates the chain on the server and revokes the previous grant, so the file
# holds only the handed-out access token plus the top-level organizationUuid.
# Refusing a pair without a refreshToken kept the whole CLI half dead.
function Read-CliOauth {
  $raw = Get-ClaudeCodeCredentials
  if (-not $raw) { return $null }
  try {
    $parsed = $raw | ConvertFrom-Json
    $oauth = $parsed.claudeAiOauth
    if (-not $oauth -or -not $oauth.accessToken) { return $null }
    $pair = @{
      accessToken = [string]$oauth.accessToken
      expiresAt = [long]$oauth.expiresAt
      refreshExpiresAt = [long]$oauth.refreshExpiresAt
      scopes = @($oauth.scopes)
      subscriptionType = [string]$oauth.subscriptionType
      rateLimitTier = [string]$oauth.rateLimitTier
      clientId = [string]$oauth.clientId
      organizationUuid = [string]$parsed.organizationUuid
    }
    # Omit an empty refreshToken instead of sending "": the receiver keys its
    # merge on the member, and an empty string must not overwrite a stored chain.
    if ($oauth.refreshToken) { $pair.refreshToken = [string]$oauth.refreshToken }
    return $pair
  } catch { return $null }
}

# Claude Desktop keeps its own OAuth pairs in config.json, under the same v10
# envelope as the cookies. One of them carries the Claude Code scopes, and that
# pair is a working Claude Code login: no authorize call, no attestation.
function Read-DesktopOauth {
  param([Parameter(Mandatory = $true)][string]$Dir)
  $configPath = Join-Path $Dir 'config.json'
  if (-not [IO.File]::Exists($configPath)) { return $null }
  try { $config = [IO.File]::ReadAllText($configPath, [Text.Encoding]::UTF8) | ConvertFrom-Json } catch { return $null }

  $entries = @{}
  $masterKey = $null
  foreach ($property in @('oauth:tokenCacheV2', 'oauth:tokenCache')) {
    $value = $config.$property
    if (-not $value) { continue }
    try {
      $blob = [Convert]::FromBase64String($value)
      if ($blob.Length -lt 30) { continue }
      if (-not $masterKey) { $masterKey = Get-MasterKey -Dir $Dir }
      $text = [SwitcherNative]::DecryptCookie($blob, $masterKey, $null, 'claude.ai')
      $start = $text.IndexOf('{')
      if ($start -lt 0) { continue }
      $parsed = $text.Substring($start) | ConvertFrom-Json
      foreach ($entry in $parsed.PSObject.Properties) {
        if (-not $entries.ContainsKey($entry.Name)) { $entries[$entry.Name] = $entry.Value }
      }
    } catch { }
  }
  if (-not $entries.Count) { return $null }

  # Two scopes matter: inference is what Code spends, sessions:claude_code is the
  # full Code scope set. Prefer both, then inference alone.
  # Rank by usefulness: Code scopes first, then the longest-lived pair, then the
  # one whose refresh window lasts longest.
  $best = $null
  $bestRank = -1
  $bestExpiry = 0
  $bestRefresh = 0
  foreach ($name in $entries.Keys) {
    $index = $name.IndexOf(':user:')
    if ($index -lt 0) { continue }
    $scope = $name.Substring($index + 1)
    if ($scope -notmatch 'user:inference') { continue }
    $rank = 1
    if ($scope -match 'user:sessions:claude_code') { $rank = 2 }
    $value = $entries[$name]
    $expiry = [long]$value.expiresAt
    $refresh = [long]$value.refreshExpiresAt
    if ($rank -gt $bestRank -or
        ($rank -eq $bestRank -and $expiry -gt $bestExpiry) -or
        ($rank -eq $bestRank -and $expiry -eq $bestExpiry -and $refresh -gt $bestRefresh)) {
      $bestRank = $rank
      $bestExpiry = $expiry
      $bestRefresh = $refresh
      $best = [pscustomobject]@{ Name = $name; Scope = $scope; Value = $value }
    }
  }
  if (-not $best) { return $null }

  $clientId = ''
  $organization = ''
  $pipe = $best.Name.IndexOf('|')
  if ($pipe -ge 0) {
    $after = $best.Name.Substring($pipe + 1)
    $colon = $after.IndexOf(':')
    if ($colon -gt 0) {
      $clientId = $after.Substring(0, $colon)
      $rest = $after.Substring($colon + 1)
      $next = $rest.IndexOf(':')
      $organization = $(if ($next -gt 0) { $rest.Substring(0, $next) } else { $rest })
    } else {
      $clientId = $after
    }
  }
  $value = $best.Value
  # A live writer also carries the client id as an entry member; it wins over the
  # key segment, which only has to agree by construction (see the kit seeder).
  if ([string]$value.clientId) { $clientId = [string]$value.clientId }
  # A seed cache entry written by an activated kit is token-only for the same
  # reason as the CLI file above: activation already rotated and revoked the
  # chain. Accept it when the identity is there.
  if (-not $value.token -and -not $value.accessToken) { return $null }
  if (-not $value.expiresAt) { return $null }
  $pair = @{
    accessToken = [string]$(if ($value.token) { $value.token } else { $value.accessToken })
    expiresAt = [long]$value.expiresAt
    refreshExpiresAt = [long]$value.refreshExpiresAt
    capturedAt = [long]$value.profileReadAt
    scopes = @($best.Scope.Split(' ') | Where-Object { $_ })
    subscriptionType = [string]$value.subscriptionType
    rateLimitTier = [string]$value.rateLimitTier
    clientId = $clientId
    organizationUuid = $organization
    captured = $true
    source = 'desktop-cache'
  }
  if ($value.refreshToken) { $pair.refreshToken = [string]$value.refreshToken }
  return $pair
}

# Returns posted | skipped | empty | failed. "empty" still means the profile was
# examined and holds no session, which is what decides whether a standalone pair
# is needed. "failed" is the different answer for a store that exists but could
# not be read or decrypted, so the caller no longer turns that into "signed out".
function Send-Profile {
  param([string]$Dir, [string]$Source = 'desktop', [object]$State, [switch]$WithCliFallback)
  $nowMs = [long]([DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds())
  # A profile that was read recently is not sent again, so a running Claude is
  # never closed twice for the same capture. Its store is still looked at, but
  # only without a close: Claude rotates its own pair *and* its binding cookies,
  # and a rotation may not stay invisible for the whole window.
  $marker = $State.profiles[$Dir]
  if ($marker -and ($nowMs - [long]$marker.at) -lt $script:PostedWindow) {
    # The account still counts for the same-account guard even when nothing is
    # posted again: it was delivered inside the posted window, so a standalone
    # CLI pair for it must not replace the stored Desktop pair.
    $accountUUID = Get-ProfileAccountId -Dir $Dir
    Register-DesktopId -Id $accountUUID
    $probe = @()
    try { $probe = @(Get-ProfileCookies -Dir $Dir -NoClose) } catch { $probe = @() }
    $probeSession = $null
    if ($probe.Count) { $probeSession = Get-SessionCookie -Cookies $probe }
    if ($probeSession -and $probeSession.value -match '^sk-ant-sid') {
      $hash = Get-CaptureHash -Cookies $probe
      if ($hash -ne [string]$marker.hash) {
        # A binding (or the session) rotated while the profile was windowed.
        $payload = New-Snapshot -Cookies $probe -AccountUUID $accountUUID -Source $Source
        $rotated = Read-DesktopOauth -Dir $Dir
        if ($rotated) {
          $payload.oauth = $rotated
          Register-DesktopId -Id $rotated.organizationUuid
        }
        if (Send-OrQueue -Payload $payload -Base $Base) {
          $State.posted[$hash] = $nowMs
          $State.profiles[$Dir] = @{ hash = $hash; at = $nowMs }
          if ($rotated) { $State.pairs[$Dir] = Get-OauthPairHash $rotated }
          Write-AppLog ('re-stored ' + $Source + ' profile after a cookie rotation: ' + $Dir)
        } else {
          # Parked: mark it too, or the rotation is re-queued every run.
          $State.posted[$hash] = $nowMs
          $State.profiles[$Dir] = @{ hash = $hash; at = $nowMs }
          Write-AppLog ('parked ' + $Source + ' profile after a cookie rotation: ' + $Dir)
        }
        return 'posted'
      }
    }
    # The session and its bindings are unchanged, but Claude Desktop rotates its
    # own pair. Read the (unlocked) token cache and send just the pair when it
    # moved on.
    $fresh = Read-DesktopOauth -Dir $Dir
    if ($fresh) {
      Register-DesktopId -Id $fresh.organizationUuid
      $pairHash = Get-OauthPairHash $fresh
      if ($State.pairs[$Dir] -ne $pairHash) {
        $pairPayload = @{
          oauth = $fresh
          source = $Source
          capturedAt = (Get-Date).ToUniversalTime().ToString('o')
          browser = @{ userAgent = $script:UserAgent; platform = 'Win32' }
        }
        if ($accountUUID) { $pairPayload.accountUUID = $accountUUID }
        if (Send-OrQueue -Payload $pairPayload -Base $Base) {
          $State.pairs[$Dir] = $pairHash
          Write-AppLog ('updated pair for ' + $Dir)
        } else {
          # Parked: the queue holds this pair, so it must not be added again
          # every run until the receiver comes back.
          $State.pairs[$Dir] = $pairHash
          Write-AppLog ('parked pair for ' + $Dir)
        }
      }
    }
    return 'skipped'
  }
  foreach ($attempt in 1..2) {
    try {
      # The store's own scheme picks the keys (v10 DPAPI or v20 app-bound) and
      # the probe logs which one was used.
      # One probe, then the owner-scoped close: a second full read with
      # -AllowClose only repeated the probe that had just failed.
      $cookies = Get-ProfileCookies -Dir $Dir -AllowClose
      $session = Get-SessionCookie -Cookies $cookies
      if (-not $session) { return 'empty' }
      if ($session.value -notmatch '^sk-ant-sid') { return 'empty' }
      $hash = Get-CaptureHash -Cookies $cookies
      $postedAt = [long]($State.posted[$hash])
      $nowMs = [long]([DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds())
      if ($postedAt -and ($nowMs - $postedAt) -lt $script:PostedWindow) {
        $State.profiles[$Dir] = @{ hash = $hash; at = $nowMs }
        # A deduped session was posted inside the window; keep its identifiers in
        # the guard so a standalone CLI pair cannot overwrite the stored pair.
        $accountUUID = Get-ProfileAccountId -Dir $Dir
        Register-DesktopId -Id $accountUUID
        $postedPair = Read-DesktopOauth -Dir $Dir
        if ($postedPair) { Register-DesktopId -Id $postedPair.organizationUuid }
        return 'skipped'
      }

      $accountUUID = Get-ProfileAccountId -Dir $Dir
      $payload = New-Snapshot -Cookies $cookies -AccountUUID $accountUUID -Source $Source
      # Every profile has its own token cache; read the pair from this one.
      # Only when it has none may the CLI file stand in, and only when the pair
      # names this very profile: otherwise the CLI account's pair was filed under
      # this profile's account id and Send-CliPair never posted it standalone.
      $oauth = Read-DesktopOauth -Dir $Dir
      if (-not $oauth -and $WithCliFallback) {
        $cliPair = Read-CliOauth
        if ($cliPair -and $accountUUID -and
            ([string]$cliPair.organizationUuid).ToLowerInvariant() -eq ([string]$accountUUID).ToLowerInvariant()) {
          $oauth = $cliPair
        }
      }
      if ($oauth) { $payload.oauth = $oauth }
      $result = Send-OrQueue -Payload $payload -Base $Base
      if ($result) {
        $State.posted[$hash] = $nowMs
        $State.profiles[$Dir] = @{ hash = $hash; at = $nowMs }
        if ($oauth) { $State.pairs[$Dir] = Get-OauthPairHash $oauth }
        Register-DesktopId -Id $accountUUID
        if ($oauth) { Register-DesktopId -Id $oauth.organizationUuid }
        Write-AppLog ("stored $Source profile " + $Dir)
      } else {
        # Parked, not delivered. The queue owns the payload now, so the same
        # capture must not be added again on every run: a permanently refused
        # account used to push a fresh copy each time until the cap evicted
        # other accounts' undelivered captures.
        $State.posted[$hash] = $nowMs
        $State.profiles[$Dir] = @{ hash = $hash; at = $nowMs }
        Write-AppLog ("parked $Source profile (receiver unavailable): " + $Dir)
      }
      return 'posted'
    } catch {
      $reason = $_.Exception.Message
      Write-AppLog ('profile failed: ' + $reason)
      # A store that decrypts on neither read does not decrypt on a retry either;
      # say so plainly and let the caller treat it as unreadable, not signed out.
      if ($reason -match 'could not be decrypted') {
        Write-AppLog ('profile undecryptable: ' + $Dir)
        return 'failed'
      }
      Start-Sleep -Milliseconds 150
    }
  }
  return 'failed'
}

# Standalone Claude Code CLI pair from ~/.claude/.credentials.json. It is sent
# on every run, even when Desktop profiles exist, because the CLI can be signed
# into a different account than Desktop. The organizationUuid requirement and
# the cli: hash dedupe are unchanged. The same-account guard is the important
# part: when the CLI organizationUuid is an identifier already posted by a
# Desktop snapshot in this run, sending the standalone pair would merge two
# payloads under one accountUUID and the CLI copy would replace the fuller
# Desktop pair.
function Send-CliPair {
  param([object]$State)
  $oauth = Read-CliOauth
  if (-not $oauth) { return $false }
  # Standalone credentials only make sense when they name their account;
  # otherwise they are attached to the desktop snapshot instead.
  if (-not $oauth.organizationUuid -or $oauth.organizationUuid -notmatch '^[0-9a-f-]{36}$') { return $false }
  if (Test-DesktopIdPosted -Id $oauth.organizationUuid) {
    Write-AppLog ('cli pair covers a desktop account: ' + $oauth.organizationUuid)
    return $false
  }
  try {
    # An activated kit pair has no refreshToken, so the access token is what
    # identifies it; otherwise the dedupe would treat every activation alike.
    $hash = Get-OauthPairHash $oauth -Prefix 'cli'
    $nowMs = [long]([DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds())
    if ($State.posted[$hash] -and ($nowMs - [long]$State.posted[$hash]) -lt $script:PostedWindow) { return $false }
    $payload = @{
      oauth = $oauth
      source = 'cli'
      accountUUID = $oauth.organizationUuid
      capturedAt = (Get-Date).ToUniversalTime().ToString('o')
    }
    $result = Send-OrQueue -Payload $payload -Base $Base
    if ($result) {
      $State.posted[$hash] = $nowMs
      Write-AppLog 'stored cli credentials'
    }
    return $true
  } catch {
    Write-AppLog ('cli failed: ' + $_.Exception.Message)
    return $false
  }
}

# Browser stores are optional: a current Chrome seals its values with the
# app-bound scheme, which needs the elevation service, so the browser path stays
# opt-in. Desktop profiles are the source.
function Get-BrowserRoots {
  $roots = @()
  if (-not $env:LOCALAPPDATA) { return $roots }
  foreach ($name in @('Google\Chrome\User Data', 'Microsoft\Edge\User Data', 'BraveSoftware\Brave-Browser\User Data')) {
    $root = Join-Path $env:LOCALAPPDATA $name
    if ([IO.Directory]::Exists($root)) { $roots += $root }
  }
  return $roots
}

function Send-Browser {
  param([object]$State)
  foreach ($root in Get-BrowserRoots) {
    # The cookie key lives in the browser root, not in each profile.
    if (-not [IO.File]::Exists((Join-Path $root 'Local State'))) { continue }
    $keys = $null
    try { $keys = Get-CookieKeySet -Dir $root } catch { continue }
    foreach ($entry in @(Get-ChildItem -LiteralPath $root -Directory -ErrorAction SilentlyContinue)) {
      if ($entry.Name -ne 'Default' -and $entry.Name -notlike 'Profile *') { continue }
      $dir = $entry.FullName
      if (-not [IO.File]::Exists((Join-Path $dir 'Network\Cookies'))) { continue }
      try {
        $cookies = Get-ProfileCookies -Dir $dir -MasterKey $keys.V10 -AppKey $keys.V20
        $session = Get-SessionCookie -Cookies $cookies
        if (-not $session) { continue }
        $hash = Get-SessionHash $session.value
        $nowMs = [long]([DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds())
        if ($State.posted[$hash] -and ($nowMs - [long]$State.posted[$hash]) -lt $script:PostedWindow) { continue }
        $payload = New-Snapshot -Cookies $cookies -Source 'browser'
        $result = Send-OrQueue -Payload $payload -Base $Base
        if ($result) {
          $State.posted[$hash] = $nowMs
          Write-AppLog ('stored browser profile ' + $dir)
        }
      } catch {
        Write-AppLog ('browser locked: ' + $dir)
      }
      Start-Sleep -Milliseconds 200
    }
  }
}

# ---- run ----

$resolvedBase = Get-SyncBase -Override $Base

# -QueueOnly is the hidden retry path from the window. It drains only the
# queue and returns before state, profile, token-cache, browser and remote work.
if ($queueOnly) {
  if (Invoke-QueueOnlyDrain -Base $resolvedBase) { exit 0 }
  exit 1
}

$state = Read-SyncState
Drain-Queue -Base $resolvedBase

# "empty" and "failed" are reported apart. Send-Profile logs the reason itself;
# this keeps the outcome from being thrown away, so an undecryptable or
# unreadable profile is visible in the log as such instead of vanishing behind
# the same silence that covers a genuinely signed-out profile.
function Write-ProfileOutcome {
  param([string]$Outcome, [string]$Dir)
  if ($Outcome -eq 'failed') { Write-AppLog ('profile not captured (unreadable or undecryptable): ' + $Dir) }
}

if ($ProfileDir) {
  Write-ProfileOutcome -Outcome (Send-Profile -Dir $ProfileDir -State $state -WithCliFallback) -Dir $ProfileDir
  [void](Send-CliPair -State $state)
} else {
  $profiles = @(Get-ClaudeProfiles)
  $first = $true
  foreach ($profile in $profiles) {
    # One profile must never take the run down with it. Send-Profile guards its
    # own read and send block, but the windowed path (rotation, pair update) has
    # bare calls, and a throw there used to abort the loop: every later profile,
    # the CLI pair and the state save were skipped for the whole run.
    try {
      Write-ProfileOutcome -Outcome (Send-Profile -Dir $profile.Dir -State $state -WithCliFallback:$first) -Dir $profile.Dir
    } catch {
      Write-ProfileOutcome -Outcome 'failed' -Dir $profile.Dir
      Write-AppLog ('profile loop continued after ' + $profile.Dir + ': ' + $_.Exception.Message)
    }
    $first = $false
    Start-Sleep -Milliseconds 300
  }
  # Always capture a genuine CLI pair; Send-CliPair itself skips it when a
  # Desktop snapshot in this run already covers the same account.
  [void](Send-CliPair -State $state)
  # Browser stores are locked and app-bound-key encrypted on current Chrome, so
  # this is opt-in rather than the default path. Desktop profiles are the source.
  if ($env:SWITCHER_BROWSER -eq '1') { [void](Send-Browser -State $state) }
}

[void](Sync-RemoteAccounts -State $state -Base $resolvedBase)

Save-SyncState -State $state
Drain-Queue -Base $resolvedBase
if (-not @(Get-Queue).Count) { Clear-QueueRetryHint }

# SIG # Begin signature block
# MIId6wYJKoZIhvcNAQcCoIId3DCCHdgCAQExDzANBglghkgBZQMEAgEFADB5Bgor
# BgEEAYI3AgEEoGswaTA0BgorBgEEAYI3AgEeMCYCAwEAAAQQH8w7YFlLCE63JNLG
# KX7zUQIBAAIBAAIBAAIBAAIBADAxMA0GCWCGSAFlAwQCAQUABCCVX7A4sDF+NqAH
# b7QBxZTDk/xDL3A9IUOgSeyqGVzq/6CCF5AwggRSMIICuqADAgECAhAQIHK8NpRC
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
# CzEOMAwGCisGAQQBgjcCARUwLwYJKoZIhvcNAQkEMSIEIHGOJvlpBaQ2DZDts17h
# gG4VRUtV/X4FSopupoRf5TkmMA0GCSqGSIb3DQEBAQUABIIBgBrMtUa9LVuHpKwC
# qiZgOEGSz6sgqfDbfLj6HbEhWz9UDiE8cGJJF7J9jNRZOhSh4ar7wiNyW4J7Ut1z
# 5JAEOZ9L0Z/2Ai/rgORnqIkuG8lxl1FM0vYVzpltFPHI9zX3H2u3YkVH5SGHOSps
# 8bAlpb4R9nxkUEIELF1V4dv13INdiIVpwZ7VtOjbLjOGsPucJ9TUO+GHESiONuoP
# oQKD8YMPfWPTOfWGH/mdm69g/zi/UT+kfkrzD55plNdRvPKZbgBXCTwR6uWsSVDt
# 0JDNzihfrCQ/LO2DcCe87kMf54X1wcczb8LOZFuDSEhu+oqzuCimD1iTMmTsesbb
# 3ZTocrEbsacJewI80+uruFf1LVsENxrI5IBlk5GuefPHSOIx0gZsvw7nkyGPR1SF
# ALIAk3qY9WWnl6Oujc4WhLlFiO1/jEUfVYy1WI7BKYq7mFZUf8rUp5bl/aoEUgrM
# MAgWoTmSvHnO4F0C6eteeXYwcxvkSGouIMwHv6jS/FIw4q6XJqGCAyYwggMiBgkq
# hkiG9w0BCQYxggMTMIIDDwIBATB9MGkxCzAJBgNVBAYTAlVTMRcwFQYDVQQKEw5E
# aWdpQ2VydCwgSW5jLjFBMD8GA1UEAxM4RGlnaUNlcnQgVHJ1c3RlZCBHNCBUaW1l
# U3RhbXBpbmcgUlNBNDA5NiBTSEEyNTYgMjAyNSBDQTECEAhP3DNPfkVO28MPj/mS
# GDUwDQYJYIZIAWUDBAIBBQCgaTAYBgkqhkiG9w0BCQMxCwYJKoZIhvcNAQcBMBwG
# CSqGSIb3DQEJBTEPFw0yNjExMjkxOTA5MzlaMC8GCSqGSIb3DQEJBDEiBCDlheMs
# bjIv1yAI4x+sK+fh/U6w/scqsYF/rZtaO3J7QTANBgkqhkiG9w0BAQEFAASCAgBB
# Uel65LPcIKiMUFYKSP3QHqaSxWl1ub8W/Agc8s+vtDvCbC/+rSP16JPfDhrlK0in
# 8OnqypzgP1u54yYD3jZbdSvWmKY0ASC7EQJEiZcHKqomoHXl2JaOJtCtfRErvQ9i
# 3ScQgk/QAvKhP+oamD9ICVKdhPDLvoUJ9qNeAXD23pQAJwXcrfXemCPQDjbI8fpF
# mkNtZJlGXpWn1YB93eJ0gaTSap4JMOjULH1LK3M3U7AVyqAMBAiRFND2h2AgdwpL
# EuofxGzoJ6ZHg7VDpZqL0rcdV8qbUlG5z0InQoPbHCr86NtZDG6MvcGYYJhLON0o
# Z4omE0blIGVDZ07VfQjMSFoq6/sIs5bz8KQvn5E11Q6pd7nrurO3LasWC808/A8q
# FAz3+4dhyo7ISg8I402FgsufJwpmVFijkUY6JPQ1ONPTp9eotUaY/9zTuQbIkr1j
# Kr4Pq8UnzFfiSaNFH/FZzfXF00NQ1KvNPudPM/9UU0HumXI8smQDv3jgmhnzyMRu
# +ERnxqy/B161KSqZNnhrhhzxqkmC86ZFhSJqc6ZldBfdeS6/z+VH9FBvhzYJ67pC
# /9jqGy7RE/y7BzmUBRXIilvtDiI7Oz/N8pjOMKsbubR885id5uYuERy1084kyDQ1
# 5GajfhpAdTjTk4YSbGhRMTAOTMVp+ftzpO5VwQKyeg==
# SIG # End signature block
