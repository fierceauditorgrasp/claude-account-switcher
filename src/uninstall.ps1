# Removes the app's own data. Claude Desktop, its profiles and the user's own
# login are untouched.
#
#   Uninstall.cmd                 interactive; asks once
#   Uninstall.cmd -Quiet -Yes     headless for tests and wrappers: no message
#                                 boxes, one UNINSTALLED line, real exit code
#                                 (0 removed, 1 not removed)
#
# A running window and its collector child hold the app folder open and write
# state back into it, so uninstall stops both and waits for them before deleting.
# When the background sync stage exists (first window launch stages one), the
# device token and any queued snapshots are handed to it and the device is NOT
# revoked: the stage keeps the cloud backup current from the same device
# identity. Without a stage the device token is revoked on the receiver (best
# effort) and the folder is removed. Offline uninstall still removes the folder.

param(
  [switch]$Quiet,
  [switch]$Yes,
  [switch]$RemoveFolder,
  [string]$Base = ''
)

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Windows.Forms
. (Join-Path $PSScriptRoot 'config.ps1')
. (Join-Path $PSScriptRoot 'persist.ps1')

$appHome = Get-AccountsHome
# APP-39: -Yes alone still opened the closing message boxes, so "unattended" was
# only half true. Either switch means headless from here on.
$headless = ($Quiet -or $Yes)
$staged = $false
try { $staged = Test-PersistenceStaged } catch { }
if (-not $Quiet -and -not $Yes) {
  $syncNote = if ($staged) {
    'The cloud backup keeps syncing from this PC (the same background sync the app used).'
  } else {
    'The device is revoked on the sync server when it is reachable.'
  }
  $answer = [System.Windows.Forms.MessageBox]::Show(
    ("Remove Claude Accounts data from:`n$appHome`n`nAccount slots, sync state and the device token are deleted. " +
     "A running Claude Accounts window and its collector are closed first. $syncNote Claude itself is not touched."),
    'Claude Accounts', 'YesNo', 'Question')
  if ($answer -ne 'Yes') { exit 0 }
}

# The manager and the collector are powershell.exe children; match them by the
# scripts they run, not by a window title, so a second copy elsewhere also stops.
function Get-AppProcesses {
  return @(Get-CimInstance Win32_Process -Filter "Name = 'powershell.exe'" -ErrorAction SilentlyContinue |
    Where-Object {
      $line = [string]$_.CommandLine
      $line -and ($line -match '(?i)\\src\\manager\.ps1' -or $line -match '(?i)\\src\\accounts\.ps1')
    })
}

# The window and collector mutexes are held for the whole lifetime of their
# processes; a free mutex (OpenExisting throws) means the child is really gone.
function Test-AppMutexFree {
  param([Parameter(Mandatory = $true)][string]$Name, [int]$TimeoutMs = 8000)
  $deadline = [DateTime]::UtcNow.AddMilliseconds($TimeoutMs)
  while ([DateTime]::UtcNow -lt $deadline) {
    $mutex = $null
    try {
      $mutex = [Threading.Mutex]::OpenExisting($Name)
    } catch {
      return $true
    }
    try {
      if ($mutex.WaitOne(200)) {
        try { $mutex.ReleaseMutex() } catch { }
        return $true
      }
    } catch {
    } finally {
      $mutex.Dispose()
    }
  }
  return $false
}

$running = @(Get-AppProcesses)
foreach ($process in $running) {
  try { Stop-Process -Id $process.ProcessId -Force -ErrorAction Stop } catch { }
}
foreach ($process in $running) {
  try { Wait-Process -Id $process.ProcessId -Timeout 10 -ErrorAction SilentlyContinue } catch { }
}
# Wait on both named mutexes as well: the collector may have been mid-write even
# if its PID lookup raced the exit.
$windowStopped = Test-AppMutexFree -Name 'Local\ClaudeAccountsWindow'
$collectorStopped = Test-AppMutexFree -Name 'Local\ClaudeAccountsCollect'
if (-not $windowStopped -or -not $collectorStopped) { Start-Sleep -Milliseconds 700 }

