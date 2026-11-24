# Shows a Windows toast for lua/baseline/claudenotify.lua.
#
# Input is JSON in $env:CLAUDE_TOAST: { title, body, tag }. Toasts with the same
# tag replace each other, so one Claude session never stacks up several.
#
# Toasts are sent under their own AppUserModelID ("Claude Code" in the toast
# header and in Settings > System > Notifications, where you can mute it or
# change how it shows). It's registered under HKCU on first use; to remove it,
# delete HKCU:\Software\Classes\AppUserModelId\Baseline.ClaudeCode.

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

$appId = 'Baseline.ClaudeCode'
$key = "HKCU:\Software\Classes\AppUserModelId\$appId"
if (-not (Test-Path $key)) {
    New-Item -Path $key -Force | Out-Null
    New-ItemProperty -Path $key -Name DisplayName -Value 'Claude Code' -PropertyType String | Out-Null
    New-ItemProperty -Path $key -Name ShowInSettings -Value 1 -PropertyType DWord | Out-Null
}

$t = $env:CLAUDE_TOAST | ConvertFrom-Json
$title = [System.Security.SecurityElement]::Escape([string]$t.title)
$body = [System.Security.SecurityElement]::Escape([string]$t.body)

$null = [Windows.UI.Notifications.ToastNotificationManager, Windows.UI.Notifications, ContentType = WindowsRuntime]
$null = [Windows.Data.Xml.Dom.XmlDocument, Windows.Data.Xml.Dom.XmlDocument, ContentType = WindowsRuntime]

$xml = New-Object Windows.Data.Xml.Dom.XmlDocument
$xml.LoadXml(@"
<toast>
  <visual>
    <binding template="ToastGeneric">
      <text>$title</text>
      <text>$body</text>
    </binding>
  </visual>
</toast>
"@)

$toast = New-Object Windows.UI.Notifications.ToastNotification $xml
if ($t.tag) {
    $toast.Tag = [string]$t.tag
    $toast.Group = 'claude'
}
[Windows.UI.Notifications.ToastNotificationManager]::CreateToastNotifier($appId).Show($toast)
