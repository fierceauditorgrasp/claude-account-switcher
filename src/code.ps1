# Claude Code and the VS Code extension
#
# Those two do not have their own account store: both read the single login in
# ~/.claude (macOS: Keychain). So there is no per-window profile to point at a
# directory - parity here means keeping a *copy* of each account's Code login and
# swapping the live one, exactly the way the CLI and the extension expect.
#
# Rules that keep the swap honest, each learned from how Claude Code behaves:
#
# - The login lives in two places: <config>\.credentials.json and the
#   `oauthAccount` block of the global config (~/.claude.json). Both are written;
#   every other key of the global config is left alone, so projects, MCP servers
#   and settings survive a switch.
# - Claude Code guards a token refresh with npm proper-lockfile directories:
#   <config>\.oauth_refresh.lock, the legacy ~/.claude.lock and, for the config
#   file, ~/.claude.json.lock. A swap that lands inside a refresh is overwritten
#   by the refreshed old token, so both credential locks are held across the
#   write. A lock younger than 60 s belongs to a live holder; the config lock
#   goes stale after 10 s. Holding for the milliseconds a write takes makes the
#   refresh's own double-check see the new credential and abort.
# - Activating the account that is already live is not harmless: a stored copy
#   can be behind the live token, and writing it rolls the login back. So the
#   identity is compared first, and re-read under the lock.
# - Nothing here is a secret of its own: the copy is a credential file, kept in
#   the account's slot next to the profile, readable only by the user.

$script:CodeLockWaitSeconds = 12
$script:CodeCredentialStaleSeconds = 60
$script:CodeConfigStaleSeconds = 10

function Get-ClaudeCodeHome {
  if ($env:CLAUDE_SECURESTORAGE_CONFIG_DIR) { return [IO.Path]::GetFullPath($env:CLAUDE_SECURESTORAGE_CONFIG_DIR) }
  if ($env:CLAUDE_CONFIG_DIR) { return [IO.Path]::GetFullPath($env:CLAUDE_CONFIG_DIR) }
  return (Join-Path $HOME '.claude')
}

function Get-ClaudeGlobalConfigPath {
  $home_ = $HOME
  $global_ = Join-Path $home_ '.claude.json'
  $legacy = Join-Path (Get-ClaudeCodeHome) '.config.json'
  # Claude Code 2.1.299 prefers the legacy file when it is a regular, non-empty
  # file, or empty and writable while the global file does not exist.
  if (Test-Path -LiteralPath $legacy -PathType Leaf) {
    $item = Get-Item -LiteralPath $legacy
    if ($item.Length -gt 0) { return $legacy }
    if (-not (Test-Path -LiteralPath $global_)) { return $legacy }
  }
  return $global_
}

function Get-ClaudeCodeCredentialPath {
  return (Join-Path (Get-ClaudeCodeHome) '.credentials.json')
}

function Get-CodeStoreDir {
  param([Parameter(Mandatory)][string]$SlotId)
  return (Join-Path (Join-Path $script:StateDir 'slots') (Join-Path $SlotId 'code'))
}

function Test-CodeLoginSaved {
  param([Parameter(Mandatory)][string]$SlotId)
  $dir = Get-CodeStoreDir -SlotId $SlotId
  return (Test-Path -LiteralPath (Join-Path $dir 'credentials.json') -PathType Leaf)
}

# (email, organization) from a config file, or $null. Used both to name what is
# stored and to compare the live login with a target.
function Get-CodeIdentityFromConfig {
  param([Parameter(Mandatory)][string]$Path)
  if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $null }
  try { $data = Get-Content -LiteralPath $Path -Raw -ErrorAction Stop | ConvertFrom-Json } catch { return $null }
  if (-not $data -or -not $data.oauthAccount) { return $null }
  $email = [string]$data.oauthAccount.emailAddress
  if (-not $email) { return $null }
  return [pscustomobject]@{
    Email = $email
    Organization = [string]$data.oauthAccount.organizationUuid
    Account = [string]$data.oauthAccount.accountUuid
  }
}

function Get-CodeLiveIdentity {
  return (Get-CodeIdentityFromConfig -Path (Get-ClaudeGlobalConfigPath))
}

function Get-CodeSavedIdentity {
  param([Parameter(Mandatory)][string]$SlotId)
  return (Get-CodeIdentityFromConfig -Path (Join-Path (Get-CodeStoreDir -SlotId $SlotId) 'account.json'))
}