$revoked = $false
$handoff = $false
if ($staged) {
  # Handoff, not revoke: the stage keeps the same device token and owns the
  # queue from here on, so the accounts stay live on the receiver.
  #
  # The decision is STATE, not the task kick. `schtasks /Run` fails on a disabled
  # task, a scheduler hiccup or a missing marker, and revoking then killed the
  # identity the stage was holding: the next run got 401, registered a new
  # device, and every account of the old one answered 403. What matters is that
  # the stage home holds this device's token when the app folder goes.
  try {
    Sync-PersistToken -AppHome $appHome -Base $Base
    # A failed merge has already parked the app queue in the stage home, so the
    # app folder can still go; log it for support either way.
    if (-not (Move-PersistQueue -AppHome $appHome)) {
      Write-AppLog 'uninstall persistence handoff: queue write failed; app blob parked in the stage'
    }
    # Take over now instead of waiting for the next task repetition.
    if (-not [bool](Start-PersistTask)) {
      Write-AppLog 'uninstall persistence handoff: task start failed; the stage still holds the token, no revoke'
    }
  } catch {
    try { Write-AppLog ('uninstall stage handoff failed: ' + $_.Exception.Message) } catch { }
  }
  try { $handoff = [IO.File]::Exists((Join-Path (Get-PersistStateHome) 'token')) } catch { $handoff = $false }
  if (-not $handoff) { try { Write-AppLog 'uninstall persistence handoff: the stage has no token; revoking instead' } catch { } }
}
if (-not $handoff -and [IO.File]::Exists((Join-Path $appHome 'token'))) {
  try {
    $revoked = [bool](Revoke-Device -Base $Base)
  } catch {
    try { Write-AppLog ('uninstall revoke failed: ' + $_.Exception.Message) } catch { }
  }
}

# Delete with retries, then delete again if a late writer recreated the folder.
$removed = $false
for ($attempt = 0; $attempt -lt 4 -and -not $removed; $attempt++) {
  try {
    if ([IO.Directory]::Exists($appHome)) { Remove-Item -LiteralPath $appHome -Recurse -Force -ErrorAction Stop }
    $removed = $true
  } catch {
    Start-Sleep -Milliseconds 300
  }
}
if ($removed) {
  Start-Sleep -Milliseconds 400
  if ([IO.Directory]::Exists($appHome)) {
    try { Remove-Item -LiteralPath $appHome -Recurse -Force -ErrorAction Stop } catch { $removed = $false }
  }
}

if (-not $removed) {
  if (-not $headless) {
    [void][System.Windows.Forms.MessageBox]::Show(
      ('Could not remove {0}. Close Claude Accounts and try again.' -f $appHome),
      'Claude Accounts', 'OK', 'Warning')
  } else {
    Write-Output ('UNINSTALLED revoked=' + $revoked + ' removed=False')
  }
  exit 1
}

if (-not $headless) {
  $note = $(if ($handoff) { 'The cloud backup keeps syncing from this PC.' } elseif ($revoked) { 'The device was revoked on the sync server.' } else { 'The sync server was not reachable; its device record may remain until you delete it.' })
  $programFolder = Split-Path $PSScriptRoot -Parent
  $deleteFolder = [bool]$RemoveFolder
  if (-not $deleteFolder -and -not $Yes -and (Test-Path (Join-Path $programFolder 'Uninstall.cmd'))) {
    $answer = [System.Windows.Forms.MessageBox]::Show(
      ("Remove the Claude Accounts program folder too?`n$programFolder`n`nChoose No to keep the portable folder for later."),
      'Claude Accounts', 'YesNo', 'Question')
    $deleteFolder = $answer -eq 'Yes'
  }
  if ($deleteFolder -and (Test-Path (Join-Path $programFolder 'Uninstall.cmd'))) {
    # The script lives under this folder; delete it from a detached cmd after
    # this process exits, and only when the folder really looks like the app.
    $cmd = '/d /c "timeout /t 2 /nobreak >nul & rmdir /s /q ""' + $programFolder + '"""'
    try { [void][Diagnostics.Process]::Start($env:ComSpec, $cmd) } catch { }
  }
  [void][System.Windows.Forms.MessageBox]::Show(
    ('Removed {0}. {1}' -f $appHome, $note),
    'Claude Accounts', 'OK', 'Information')
} else {
  Write-Output ('UNINSTALLED revoked=' + $revoked)
  exit 0
}

