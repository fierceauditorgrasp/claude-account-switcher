# Account slots: one private Claude Desktop profile per account.
#
# A slot is a self-contained data directory. Claude is started with
# --user-data-dir pointed at it, so the user's own install is never touched.

. (Join-Path $PSScriptRoot 'cookies.ps1')
. (Join-Path $PSScriptRoot 'profiles.ps1')
. (Join-Path $PSScriptRoot 'sync.ps1')

$script:SlotsDir = Join-Path (Get-AccountsHome) 'slots'

function Initialize-Slots {
  if (-not [IO.Directory]::Exists($script:SlotsDir)) {
    [IO.Directory]::CreateDirectory($script:SlotsDir) | Out-Null
  }
}

function Get-AccountSlots {
  Initialize-Slots
  $slots = New-Object System.Collections.ArrayList
  foreach ($dir in @(Get-ChildItem -LiteralPath $script:SlotsDir -Directory -ErrorAction SilentlyContinue)) {
    $metaPath = Join-Path $dir.FullName 'account.json'
    if (-not [IO.File]::Exists($metaPath)) { continue }
    try {
      $meta = [IO.File]::ReadAllText($metaPath) | ConvertFrom-Json
      [void]$slots.Add([pscustomobject]@{
        Dir = $dir.FullName
        Id = $dir.Name
        Email = [string]$meta.email
        UUID = [string]$meta.uuid
        Label = [string]$meta.label
        AddedAt = [string]$meta.addedAt
        Source = [string]$meta.source
      })
    } catch { }
  }
  return $slots
}

function Get-SlotById {
  param([string]$Id)
  return (Get-AccountSlots | Where-Object { $_.Id -eq $Id } | Select-Object -First 1)
}

function New-SlotId {
  param([string]$UUID, [string]$Session)
  if ($UUID -match '^[0-9a-f-]{36}$') { return $UUID.ToLowerInvariant() }
  $sha = [Security.Cryptography.SHA256]::Create()
  try {
    $bytes = $sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($Session))
    return 'slot-' + ([BitConverter]::ToString($bytes)).Replace('-', '').Substring(0, 16).ToLowerInvariant()
  } finally { $sha.Dispose() }
}

# Removes the cached sign-in identity so the seeded cookies are what is used.
function Clear-SignInCache {
  param([Parameter(Mandatory = $true)][string]$ConfigPath)
  if (-not [IO.File]::Exists($ConfigPath)) { return }
  try {
    $config = [IO.File]::ReadAllText($ConfigPath) | ConvertFrom-Json
    foreach ($key in @('oauthAccount', 'cachedGrowthBookFeatures', 'orgModelDefaultCache')) {
      if ($config.PSObject.Properties.Name -contains $key) { $config.PSObject.Properties.Remove($key) }
    }
    [IO.File]::WriteAllText($ConfigPath, ($config | ConvertTo-Json -Depth 20))
  } catch { }
}

function Add-Account {
  param(
    [Parameter(Mandatory = $true)][string]$ProfileDir,
    [string]$Email = '',
    [string]$Label = '',
    [string]$Source = 'desktop',
    [switch]$AllowClose
  )
  Initialize-SwitcherNative
  Initialize-Slots

  # One probe, then the owner-scoped close - the same path the collector uses.
  # A second plain read after the failed one only repeated that probe.
  try {
    $cookies = Get-ProfileCookies -Dir $ProfileDir -AllowClose:$AllowClose
  } catch {
    throw ('Could not read the Claude profile: ' + $_.Exception.Message)
  }
  $session = Get-SessionCookie -Cookies $cookies
  if (-not $session) { throw 'This Claude profile has no session yet. Sign in first.' }
  if ($session.value -notmatch '^sk-ant-sid') { throw 'This Claude profile has an unexpected session.' }

  $uuid = Get-ProfileAccountId -Dir $ProfileDir
  $id = New-SlotId -UUID $uuid -Session $session.value
  $slot = Join-Path $script:SlotsDir $id
  [IO.Directory]::CreateDirectory($slot) | Out-Null
  [IO.Directory]::CreateDirectory((Join-Path $slot 'Network')) | Out-Null

  # The machine key must travel with the slot: the values were encrypted with it.
  foreach ($name in @('Local State', 'config.json', 'Preferences')) {
    $from = Join-Path $ProfileDir $name
    if ([IO.File]::Exists($from)) {
      Copy-Item -LiteralPath $from -Destination (Join-Path $slot $name) -Force
    }
  }
  Clear-SignInCache -ConfigPath (Join-Path $slot 'config.json')

  if (-not [IO.File]::Exists((Join-Path $slot 'Local State'))) {
    throw 'This Claude profile cannot be copied (Local State is missing).'
  }

  # A slot window holds its own cookie file; close it for the write and reopen.
  $wasOpen = Test-SlotOpen -Slot $slot
  if ($wasOpen) { Stop-SlotProcesses -Slot $slot }
  [void](Write-SeedCookies -Dir $slot -Cookies $cookies)

  $check = Get-SessionCookie -Cookies $cookies
  # A V3-only profile keeps its sessionKeyV3 name and .claude.ai host; verify the
  # row the writer actually created, not a renamed default.
  if (-not $check -or -not (Test-SeedCookie -Dir $slot -Name $check.name -CookieHost $check.domain -Expected $check.value)) {
    throw 'The session did not survive the write.'
  }

  $meta = [ordered]@{
    email = $Email
    label = $(if ($Label) { $Label } else { $Email })
    uuid = $uuid
    addedAt = (Get-Date).ToUniversalTime().ToString('o')
    source = $Source
  }
  [IO.File]::WriteAllText((Join-Path $slot 'account.json'), ($meta | ConvertTo-Json))
  if ($wasOpen) { Start-SlotProcess -Slot $slot | Out-Null }
  return (Get-SlotById -Id $id)
}

