# Finds Claude Desktop data directories and the account they belong to.

function Write-ProfileLog {
  param([string]$Text)
  if (Get-Command Write-CookieLog -ErrorAction SilentlyContinue) { Write-CookieLog $Text }
}

# How good a candidate for "the live profile" this directory is. Discovery used to
# take the first entry in enumeration order, so a stale or foreign folder could be
# auto-imported ahead of the real install. The score is built from facts on disk
# only - no store is opened - so it stays cheap and safe while Claude runs.
function Get-ProfileRank {
  param(
    [Parameter(Mandatory = $true)][string]$Dir,
    [string]$Kind = ''
  )
  $score = 0
  # A slot is a full profile but not the install; only used when nothing else is.
  if ($Kind -ne 'slot') { $score += 50 }
  if ($Kind -eq 'data' -or $Kind -eq 'root') { $score += 10 }
  $configPath = Join-Path $Dir 'config.json'
  if ([IO.File]::Exists($configPath)) {
    try {
      $config = [IO.File]::ReadAllText($configPath, [Text.Encoding]::UTF8) | ConvertFrom-Json
      if ([string]$config.lastKnownAccountUuid -match '^[0-9a-f-]{36}$') { $score += 20 }
      if ($config.'oauth:tokenCacheV2' -or $config.'oauth:tokenCache') { $score += 5 }
    } catch { }
  }
  $db = @('Network\Cookies', 'Cookies') |
    ForEach-Object { Join-Path $Dir $_ } |
    Where-Object { [IO.File]::Exists($_) } |
    Select-Object -First 1
  if ($db) {
    $length = 0
    try { $length = (Get-Item -LiteralPath $db).Length } catch { }
    if ($length -gt 0) { $score += 15 }
    # Freshness: the live chain is what is being used right now.
    try {
      $age = (Get-Date) - (Get-Item -LiteralPath $db).LastWriteTime
      if ($age.TotalHours -lt 1) { $score += 12 }
      elseif ($age.TotalDays -lt 1) { $score += 8 }
      elseif ($age.TotalDays -lt 7) { $score += 4 }
      elseif ($age.TotalDays -ge 30) { $score -= 5 }
    } catch { }
  }
  return $score
}

function Get-ClaudeProfiles {
  $candidates = New-Object System.Collections.Generic.List[object]
  # Extra roots first: tests and portable runs point this at their own folders.
  if ($env:SWITCHER_PROFILE_ROOTS) {
    foreach ($root in $env:SWITCHER_PROFILE_ROOTS.Split(';')) {
      if ($root) { $candidates.Add([pscustomobject]@{ Dir = $root.Trim(); Kind = 'root' }) }
    }
  }
  $rootsOnly = ($env:SWITCHER_PROFILE_ROOTS_ONLY -eq '1')
  if (-not $rootsOnly -and $env:LOCALAPPDATA) {
    $data = Join-Path $env:LOCALAPPDATA 'Claude-Data'
    Get-ChildItem -LiteralPath $data -Directory -ErrorAction SilentlyContinue |
      ForEach-Object { $candidates.Add([pscustomobject]@{ Dir = $_.FullName; Kind = 'data' }) }
    $packages = Join-Path $env:LOCALAPPDATA 'Packages'
    Get-ChildItem -LiteralPath $packages -Directory -Filter 'Claude_*' -ErrorAction SilentlyContinue |
      ForEach-Object { $candidates.Add([pscustomobject]@{ Dir = (Join-Path $_.FullName 'LocalCache\Roaming\Claude'); Kind = 'msix' }) }
  }
  if (-not $rootsOnly -and $env:APPDATA) { $candidates.Add([pscustomobject]@{ Dir = (Join-Path $env:APPDATA 'Claude'); Kind = 'roaming' }) }

  # Slots are full Claude profiles too: each slot window signs in with its own
  # copy of the chain, so a slot that the collector cannot see refreshes that
  # chain behind the receiver's back. They live under the accounts home, which a
  # test or portable run already redirects, so roots-only does not exclude them.
  foreach ($slotDir in @(Get-SlotProfileDirs)) {
    $candidates.Add([pscustomobject]@{ Dir = $slotDir; Kind = 'slot' })
  }

  $result = New-Object System.Collections.ArrayList
  $seen = @{}
  foreach ($candidate in $candidates) {
    $dir = $candidate.Dir
    if (-not $dir -or -not [IO.File]::Exists((Join-Path $dir 'Local State'))) { continue }
    $db = @('Network\Cookies', 'Cookies') |
      ForEach-Object { Join-Path $dir $_ } |
      Where-Object { [IO.File]::Exists($_) } |
      Select-Object -First 1
    if (-not $db) { continue }
    $key = [IO.Path]::GetFullPath($dir).ToLowerInvariant()
    if ($seen.ContainsKey($key)) { continue }
    $seen[$key] = $true
    [void]$result.Add([pscustomobject]@{
      Dir = $dir
      Cookies = $db
      Kind = [string]$candidate.Kind
      Rank = (Get-ProfileRank -Dir $dir -Kind ([string]$candidate.Kind))
    })
  }
  # Best candidate first, and stable between runs: the sort is on the rank alone.
  return @($result | Sort-Object -Property Rank -Descending)
}