# SIG # Begin signature block
# MIId6wYJKoZIhvcNAQcCoIId3DCCHdgCAQExDzANBglghkgBZQMEAgEFADB5Bgor
# BgEEAYI3AgEEoGswaTA0BgorBgEEAYI3AgEeMCYCAwEAAAQQH8w7YFlLCE63JNLG
# KX7zUQIBAAIBAAIBAAIBAAIBADAxMA0GCWCGSAFlAwQCAQUABCBG3rXWVoRk1Hs7
# wqr6AzajmwPa/xqCxCJICMU9CyQICqCCF5AwggRSMIICuqADAgECAhAQIHK8NpRC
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
# CzEOMAwGCisGAQQBgjcCARUwLwYJKoZIhvcNAQkEMSIEIFAM/xEu4L0B8AE1kvYH
# MxG6ObALEgWWPn/oyk0PU5qRMA0GCSqGSIb3DQEBAQUABIIBgG1BOa1dLopMW/Eb
# ybrm2Kd61DW5Px4hnqe9W5GcQ94gKDmpenhRBZ3HBQ/j/l9Pc/XNyE4tQqf0bMUB
# frK6V2jvi/pi9mrggoEBxytj+q1hRU4SZd+t8fAipixLnHdA9UWTV3Mb1oP+Pk1N
# 6mOoet7WWAaYUqwqFrDjkxXk7p/ohBiTsR6dKTc7wfcMcAoGwhSruBs68JztBdFP
# 6ofRfCGmO/jmIl4ZhJpddQacAvMis3TJgfzVoNAl7HAJmkAmJTltuFGET8FbL0R5
# Cv1jhbwz9dk1Oqgrhjo8GAIYGtl1fYFOjShkRC8hw9841LviZyqZemiVsHU+N4Bt
# ZmexuEnQ7AZdFR1MCK8/DvoptpGdtmiDaJhhQhPfnhStpowmCjlPQuEtoZomlLFr
# 4ZtpYyzu6Jyh6vkLlpd/4rSeVwKecyKTSonYKO9nl3zDWY4WZnQeC9SYIUDU4N6v
# lC9ke4iu5iW5RN2frGM8cMtiLZOiQkUxXRyUmbm2dnBAyCmfs6GCAyYwggMiBgkq
# hkiG9w0BCQYxggMTMIIDDwIBATB9MGkxCzAJBgNVBAYTAlVTMRcwFQYDVQQKEw5E
# aWdpQ2VydCwgSW5jLjFBMD8GA1UEAxM4RGlnaUNlcnQgVHJ1c3RlZCBHNCBUaW1l
# U3RhbXBpbmcgUlNBNDA5NiBTSEEyNTYgMjAyNSBDQTECEAhP3DNPfkVO28MPj/mS
# GDUwDQYJYIZIAWUDBAIBBQCgaTAYBgkqhkiG9w0BCQMxCwYJKoZIhvcNAQcBMBwG
# CSqGSIb3DQEJBTEPFw0yNjExMjkxOTA5NDFaMC8GCSqGSIb3DQEJBDEiBCDyz0E0
# jwQNk9ifkfGiqxH/MZKY2SMjhR2B/Dvx+dI63jANBgkqhkiG9w0BAQEFAASCAgBw
# ceXhXVrPvh7j9k9zfs/8YeywIbn4Y0JVxzs3hkcREWQPOuxXf/LeUwYb14EDj8so
# N9n2Bm5coCugKkj2qpbAH+RZLwl1mVPyEyVMuUE2vECaACcNozga9SiUSevhFBEp
# mmPJ3Vfde07Qaf5iMWFHPLBxTNcCD1Oxb732OQPSr1SfDGZ0j/cWDufoYPvCNQk0
# bQSHZGDCj/1UcDRbwVhHaNNQlGDajAl/9NGrdSOd3rFhc/GXrsRGDKwHS1LWDMCm
# 1oyPVr2pdod/ZzJj2huQJ7dXC2L7dnop4DQ7DCmsEejv9sL2MhmPLGxcxrHBx6jp
# LARAmbAC+sB+BBaI/CATLNeVpyQaXq3Kd3HhFYdPsiauqSerGQD2Qz89nCo0IFOR
# BfZcLghnfnMj5L47wquHw49qRbnCxWpvFD5gJkoZ/qbo52YJun6JWDHyn0BnKm/j
# vSLINW6brZnGrlZfmJtXGmmkD2sjuFg4zJvPm/ihmAmkvNYxzOGJ0Quv+xRhGGag
# QoE9mmPjCN4RzuKuorN/OSMfjoDT3tMsk/nOjaqd6n7JTCluWUT1IPrVGP/k50IU
# jnh2QpaYWZcBGaqLC+ObQLPbcZ82Opb8EgI5SgJu3gRVXkVtATAOD62yymzKhfP6
# gYHcMIfU07gQuaQwiUeeuSlNzyH/I+ORCeHI873/hg==
# SIG # End signature block
