# Pre-launch signature check for the portable app.
#
# The .cmd cannot carry an Authenticode signature itself, so it runs this file
# under the Bypass policy and only switches to AllSigned when every src\*.ps1 is
# valid and signed by the project certificate. A single bad secondary script used
# to fail later inside a hidden window; now it is named here before anything is
# launched.
#
#   powershell -File src\verify.ps1 -Root <app folder> -ExpectedThumbprint <40 hex chars>
#   powershell -File src\verify.ps1 -Root <app folder> -ExpectedThumbprint <...> -CheckOnly
#   powershell -File src\verify.ps1 -Root <app folder> -CheckOnly -AnySigner
#
# The set of loaded scripts is pinned by a manifest (`SIGNATURES.txt`, written by
# tools/sign-portable.ps1 for a release and by Install-Persistence for the
# persistence stage, passed explicitly with -Manifest). Every listed file must
# exist and hash exactly, and every loaded script must be listed, so a deleted
# manager.ps1 or a spliced-in extra script is a hard failure rather than
# "everything that is still there is signed". Without a manifest (a working
# tree) only the signatures are checked.
#
# -ExpectedThumbprint is required. The one exception is -CheckOnly with an
# explicit -AnySigner, the mode the unsigned development tree is checked in; in
# that mode any *trusted* signer is accepted. Omitting the pin used to silently
# degrade the check to "signed by anybody trusted", which a foreign certificate
# satisfied. An untrusted chain stays hard without a pin (only a pin can make it
# the soft case), so the old expectations for an unpinned untrusted tree hold.
#
# Exit codes:
#   0 = every script is valid, trusted and signed by the expected thumbprint, and
#       the loaded set matches the manifest.
#   3 = SOFT failure: every script carries the expected signer certificate, but
#       the chain is not trusted on this PC (Status is UnknownError, NotTrusted or
#       similar). The files are intact; only the user's trust store is missing the
#       certificate. Claude Accounts.cmd prints one friendly line and starts with
#       Bypass without a pause. Only a pinned -ExpectedThumbprint can classify as
#       soft: without the pin an untrusted signer is a hard failure, so a foreign
#       certificate never gets the friendly path.
#   2 = HARD failure: a script is missing/unreadable/not signed, its hash does not
#       match, it is signed by another certificate, trusted and untrusted files are
#       mixed, an untrusted file shows without a pinned thumbprint, the folder
#       has no scripts, no pin was supplied and -AnySigner was not given, or the
#       signed manifest is unreadable/missing a file/listing a file that is gone
#       or changed. Claude Accounts.cmd names the failing files, pauses and uses
#       the documented Bypass fallback.
#
# The failing names are printed and appended to the app log at
# %LOCALAPPDATA%\ClaudeAccounts\log.txt (or CLAUDE_ACCOUNTS_HOME). This script
# never imports the certificate: trusting it stays an explicit user action.

param(
  [Parameter(Mandatory = $true)][string]$Root,
  [string]$ExpectedThumbprint = '',
  [string]$Manifest = '',
  [switch]$CheckOnly,
  [switch]$AnySigner
)