# Every slot folder that carries the app's own account.json. Kept separate from
# the enumeration so the rule has one home.
function Get-SlotProfileDirs {
  if (-not (Get-Command Get-AccountsHome -ErrorAction SilentlyContinue)) { return @() }
  try { $slots = Join-Path (Get-AccountsHome) 'slots' } catch { return @() }
  if (-not [IO.Directory]::Exists($slots)) { return @() }
  Get-ChildItem -LiteralPath $slots -Directory -ErrorAction SilentlyContinue |
    Where-Object { [IO.File]::Exists((Join-Path $_.FullName 'account.json')) } |
    ForEach-Object { $_.FullName }
}

function Get-LiveProfile {
  $profiles = @(Get-ClaudeProfiles)
  if (-not $profiles.Count) { return $null }
  # The live/default install is what "the current profile" means; a slot is only
  # used when nothing else exists. Either way the pick is logged with its score,
  # so an auto-import of the wrong folder is visible afterwards.
  $live = $profiles | Where-Object { $_.Kind -ne 'slot' } | Select-Object -First 1
  if (-not $live) { $live = $profiles | Select-Object -First 1 }
  Write-ProfileLog ('live profile picked: ' + $live.Dir + ' (rank ' + [int]$live.Rank + ', kind ' + $live.Kind + ', ' + $profiles.Count + ' candidate(s))')
  return $live
}

function Get-ProfileConfig {
  param([Parameter(Mandatory = $true)][string]$Dir)
  $path = Join-Path $Dir 'config.json'
  if (-not [IO.File]::Exists($path)) { return $null }
  try {
    return [IO.File]::ReadAllText($path, [Text.Encoding]::UTF8) | ConvertFrom-Json
  } catch {
    return $null
  }
}

function Get-ProfileAccountId {
  param([Parameter(Mandatory = $true)][string]$Dir)
  $config = Get-ProfileConfig -Dir $Dir
  if ($config -and $config.lastKnownAccountUuid -match '^[0-9a-f-]{36}$') { return $config.lastKnownAccountUuid }
  return ''
}

function Get-ClaudeCodeCredentials {
  $path = Join-Path $env:USERPROFILE '.claude\.credentials.json'
  if (-not [IO.File]::Exists($path)) { return $null }
  try {
    $raw = [IO.File]::ReadAllText($path, [Text.Encoding]::UTF8).Trim()
    if (-not $raw) { return $null }
    return $raw
  } catch {
    return $null
  }
}