function Test-SameCodeIdentity {
  param($Left, $Right)
  if (-not $Left -or -not $Right) { return $false }
  return ($Left.Email -eq $Right.Email -and $Left.Organization -eq $Right.Organization)
}

# proper-lockfile is a directory: mkdir either wins or fails, which is the mutex.
function Enter-ClaudeLock {
  param(
    [Parameter(Mandatory)][string]$Path,
    [Parameter(Mandatory)][int]$StaleSeconds
  )
  $deadline = (Get-Date).AddSeconds($script:CodeLockWaitSeconds)
  while ($true) {
    try {
      New-Item -ItemType Directory -Path $Path -ErrorAction Stop | Out-Null
      return $true
    } catch {
      $item = Get-Item -LiteralPath $Path -ErrorAction SilentlyContinue
      if ($item -and ((Get-Date) - $item.LastWriteTime).TotalSeconds -gt $StaleSeconds) {
        Remove-Item -LiteralPath $Path -Recurse -Force -ErrorAction SilentlyContinue
        continue
      }
      if ((Get-Date) -gt $deadline) { return $false }
      Start-Sleep -Milliseconds 120
    }
  }
}

function Exit-ClaudeLock {
  param([Parameter(Mandatory)][string]$Path)
  Remove-Item -LiteralPath $Path -Recurse -Force -ErrorAction SilentlyContinue
}

# Both credential locks, primary first, then the legacy one - the order and the
# pairing Claude Code itself takes.
function Enter-CredentialLocks {
  $config = Get-ClaudeCodeHome
  $primary = Join-Path $config '.oauth_refresh.lock'
  $legacy = Join-Path $HOME '.claude.lock'
  if (-not (Enter-ClaudeLock -Path $primary -StaleSeconds $script:CodeCredentialStaleSeconds)) { return @() }
  if (-not (Enter-ClaudeLock -Path $legacy -StaleSeconds $script:CodeCredentialStaleSeconds)) {
    Exit-ClaudeLock -Path $primary
    return @()
  }
  return @($primary, $legacy)
}

function Exit-CredentialLocks {
  param([string[]]$Held)
  foreach ($path in $Held) { Exit-ClaudeLock -Path $path }
}

function Write-JsonAtomic {
  param(
    [Parameter(Mandatory)][string]$Path,
    [Parameter(Mandatory)]$Value
  )
  $dir = Split-Path -Parent $Path
  if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
  $tmp = "$Path.tmp"
  $Value | ConvertTo-Json -Depth 24 | Set-Content -LiteralPath $tmp -Encoding UTF8
  Move-Item -LiteralPath $tmp -Destination $Path -Force
}

# Copies the login Claude Code is holding right now into the account's slot.
function Save-CodeLogin {
  param([Parameter(Mandatory)][string]$SlotId)

  $live = Get-ClaudeCodeCredentialPath
  if (-not (Test-Path -LiteralPath $live -PathType Leaf)) {
    throw 'Claude Code is not logged in on this PC. Run `claude` once and sign in, then save again.'
  }
  $identity = Get-CodeLiveIdentity
  if (-not $identity) {
    throw 'The Claude Code login cannot be read from the global config, so it cannot be named.'
  }

  $dir = Get-CodeStoreDir -SlotId $SlotId
  New-Item -ItemType Directory -Path $dir -Force | Out-Null
  Copy-Item -LiteralPath $live -Destination (Join-Path $dir 'credentials.json') -Force

  $configPath = Get-ClaudeGlobalConfigPath
  $data = $null
  try { $data = Get-Content -LiteralPath $configPath -Raw -ErrorAction Stop | ConvertFrom-Json } catch { $data = $null }
  if ($data) { Write-JsonAtomic -Path (Join-Path $dir 'account.json') -Value ([pscustomobject]@{ oauthAccount = $data.oauthAccount }) }

  return $identity
}