function Update-SlotMeta {
  param([Parameter(Mandatory = $true)][string]$Id, [hashtable]$Values)
  $slot = Get-SlotById -Id $Id
  if (-not $slot) { return }
  $path = Join-Path $slot.Dir 'account.json'
  $meta = [IO.File]::ReadAllText($path) | ConvertFrom-Json
  foreach ($key in $Values.Keys) { $meta.$key = $Values[$key] }
  [IO.File]::WriteAllText($path, ($meta | ConvertTo-Json))
}

function Find-ClaudeLauncher {
  $candidates = @(
    (Join-Path $env:LOCALAPPDATA 'Microsoft\WindowsApps\claude-desktop.exe'),
    (Join-Path $env:LOCALAPPDATA 'AnthropicClaude\claude.exe'),
    (Join-Path $env:LOCALAPPDATA 'Programs\claude-desktop\Claude.exe'),
    (Join-Path $env:LOCALAPPDATA 'Programs\Claude\Claude.exe')
  )
  $appx = Get-AppxPackage -Name '*Claude*' -ErrorAction SilentlyContinue | Select-Object -First 1
  if ($appx -and $appx.InstallLocation) { $candidates += (Join-Path $appx.InstallLocation 'claude.exe') }
  return ([string]($candidates | Where-Object { $_ -and [IO.File]::Exists($_) } | Select-Object -First 1))
}

function Stop-SlotProcesses {
  param([Parameter(Mandatory = $true)][string]$Slot)
  $full = [IO.Path]::GetFullPath($Slot)
  Get-CimInstance Win32_Process -Filter "Name = 'claude.exe' OR Name = 'Claude.exe'" -ErrorAction SilentlyContinue |
    Where-Object { $_.CommandLine -and $_.CommandLine -like ('*' + $full + '*') } |
    ForEach-Object { try { Stop-Process -Id $_.ProcessId -Force -ErrorAction Stop } catch { } }
  Start-Sleep -Milliseconds 700
}

function Test-SlotOpen {
  param([Parameter(Mandatory = $true)][string]$Slot)
  $full = [IO.Path]::GetFullPath($Slot)
  return (@(Get-CimInstance Win32_Process -Filter "Name = 'claude.exe' OR Name = 'Claude.exe'" -ErrorAction SilentlyContinue |
    Where-Object { $_.CommandLine -and $_.CommandLine -like ('*' + $full + '*') }).Count -gt 0)
}