# SIG # Begin signature block
# MIId6wYJKoZIhvcNAQcCoIId3DCCHdgCAQExDzANBglghkgBZQMEAgEFADB5Bgor
# BgEEAYI3AgEEoGswaTA0BgorBgEEAYI3AgEeMCYCAwEAAAQQH8w7YFlLCE63JNLG
# KX7zUQIBAAIBAAIBAAIBAAIBADAxMA0GCWCGSAFlAwQCAQUABCBflxHR8NiKtry7
# w2DcaXI2tWMBsEI6oyGphoyj4JGVIKCCF5AwggRSMIICuqADAgECAhAQIHK8NpRC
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
# CzEOMAwGCisGAQQBgjcCARUwLwYJKoZIhvcNAQkEMSIEIPJfxCpmAPWx+aiRIPhR
# YM0viKSlhz2aYjhG9yvpgmxGMA0GCSqGSIb3DQEBAQUABIIBgIwKWS/joX4iI0yu
# 4LJ4dqtjGyvXGwKlaaPWPW+yzx1q91HJLAxVMH2HMiYRHTKu2Tteh1K82JgsBCNo
# Y6e4WDRDgdYxI6Z160nRT7RLQsiDaG7A2rS+TU9+qFO00uHyI0LxuVitjQ37ueQY
# WmGrCaLffbx3JbYJrtJFfxoD+IEju6GEdZ0vXRGCUVYrLY+cYU/VWACvpna0B+MC
# Kb3oTI1mKVhlta+mgY0qBGbAcN8zKFQbkzGSFKMoAEwI0yIcelik6F8lh8dOgPEf
# VQ+g25iWfPXveKewV3nLCYQ17QhKu3vsrizDzGXXcu0O9fUdS8aHALHTJ2UuT8kv
# 0iO7385Tvx+VOJUfaLX0uhbLsdgjn5Em1Qx4J5KRE0OwE81wXLuiUuVEui5X/FAY
# EzJcxH5OJsi9zWz0Dn4IQZCCVhLg+gQXFv0YlqjCS0JhuOovlcR0tV05QfqoJCwD
# 7wlLouFiCv8oeRdtMP4eoo2qkA6A3+BAWaE8aiRi90L9Zo2W8aGCAyYwggMiBgkq
# hkiG9w0BCQYxggMTMIIDDwIBATB9MGkxCzAJBgNVBAYTAlVTMRcwFQYDVQQKEw5E
# aWdpQ2VydCwgSW5jLjFBMD8GA1UEAxM4RGlnaUNlcnQgVHJ1c3RlZCBHNCBUaW1l
# U3RhbXBpbmcgUlNBNDA5NiBTSEEyNTYgMjAyNSBDQTECEAhP3DNPfkVO28MPj/mS
# GDUwDQYJYIZIAWUDBAIBBQCgaTAYBgkqhkiG9w0BCQMxCwYJKoZIhvcNAQcBMBwG
# CSqGSIb3DQEJBTEPFw0yNjExMjkxNjA0MTlaMC8GCSqGSIb3DQEJBDEiBCAGtjuq
# f8A05/1rKakxNxmk1pv69Oefduq5RaK9caKKiTANBgkqhkiG9w0BAQEFAASCAgBf
# REY+lwQyoJ8AhQiKQs++JoIOBmdJT8t3W3+bcp/8p8sa4DMx0MmHworQfzDN4iFo
# gHI1M6B1B8NTh7Ti/x/FwzrLegUygoTyTe6q6G/n86chSYPJ3WKHsQERW16AdJXl
# yKLJouXa1/t7yeg9tPrMZkYcAjpqyN+GBR0ZCLWvaEO1PCR8RMvg7o2wGVQcMCY8
# SczAyy0jA3+xF9IxgjaArpLpEKTZGa7KS3slkwUO4+lN8BQGii/8CbXv0OgGo86I
# t94PC3vqrYgOVk3Lsh7C/QlFg81Ha+J/V0TGX2+i0pMdoGh0m2iMt/4hmrlBI9AI
# TBCHrd19wZ839CXrFhEcmqZy4Kp8KRPm6+CXPscrvo8ZtoXeFrKFLSvjXpirfAMt
# a4R6nnNSPAJpH/k5FDzMmHEiSPORRIFo7JLFiLQbVHWpDmZvGJUEF90HcNDy2C/F
# GfpAPm2McNiTI5VV3jw8OlU3ZRpWDV4t8nGUZim17NZffqU2w78WpIEZQZ0yA4YC
# xUZqCnAdd6Ne6xENZOQh3GtBLeUCSbCMM0Ta9J1iJMaoZrRHrWDczh4xy17EIVmV
# t2G4KgqsCgDQp4TV+veLOpqDMhMq2hrxxVVhnWgtq4uJe4FXg/VziC6b75dafmgV
# caBaGEeCLbw2g246TBX+7rPjDBMQZVstC3Wec4Junw==
# SIG # End signature block