# Makes a stored login the live one. Returns 'switched', 'already' or throws.
function Use-CodeLogin {
  param(
    [Parameter(Mandatory)][string]$SlotId,
    [switch]$Force
  )

  $dir = Get-CodeStoreDir -SlotId $SlotId
  $storedCredential = Join-Path $dir 'credentials.json'
  if (-not (Test-Path -LiteralPath $storedCredential -PathType Leaf)) {
    throw 'This account has no saved Claude Code login yet.'
  }
  $storedIdentity = Get-CodeSavedIdentity -SlotId $SlotId

  if (-not $Force -and (Test-SameCodeIdentity (Get-CodeLiveIdentity) $storedIdentity)) { return 'already' }

  $held = Enter-CredentialLocks
  if (-not $held.Count) { throw 'Claude Code is refreshing its token right now. Try again in a moment.' }
  try {
    # Under the lock the live login may have moved; re-check before overwriting.
    if (-not $Force -and (Test-SameCodeIdentity (Get-CodeLiveIdentity) $storedIdentity)) { return 'already' }

    $live = Get-ClaudeCodeCredentialPath
    $liveDir = Split-Path -Parent $live
    if (-not (Test-Path -LiteralPath $liveDir)) { New-Item -ItemType Directory -Path $liveDir -Force | Out-Null }
    Copy-Item -LiteralPath $storedCredential -Destination $live -Force

    $configPath = Get-ClaudeGlobalConfigPath
    $configLock = "$configPath.lock"
    if (-not (Enter-ClaudeLock -Path $configLock -StaleSeconds $script:CodeConfigStaleSeconds)) {
      throw 'The Claude config is being written right now. The login is in place, try again to finish the identity block.'
    }
    try {
      $data = $null
      if (Test-Path -LiteralPath $configPath -PathType Leaf) {
        try { $data = Get-Content -LiteralPath $configPath -Raw -ErrorAction Stop | ConvertFrom-Json } catch { $data = $null }
      }
      if (-not $data) { $data = [pscustomobject]@{} }
      $account = $null
      $stored = Join-Path $dir 'account.json'
      if (Test-Path -LiteralPath $stored -PathType Leaf) {
        try { $account = (Get-Content -LiteralPath $stored -Raw -ErrorAction Stop | ConvertFrom-Json).oauthAccount } catch { $account = $null }
      }
      if ($account) {
        if ($data.PSObject.Properties.Name -contains 'oauthAccount') { $data.oauthAccount = $account }
        else { $data | Add-Member -NotePropertyName oauthAccount -NotePropertyValue $account }
      }
      Write-JsonAtomic -Path $configPath -Value $data
    } finally {
      Exit-ClaudeLock -Path $configLock
    }
  } finally {
    Exit-CredentialLocks -Held $held
  }
  return 'switched'
}

# Text for the account row: which of the two app-side logins this account has.
function Get-CodeStatusText {
  param([Parameter(Mandatory)][string]$SlotId)
  if (-not (Test-CodeLoginSaved -SlotId $SlotId)) { return 'no Code login' }
  $saved = Get-CodeSavedIdentity -SlotId $SlotId
  $live = Get-CodeLiveIdentity
  if (Test-SameCodeIdentity $live $saved) { return 'active for Code' }
  return 'Code login saved'
}

# Opens VS Code in the folder, so the extension starts against the live login.
function Start-VSCode {
  param([string]$Path)
  if (-not $Path) { $Path = (Get-Location).Path }
  $code = Get-Command 'code' -ErrorAction SilentlyContinue
  if (-not $code) { $code = Get-Command 'code.cmd' -ErrorAction SilentlyContinue }
  if ($code) {
    Start-Process -FilePath $code.Source -ArgumentList @('.') -WorkingDirectory $Path | Out-Null
    return $true
  }
  $candidates = @(
    (Join-Path $env:LOCALAPPDATA 'Programs\Microsoft VS Code\Code.exe'),
    (Join-Path $env:ProgramFiles 'Microsoft VS Code\Code.exe')
  )
  foreach ($candidate in $candidates) {
    if (Test-Path -LiteralPath $candidate -PathType Leaf) {
      Start-Process -FilePath $candidate -ArgumentList @('.') -WorkingDirectory $Path | Out-Null
      return $true
    }
  }
  return $false
}

function Start-ClaudeTerminal {
  $wt = Get-Command 'wt.exe' -ErrorAction SilentlyContinue
  if ($wt) { Start-Process -FilePath $wt.Source -ArgumentList @('claude') | Out-Null; return $true }
  Start-Process -FilePath 'powershell.exe' -ArgumentList @('-NoExit', '-Command', 'claude') | Out-Null
  return $true
}

