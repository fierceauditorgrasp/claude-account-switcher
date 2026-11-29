# Version check against the public GitHub releases.
#
# A newer version is only offered. Applying it means downloading the release
# archive and checking it against the sha256 the release publishes; a release
# without a hash is not applied by the app (the release page stays one click
# away). A failed or rate-limited check never blocks the window.

function Split-AppVersion {
  # One version string -> @{ Core = @(major,minor,patch); Pre = @(identifiers) }.
  # Only the numeric x.y.z core is authoritative; the prerelease tail is kept for
  # the ordering below and build metadata (+...) is dropped, per SemVer.
  param([string]$Version)
  $text = ([string]$Version).Trim()
  if ($text.StartsWith('v') -or $text.StartsWith('V')) { $text = $text.Substring(1) }
  $plus = $text.IndexOf('+')
  if ($plus -ge 0) { $text = $text.Substring(0, $plus) }
  $pre = @()
  $dash = $text.IndexOf('-')
  if ($dash -ge 0) {
    $pre = @($text.Substring($dash + 1).Split('.') | Where-Object { $_ -ne '' })
    $text = $text.Substring(0, $dash)
  }
  $core = @(0, 0, 0)
  $parts = $text.Split('.')
  for ($i = 0; $i -lt 3; $i++) {
    $value = 0
    if ($i -lt $parts.Count -and [int]::TryParse($parts[$i], [ref]$value)) { $core[$i] = $value }
  }
  return @{ Core = $core; Pre = $pre }
}

function Compare-AppPrerelease {
  # SemVer 11: no prerelease ranks above a prerelease; identifiers are compared
  # numerically when both are numbers and lexically otherwise; a longer list wins
  # only when the shorter one is a prefix of it. Without this, `1.1.1-beta`
  # parsed to 0.0.0 against `1.1.0` and the update could never be offered.
  param([string[]]$Left, [string[]]$Right)
  $leftCount = @($Left).Count
  $rightCount = @($Right).Count
  if (-not $leftCount -and -not $rightCount) { return 0 }
  if (-not $leftCount) { return 1 }
  if (-not $rightCount) { return -1 }
  $limit = [Math]::Min($leftCount, $rightCount)
  for ($i = 0; $i -lt $limit; $i++) {
    $a = [string]$Left[$i]
    $b = [string]$Right[$i]
    $aNumber = 0
    $bNumber = 0
    $aIsNumber = [int]::TryParse($a, [ref]$aNumber)
    $bIsNumber = [int]::TryParse($b, [ref]$bNumber)
    if ($aIsNumber -and $bIsNumber) {
      if ($aNumber -gt $bNumber) { return 1 }
      if ($aNumber -lt $bNumber) { return -1 }
      continue
    }
    if ($aIsNumber) { return -1 }
    if ($bIsNumber) { return 1 }
    $comparison = [string]::CompareOrdinal($a.ToLowerInvariant(), $b.ToLowerInvariant())
    if ($comparison -gt 0) { return 1 }
    if ($comparison -lt 0) { return -1 }
  }
  if ($leftCount -gt $rightCount) { return 1 }
  if ($leftCount -lt $rightCount) { return -1 }
  return 0
}

function Compare-AppVersion {
  # 1 when Left is newer, -1 when Right is newer, 0 when they are equivalent.
  param([string]$Left, [string]$Right)
  $a = Split-AppVersion $Left
  $b = Split-AppVersion $Right
  for ($i = 0; $i -lt 3; $i++) {
    if ($a.Core[$i] -gt $b.Core[$i]) { return 1 }
    if ($a.Core[$i] -lt $b.Core[$i]) { return -1 }
  }
  return (Compare-AppPrerelease -Left $a.Pre -Right $b.Pre)
}