$ErrorActionPreference = 'Continue'
$root = [IO.Path]::GetFullPath($Root).TrimEnd('\')
$src = Join-Path $root 'src'
$expected = ([string]$ExpectedThumbprint -replace '[^0-9a-fA-F]', '').ToUpperInvariant()
$anySigner = [bool]$AnySigner.IsPresent

$homeDir = if ($env:CLAUDE_ACCOUNTS_HOME) { [IO.Path]::GetFullPath($env:CLAUDE_ACCOUNTS_HOME) } else { Join-Path $env:LOCALAPPDATA 'ClaudeAccounts' }
$logPath = Join-Path $homeDir 'log.txt'

function Write-CheckLog {
  param([string[]]$Lines)
  if ($CheckOnly) { return }
  try {
    if (-not [IO.Directory]::Exists($homeDir)) { [IO.Directory]::CreateDirectory($homeDir) | Out-Null }
    $stamp = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
    foreach ($line in $Lines) {
      [IO.File]::AppendAllText($logPath, ('{0} signature check: {1}' -f $stamp, $line) + [Environment]::NewLine)
    }
  } catch { }
}

$files = @(Get-ChildItem -LiteralPath $src -Filter '*.ps1' -File -ErrorAction SilentlyContinue | Sort-Object Name)
if (-not $files.Count) {
  $message = ('no scripts under {0}' -f $src)
  Write-Output ('BAD ' + $message)
  Write-Output ('SIGNATURE FAILED: ' + $message)
  Write-CheckLog @($message)
  exit 2
}

# A pin that is absent is not "any signer": only an explicit -CheckOnly
# -AnySigner may run without it, because that is the development-tree mode.
if (-not $expected -and -not $anySigner) {
  $message = 'no -ExpectedThumbprint pin; pass one, or -CheckOnly -AnySigner for the unsigned tree'
  Write-Output ('BAD ' + $message)
  Write-Output ('SIGNATURE FAILED: ' + $message)
  Write-CheckLog @($message)
  exit 2
}
if ($anySigner -and -not $CheckOnly) {
  $message = '-AnySigner is only accepted together with -CheckOnly'
  Write-Output ('BAD ' + $message)
  Write-Output ('SIGNATURE FAILED: ' + $message)
  Write-CheckLog @($message)
  exit 2
}

# REL-06: the loaded set must equal the signed set. The manifest is the signed
# set. It is optional only when the tree really has none (a working copy); a
# manifest that exists but cannot be read is a hard failure, not "no manifest".
$manifestPath = if ($Manifest) { [IO.Path]::GetFullPath($Manifest) } else { Join-Path $root 'SIGNATURES.txt' }
$haveManifest = [IO.File]::Exists($manifestPath)
$manifestHashes = @{}
$manifestProblem = ''
if ($haveManifest) {
  try {
    $rowPattern = '^(?<name>[^\\/]+?)\s{2}(?<thumb>\S+)\s{2}(?<timestamped>\S+)\s{2}(?<hash>[0-9a-fA-F]{64})\s*$'
    foreach ($line in [IO.File]::ReadAllLines($manifestPath, [Text.Encoding]::UTF8)) {
      $row = [regex]::Match($line, $rowPattern)
      if ($row.Success) { $manifestHashes[$row.Groups['name'].Value] = $row.Groups['hash'].Value.ToUpperInvariant() }
    }
    if (-not $manifestHashes.Count) { $manifestProblem = ('the signed manifest has no file rows: ' + $manifestPath) }
  } catch {
    $manifestProblem = ('the signed manifest is unreadable: ' + $_.Exception.Message)
  }
}

# A file is either OK (trusted expected signer), UNTRUSTED (expected signer but
# the chain is not trusted yet) or HARD (anything that means the release is not
# the signed release the launcher pinned). Untrusted files are only a soft
# failure when every single file is in that state.
$bad = New-Object System.Collections.ArrayList
$untrusted = New-Object System.Collections.ArrayList
$trustedCount = 0
foreach ($file in $files) {
  $why = ''
  try {
    $signature = Get-AuthenticodeSignature -LiteralPath $file.FullName
    if (-not $signature) {
      $why = 'unreadable'
    } elseif (-not $signature.SignerCertificate) {
      $status = [string]$signature.Status
      $why = if ($status -eq 'NotSigned') { 'missing signature' } else { $status }
    } else {
      $status = [string]$signature.Status
      $thumbprint = ([string]$signature.SignerCertificate.Thumbprint).ToUpperInvariant()
      if ($expected -and $thumbprint -ne $expected) {
        $why = 'signer ' + $thumbprint
      } elseif ($status -eq 'Valid') {
        $trustedCount++
      } elseif ($expected -and ($status -eq 'NotTrusted' -or $status -eq 'UnknownError')) {
        # Soft only with the pin: the signer is the expected one and only the
        # trust store lags. Without a pin this is just an unknown certificate
        # that happens to be untrusted, and that must stay a hard failure.
        [void]$untrusted.Add(('{0}: {1} (signer {2})' -f $file.Name, $status, $thumbprint))
      } else {
        $why = $status
      }
    }
  } catch {
    $why = 'check failed: ' + $_.Exception.Message
  }
  if ($why) { [void]$bad.Add(('{0}: {1}' -f $file.Name, $why)) }
}

# The signed set, both directions. A single deleted script used to disappear from
# the loop above without a trace, and a script added after signing was never
# checked at all.
if ($haveManifest) {
  if ($manifestProblem) {
    [void]$bad.Add($manifestProblem)
  } else {
    foreach ($name in @($manifestHashes.Keys | Sort-Object)) {
      $listed = Join-Path $src $name
      if (-not [IO.File]::Exists($listed)) {
        [void]$bad.Add(('{0}: listed in the signed manifest but missing from src' -f $name))
        continue
      }
      $listedHash = ''
      try { $listedHash = (Get-FileHash -LiteralPath $listed -Algorithm SHA256).Hash.ToUpperInvariant() } catch { }
      if ($listedHash -ne $manifestHashes[$name]) {
        [void]$bad.Add(('{0}: sha256 does not match the signed manifest' -f $name))
      }
    }
    foreach ($file in $files) {
      if (-not $manifestHashes.ContainsKey($file.Name)) {
        [void]$bad.Add(('{0}: not in the signed manifest' -f $file.Name))
      }
    }
  }
}

if ($bad.Count) {
  foreach ($reason in $bad) { Write-Output ('BAD ' + $reason) }
  # Untrusted expected-signer files are still hard here because at least one
  # other file failed: a partially readable release must not pass as soft.
  foreach ($reason in $untrusted) { Write-Output ('BAD ' + $reason + ' (not trusted)') }
  $failed = $bad.Count + $untrusted.Count
  $summary = ('SIGNATURE FAILED: {0} of {1} script(s) not valid/trusted; first failure: {2}' -f $failed, $files.Count, $bad[0])
  Write-Output $summary
  Write-Output 'Import code-signing.cer once (TRUST.md) or re-extract the release.'
  Write-CheckLog @($bad)
  Write-CheckLog @($untrusted)
  Write-CheckLog @($summary)
  exit 2
}

if ($untrusted.Count -and $trustedCount -gt 0) {
  # Mixed trusted and untrusted signatures cannot be a clean soft launch: the
  # same pinned certificate would be trusted for one file and not for another,
  # which means the chain state is ambiguous (for example a timestamp or an
  # expiry difference). Treat it as a hard failure.
  foreach ($reason in $untrusted) { Write-Output ('BAD ' + $reason + ' (untrusted; mixed with trusted files)') }
  $summary = ('SIGNATURE FAILED: mixed trusted and untrusted signatures; {0} of {1} script(s) untrusted; first: {2}' -f $untrusted.Count, $files.Count, $untrusted[0])
  Write-Output $summary
  Write-Output 'Import code-signing.cer once (TRUST.md) or re-extract the release.'
  Write-CheckLog @($untrusted)
  Write-CheckLog @($summary)
  exit 2
}

if ($untrusted.Count) {
  foreach ($reason in $untrusted) { Write-Output ('UNTRUSTED ' + $reason) }
  $signer = $expected
  if (-not $signer) { $signer = (Get-AuthenticodeSignature -LiteralPath $files[0].FullName).SignerCertificate.Thumbprint }
  $summary = ('UNTRUSTED: all {0} script(s) are signed by {1}, but that certificate is not trusted on this PC' -f $files.Count, $signer)
  Write-Output $summary
  Write-Output 'The scripts are intact; import code-signing.cer once (TRUST.md) to enable the AllSigned launch.'
  Write-CheckLog @($untrusted)
  Write-CheckLog @($summary)
  exit 3
}

$signer = $expected
if (-not $signer) { $signer = (Get-AuthenticodeSignature -LiteralPath $files[0].FullName).SignerCertificate.Thumbprint }
$manifestNote = if ($haveManifest) { ('{0} file(s) listed in the signed manifest' -f $manifestHashes.Count) } else { 'no manifest in this tree, signatures only' }
Write-Output ('SIGNATURE OK: {0} script(s) valid, signer {1}; {2}' -f $files.Count, $signer, $manifestNote)
Write-CheckLog @(('ok: {0} scripts, signer {1}; {2}' -f $files.Count, $signer, $manifestNote))
exit 0

# SIG # Begin signature block
# MIId6wYJKoZIhvcNAQcCoIId3DCCHdgCAQExDzANBglghkgBZQMEAgEFADB5Bgor
# BgEEAYI3AgEEoGswaTA0BgorBgEEAYI3AgEeMCYCAwEAAAQQH8w7YFlLCE63JNLG
# KX7zUQIBAAIBAAIBAAIBAAIBADAxMA0GCWCGSAFlAwQCAQUABCDZYhu5olPLq6V8
# rjrWP/hGf2iGo2OQK5ZneEItSl/Sj6CCF5AwggRSMIICuqADAgECAhAQIHK8NpRC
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
# CzEOMAwGCisGAQQBgjcCARUwLwYJKoZIhvcNAQkEMSIEIEkiBbtfk3E1smKNCtU0
# ySQ0kQptW3ztpUpqVJrMeT9KMA0GCSqGSIb3DQEBAQUABIIBgKQlOV5FybxiId/0
# gbZzeKkCPIFaeY/AlzoWs3VqqhbeSdx+A2SZ9r/d3JD5f+wZxlKuJtkdxVo1Yjfu
# EjE+qST5WlEV29lsR6KGgwfD1AIK+mNgjMVP7GCZXeQ8eIvHaIhoa1cKGabil892
# JaNHc+DWjd4eQcIpthjm+O8oZa/Vavh0xRzq2Er81Ia7gOY4ougxydGkTB8jjUZU
# UIe2CbD4SQl8W8LHT0OzY9hAxCpReo865kXGzg02FhfyKev9Jr+67LixLimfhEG1
# R5IGOLOgT6HW7SQI9GvEqqK1lCjCPxvUgdADGTKqljsgWuuxJg1JdncPWPd3kBnD
# SvP3+g0gu9jfsQmzIQNnIMldXGTMcO+vHTmZBFDpcbZbY7f69ayhlm07daR+6MkB
# zLUMqQWuhGBEL2Fu7PpDXPQqw96EYIJEuxnoaH/w0XXycqlJJR/w3KTFgLl7x4RB
# 67REx7y7uwCiOVehJh0B1OF0DTe1w824Gsa5lECzMNjTodcXPaGCAyYwggMiBgkq
# hkiG9w0BCQYxggMTMIIDDwIBATB9MGkxCzAJBgNVBAYTAlVTMRcwFQYDVQQKEw5E
# aWdpQ2VydCwgSW5jLjFBMD8GA1UEAxM4RGlnaUNlcnQgVHJ1c3RlZCBHNCBUaW1l
# U3RhbXBpbmcgUlNBNDA5NiBTSEEyNTYgMjAyNSBDQTECEAhP3DNPfkVO28MPj/mS
# GDUwDQYJYIZIAWUDBAIBBQCgaTAYBgkqhkiG9w0BCQMxCwYJKoZIhvcNAQcBMBwG
# CSqGSIb3DQEJBTEPFw0yNjExMjkxNjM1MzJaMC8GCSqGSIb3DQEJBDEiBCC+sWgR
# GQjVO5qm/SfLayPYGa+aSJBFntFk/vMrdT34CTANBgkqhkiG9w0BAQEFAASCAgAh
# aWBogjUiWxcl7yvp5xF2AxTp8oVnfZTAP+DB0BG5XMjBTzoCOTjmWI7CFMbfEA0B
# eYVNV6xJFUbWNIAeMdpVU/8YiF2t1QP6J6xEmFAgqA7dTJmck00zTThBHZ9jhDxG
# WHgyDDoUJmlwLrV4oyyPtpAy035u1GiVVz5VPf1l5ZPrWwrQ4rem5VZCZNyuTVmX
# ILfFFLZZENszId7/DoHRA11IlMrVR25EcPsRwLDoGg9nmnkulxk89utouOGt90GJ
# YZR5zca4ARJRkFUATvKIvyFqvEmhdCXjvLz1hWf3KFNluaFG6jzWnouN6sFpv35A
# Vizefhi7sSTB63QFxC97ZyfQlbhE6ZCsh7QVahTEZXMyE8mDC553RMlZ9lzJpYaI
# ECpeB8M+eGfjY9R7bWLKE0f0/LiYPyVHrvFUiy7jnnRI1LJsdO8Ml7Q0x0Dy5irZ
# IhI2jzipQSZOiYql2ZIuuEr6XynQgJQ20WDpEexEy4Oi+eHCafglYR3e+6jsj44P
# bTpw6U1W9MHQVIuNN4JJjWTg6h9+R5eNIS7ebRzGNdxunYteNfYjnibnBwZjbaRk
# bq8DJx0QMnOg74XwdGdMd9+lvJjy6vJWjqoMqfgXPjzc8vfU2Ha85+ZJmXu0kPzv
# VFgz9FtbIl5IZI26EO1VJa6Vsvj7JOjOT/vIVOdGsg==
# SIG # End signature block