# SIG # Begin signature block
# MIId6wYJKoZIhvcNAQcCoIId3DCCHdgCAQExDzANBglghkgBZQMEAgEFADB5Bgor
# BgEEAYI3AgEEoGswaTA0BgorBgEEAYI3AgEeMCYCAwEAAAQQH8w7YFlLCE63JNLG
# KX7zUQIBAAIBAAIBAAIBAAIBADAxMA0GCWCGSAFlAwQCAQUABCB+tkdT3P9xrdNf
# j7uAmdqepiHiidzUW7y53AjvUmrsL6CCF5AwggRSMIICuqADAgECAhAQIHK8NpRC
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
# CzEOMAwGCisGAQQBgjcCARUwLwYJKoZIhvcNAQkEMSIEILTnRxhG8BCxeaiHM/pJ
# rrxJ194XzmYVxLGIxnXY8aEUMA0GCSqGSIb3DQEBAQUABIIBgMWC7jQRCR2gOxFt
# Wz35PYy4gBFPn2nh+wYIe6ZvIdMEZ7foIAXKcKXLs1rsn13Uml5ViMeI/ckbsmxc
# qLQ9AqZftEO0+Biiyfe78PWagdCUiXsRO+ezlLf0Q/rsmwXEbghtPQlhxA42TuaU
# 6CaXNOH+78Wi5xWEVrLb++7IoQ6UlJ9cJ+Oamzbdzeiatp2dOwR8U53rchZYnaHA
# O8d51mRychT+e9wt0xvkiEa/7/o6o72OPcJ8TAXc94A9sL4r3VDPRYGpkpHYFLoG
# HzmW9vRKk6vxr9Ldh9PnJ+Z/nBF4HXnHsAN8KRgEQCOKrCPjorsDpC1zEWbmi8ee
# T+COOSVLEfGy+MTpGTj4ypf4xiofoP4eumHwnH8u/LszqNwYa54EkPMVUdTI+vGk
# gxdkqlB5UlJ7UJ9EDE82Dm+rp4qOIRPmnEPb9kIiaIVDTD21T93ye7oFj8v/Twct
# wHRjrvfAxXQCl8FeHHPfxfyPuFQsUFwkvioLtFDR9ftKZj26GKGCAyYwggMiBgkq
# hkiG9w0BCQYxggMTMIIDDwIBATB9MGkxCzAJBgNVBAYTAlVTMRcwFQYDVQQKEw5E
# aWdpQ2VydCwgSW5jLjFBMD8GA1UEAxM4RGlnaUNlcnQgVHJ1c3RlZCBHNCBUaW1l
# U3RhbXBpbmcgUlNBNDA5NiBTSEEyNTYgMjAyNSBDQTECEAhP3DNPfkVO28MPj/mS
# GDUwDQYJYIZIAWUDBAIBBQCgaTAYBgkqhkiG9w0BCQMxCwYJKoZIhvcNAQcBMBwG
# CSqGSIb3DQEJBTEPFw0yNjExMjkxNjA0MTdaMC8GCSqGSIb3DQEJBDEiBCC0Avqd
# pYbDdP0tc0o9yS6UXXBjj0cdgNfBjESZ8BqeHzANBgkqhkiG9w0BAQEFAASCAgBL
# lPQI5rGkF7i9iOvn14SSECvkgpe/dTWcfqYS7XmL22W07QqyS4YhV01vDbYzKeFt
# rW7Z5cK/gBakOHVJS8A7p7nCmO+3c52lOmuqAFjAlbhI2jVXQWvg4w2XXOvZL4NB
# IMHlXcSuoggNoLVDdkntP68pVFYsjleq0ICacjD0wz5+tqZrvlWkNDHYv0nNrmoX
# Q7usmRBWVaeRh6vzi+E0t8NOBNFl60mqrU/E6ZfMrS2NYt613jL7mXPue6V7JjxH
# yZoEPC6CVGUfHhFloDuCdTcwqWaeG7qqTuHp8xwJSGN04Xaf4aG0Nwtw6BmkDIPG
# kYl6Y6hcSC7oyYGFJRGl0Kpd3j9pBUlrOAfR6To1O+yMisYwnwNuN0hzUXwG1B+h
# Ma4mHMqfTCE9vCJ/GgyVI/OQxKHWbleNTAH2zmU2Aa23gKNM4W39I+5NYutGxmfI
# vT4VYuE8ZaU4c1asfQJMj329v+089o/0hFMSM6TTRBOMTlRA2WokT6TXxNwYtkx+
# lGOrkNtpk52xwOLwZDLwliVl2c3J/i9AXEeew1dDSv541sQW8/J4+2vbaArrLdI8
# M9juyxbl7J0i+zbbWHqtRgl8QVjE9KjsnSw6J7rFnci296R61ChAZDUjJ7rOCbAW
# zMj51xTmHVKmZHqbXLKBaqlfo6KmyxDgl3WlZAcYMA==
# SIG # End signature block