function Get-LatestRelease {
  param([string]$Repo, [string]$Url = '', [string]$Json = '')
  if (-not $Url -and -not $Json) {
    if (-not $Repo) { return $null }
    $Url = 'https://api.github.com/repos/' + $Repo + '/releases/latest'
  }
  try {
    if ($Json) {
      $release = $Json | ConvertFrom-Json
    } else {
      $release = Invoke-RestMethod -Uri $Url -Method Get -Headers @{ 'User-Agent' = 'AccountSwitcher' } -TimeoutSec 6
    }
    if (-not $release.tag_name) { return $null }
    # The archive and the hash that must be proved before it is applied. GitHub
    # publishes `digest` as `sha256:<hex>`; older doubles put it in the body.
    $asset = @($release.assets) | Where-Object { $_ -and ([string]$_.name -match '(?i)\.zip$') } | Select-Object -First 1
    $hash = ''
    $assetUrl = ''
    $assetName = ''
    if ($asset) {
      $assetUrl = [string]$asset.browser_download_url
      $assetName = [string]$asset.name
      if ([string]$asset.digest -match '^(?i)sha256:([0-9a-fA-F]{64})$') { $hash = $Matches[1].ToLowerInvariant() }
    }
    if (-not $hash -and [string]$release.body -match '(?im)^\W*sha256[:\s]+([0-9a-fA-F]{64})\s*$') {
      $hash = $Matches[1].ToLowerInvariant()
    }
    return [pscustomobject]@{
      Version = ([string]$release.tag_name).TrimStart('v')
      Url = [string]$release.html_url
      Name = [string]$release.name
      AssetUrl = $assetUrl
      AssetName = $assetName
      AssetHash = $hash
    }
  } catch {
    return $null
  }
}

# Downloads the release archive and only returns it once its sha256 matches.
# `-SourceFile` replaces the network fetch for tests.
function Save-AppUpdate {
  param($Release, [string]$SourceFile = '', [string]$Directory = '')
  if (-not $Release) { throw 'no release to apply' }
  if (-not $Release.AssetUrl -and -not $SourceFile) { throw 'the release has no downloadable archive' }
  if (-not $Release.AssetHash) { throw 'the release publishes no sha256 for its archive; open the release page instead' }
  if (-not $Directory) { $Directory = Join-Path $env:TEMP ('claude-accounts-update-' + [guid]::NewGuid().ToString('N')) }
  [IO.Directory]::CreateDirectory($Directory) | Out-Null
  $name = if ([string]$Release.AssetName) { [IO.Path]::GetFileName([string]$Release.AssetName) } else { 'update.zip' }
  $target = Join-Path $Directory $name
  if ($SourceFile) {
    [IO.File]::Copy($SourceFile, $target, $true)
  } else {
    Invoke-WebRequest -Uri $Release.AssetUrl -OutFile $target -Headers @{ 'User-Agent' = 'AccountSwitcher' } -TimeoutSec 120
  }
  $actual = (Get-FileHash -LiteralPath $target -Algorithm SHA256).Hash.ToLowerInvariant()
  if ($actual -ne ([string]$Release.AssetHash).ToLowerInvariant()) {
    Remove-Item -LiteralPath $target -Force -ErrorAction SilentlyContinue
    throw ('the downloaded update does not match its sha256 (expected ' + $Release.AssetHash + ', got ' + $actual + ')')
  }
  return $target
}

