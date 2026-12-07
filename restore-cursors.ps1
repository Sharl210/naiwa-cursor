$ErrorActionPreference = 'Stop'

$schemeName = 'NaiwaCursors'
$scriptRoot = Split-Path -Parent $MyInvocation.MyCommand.Path
$installDir = Join-Path $env:LOCALAPPDATA 'Microsoft\Windows\Cursors\NaiwaCursors'
$previousFile = Join-Path $installDir 'previous-base-size.txt'
$restoreSize = 32
$roles = @('Arrow','Help','AppStarting','Wait','Crosshair','IBeam','NWPen','No','SizeNS','SizeWE','SizeNWSE','SizeNESW','SizeAll','UpArrow','Hand','Pin','Person')

$systemSchemesPath = 'SOFTWARE\Microsoft\Windows\CurrentVersion\Control Panel\Cursors\Schemes'
$systemSchemes = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey($systemSchemesPath, $false)
if ($null -eq $systemSchemes) { throw 'Windows default cursor scheme was not found.' }
try { $scheme = [string]$systemSchemes.GetValue('Windows Aero') } finally { $systemSchemes.Close() }
if ([string]::IsNullOrWhiteSpace($scheme)) { throw 'Windows Aero cursor scheme is unavailable.' }
$paths = $scheme.Split([char]',')
if ($paths.Length -lt $roles.Length) { throw 'Windows default cursor scheme is incomplete.' }

$cursorKey = [Microsoft.Win32.Registry]::CurrentUser.CreateSubKey('Control Panel\Cursors')
if ($null -eq $cursorKey) { throw 'Could not open the current user cursor settings.' }
try {
    $cursorKey.SetValue('', 'Windows Aero', [Microsoft.Win32.RegistryValueKind]::String)
    for ($i = 0; $i -lt $roles.Length; $i++) {
        $cursorKey.SetValue($roles[$i], $paths[$i], [Microsoft.Win32.RegistryValueKind]::String)
    }
    $cursorKey.SetValue('Scheme Source', 2, [Microsoft.Win32.RegistryValueKind]::DWord)

    # 把安装前的指针基准大小写回去，否则自定义尺寸会残留。
    if (Test-Path -LiteralPath $previousFile) {
        $restored = 0
        $text = (Get-Content -LiteralPath $previousFile -Raw).Trim()
        if ([int]::TryParse($text, [ref]$restored) -and $restored -ge 16 -and $restored -le 256) {
            $cursorKey.SetValue('CursorBaseSize', $restored, [Microsoft.Win32.RegistryValueKind]::DWord)
            $restoreSize = $restored
        }
    }
} finally { $cursorKey.Close() }

$userSchemes = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey('Control Panel\Cursors\Schemes', $true)
if ($null -ne $userSchemes) {
    try { $userSchemes.DeleteValue($schemeName, $false) } finally { $userSchemes.Close() }
}

if (-not ('CursorReload' -as [type])) {
    Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public static class CursorReload {
    [DllImport("user32.dll", EntryPoint="SystemParametersInfoW", SetLastError=true)]
    public static extern bool Apply(uint action, uint parameter, IntPtr data, uint flags);
}
"@
}
# 可访问性档位也要跟着还原，否则它会盖住 CursorBaseSize。
try {
    if ($restoreSize -ge 32) {
        $accessStep = [int][math]::Round(($restoreSize - 32) / 16.0) + 1
    }
    else {
        $accessStep = 1
    }
    if ($accessStep -lt 1) { $accessStep = 1 }
    if ($accessStep -gt 15) { $accessStep = 15 }
    $accessKey = [Microsoft.Win32.Registry]::CurrentUser.CreateSubKey('Software\Microsoft\Accessibility')
    if ($null -ne $accessKey) {
        try {
            $accessKey.SetValue('CursorSize', $accessStep, [Microsoft.Win32.RegistryValueKind]::DWord)
        } finally { $accessKey.Close() }
    }
} catch { }

# 与安装一致：0x2029 带像素值才会按新尺寸重建光标缓存，0x57 只重载文件。
try { [CursorReload]::Apply(0x2029, 0, [IntPtr]$restoreSize, 1) | Out-Null } catch { }
if (-not [CursorReload]::Apply(0x57, 0, [IntPtr]::Zero, 2)) { throw 'Cursor refresh failed.' }

# 清理安装目录，下次安装会重新记录基准大小。
if (Test-Path -LiteralPath $installDir) {
    Remove-Item -LiteralPath $installDir -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host 'Windows default cursor scheme restored.'