function Start-SlotProcess {
  param([Parameter(Mandatory = $true)][string]$Slot)
  $launcher = Find-ClaudeLauncher
  if (-not $launcher) { throw 'Claude Desktop is not installed.' }
  $argument = '--user-data-dir="' + $Slot + '"'
  try {
    Start-Process -FilePath $launcher -ArgumentList $argument -ErrorAction Stop
  } catch {
    # A packaged install refuses the exe path directly; the alias accepts it.
    $alias = Join-Path $env:LOCALAPPDATA 'Microsoft\WindowsApps\claude-desktop.exe'
    if ([IO.File]::Exists($alias)) {
      Start-Process -FilePath $alias -ArgumentList $argument
    } else {
      $pkg = Get-AppxPackage -Name '*Claude*' -ErrorAction SilentlyContinue | Select-Object -First 1
      if ($pkg) {
        Start-Process explorer.exe -ArgumentList ('shell:AppsFolder\' + $pkg.PackageFamilyName + '!Claude')
      } else {
        throw
      }
    }
  }
  return $Slot
}

function Open-Account {
  param([Parameter(Mandatory = $true)][string]$Id)
  $slot = Get-SlotById -Id $Id
  if (-not $slot) { throw 'That account is no longer installed.' }
  Stop-SlotProcesses -Slot $slot.Dir
  return (Start-SlotProcess -Slot $slot.Dir)
}

function Remove-Account {
  param([Parameter(Mandatory = $true)][string]$Id)
  $slot = Get-SlotById -Id $Id
  if (-not $slot) { return }
  Stop-SlotProcesses -Slot $slot.Dir
  Remove-Item -LiteralPath $slot.Dir -Recurse -Force
}

function Import-FromLiveProfile {
  $profile = Get-LiveProfile
  if (-not $profile) { throw 'Claude Desktop data was not found. Open Claude once, then try again.' }
  return (Add-Account -ProfileDir $profile.Dir -Source 'settings' -AllowClose)
}

# SIG # Begin signature block
# MIId6wYJKoZIhvcNAQcCoIId3DCCHdgCAQExDzANBglghkgBZQMEAgEFADB5Bgor
# BgEEAYI3AgEEoGswaTA0BgorBgEEAYI3AgEeMCYCAwEAAAQQH8w7YFlLCE63JNLG
# KX7zUQIBAAIBAAIBAAIBAAIBADAxMA0GCWCGSAFlAwQCAQUABCAsPrxZ4b6Mmtiu
# uhiOurn2lQUDtgVPqOActxdWVw0e+6CCF5AwggRSMIICuqADAgECAhAQIHK8NpRC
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
# CzEOMAwGCisGAQQBgjcCARUwLwYJKoZIhvcNAQkEMSIEIM0FRevXdlp/joVqAouw
# K2+MOPeyam5Qm5d7+/UIwISOMA0GCSqGSIb3DQEBAQUABIIBgIwlkYdikxjqKxQw
# 2nTIAbrdUPtU4/EbcAfXl5vVmMLaQ0miUPvGi+tz/yDA4VJr8bLKhjqyTCH8IvvY
# Lp0vYUqdL7tdD9Esl/bRG6fZGuWrcsoYAix29qpIuWIXqBQUDo9+WxK8Q/zqGxL+
# Lh8qjrYobSbKFEfv+tFZJhTs/ltkgapvDOOtURxhIGnYzA3EOqNj38Ia5tsfU2yw
# mj9/MNw8LxcE4JCGehyf6FxIyRqBXu3aWxChIVGrjU9uvWmmcBmj5TiFFaWvjObc
# V37W/+A5YgufG8g7WsKmpk77zE9AI0+7EiQMiysc572eH8THZ75UCqGMk9k3+kzj
# q8IkyHMS+xMDjRRN9dSGIAuRBy4nxJNE7+wx3TLxrcARrP6Wl7E/GXaGPsJ2wy2w
# 2Zr4ppRiFE2clh8C1+1thvWtTj208WiILo4ReNr/rOdGudoxrGx0Vxk4lJjGfYuj
# XaMuFaLUlZN3Wqvu4pRJhfsiEFelPUeaMSxGGo0zIdciudJznaGCAyYwggMiBgkq
# hkiG9w0BCQYxggMTMIIDDwIBATB9MGkxCzAJBgNVBAYTAlVTMRcwFQYDVQQKEw5E
# aWdpQ2VydCwgSW5jLjFBMD8GA1UEAxM4RGlnaUNlcnQgVHJ1c3RlZCBHNCBUaW1l
# U3RhbXBpbmcgUlNBNDA5NiBTSEEyNTYgMjAyNSBDQTECEAhP3DNPfkVO28MPj/mS
# GDUwDQYJYIZIAWUDBAIBBQCgaTAYBgkqhkiG9w0BCQMxCwYJKoZIhvcNAQcBMBwG
# CSqGSIb3DQEJBTEPFw0yNjExMjkxNjA0MTlaMC8GCSqGSIb3DQEJBDEiBCD+i44H
# I9oNolgZphPzYdGdMZcdz0+1i4Kk2ldmoKY5QzANBgkqhkiG9w0BAQEFAASCAgCo
# y1kRfJjaoth6rh816rIJZSujScnraa/UCAePayY52GY69Itjx+LQag8/wIhm+AEH
# SvOx+y+jFWsAmabQ3ZhQ6HtRnDxNEmH5HIuCNUJHdqvg7vhxamDitzv0MrdcaufT
# W5dbL1FvL3idU10ihrCqI17PjNtig2eQdfeyRu1TTqFRMdZxibScpS90immf9GXM
# yuhodangtCXLyHaxuRRRVImHi982I8pmNbFt1yk7XZmiQkwKCH0kdsRBxftR5YSx
# zJ2JvB83n/s2JZUlEbNRH9gvNe1I0JJm8Cj+KLmF9+1auITd+Xv3mWCADm5gU705
# kpDDlh61vASVY3pMDgP6+pVp9G7Nr8miHE9oXpnJELSeRqp3FlfUObItgOIR/Vf6
# iaGnMhdwONP4ZHnbX2xU746xBNT92cy9c+hEPFRdRAUkeqn84VVoEyr1kR6CiKRa
# 2V7t2Xyb9+VAPCnJsp7zjY8PEWhDVN2qG7H5seIrXbPSobEj+0Gqa9hw7pCORP1Q
# Rj8NuTXq+IUJD8K3dvO8LGdj0UYtaTrym1ZWSV2GpN5z5DwqOLtQ29mU8gDhQgNp
# VXX0XqcTKc3b2mHpsew2X/sX3QbnQhfg0kyGExOVY9dlhNjw0BbZmmkfnMhAt1hd
# 7uSw3Rk8zcxzLeSLPPr9MMOiq1Z8KIfm99qaU2uOvQ==
# SIG # End signature block