# SIG # Begin signature block
# MIId6wYJKoZIhvcNAQcCoIId3DCCHdgCAQExDzANBglghkgBZQMEAgEFADB5Bgor
# BgEEAYI3AgEEoGswaTA0BgorBgEEAYI3AgEeMCYCAwEAAAQQH8w7YFlLCE63JNLG
# KX7zUQIBAAIBAAIBAAIBAAIBADAxMA0GCWCGSAFlAwQCAQUABCAz2aNHA8LO9jnc
# cXp2gqeNBImXG8IIDLg7t/93bVvuL6CCF5AwggRSMIICuqADAgECAhAQIHK8NpRC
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
# CzEOMAwGCisGAQQBgjcCARUwLwYJKoZIhvcNAQkEMSIEILPEJ3SCoteSNCE2ALQf
# W0jrQMtjFMtycQ4KhHf5n7liMA0GCSqGSIb3DQEBAQUABIIBgF/+l16cn8mxsPdi
# 42lNguiPoQ4l3sKnYfjZAm5G5i7PVfo2XpFahbIqyN+zWFYulEb/sPHEVMpCm1iI
# YM5nI2dQ3pCR0YybI32hrFHCIjbrO/kGyoOOdWqYzNsXC+ndsxaLia8nJUAm2Kad
# sL21I3HXJmw6rJyw7WThgTQz39jHw2SBAc+10Sq1pXxtWOrHxsKqyv08t2jnYL0v
# b+suSKVNDLIVWDO+V6mmUM/lhh1oo7VcWPZfVYC36VDvPtF/roPOBd75ROM2Wmpq
# jI1g6y+AM52U9nwgucQDNSqT8iwnVR/U4UaJzktOBOY/wpGP1NTc9AdQeIY/ZHRP
# Obywra9DDt5/HokYK392j90nhCjdmp4zdzeBws2wEHxjWzWsbDNLXLqjkw+tBaEv
# 6BEBUskOt1nWEA/AYqW2Sm9Yu0aNO8Myhzi3K32qRmp8c13fqNS0WHocYChzCMUj
# mupaf1YRSWSEXWOl5fetn/md3gj5F0hxFcrl3Tm22O3YsRM+j6GCAyYwggMiBgkq
# hkiG9w0BCQYxggMTMIIDDwIBATB9MGkxCzAJBgNVBAYTAlVTMRcwFQYDVQQKEw5E
# aWdpQ2VydCwgSW5jLjFBMD8GA1UEAxM4RGlnaUNlcnQgVHJ1c3RlZCBHNCBUaW1l
# U3RhbXBpbmcgUlNBNDA5NiBTSEEyNTYgMjAyNSBDQTECEAhP3DNPfkVO28MPj/mS
# GDUwDQYJYIZIAWUDBAIBBQCgaTAYBgkqhkiG9w0BCQMxCwYJKoZIhvcNAQcBMBwG
# CSqGSIb3DQEJBTEPFw0yNjExMjkxNDI0NDZaMC8GCSqGSIb3DQEJBDEiBCAdM1pO
# iJ8pd+XbyGi0/FgKVDLex4IOOKCm2nUVDqRS6zANBgkqhkiG9w0BAQEFAASCAgCi
# vfOycQQ6Udt3TltVF6IOCC87ezUG6Fijcnm62Y2328GpVEWvuk10l5c8h3RxrJ7L
# mmcIOo98C/MFirSTeBeoSGkOkFBngdcPOtLcJzm1beVq+pZVQiCXw88U+X3UBqx8
# DdZl+SkDY/rIzpwCRRzR0Yx3+V+AFrEVJ9sCAvJDflAUprbVIWl9JJ3S6Hfj55Gg
# B0ofNNaobkiwQ4Jue25uL1G2YANrszROoje9fDdTNadBlvMRU90XQNq2NAmdf3KG
# NR6G+576iI2BlWZwGTcj0uKDVLIAXtdhZHc8gaR+fS8eh37zB6rWOBSXOOUGBpI6
# nL1vd0EsuJCwXFvjXCE8M5dFXnWdQ+IfTdm+mrPs6eDXTIchSpvcd079YgIKMDil
# AniQVnQrEz6rjzIUuwx/Hc9Ii4vg31qUNMb+cmUyhze72bxfeEwiwCx0WCDrTSAK
# gArgWFgjHJz/3WYOO2B+LLqy8e8U4wOmayhHOJ9d8K8irJOBb7+ZTBwc6qHGspdy
# sD0cCnWpDuojFxmFURgoNj2LsTPSpCy1EzmLAiQsmIJJoJMzh68kVA2t/KpwnO3z
# rIDIfOF8nCXSrbRTcIV/Ax7F/HGh0RMuHS1yeP4qPyO+Ow/7J8CaO4Vs+EN8A3wP
# FzP1Vmajezhwj5YIyyDPp7Ji2yUTltEEorhNFY6a9Q==
# SIG # End signature block
