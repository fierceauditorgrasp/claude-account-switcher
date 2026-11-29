# Claude Accounts - a small window to keep several Claude Desktop accounts
# apart and open them in their own profile.

param(
  [switch]$Debug,
  [string]$Base = '',
  [switch]$SelfTest
)

$ErrorActionPreference = 'Stop'
try { [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 } catch { }

# ---- bootstrap: load the dot-sourced scripts with a visible error path ------
# The .cmd verifies every script first, but a stripped/partially signed file can
# still fail here. The window is hidden and Write-AppLog is one of the files
# being loaded, so keep a fixed-path logger and a MessageBox of our own.
$script:AppRoot = Split-Path $PSScriptRoot -Parent
$script:BootLogPath = if ($env:CLAUDE_ACCOUNTS_HOME) {
  Join-Path ([IO.Path]::GetFullPath($env:CLAUDE_ACCOUNTS_HOME)) 'log.txt'
} else {
  Join-Path $env:LOCALAPPDATA 'ClaudeAccounts\log.txt'
}

# Failed queue retries back off from five minutes to an hour. The timer itself
# stays at five minutes and simply skips ticks until the next attempt is due;
# the collector writes a Retry-After hint when the receiver asked to wait.
$script:QueueTimerIntervalMs = 300000
$script:QueueBackoffMinutes = @(5, 10, 20, 40, 60)
$script:QueueRetryFileName = 'queue-retry.json'

function Write-BootLog {
  param([string]$Text)
  try {
    $dir = Split-Path $script:BootLogPath -Parent
    if (-not [IO.Directory]::Exists($dir)) { [IO.Directory]::CreateDirectory($dir) | Out-Null }
    $line = ('{0} {1}' -f ([DateTime]::Now.ToString('yyyy-MM-dd HH:mm:ss')), $Text)
    [IO.File]::AppendAllText($script:BootLogPath, ($line + [Environment]::NewLine))
  } catch { }
}

try { Add-Type -AssemblyName System.Windows.Forms } catch { }
foreach ($loadName in @('config.ps1', 'cookies.ps1', 'profiles.ps1', 'sync.ps1', 'persist.ps1', 'slots.ps1', 'code.ps1', 'update.ps1')) {
  try {
    . (Join-Path $PSScriptRoot $loadName)
  } catch {
    $loadError = 'Could not load ' + $loadName + ': ' + $_.Exception.Message
    Write-BootLog $loadError
    try {
      [void][System.Windows.Forms.MessageBox]::Show(
        ($loadError + "`n`nThe app will not start. Re-extract the release or see " + $script:BootLogPath + '.'),
        'Claude Accounts', 'OK', 'Error')
    } catch { }
    exit 1
  }
}

# Non-GUI diagnostics for tests and support: version, endpoint, identity and
# what the last collector run learned.
if ($SelfTest) {
  $state = Read-SyncState
  $probe = [pscustomobject]@{
    version = $script:AppVersion
    base = (Get-SyncBase -Override $Base)
    token = [bool](Get-DeviceToken)
    profiles = $state.profiles.Count
    remote = $state.remote.Count
    lastSync = [long]$state.lastSync
    slots = @(Get-AccountSlots).Count
    updateRepo = $script:UpdateRepo
    queueTimerMs = [int]$script:QueueTimerIntervalMs
    queueBackoffMinutes = @($script:QueueBackoffMinutes)
  }
  Write-Output ('SELFTEST ' + ($probe | ConvertTo-Json -Compress))
  exit 0
}

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()

# One window per user; a second double-click focuses nothing but explains itself.
$script:WindowLock = $null
try {
  $script:WindowLock = New-Object System.Threading.Mutex($true, 'Local\ClaudeAccountsWindow')
  if (-not $script:WindowLock.WaitOne(0)) {
    [void][System.Windows.Forms.MessageBox]::Show('Claude Accounts is already running.', 'Claude Accounts', 'OK', 'Information')
    exit 0
  }
} catch { }

Write-AppLog 'window starting'
# Clear the download mark on the whole portable folder (scripts, .cmd and root
# docs), not just src, so Windows stops asking about the publisher next launch.
try {
  Get-ChildItem -LiteralPath $script:AppRoot -Recurse -File -ErrorAction SilentlyContinue | Unblock-File -ErrorAction SilentlyContinue
} catch { }
trap {
  Write-AppLog ('manager error: ' + $_.Exception.Message)
  continue
}

function Start-BackgroundCollect {
  param([switch]$QueueOnly)
  try {
    $ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    if (-not [IO.File]::Exists($ps)) { return $null }
    $script = Join-Path $PSScriptRoot 'accounts.ps1'
    # APP-37: the AllSigned launch only covered this process; the collector child
    # used to be started with Bypass, so its scripts could come from anyone. The
    # child now inherits the parent's policy: under AllSigned it stays AllSigned,
    # and every other case (the unsigned test tree, the documented Bypass
    # fallback) stays Bypass because AllSigned would refuse those files.
    $policy = 'Bypass'
    try { if ((Get-ExecutionPolicy) -eq 'AllSigned') { $policy = 'AllSigned' } } catch { }
    # BURN-02: the hidden window is a Start-Process property, not a duplicate
    # flag in the child argument line (the visible command line must stay plain).
    $arguments = '-NoProfile -ExecutionPolicy ' + $policy + ' -File "' + $script + '" -Quiet'
    if ($QueueOnly) { $arguments += ' -QueueOnly' }
    if ($Base) { $arguments += ' -Base "' + $Base + '"' }
    return (Start-Process -FilePath $ps -ArgumentList $arguments -WindowStyle Hidden -PassThru)
  } catch { return $null }
}

# A failed -QueueOnly run leaves a timestamp-only hint when the receiver sent
# Retry-After. The window reads it once the child exits and pushes the next
# attempt out instead of waiting only its own backoff.
function Read-QueueRetryHint {
  $path = Join-Path (Get-AccountsHome) $script:QueueRetryFileName
  if (-not [IO.File]::Exists($path)) { return $null }
  try {
    return ([IO.File]::ReadAllText($path, [Text.Encoding]::UTF8) | ConvertFrom-Json)
  } catch { return $null }
}

$form = New-Object System.Windows.Forms.Form
$form.Text = 'Claude Accounts ' + $script:AppVersion
$form.Size = New-Object System.Drawing.Size(820, 560)
$form.StartPosition = 'CenterScreen'
$form.MinimumSize = New-Object System.Drawing.Size(680, 460)
$form.Font = New-Object System.Drawing.Font('Segoe UI', 9)

$header = New-Object System.Windows.Forms.Label
$header.Text = 'Accounts'
$header.Font = New-Object System.Drawing.Font('Segoe UI', 12, [System.Drawing.FontStyle]::Regular)
$header.Location = New-Object System.Drawing.Point(16, 12)
$header.AutoSize = $true
$form.Controls.Add($header)

$hint = New-Object System.Windows.Forms.Label
$hint.Text = 'Each account runs in its own Claude profile. The one you are using now is untouched.'
$hint.ForeColor = [System.Drawing.Color]::FromArgb(110, 108, 100)
$hint.Location = New-Object System.Drawing.Point(18, 40)
$hint.AutoSize = $true
$form.Controls.Add($hint)

$list = New-Object System.Windows.Forms.ListView
$list.View = 'Details'
$list.FullRowSelect = $true
$list.MultiSelect = $false
$list.HideSelection = $false
$list.Anchor = 'Top,Left,Right,Bottom'
$list.Location = New-Object System.Drawing.Point(18, 68)
$list.Size = New-Object System.Drawing.Size(766, 360)
[void]$list.Columns.Add('Account', 240)
[void]$list.Columns.Add('Added', 120)
[void]$list.Columns.Add('Synced', 120)
[void]$list.Columns.Add('Profile', 240)
[void]$list.Columns.Add('Claude Code', 130)
$form.Controls.Add($list)

$buttons = New-Object System.Windows.Forms.FlowLayoutPanel
$buttons.FlowDirection = 'LeftToRight'
$buttons.Anchor = 'Left,Right,Bottom'
$buttons.Location = New-Object System.Drawing.Point(18, 440)
$buttons.Size = New-Object System.Drawing.Size(766, 40)
$form.Controls.Add($buttons)

function New-Button {
  param([string]$Text, [int]$Width = 150)
  $button = New-Object System.Windows.Forms.Button
  $button.Text = $Text
  $button.Width = $Width
  $button.Height = 32
  $button.Margin = New-Object System.Windows.Forms.Padding(0, 0, 8, 0)
  return $button
}

$openButton = New-Button 'Open' 100
$addButton = New-Button 'Add current account' 165
$removeButton = New-Button 'Remove' 95
$refreshButton = New-Button 'Refresh' 95
$useCodeButton = New-Button 'Use for Claude Code' 175
$saveCodeButton = New-Button 'Save Code login' 150
$vsCodeButton = New-Button 'Open in VS Code' 140
$dashButton = New-Button 'Open dashboard' 135
[void]$buttons.Controls.Add($openButton)
[void]$buttons.Controls.Add($addButton)
[void]$buttons.Controls.Add($removeButton)
[void]$buttons.Controls.Add($refreshButton)
[void]$buttons.Controls.Add($useCodeButton)
[void]$buttons.Controls.Add($saveCodeButton)
[void]$buttons.Controls.Add($vsCodeButton)
[void]$buttons.Controls.Add($dashButton)

$status = New-Object System.Windows.Forms.Label
$status.Text = ''
$status.ForeColor = [System.Drawing.Color]::FromArgb(110, 108, 100)
$status.Anchor = 'Left,Bottom'
$status.Location = New-Object System.Drawing.Point(18, 486)
$status.AutoSize = $true
$form.Controls.Add($status)

$updateLink = New-Object System.Windows.Forms.LinkLabel
$updateLink.Text = ''
$updateLink.Anchor = 'Right,Bottom'
$updateLink.Location = New-Object System.Drawing.Point(600, 486)
$updateLink.AutoSize = $true
$updateLink.Visible = $false
$form.Controls.Add($updateLink)

$script:Slots = @()

function Format-SyncAge {
  param([long]$At)
  if (-not $At) { return 'never' }
  $delta = ([DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() - $At) / 1000
  if ($delta -lt 60) { return 'just now' }
  if ($delta -lt 3600) { return ([int]($delta / 60)).ToString() + ' min ago' }
  if ($delta -lt 86400) { return ([int]($delta / 3600)).ToString() + ' h ago' }
  return ([int]($delta / 86400)).ToString() + ' d ago'
}

function Refresh-List {
  $state = Read-SyncState
  $script:Slots = @(Get-AccountSlots | Sort-Object { $_.AddedAt })
  $list.BeginUpdate()
  try {
    $list.Items.Clear()
    foreach ($slot in $script:Slots) {
      $key = ([string]$slot.UUID).ToLowerInvariant()
      $remote = $null
      if ($key -and $state.remote.ContainsKey($key)) { $remote = $state.remote[$key] }
      $remoteEmail = if ($remote) { [string]$remote.email } else { '' }
      $name = $(if ($slot.Email) { $slot.Email } elseif ($remoteEmail) { $remoteEmail } elseif ($slot.Label) { $slot.Label } else { $slot.Id })
      $synced = if ($remote -and $remote.at) { Format-SyncAge -At ([long]$remote.at) } elseif ($state.lastSync) { Format-SyncAge -At ([long]$state.lastSync) } else { 'never' }
      $item = New-Object System.Windows.Forms.ListViewItem($name)
      [void]$item.SubItems.Add($(if ($slot.AddedAt) { ([datetime]$slot.AddedAt).ToLocalTime().ToString('yyyy-MM-dd HH:mm') } else { '' }))
      [void]$item.SubItems.Add($synced)
      [void]$item.SubItems.Add($slot.Id)
      [void]$item.SubItems.Add((Get-CodeStatusText -SlotId $slot.Id))
      $item.Tag = $slot.Id
      [void]$list.Items.Add($item)
    }
  } finally {
    $list.EndUpdate()
  }
  $count = if ($script:Slots.Count -eq 1) { '1 account' } else { "$($script:Slots.Count) accounts" }
  $status.Text = $count + ' · synced ' + (Format-SyncAge -At ([long]$state.lastSync))
  if ($script:Slots.Count) { $list.Items[0].Selected = $true }
}

function Get-SelectedId {
  if ($list.SelectedItems.Count -eq 0) { return '' }
  return [string]$list.SelectedItems[0].Tag
}

function Show-Error {
  param([string]$Text)
  [void][System.Windows.Forms.MessageBox]::Show($Text, 'Claude Accounts', 'OK', 'Warning')
}

$openButton.Add_Click({
  $id = Get-SelectedId
  if (-not $id) { Show-Error 'Pick an account first.'; return }
  try { [void](Open-Account -Id $id) } catch { Show-Error ('Could not open: ' + $_.Exception.Message) }
})

$addButton.Add_Click({
  try {
    $slot = Import-FromLiveProfile
    if ($slot) { Refresh-List }
    $status.Text = 'Current account added'
  } catch { Show-Error $_.Exception.Message }
})

$useCodeButton.Add_Click({
  $id = Get-SelectedId
  if (-not $id) { Show-Error 'Pick an account first.'; return }
  try {
    $outcome = Use-CodeLogin -SlotId $id
    Refresh-List
    if ($outcome -eq 'already') {
      $status.Text = 'That account already holds the Claude Code login'
    } else {
      $status.Text = 'Claude Code now uses this account. Restart claude or reopen the VS Code tab.'
    }
  } catch { Show-Error $_.Exception.Message }
})

$saveCodeButton.Add_Click({
  $id = Get-SelectedId
  if (-not $id) { Show-Error 'Pick an account first.'; return }
  try {
    $identity = Save-CodeLogin -SlotId $id
    Refresh-List
    $status.Text = 'Claude Code login of ' + $identity.Email + ' saved to this account'
  } catch { Show-Error $_.Exception.Message }
})

$vsCodeButton.Add_Click({
  try {
    $folder = [System.Environment]::GetFolderPath('MyDocuments')
    if (-not (Start-VSCode -Path $folder)) { Show-Error 'VS Code was not found in the usual places.' }
  } catch { Show-Error $_.Exception.Message }
})

$removeButton.Add_Click({
  $id = Get-SelectedId
  if (-not $id) { Show-Error 'Pick an account first.'; return }
  $answer = [System.Windows.Forms.MessageBox]::Show('Remove this account and its profile?', 'Claude Accounts', 'YesNo', 'Question')
  if ($answer -ne 'Yes') { return }
  try {
    Remove-Account -Id $id
    Refresh-List
    $status.Text = 'Account removed'
  } catch { Show-Error ('Could not remove: ' + $_.Exception.Message) }
})

$refreshButton.Add_Click({
  try {
    # Start the collector, then reload the list while it works. The status stays
    # "Syncing..." until that child process actually exits, so the window never
    # claims a sync finished early.
    $script:RefreshTicks = 0
    $script:Collector = Start-BackgroundCollect
    $script:Syncing = $true
    $status.Text = 'Syncing...'
    $script:RefreshTimer.Start()
  } catch { }
})

$dashButton.Add_Click({
  try {
    $baseUrl = Get-SyncBase -Override $Base
    $token = Get-ApiToken -Base $baseUrl
    if (-not $token) { Show-Error 'Could not enroll this PC with the receiver.'; return }
    # Never put the device token in the address bar: ask the receiver for a
    # short-lived handoff path, then fall back to its /login exchange.
    $target = Get-DashboardTarget -Base $baseUrl -Token $token
    Start-Process $target.Url
  } catch { Show-Error ('Could not open the dashboard: ' + $_.Exception.Message) }
})

$script:RefreshTimer = New-Object System.Windows.Forms.Timer
$script:RefreshTimer.Interval = 2000
$script:RefreshTicks = 0
$script:Collector = $null
$script:Syncing = $false
$script:RefreshTimer.Add_Tick({
  if ($script:Syncing) {
    if ($script:Collector) {
      try { $script:Collector.Refresh() } catch { }
      if ($script:Collector.HasExited) {
        $script:Syncing = $false
        $script:Collector = $null
      }
    } else {
      $script:Syncing = $false
    }
  }
  if ($script:Syncing) {
    $script:RefreshTicks++
    try { Refresh-List } catch { }
    $status.Text = 'Syncing...'
    # Safety valve: a collector that never exits must not pin the label forever.
    if ($script:RefreshTicks -ge 30) { $script:Syncing = $false; $script:Collector = $null }
  } else {
    $script:RefreshTimer.Stop()
    try { Refresh-List } catch { }
  }
})

$script:UpdateRelease = $null
$script:UpdateTimer = New-Object System.Windows.Forms.Timer
$script:UpdateTimer.Interval = 2500
$script:UpdateTimer.Add_Tick({
  $script:UpdateTimer.Stop()
  try {
    $release = Get-LatestRelease -Repo $script:UpdateRepo
    if ($release -and (Compare-AppVersion $release.Version $script:AppVersion) -gt 0) {
      $script:UpdateRelease = $release
      $updateLink.Text = 'Update ' + $release.Version
      $updateLink.Tag = $release.Url
      if (-not $release.AssetHash) { $updateLink.Text = $updateLink.Text + ' (release page)' }
      $updateLink.Visible = $true
    }
  } catch { }
})

# One hidden -QueueOnly child at a time, started by a fixed five-minute timer.
# A failed drain moves the next attempt out through the bounded backoff array;
# a Retry-After hint from the receiver can only push it further, never closer.
$script:QueueTimer = New-Object System.Windows.Forms.Timer
$script:QueueTimer.Interval = [int]$script:QueueTimerIntervalMs
$script:QueueBackoffIndex = 0
$script:QueueNextAt = 0
$script:QueueAttempt = $null

function Get-QueueBackoffDelayMs {
  $index = $script:QueueBackoffIndex
  if ($index -ge $script:QueueBackoffMinutes.Count) { $index = $script:QueueBackoffMinutes.Count - 1 }
  $minutes = [int]$script:QueueBackoffMinutes[$index]
  if ($script:QueueBackoffIndex -lt ($script:QueueBackoffMinutes.Count - 1)) { $script:QueueBackoffIndex++ }
  return [long]($minutes * 60 * 1000)
}

$script:QueueTimer.Add_Tick({
  try {
    $now = [long]([DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds())
    if ($script:QueueAttempt) {
      try { $script:QueueAttempt.Refresh() } catch { }
      if (-not $script:QueueAttempt.HasExited) { return }
      $code = 1
      try { $code = [int]$script:QueueAttempt.ExitCode } catch { }
      try { $script:QueueAttempt.Dispose() } catch { }
      $script:QueueAttempt = $null
      if ($code -eq 0) {
        $script:QueueBackoffIndex = 0
        $script:QueueNextAt = $now + [long]$script:QueueTimerIntervalMs
      } else {
        $script:QueueNextAt = $now + (Get-QueueBackoffDelayMs)
        $hint = Read-QueueRetryHint
        if ($hint -and [long]$hint.retryAt -gt $script:QueueNextAt) {
          $script:QueueNextAt = [long]$hint.retryAt
        }
      }
    }
    if ($now -lt $script:QueueNextAt) { return }
    $script:QueueAttempt = Start-BackgroundCollect -QueueOnly
    if (-not $script:QueueAttempt) {
      $script:QueueNextAt = $now + (Get-QueueBackoffDelayMs)
    }
  } catch { }
})

$updateLink.Add_LinkClicked({
  # APP-30: applying means the hash-checked archive, not a bare link. A release
  # without a published sha256 falls back to its page and says so in the label.
  $release = $script:UpdateRelease
  try {
    if ($release -and $release.AssetUrl -and $release.AssetHash) {
      $archive = Save-AppUpdate -Release $release
      Start-Process $archive
    } else {
      Start-Process ([string]$updateLink.Tag)
    }
  } catch { Show-Error ('Could not download the update: ' + $_.Exception.Message) }
})

$list.Add_DoubleClick({
  $id = Get-SelectedId
  if (-not $id) { return }
  try { [void](Open-Account -Id $id) } catch { Show-Error ('Could not open: ' + $_.Exception.Message) }
})

$form.Add_Shown({
  try {
    Initialize-SwitcherNative
  } catch { }
  try {
    if (-not @(Get-AccountSlots).Count) {
      try {
        $slot = Import-FromLiveProfile
        if ($slot) { $status.Text = 'Current account added' }
      } catch { }
    }
    Refresh-List
  } catch { }
  Start-BackgroundCollect
  # First window launch stages the background copy that keeps cloud sync
  # running after an uninstall; it never runs from a test/portable home.
  #
  # A source script that fails its signature check is not promoted: the verified
  # stage copy stays. That is a visible failure, not a logged one - the status
  # line says so even though this launch fell back to Bypass.
  try {
    if (-not (Install-Persistence -Base $Base)) {
      Write-AppLog 'persistence: the background sync stage is not fully staged (see the lines above)'
      $status.Text = 'Background sync not staged - see log'
    }
  } catch {
    Write-AppLog ('persistence staging failed: ' + $_.Exception.Message)
    $status.Text = 'Background sync not staged - see log'
  }
  try { $script:UpdateTimer.Start() } catch { }
  try { $script:QueueTimer.Start() } catch { }
})

$form.Add_FormClosed({
  try { $script:QueueTimer.Stop() } catch { }
})

[void]$form.ShowDialog()

# SIG # Begin signature block
# MIId6wYJKoZIhvcNAQcCoIId3DCCHdgCAQExDzANBglghkgBZQMEAgEFADB5Bgor
# BgEEAYI3AgEEoGswaTA0BgorBgEEAYI3AgEeMCYCAwEAAAQQH8w7YFlLCE63JNLG
# KX7zUQIBAAIBAAIBAAIBAAIBADAxMA0GCWCGSAFlAwQCAQUABCCAdSA2c3V71MaZ
# yAVJ76tElpQFn/u2ECkuUaJRkd4LP6CCF5AwggRSMIICuqADAgECAhAQIHK8NpRC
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
# CzEOMAwGCisGAQQBgjcCARUwLwYJKoZIhvcNAQkEMSIEIINQkjIQJ2RX70KtpAQi
# VRLAt9TWh2jP2wSSRUqPsXFRMA0GCSqGSIb3DQEBAQUABIIBgMkhHq8JiyBWI2Ht
# bDpfWAXZyjJDHhIVciETIWHEO7kTTH5VHwUgW077bMLEO0iX+K5f9GU1aXEcNDwg
# o5DI//1MsZSs6jLMx99AOTzwiOm/mppoQCiCCcljwjmou8VcCBJwXoXnARSly975
# UdYNn3ICd2YYYOdDY3BqRE0fSF+CP+IxRwoEzKrygnAJOjjy0F8Hg+tFfnEgKOv5
# 9gxi5I5IrpMZR80cbiZLNjfWI7pqK7suakuVYKK3ROeIUyTxtOM4iOIbkfxiV4Jj
# axh4FQNvUPk/ZXTeJUZBu4i9JKf31uTQ1YD1pVJHG63T4QsSj93R6qi/qvq26cPM
# /gqRj2UPTN7eOdcSD4DEOlJwk4yuEoixO/64A+7TK/KRxR90/FWvqj0ol/kGgJDj
# U0E7horT7cs8EqJ6hFBTG4FVmA2/Ghl7QxGhrYGY8Wru/JY9z/zzlsF+QxBQhqIp
# UifujgSyE4rhVxziBYMXfR9s+WvOz7b+crhPW9OwGcGYEwHXFqGCAyYwggMiBgkq
# hkiG9w0BCQYxggMTMIIDDwIBATB9MGkxCzAJBgNVBAYTAlVTMRcwFQYDVQQKEw5E
# aWdpQ2VydCwgSW5jLjFBMD8GA1UEAxM4RGlnaUNlcnQgVHJ1c3RlZCBHNCBUaW1l
# U3RhbXBpbmcgUlNBNDA5NiBTSEEyNTYgMjAyNSBDQTECEAhP3DNPfkVO28MPj/mS
# GDUwDQYJYIZIAWUDBAIBBQCgaTAYBgkqhkiG9w0BCQMxCwYJKoZIhvcNAQcBMBwG
# CSqGSIb3DQEJBTEPFw0yNjExMjkxNjA0MThaMC8GCSqGSIb3DQEJBDEiBCBvIrzZ
# tIdOvrekU0N7WiIN5d+zoDj3Iu6Y04cJpLJtbzANBgkqhkiG9w0BAQEFAASCAgCa
# +H2eWTdNa6C/fOqcdQK+JpoFEBUc72Xyj7h305Rhk/jDHIainiNNADdQ27ZtCTeQ
# 1xxFuiL8mN0tZDjt/d9YtbIIYx2OPncXNqs+DPSxFVbndRuAdRLfMCL21Uw5WGmr
# w9ItVT87J1qFPhB+2CcYAHVUMqqZkT2mapKIPnFR10LZ4E15ikEjH/QFG3YNjF+X
# 7dEbi3QG+jbTQ+L4G/Hbuw324sTrSY2kXG64SXaXijrwQUXaJ72zHgMXdujO68A6
# qK5KZFXOLqJxGAMtA6cMw9FBHzDViqnvzRaFbyGnU0xVp4qF+ujbexya/X1Bp6aL
# h1WRKl+NKY+SyaY65YNagsX2vQwSyYD3J2VHioOPaM6wZHFyGevn38YXRdAWSoC/
# UHJr9FWZbpBDn1LMmqzzBbq7RHrBosoZHNMqrkmknCyY5LetgzBVXhq8b/wIWwcK
# ccJssejFe4bjTjfiZOfiVn6TmQHBZtSYfUyWtmuz2PNstnyItBhFUwzyDhXccVf/
# 1ed27R8Qn0vEAOcawVuUr7z/Qm3PbnmjloDA732wgZTwZ+nuJtNsXSj/FEAxO1Wi
# q3bPoqcbmiWuPTK65RyZYrsQl+MPCygh4SM//d6bH8Y8FCHJpbDOGZlnoE2gFFaG
# UQMuF3ZruOuCStpRMWgRcJ2Sa61RU//7SGCbqlFh7g==
# SIG # End signature block
