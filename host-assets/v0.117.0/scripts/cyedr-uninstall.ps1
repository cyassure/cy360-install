#Requires -Version 5.1
<#
.SYNOPSIS
    CyAssure 360 — CyEDR Agent FORCE Uninstaller for Windows

.DESCRIPTION
    Removes CyEDR completely from this Windows endpoint: stops and deletes
    the CyEDRAgent service, Sysmon64, the tray scheduled task, the
    PowerShell Script Block Logging policy, and every file/directory
    cyedr-install.ps1 ever created — so a subsequent install starts clean.

    This is destructive and irreversible on this host. Local logs,
    quarantined files, and IOC/policy state are deleted. The agent's
    platform-side history (past detections, alerts, cases) is NOT touched —
    only local endpoint state. Every step is best-effort: a missing
    service/file is not a failure, and later steps still run even if an
    earlier one errors.

.PARAMETER Force
    Required switch — confirms you intend to force-remove CyEDR.

.EXAMPLE
    $u="https://cy360.example.com/api/edr/installer/uninstall-win"
    $f="$env:TEMP\cyedr-uninstall.ps1"
    Invoke-WebRequest -Uri $u -OutFile $f -UseBasicParsing
    & $f -Force
#>
[CmdletBinding()]
param(
    [switch]$Force
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Continue"   # force uninstall: keep going even if one step fails
$ProgressPreference    = "SilentlyContinue"

$EdrHome   = "C:\Program Files\CyAssure\edr"
$TrayHome  = "C:\Program Files\CyAssure\edr-tray"
$SysmonDir = "C:\Program Files\CyAssure\sysmon"
$IpcDir    = "C:\Program Files\CyAssure\edr-ipc"
# The installer unpacks nssm here (not on PATH) to run the agent as a service.
$NssmDir   = "C:\Program Files\CyAssure\nssm"

function Write-CyInfo  { param($m) Write-Host "[CyEDR] $m"  -ForegroundColor Cyan }
function Write-CyOk    { param($m) Write-Host "[CyEDR] $m"  -ForegroundColor Green }
function Write-CyWarn  { param($m) Write-Host "[CyEDR] WARN: $m" -ForegroundColor Yellow }
function Write-CyError { param($m) Write-Host "[CyEDR] ERROR: $m" -ForegroundColor Red; exit 1 }

function Assert-Admin {
    $id = [System.Security.Principal.WindowsIdentity]::GetCurrent()
    $p  = New-Object System.Security.Principal.WindowsPrincipal($id)
    if (-not $p.IsInRole([System.Security.Principal.WindowsBuiltInRole]::Administrator)) {
        Write-CyError "This script must run as Administrator. Right-click PowerShell -> 'Run as Administrator'."
    }
}

if (-not $Force) {
    Write-CyError "Refusing to run without -Force (this permanently removes CyEDR and all local agent state)"
}

Assert-Admin

# ── Tamper protection gate (2026-09-15) ──────────────────────────────────────
# tamper_protection.protect_uninstall was declared in POLICY_DEFAULTS
# (defaulting true) and exposed as its own live portal toggle, but this
# script never checked it — a -Force uninstall always proceeded regardless
# of policy, confirmed by grep before this fix (same gap cyedr-uninstall.sh
# had). Checked here, before anything is stopped or removed, by shelling
# out to the agent binary's own --verify-tamper-password-uninstall mode —
# a one-shot local password check reusing the exact bcrypt/lockout logic
# the tray's Stop/Exit action already gates on
# (internal/response/tamper.go's VerifyTamperPasswordForUninstall). If the
# agent binary or config.json is missing, the gate is skipped — nothing to
# verify against.
$AgentBin = "$EdrHome\cyedr-agent.exe"
if ((Test-Path $AgentBin) -and (Test-Path "$EdrHome\config.json")) {
    if ([Environment]::UserInteractive -and -not [Console]::IsInputRedirected) {
        $securePwd = Read-Host -Prompt "This host has tamper protection configured. If it requires a password to uninstall, enter it now (leave blank if none)" -AsSecureString
        $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($securePwd)
        $tamperPassword = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr)
        [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr)
    } else {
        # Non-interactive invocation: no console to prompt on. Pass an empty
        # password through the same gate rather than skipping it silently —
        # a host with protect_uninstall=true and a real password set
        # correctly rejects an empty guess below, so this can't bypass the
        # gate, only fail it the same way a wrong guess would.
        $tamperPassword = ""
    }
    $tamperDetail = $tamperPassword | & $AgentBin --config "$EdrHome\config.json" --verify-tamper-password-uninstall 2>&1
    $tamperStatus = $LASTEXITCODE
    Remove-Variable tamperPassword -ErrorAction SilentlyContinue
    if ($tamperStatus -ne 0) {
        Write-CyError "Tamper protection blocked this uninstall: $tamperDetail"
    }
    if ($tamperDetail -ne "no admin password configured") {
        Write-CyOk "Tamper protection: $tamperDetail"
    }
}

Write-Host ""
Write-Host "[CyEDR] Force-uninstalling CyEDR from this Windows host..." -ForegroundColor Cyan

# ── Kill any running CyEDR/tray processes first ──────────────────────────────
Get-Process -Name "cyedr-agent","cyedr-tray" -ErrorAction SilentlyContinue |
    Stop-Process -Force -ErrorAction SilentlyContinue
Write-CyOk "Any running CyEDR processes killed"

# ── Stop + remove the CyEDRAgent service ─────────────────────────────────────
$svc = Get-Service -Name "CyEDRAgent" -ErrorAction SilentlyContinue
if ($svc) {
    Stop-Service -Name "CyEDRAgent" -Force -ErrorAction SilentlyContinue
    $nssm = Get-Command "nssm" -ErrorAction SilentlyContinue
    $nssmPath = if ($nssm) { $nssm.Source } else {
        Get-ChildItem -LiteralPath $NssmDir -Filter "nssm.exe" -Recurse -ErrorAction SilentlyContinue |
            Select-Object -First 1 -ExpandProperty FullName
    }
    if ($nssmPath) { & $nssmPath remove CyEDRAgent confirm 2>&1 | Out-Null }
    sc.exe delete CyEDRAgent | Out-Null
    Write-CyOk "CyEDRAgent service removed"
} else {
    Write-CyInfo "CyEDRAgent service not present"
}
# Only CyEDR's own copy of nssm: another product's nssm services are left alone.
# A copy still running blocks deleting its folder and the next install.
Get-CimInstance Win32_Process -Filter "Name='nssm.exe'" -ErrorAction SilentlyContinue |
    Where-Object { $_.ExecutablePath -and $_.ExecutablePath.StartsWith($NssmDir, [StringComparison]::OrdinalIgnoreCase) } |
    ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }

# ── Stop + remove Sysmon64 (installed by CyEDR on this platform) ─────────────
$sysmonExe = "$SysmonDir\Sysmon64.exe"
$sysmonSvc = Get-Service -Name "Sysmon64" -ErrorAction SilentlyContinue
if ($sysmonSvc) {
    if (Test-Path $sysmonExe) {
        & $sysmonExe -u force 2>&1 | Out-Null
    } else {
        Stop-Service -Name "Sysmon64" -Force -ErrorAction SilentlyContinue
        sc.exe delete Sysmon64 | Out-Null
    }
    Write-CyOk "Sysmon64 removed"
} else {
    Write-CyInfo "Sysmon64 service not present"
}

# ── Remove tray scheduled task ────────────────────────────────────────────────
Unregister-ScheduledTask -TaskName "CyEDR Tray" -Confirm:$false -ErrorAction SilentlyContinue
foreach ($task in @("CyEDR-AutoUpdate", "CyEDR-DeepScan", "CyEDR-RansomwareSnapshot")) {
    Unregister-ScheduledTask -TaskName $task -Confirm:$false -ErrorAction SilentlyContinue
}
# Decoy files the ransomware detector planted in each user's folders.
Get-ChildItem "$env:SystemDrive\Users\*\*\.~cyassure-decoy-*" -Force -File -ErrorAction SilentlyContinue |
    Remove-Item -Force -ErrorAction SilentlyContinue
# The agent's folder is gone, so its attack surface exemption goes too.
Remove-MpPreference -AttackSurfaceReductionOnlyExclusions $EdrHome -ErrorAction SilentlyContinue
# What policies applied to this endpoint: a removed agent must not leave USB
# disks read-only, firewall rules blocking traffic or domains sinkholed.
$rsd = "HKLM:\SOFTWARE\Policies\Microsoft\Windows\RemovableStorageDevices"
Remove-ItemProperty -Path $rsd -Name "Deny_All" -ErrorAction SilentlyContinue
Remove-ItemProperty -Path "$rsd\{53f5630d-b6bf-11d0-94f2-00a0c91efb8b}" -Name "Deny_Write" -ErrorAction SilentlyContinue
# The rest of device control, put back the way the agent's own "allow" does
# (found left blocked after uninstall on the Windows test VM, 2026-11-07).
Remove-ItemProperty -Path "$rsd\{53f56308-b6bf-11d0-94f2-00a0c91efb8b}" -Name "Deny_Read", "Deny_Write" -ErrorAction SilentlyContinue  # CD/DVD
Remove-ItemProperty -Path "HKLM:\SOFTWARE\Policies\Microsoft\Camera" -Name "AllowCamera" -ErrorAction SilentlyContinue
Remove-ItemProperty -Path "HKLM:\SOFTWARE\Policies\Microsoft\Windows\AppPrivacy" -Name "LetAppsAccessMicrophone" -ErrorAction SilentlyContinue
Get-PnpDevice -Class Bluetooth -PresentOnly -ErrorAction SilentlyContinue |
    Where-Object { $_.InstanceId -notmatch '^BTH' -and $_.ConfigManagerErrorCode -eq 22 } |
    Enable-PnpDevice -Confirm:$false -ErrorAction SilentlyContinue
Get-NetAdapter -Physical -ErrorAction SilentlyContinue |
    Where-Object { $_.NdisPhysicalMedium -eq 9 -and $_.Status -eq "Disabled" } |
    Enable-NetAdapter -Confirm:$false -ErrorAction SilentlyContinue
if (Get-Command netsh -ErrorAction SilentlyContinue) {
    $prevPref = $ErrorActionPreference; $ErrorActionPreference = "Continue"
    netsh wlan delete filter permission=denyall networktype=infrastructure *> $null
    $ErrorActionPreference = $prevPref
}
Get-CimInstance Win32_Printer -ErrorAction SilentlyContinue | Where-Object { $_.PrinterState -band 1 } |
    ForEach-Object { Invoke-CimMethod -InputObject $_ -MethodName Resume -ErrorAction SilentlyContinue | Out-Null }
$prevPref = $ErrorActionPreference; $ErrorActionPreference = "Continue"
# Reset the firewall default only if CyEDR's rules were in force: otherwise it
# is the customer's own setting.
if (Get-NetFirewallRule -DisplayName "CyEDR-Policy", "CyEDR-Isolation" -ErrorAction SilentlyContinue) {
    netsh advfirewall firewall delete rule name=CyEDR-Policy *> $null
    netsh advfirewall firewall delete rule name=CyEDR-Isolation *> $null
    netsh advfirewall set allprofiles firewallpolicy "blockinbound,allowoutbound" *> $null
}
$ErrorActionPreference = $prevPref
$hostsFile = "$env:SystemRoot\System32\drivers\etc\hosts"
if (Select-String -Path $hostsFile -Pattern "BEGIN CyEDR-SINKHOLE" -Quiet -ErrorAction SilentlyContinue) {
    $hostsText = [IO.File]::ReadAllText($hostsFile)
    $hostsText = [regex]::Replace($hostsText, "(?s)\r?\n?# BEGIN CyEDR-SINKHOLE.*?# END CyEDR-SINKHOLE\r?\n?", "`r`n")
    [IO.File]::WriteAllText($hostsFile, $hostsText)
    $prevPref = $ErrorActionPreference; $ErrorActionPreference = "Continue"
    ipconfig /flushdns *> $null
    $ErrorActionPreference = $prevPref
}
Write-CyOk "Tray scheduled task removed"

# ── Revert PowerShell Script Block Logging policy (set by CyEDR installer) ───
$regPath = "HKLM:\SOFTWARE\Policies\Microsoft\Windows\PowerShell\ScriptBlockLogging"
if (Test-Path $regPath) {
    Remove-Item -Path $regPath -Recurse -Force -ErrorAction SilentlyContinue
    Write-CyOk "PowerShell Script Block Logging policy removed"
}

# ── Forced proxy ─────────────────────────────────────────────────────────────
# The agent records the machine-wide proxy it set and what was there before
# (proxy_windows.json). Put that back, only while CyEDR's proxy is still the
# one in force, so a proxy set by someone else since is left alone (2026-11-08).
$proxyState = Join-Path $EdrHome "proxy_windows.json"
if (Test-Path $proxyState) {
    try {
        $st = Get-Content $proxyState -Raw | ConvertFrom-Json
        $connKey = "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Internet Settings\Connections"
        $polKey  = "HKLM:\SOFTWARE\Policies\Microsoft\Windows\CurrentVersion\Internet Settings"
        $b = (Get-ItemProperty -Path $connKey -Name DefaultConnectionSettings -ErrorAction SilentlyContinue).DefaultConnectionSettings
        $current = ""
        if ($b -and $b.Length -ge 16 -and ([BitConverter]::ToInt32($b, 8) -band 2)) {
            $current = [Text.Encoding]::ASCII.GetString($b, 16, [BitConverter]::ToInt32($b, 12))
        }
        if ($current -and $current -ieq $st.server) {
            if ($st.prev_blob) {
                New-ItemProperty -Path $connKey -Name DefaultConnectionSettings -PropertyType Binary -Value ([Convert]::FromBase64String($st.prev_blob)) -Force | Out-Null
            } else {
                Remove-ItemProperty -Path $connKey -Name DefaultConnectionSettings -ErrorAction SilentlyContinue
            }
            if ($st.prev_policy) {
                New-ItemProperty -Path $polKey -Name ProxySettingsPerUser -PropertyType DWord -Value ([int]$st.prev_policy) -Force | Out-Null
            } else {
                Remove-ItemProperty -Path $polKey -Name ProxySettingsPerUser -ErrorAction SilentlyContinue
            }
            Write-CyOk "Proxy CyEDR set removed"
        }
    } catch {
        Write-CyWarn "Could not restore the proxy setting: $_"
    }
}

# ── Remove all CyEDR files and directories ───────────────────────────────────
# A program that has just exited can stay locked for a while, or until restart,
# while Windows still holds its process (seen with nssm.exe on Windows Server
# 2025: "access denied" for an Administrator with no process running it). A
# locked file can still be moved, so it goes to Windows\Temp and Windows deletes
# it at the next restart; the CyEDR folders themselves are removed now.
$deleteAtRestart = $null
try {
    $deleteAtRestart = Add-Type -PassThru -Name CyEdrMoveFile -Namespace CyEdr -MemberDefinition @'
[DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
public static extern bool MoveFileEx(string existing, string newName, int flags);
'@
} catch { }
$pendingRestart = 0
$dirs = @($EdrHome, $TrayHome, $SysmonDir, $IpcDir, $NssmDir)
foreach ($dir in $dirs) {
    if (-not (Test-Path -LiteralPath $dir)) { continue }
    # Anti-tamper ACLs from the installer deny BUILTIN\Users write/delete
    # but not Administrators/SYSTEM — Remove-Item as Administrator succeeds.
    for ($i = 0; $i -lt 5 -and (Test-Path -LiteralPath $dir); $i++) {
        if ($i -gt 0) { Start-Sleep -Seconds 2 }
        Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue
    }
    if (-not (Test-Path -LiteralPath $dir)) { continue }
    foreach ($file in @(Get-ChildItem -LiteralPath $dir -Recurse -File -Force -ErrorAction SilentlyContinue)) {
        $dest = Join-Path $env:SystemRoot ("Temp\CyEDR-leftover-" + [guid]::NewGuid().ToString("N") + $file.Extension)
        try {
            Move-Item -LiteralPath $file.FullName -Destination $dest -Force -ErrorAction Stop
            # MOVEFILE_DELAY_UNTIL_REBOOT; [NullString]::Value, because $null reaches
            # a string parameter as "" and Windows then answers "path not found".
            if ($deleteAtRestart -and $deleteAtRestart::MoveFileEx($dest, [NullString]::Value, 4)) { $pendingRestart++ }
        } catch { }
    }
    Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue
}
$left = @($dirs | Where-Object { Test-Path -LiteralPath $_ })
$parent = "C:\Program Files\CyAssure"
if ((Test-Path -LiteralPath $parent) -and -not (Get-ChildItem -LiteralPath $parent -Force -ErrorAction SilentlyContinue)) {
    Remove-Item -LiteralPath $parent -Force -ErrorAction SilentlyContinue
}
if ($left.Count -eq 0) {
    Write-CyOk "Removed $EdrHome, $TrayHome, $SysmonDir, $IpcDir, $NssmDir"
} else {
    Write-CyWarn "Could not remove $($left -join ', '): delete them after a restart"
}
if ($pendingRestart -gt 0) {
    Write-CyInfo "$pendingRestart file(s) Windows still had locked were moved to $env:SystemRoot\Temp and are deleted at the next restart"
}

Write-Host ""
Write-Host "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━" -ForegroundColor Green
Write-Host " CyEDR Agent Uninstalled                             " -ForegroundColor Green
Write-Host "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━" -ForegroundColor Green
Write-Host ""
Write-Host "  This endpoint is clean of all CyEDR agent/tray/Sysmon state."
Write-Host "  It will still show as 'disconnected' in Endpoint Fleet until either"
Write-Host "  removed there manually, or superseded by a fresh enrollment below."
Write-Host ""
Write-Host "  To reinstall: run the CyEDR install command from Agent Installer > Install."
Write-Host ""

# SIG # Begin signature block
# MIItlgYJKoZIhvcNAQcCoIIthzCCLYMCAQExDzANBglghkgBZQMEAgEFADB5Bgor
# BgEEAYI3AgEEoGswaTA0BgorBgEEAYI3AgEeMCYCAwEAAAQQH8w7YFlLCE63JNLG
# KX7zUQIBAAIBAAIBAAIBAAIBADAxMA0GCWCGSAFlAwQCAQUABCDABs4Y+ydV5Q0+
# DIlgulzo4kIE2hmZL4w1eRAL81R0EqCCFV4wggaMMIIEdKADAgECAhMzABCT3Csr
# ROKFpnMaAAAAEJPcMA0GCSqGSIb3DQEBDAUAMFoxCzAJBgNVBAYTAlVTMR4wHAYD
# VQQKExVNaWNyb3NvZnQgQ29ycG9yYXRpb24xKzApBgNVBAMTIk1pY3Jvc29mdCBJ
# RCBWZXJpZmllZCBDUyBBT0MgQ0EgMDMwHhcNMjYxMjIyMjMxNTA1WhcNMjYxMjI1
# MjMxNTA1WjBQMQswCQYDVQQGEwJOTDERMA8GA1UEBxMIUmlqc3dpamsxFjAUBgNV
# BAoTDUNZQVNTVVJFIEIuVi4xFjAUBgNVBAMTDUNZQVNTVVJFIEIuVi4wggGiMA0G
# CSqGSIb3DQEBAQUAA4IBjwAwggGKAoIBgQCdhvmI+DmrkKAxPP0TUXGiNy8X2PK7
# rwnEj+J5WhyHxb1KnuWiPEUxxFW+YcQHCqZ2u+0Y3sbAgKlYCLy3fVJCt+2A3S+0
# 4w5fwhprT1CMErKJ77VsXXyGWMVYIIfN5HYZVwU7OlXvTZlAkQr+EMsA5fj2+pZz
# oYOAKehw4uSSKCYLS+oTOdDeqtiZokZuQ2CRA6n4+/PbdVcYdk0/RyE7CNBFFLeK
# pannJzoi2tC8JRGkSa1JWRqwgTgVRAoe1bn4et82tDOb30+Bf6wqCIW/tUNwooCb
# 93Xvo2M3OMpqA4OfY3OOyNe2iLaQS7s8EIWVfc5ae5V4yGPX9HrquDujVohtr4fJ
# A2DjGa9W9un0ieb2DDVDXx469EsrQmsuklxDSkw8dOuPYUc0IDFIGJHW0tcsMNrD
# PInW3gj32wdfyAtJLi1+7q5dbvO6gUGe+cHISYZ8ZOBvhZl0r7qpQTxMBv5eCs2g
# AARWf++y4RZYMWC0t1lfk83KBiFCavJVBgsCAwEAAaOCAdMwggHPMAwGA1UdEwEB
# /wQCMAAwDgYDVR0PAQH/BAQDAgeAMDoGA1UdJQQzMDEGCisGAQQBgjdhAQAGCCsG
# AQUFBwMDBhkrBgEEAYI3YciZ2QLuvup+g6/c/Sbx3pUyMB0GA1UdDgQWBBRbin97
# MRxl51t87XvPWYxArVSgqDAfBgNVHSMEGDAWgBSkQwx/dlqlhec+jSgPDBeiRWlw
# xjBnBgNVHR8EYDBeMFygWqBYhlZodHRwOi8vd3d3Lm1pY3Jvc29mdC5jb20vcGtp
# b3BzL2NybC9NaWNyb3NvZnQlMjBJRCUyMFZlcmlmaWVkJTIwQ1MlMjBBT0MlMjBD
# QSUyMDAzLmNybDB0BggrBgEFBQcBAQRoMGYwZAYIKwYBBQUHMAKGWGh0dHA6Ly93
# d3cubWljcm9zb2Z0LmNvbS9wa2lvcHMvY2VydHMvTWljcm9zb2Z0JTIwSUQlMjBW
# ZXJpZmllZCUyMENTJTIwQU9DJTIwQ0ElMjAwMy5jcnQwVAYDVR0gBE0wSzBJBgRV
# HSAAMEEwPwYIKwYBBQUHAgEWM2h0dHA6Ly93d3cubWljcm9zb2Z0LmNvbS9wa2lv
# cHMvRG9jcy9SZXBvc2l0b3J5Lmh0bTANBgkqhkiG9w0BAQwFAAOCAgEAe+CnpGr3
# jxCF1/+ey26WlY+UReLf27A6uc1JUKhBwQ2rw9BdLDtissGBaXzmLd7dB7uzpvhg
# D7DLdEm35hhKYTWnBszTjZ18gn3ZQRC4r9Iaztft0zMe8b3vTL5kmnUzA1to490C
# RpXkZrGen+rVsrEqexYpcyARtweBh5Fm7gmGbaVw8E5L5qKGpDyfV1vpoHyOXWrT
# I3jh9UlknS2uoC0sENkPdXrOP3U+E4GPftpsbwI41nC3Rzf0NVV9zhQEsyCfduwy
# wSKm+ekqIQjgxCLLb1zow/F0BOoJzcwUngNXAMv9ZkV4NfMtrv9anJo0N4HPzXqy
# zCAQ1+TG/DIB7kuKxbzUu3xljedZTW7f+oibaLVmwK+GpccP1hlr4eYZqFBRxuB3
# WjffD2lRC+UlkBdIC+bz2G4mFfmLI/48eXyMBKSYmCuqRyuE+Pe/+bPHnobOKWL5
# GHhB2UPgBYlaudowEYAZtywKFWvcI8FSNIgUJrGrrjSPQufQQNCLXoCa3gpLlSi1
# jSvRGpE/dwLFDnZcXKMbrEWJdp6yCu6LaUKi0SzQ+4xUx00pEsjo0aJZDVpfL7Lw
# a5a3i3fp1GvsDzB71TmBLWX9rujSV+LTzP9pCE+tNvk2XknOeKeLJOSkgDMkrKQ3
# +xTUmxijjO8IxRl8PXGaLFesHjAoMyd4ZccwggcoMIIFEKADAgECAhMzAAAAGA3r
# kVWpigCYAAAAAAAYMA0GCSqGSIb3DQEBDAUAMGMxCzAJBgNVBAYTAlVTMR4wHAYD
# VQQKExVNaWNyb3NvZnQgQ29ycG9yYXRpb24xNDAyBgNVBAMTK01pY3Jvc29mdCBJ
# RCBWZXJpZmllZCBDb2RlIFNpZ25pbmcgUENBIDIwMjEwHhcNMjYwMzI2MTgxMTMy
# WhcNMzEwMzI2MTgxMTMyWjBaMQswCQYDVQQGEwJVUzEeMBwGA1UEChMVTWljcm9z
# b2Z0IENvcnBvcmF0aW9uMSswKQYDVQQDEyJNaWNyb3NvZnQgSUQgVmVyaWZpZWQg
# Q1MgQU9DIENBIDAzMIICIjANBgkqhkiG9w0BAQEFAAOCAg8AMIICCgKCAgEAyIDa
# YDRWoon9lVnlj+SOj5xV8Sf5Qd+3yUeeRgr0exi2QTJAYo24ilcIKQSN8TOZ3+PO
# M5x/6p3Cfjgqust44J0FvkfGXe1Puy45a5nLJGpc0kNIITMRKZwVvPxx7NlfGSc0
# JOhz/kg7G77C+y3ZR/3jtpeJpJ4QwcK9Gf0Peuk7xLYeW/JAsY9b6oleGDbYSxka
# mUfbtnyv8gTFrvN6ejuLqNhHYPvoBHsOSC+7555yhapkof0fbzyct1hdWHGXsAFM
# fLF2TVJ8d2YVYOfZdi6YrT4sMxOhTKiLKmhL1XtzM7hXdmv7lg2R+lWw8lIkSu/J
# iINQ0GAPcwxMsgRXDSPp8VUs4Jby+ruz0bjaoHFd7H+hC8cPPcrEDP2eEdYURVl0
# acjliigCrXwR05NFJzYj3MZizDGLPI3lIzonX1T40yK8v1FcJ8MXZZCvOXGXwRDG
# GfwwTTsHaJj+OfWNZ/IsypG4bGvqeJcPnEFcQEwRcfYIEe/R4a8k+xw5qTy75Cbw
# WeMFuAlt9lE9kjMg3tvJyDlN5voXx5VXinCwUHMpuVaEQ4yHAlSO7qoBltjzTBNH
# H3ovMwsAsuhwrLLCVhUu3oP2GxYZwEyXMlnzK5DbgGzHzDfDaYPHK0uo1VaMMg9B
# huc3YIvrkFXEiv+t/JgNcRGCt6ZyKEIDtPbrgwcCAwEAAaOCAdwwggHYMA4GA1Ud
# DwEB/wQEAwIBhjAQBgkrBgEEAYI3FQEEAwIBADAdBgNVHQ4EFgQUpEMMf3ZapYXn
# Po0oDwwXokVpcMYwVAYDVR0gBE0wSzBJBgRVHSAAMEEwPwYIKwYBBQUHAgEWM2h0
# dHA6Ly93d3cubWljcm9zb2Z0LmNvbS9wa2lvcHMvRG9jcy9SZXBvc2l0b3J5Lmh0
# bTAZBgkrBgEEAYI3FAIEDB4KAFMAdQBiAEMAQTASBgNVHRMBAf8ECDAGAQH/AgEA
# MB8GA1UdIwQYMBaAFNlBKbAPD2Ns72nX9c0pnqRIajDmMHAGA1UdHwRpMGcwZaBj
# oGGGX2h0dHA6Ly93d3cubWljcm9zb2Z0LmNvbS9wa2lvcHMvY3JsL01pY3Jvc29m
# dCUyMElEJTIwVmVyaWZpZWQlMjBDb2RlJTIwU2lnbmluZyUyMFBDQSUyMDIwMjEu
# Y3JsMH0GCCsGAQUFBwEBBHEwbzBtBggrBgEFBQcwAoZhaHR0cDovL3d3dy5taWNy
# b3NvZnQuY29tL3BraW9wcy9jZXJ0cy9NaWNyb3NvZnQlMjBJRCUyMFZlcmlmaWVk
# JTIwQ29kZSUyMFNpZ25pbmclMjBQQ0ElMjAyMDIxLmNydDANBgkqhkiG9w0BAQwF
# AAOCAgEAcccgVvl+poXUYksA/TzDFnBlAJ8ef0FMJzb2XRRhF/uA0QyK/VgoeAvO
# 8B7cPpYNQ97sytdA7LT19CxSwRQAt71jGF+CJl8KC4aEdMZTfJlHaKyd24J6QiVr
# iNed9WdawsD7lK0pAcXziBg5N6dhAm9x6P8R4uT0UkfzlK1rkB8F4mlzE7l7tyES
# 3s8FZGaRZjcGEQ+e0fTcdhf8jO7czmNB4dIRgmmBCt/P+ha0tEl2nV1sg1An5+Vz
# hgAkY1Apx8fiUFBtH+Ehw/om5aQCNIJfmR51ZnV18R02Xk2tAmAiIRcSj9vdtrNI
# Osy5nolddy1lJrbf1Be061l6TItv9FDZ4mg6B+65zxkVecVV/Ll8uLGYouGrMM6j
# zO2O/ps3K2p6mfBI2ZOYIy4UNwNrGWqa5TrvAmkZsn3CIlR+81X4AL5vNTFlxc4g
# H+5su0Dr58hBTxnXavDEnz7X0csP1Kt7h+iqaGiTSHz2B+n3HmUoud0WrdQPYKxM
# at0To4YUqU3HIbgSLQDDVT8aCjW1Jvokf1915C/vVkIIp48h3voVy3JWPLwBlxQ9
# aeND6jCKQGLJhCQRSlvXX+P/9TeaEA6/xWPSASZf6Ekve/Yua7U+zWc/Sr2K2gj0
# QRrNEAsvrFr4EGtHKDO9ECVS3lcJksVDv9KHdMPUK8u20i68RqAwggeeMIIFhqAD
# AgECAhMzAAAAB4ejNKN7pY4cAAAAAAAHMA0GCSqGSIb3DQEBDAUAMHcxCzAJBgNV
# BAYTAlVTMR4wHAYDVQQKExVNaWNyb3NvZnQgQ29ycG9yYXRpb24xSDBGBgNVBAMT
# P01pY3Jvc29mdCBJZGVudGl0eSBWZXJpZmljYXRpb24gUm9vdCBDZXJ0aWZpY2F0
# ZSBBdXRob3JpdHkgMjAyMDAeFw0yMTA0MDEyMDA1MjBaFw0zNjA0MDEyMDE1MjBa
# MGMxCzAJBgNVBAYTAlVTMR4wHAYDVQQKExVNaWNyb3NvZnQgQ29ycG9yYXRpb24x
# NDAyBgNVBAMTK01pY3Jvc29mdCBJRCBWZXJpZmllZCBDb2RlIFNpZ25pbmcgUENB
# IDIwMjEwggIiMA0GCSqGSIb3DQEBAQUAA4ICDwAwggIKAoICAQCy8MCvGYgo4t1U
# ekxJbGkIVQm0Uv96SvjB6yUo92cXdylN65Xy96q2YpWCiTas7QPTkGnK9QMKDXB2
# ygS27EAIQZyAd+M8X+dmw6SDtzSZXyGkxP8a8Hi6EO9Zcwh5A+wOALNQbNO+iLvp
# gOnEM7GGB/wm5dYnMEOguua1OFfTUITVMIK8faxkP/4fPdEPCXYyy8NJ1fmskNhW
# 5HduNqPZB/NkWbB9xxMqowAeWvPgHtpzyD3PLGVOmRO4ka0WcsEZqyg6efk3JiV/
# TEX39uNVGjgbODZhzspHvKFNU2K5MYfmHh4H1qObU4JKEjKGsqqA6RziybPqhvE7
# 4fEp4n1tiY9/ootdU0vPxRp4BGjQFq28nzawuvaCqUUF2PWxh+o5/TRCb/cHhcYU
# 8Mr8fTiS15kRmwFFzdVPZ3+JV3s5MulIf3II5FXeghlAH9CvicPhhP+VaSFW3Da/
# azROdEm5sv+EUwhBrzqtxoYyE2wmuHKws00x4GGIx7NTWznOm6x/niqVi7a/mxnn
# MvQq8EMse0vwX2CfqM7Le/smbRtsEeOtbnJBbtLfoAsC3TdAOnBbUkbUfG78VRcl
# sE7YDDBUbgWt75lDk53yi7C3n0WkHFU4EZ83i83abd9nHWCqfnYa9qIHPqjOiuAg
# SOf4+FRcguEBXlD9mAInS7b6V0UaNwIDAQABo4ICNTCCAjEwDgYDVR0PAQH/BAQD
# AgGGMBAGCSsGAQQBgjcVAQQDAgEAMB0GA1UdDgQWBBTZQSmwDw9jbO9p1/XNKZ6k
# SGow5jBUBgNVHSAETTBLMEkGBFUdIAAwQTA/BggrBgEFBQcCARYzaHR0cDovL3d3
# dy5taWNyb3NvZnQuY29tL3BraW9wcy9Eb2NzL1JlcG9zaXRvcnkuaHRtMBkGCSsG
# AQQBgjcUAgQMHgoAUwB1AGIAQwBBMA8GA1UdEwEB/wQFMAMBAf8wHwYDVR0jBBgw
# FoAUyH7SaoUqG8oZmAQHJ89QEE9oqKIwgYQGA1UdHwR9MHsweaB3oHWGc2h0dHA6
# Ly93d3cubWljcm9zb2Z0LmNvbS9wa2lvcHMvY3JsL01pY3Jvc29mdCUyMElkZW50
# aXR5JTIwVmVyaWZpY2F0aW9uJTIwUm9vdCUyMENlcnRpZmljYXRlJTIwQXV0aG9y
# aXR5JTIwMjAyMC5jcmwwgcMGCCsGAQUFBwEBBIG2MIGzMIGBBggrBgEFBQcwAoZ1
# aHR0cDovL3d3dy5taWNyb3NvZnQuY29tL3BraW9wcy9jZXJ0cy9NaWNyb3NvZnQl
# MjBJZGVudGl0eSUyMFZlcmlmaWNhdGlvbiUyMFJvb3QlMjBDZXJ0aWZpY2F0ZSUy
# MEF1dGhvcml0eSUyMDIwMjAuY3J0MC0GCCsGAQUFBzABhiFodHRwOi8vb25lb2Nz
# cC5taWNyb3NvZnQuY29tL29jc3AwDQYJKoZIhvcNAQEMBQADggIBAH8lKp7+1Kvq
# 3WYK21cjTLpebJDjW4ZbOX3HD5ZiG84vjsFXT0OB+eb+1TiJ55ns0BHluC6itMI2
# vnwc5wDW1ywdCq3TAmx0KWy7xulAP179qX6VSBNQkRXzReFyjvF2BGt6FvKFR/im
# R4CEESMAG8hSkPYso+GjlngM8JPn/ROUrTaeU/BRu/1RFESFVgK2wMz7fU4VTd8N
# XwGZBe/mFPZG6tWwkdmA/jLbp0kNUX7elxu2+HtHo0QO5gdiKF+YTYd1BGrmNG8s
# TURvn09jAhIUJfYNotn7OlThtfQjXqe0qrimgY4Vpoq2MgDW9ESUi1o4pzC1zTgI
# GtdJ/IvY6nqa80jFOTg5qzAiRNdsUvzVkoYP7bi4wLCj+ks2GftUct+fGUxXMdBU
# v5sdr0qFPLPB0b8vq516slCfRwaktAxK1S40MCvFbbAXXpAZnU20FaAoDwqq/jwz
# wd8Wo2J83r7O3onQbDO9TyDStgaBNlHzMMQgl95nHBYMelLEHkUnVVVTUsgC0Huj
# 09duNfMaJ9ogxhPNThgq3i8w3DAGZ61AMeF0C1M+mU5eucj1Ijod5O2MMPeJQ3/v
# KBtqGZg4eTtUHt/BPjN74SsJsyHqAdXVS5c+ItyKWg3Eforhox9k3WgtWTpgV4gk
# SiS4+A09roSdOI4vrRw+p+fL4WrxSK5nMYIXjjCCF4oCAQEwcTBaMQswCQYDVQQG
# EwJVUzEeMBwGA1UEChMVTWljcm9zb2Z0IENvcnBvcmF0aW9uMSswKQYDVQQDEyJN
# aWNyb3NvZnQgSUQgVmVyaWZpZWQgQ1MgQU9DIENBIDAzAhMzABCT3CsrROKFpnMa
# AAAAEJPcMA0GCWCGSAFlAwQCAQUAoIG5MBkGCSqGSIb3DQEJAzEMBgorBgEEAYI3
# AgEEMBwGCisGAQQBgjcCAQsxDjAMBgorBgEEAYI3AgEVMC8GCSqGSIb3DQEJBDEi
# BCAebcnp7BXTb3jvEMmHHcWvY5xD3cD9cELPiivNSdxdbzBNBgorBgEEAYI3AgEM
# MT8wPaAkgCIAQwB5AEUARABSACAAYgB5ACAAQwB5AEEAcwBzAHUAcgBloRWAE2h0
# dHBzOi8vY3lhc3N1cmUuZXUwDQYJKoZIhvcNAQEBBQAEggGAVYNHJA6Enq0nuBse
# 6av75Bv8Hg36o48PA366n7uGk+4A4dshCqnwvRjrdWrENNpwZEDFkEpBMRiH38kK
# HL92w0q6dVTzb0uofcb/X649WJBqHOzdb2tk1NctB7P4Q5UkRorCkmW3m/pyn1m/
# t35xMfs+PTy9tFdSyA4zd73aT9QhamwvOuYOOp2jfbuDYoIvE5sbAjq2JibCeOxV
# xVuu4fgfNqfZ2JfIVH0OryK33r4L4o/Co2idpzzWisEhszN4lFGgc2tnlgxiIcZ0
# 8fYXgB96mwR2SmXXg2veA2HqS3YJi4/DSg4NcQjtUeBNlhPFGi7aNYnLiRsCyVKQ
# rzksNO5E51xJXxRv6m3LY2IiIyLTRNgr2eCpM/ELbYONnNxRe0eG8G9R4NyqbVhG
# cKCVv/JXnKUfEgH2DdrHbSzoJcztj/W2Q2D8IIw2dQLmqmDAMx6GykNLPHYzVEis
# pSRcZCb85smh4e+tkY6zCWrp0A0vxXFO2FjnxjrVlOQqN/yMoYIUsjCCFK4GCisG
# AQQBgjcDAwExghSeMIIUmgYJKoZIhvcNAQcCoIIUizCCFIcCAQMxDzANBglghkgB
# ZQMEAgEFADCCAWoGCyqGSIb3DQEJEAEEoIIBWQSCAVUwggFRAgEBBgorBgEEAYRZ
# CgMBMDEwDQYJYIZIAWUDBAIBBQAEICKEXsBsSFguPD/V/NSrMqLr+4ltgwEVqRlM
# XPzdni50AgZrKYuVVv0YEzIwMjYxMjI0MTM1NTEyLjM4MlowBIACAfSggemkgeYw
# geMxCzAJBgNVBAYTAlVTMRMwEQYDVQQIEwpXYXNoaW5ndG9uMRAwDgYDVQQHEwdS
# ZWRtb25kMR4wHAYDVQQKExVNaWNyb3NvZnQgQ29ycG9yYXRpb24xLTArBgNVBAsT
# JE1pY3Jvc29mdCBJcmVsYW5kIE9wZXJhdGlvbnMgTGltaXRlZDEnMCUGA1UECxMe
# blNoaWVsZCBUU1MgRVNOOjdCMUEtMDVFMC1EOTQ3MTUwMwYDVQQDEyxNaWNyb3Nv
# ZnQgUHVibGljIFJTQSBUaW1lIFN0YW1waW5nIEF1dGhvcml0eaCCDykwggeCMIIF
# aqADAgECAhMzAAAABeXPD/9mLsmHAAAAAAAFMA0GCSqGSIb3DQEBDAUAMHcxCzAJ
# BgNVBAYTAlVTMR4wHAYDVQQKExVNaWNyb3NvZnQgQ29ycG9yYXRpb24xSDBGBgNV
# BAMTP01pY3Jvc29mdCBJZGVudGl0eSBWZXJpZmljYXRpb24gUm9vdCBDZXJ0aWZp
# Y2F0ZSBBdXRob3JpdHkgMjAyMDAeFw0yMDExMTkyMDMyMzFaFw0zNTExMTkyMDQy
# MzFaMGExCzAJBgNVBAYTAlVTMR4wHAYDVQQKExVNaWNyb3NvZnQgQ29ycG9yYXRp
# b24xMjAwBgNVBAMTKU1pY3Jvc29mdCBQdWJsaWMgUlNBIFRpbWVzdGFtcGluZyBD
# QSAyMDIwMIICIjANBgkqhkiG9w0BAQEFAAOCAg8AMIICCgKCAgEAnnznUmP94MWf
# BX1jtQYioxwe1+eXM9ETBb1lRkd3kcFdcG9/sqtDlwxKoVIcaqDb+omFio5DHC4R
# BcbyQHjXCwMk/l3TOYtgoBjxnG/eViS4sOx8y4gSq8Zg49REAf5huXhIkQRKe3Qx
# s8Sgp02KHAznEa/Ssah8nWo5hJM1xznkRsFPu6rfDHeZeG1Wa1wISvlkpOQooTUL
# Fm809Z0ZYlQ8Lp7i5F9YciFlyAKwn6yjN/kR4fkquUWfGmMopNq/B8U/pdoZkZZQ
# bxNlqJOiBGgCWpx69uKqKhTPVi3gVErnc/qi+dR8A2MiAz0kN0nh7SqINGbmw5OI
# RC0EsZ31WF3Uxp3GgZwetEKxLms73KG/Z+MkeuaVDQQheangOEMGJ4pQZH55ngI0
# Tdy1bi69INBV5Kn2HVJo9XxRYR/JPGAaM6xGl57Ei95HUw9NV/uC3yFjrhc087qL
# JQawSC3xzY/EXzsT4I7sDbxOmM2rl4uKK6eEpurRduOQ2hTkmG1hSuWYBunFGNv2
# 1Kt4N20AKmbeuSnGnsBCd2cjRKG79+TX+sTehawOoxfeOO/jR7wo3liwkGdzPJYH
# gnJ54UxbckF914AqHOiEV7xTnD1a69w/UTxwjEugpIPMIIE67SFZ2PMo27xjlLAH
# WW3l1CEAFjLNHd3EQ79PUr8FUXetXr0CAwEAAaOCAhswggIXMA4GA1UdDwEB/wQE
# AwIBhjAQBgkrBgEEAYI3FQEEAwIBADAdBgNVHQ4EFgQUa2koOjUvSGNAz3vYr0np
# Ptk92yEwVAYDVR0gBE0wSzBJBgRVHSAAMEEwPwYIKwYBBQUHAgEWM2h0dHA6Ly93
# d3cubWljcm9zb2Z0LmNvbS9wa2lvcHMvRG9jcy9SZXBvc2l0b3J5Lmh0bTATBgNV
# HSUEDDAKBggrBgEFBQcDCDAZBgkrBgEEAYI3FAIEDB4KAFMAdQBiAEMAQTAPBgNV
# HRMBAf8EBTADAQH/MB8GA1UdIwQYMBaAFMh+0mqFKhvKGZgEByfPUBBPaKiiMIGE
# BgNVHR8EfTB7MHmgd6B1hnNodHRwOi8vd3d3Lm1pY3Jvc29mdC5jb20vcGtpb3Bz
# L2NybC9NaWNyb3NvZnQlMjBJZGVudGl0eSUyMFZlcmlmaWNhdGlvbiUyMFJvb3Ql
# MjBDZXJ0aWZpY2F0ZSUyMEF1dGhvcml0eSUyMDIwMjAuY3JsMIGUBggrBgEFBQcB
# AQSBhzCBhDCBgQYIKwYBBQUHMAKGdWh0dHA6Ly93d3cubWljcm9zb2Z0LmNvbS9w
# a2lvcHMvY2VydHMvTWljcm9zb2Z0JTIwSWRlbnRpdHklMjBWZXJpZmljYXRpb24l
# MjBSb290JTIwQ2VydGlmaWNhdGUlMjBBdXRob3JpdHklMjAyMDIwLmNydDANBgkq
# hkiG9w0BAQwFAAOCAgEAX4h2x35ttVoVdedMeGj6TuHYRJklFaW4sTQ5r+k77iB7
# 9cSLNe+GzRjv4pVjJviceW6AF6ycWoEYR0LYhaa0ozJLU5Yi+LCmcrdovkl53DNt
# 4EXs87KDogYb9eGEndSpZ5ZM74LNvVzY0/nPISHz0Xva71QjD4h+8z2XMOZzY7YQ
# 0Psw+etyNZ1CesufU211rLslLKsO8F2aBs2cIo1k+aHOhrw9xw6JCWONNboZ497m
# wYW5EfN0W3zL5s3ad4Xtm7yFM7Ujrhc0aqy3xL7D5FR2J7x9cLWMq7eb0oYioXhq
# V2tgFqbKHeDick+P8tHYIFovIP7YG4ZkJWag1H91KlELGWi3SLv10o4KGag42psw
# jybTi4toQcC/irAodDW8HNtX+cbz0sMptFJK+KObAnDFHEsukxD+7jFfEV9Hh/+C
# SxKRsmnuiovCWIOb+H7DRon9TlxydiFhvu88o0w35JkNbJxTk4MhF/KgaXn0GxdH
# 8elEa2Imq45gaa8D+mTm8LWVydt4ytxYP/bqjN49D9NZ81coE6aQWm88TwIf4R4Y
# ZbOpMKN0CyejaPNN41LGXHeCUMYmBx3PkP8ADHD1J2Cr/6tjuOOCztfp+o9Nc+Zo
# IAkpUcA/X2gSMkgHAPUvIdtoSAHEUKiBhI6JQivRepyvWcl+JYbYbBh7pmgAXVsw
# ggefMIIFh6ADAgECAhMzAAAAYsdD4FuW6NGhAAAAAABiMA0GCSqGSIb3DQEBDAUA
# MGExCzAJBgNVBAYTAlVTMR4wHAYDVQQKExVNaWNyb3NvZnQgQ29ycG9yYXRpb24x
# MjAwBgNVBAMTKU1pY3Jvc29mdCBQdWJsaWMgUlNBIFRpbWVzdGFtcGluZyBDQSAy
# MDIwMB4XDTI2MTIwMzIwMDQxNloXDTI3MTIwMjIwMDQxNlowgeMxCzAJBgNVBAYT
# AlVTMRMwEQYDVQQIEwpXYXNoaW5ndG9uMRAwDgYDVQQHEwdSZWRtb25kMR4wHAYD
# VQQKExVNaWNyb3NvZnQgQ29ycG9yYXRpb24xLTArBgNVBAsTJE1pY3Jvc29mdCBJ
# cmVsYW5kIE9wZXJhdGlvbnMgTGltaXRlZDEnMCUGA1UECxMeblNoaWVsZCBUU1Mg
# RVNOOjdCMUEtMDVFMC1EOTQ3MTUwMwYDVQQDEyxNaWNyb3NvZnQgUHVibGljIFJT
# QSBUaW1lIFN0YW1waW5nIEF1dGhvcml0eTCCAiIwDQYJKoZIhvcNAQEBBQADggIP
# ADCCAgoCggIBALP4eqbgfAm19tjUG0bHc+aTIV7qt9lHpA9/FiLgykES3iwSjilw
# lq5QWWe2kj9wLbeSYzs4IeG9turbqFgnSItfdpLqETef7llpvfzqnutOAhK16f1m
# JUzImKcRz3uflAUREnNUV0KcoAkFE9IC8egXoe4b/YMvLhsstVsuP2kRJ9L2oX1l
# NKMVWkixRELMjeyuLsSg1ptDtQi4IHizUTJBj+T/daK7jQkQToUI4+9Ii+yhY8Oj
# g1usiYrPF62D3H8f+BTTsYCeuAloQr9r4snMa9hgWX4YhCVNDzGz/BodvKDxjOF4
# zfz/p+qO4ETn0UanyuK/o+mbXnbDK4IHGe/PAHcvcLv06xoF/v2OK3LXrrSsUYdT
# IFAnpywsHdxIh24V99K5FBMbZhA+md2DzXWMZGrhmLtmdrrjjBBdy4S7tJsGLVTl
# BC5vrQXEjneZYNwLux1YW376GS/uaGWJk4s/H5+OKVI6JupO1RBg/JRgOUBBbKNu
# EVoTAAo3nswUphBiDHINTZZcCyaA0usmtvpA1DlQashSEk769iiJ3brdVChLPoSc
# vZDMe3/XWzLnfZqr0GDMYOVJEhY0TbTN4PzT6E/j8pApcABVLErnWcT52jX+uCPC
# z7GMp1nWLcvEDOCSc7xwS0ZXhA6EOm85D6zBC6FOWVrAh5DDtoAWf5CTAgMBAAGj
# ggHLMIIBxzAdBgNVHQ4EFgQUJMAKGXxE3AtDjAEhxukx9aouJPIwHwYDVR0jBBgw
# FoAUa2koOjUvSGNAz3vYr0npPtk92yEwbAYDVR0fBGUwYzBhoF+gXYZbaHR0cDov
# L3d3dy5taWNyb3NvZnQuY29tL3BraW9wcy9jcmwvTWljcm9zb2Z0JTIwUHVibGlj
# JTIwUlNBJTIwVGltZXN0YW1waW5nJTIwQ0ElMjAyMDIwLmNybDB5BggrBgEFBQcB
# AQRtMGswaQYIKwYBBQUHMAKGXWh0dHA6Ly93d3cubWljcm9zb2Z0LmNvbS9wa2lv
# cHMvY2VydHMvTWljcm9zb2Z0JTIwUHVibGljJTIwUlNBJTIwVGltZXN0YW1waW5n
# JTIwQ0ElMjAyMDIwLmNydDAMBgNVHRMBAf8EAjAAMBYGA1UdJQEB/wQMMAoGCCsG
# AQUFBwMIMA4GA1UdDwEB/wQEAwIHgDBmBgNVHSAEXzBdMFEGDCsGAQQBgjdMg30B
# ATBBMD8GCCsGAQUFBwIBFjNodHRwOi8vd3d3Lm1pY3Jvc29mdC5jb20vcGtpb3Bz
# L0RvY3MvUmVwb3NpdG9yeS5odG0wCAYGZ4EMAQQCMA0GCSqGSIb3DQEBDAUAA4IC
# AQCMKrFDklVc70yipo7soPo42bkkZfBn6sPJRDZLkhYoHt12eWJuPsOvbn+hHA9n
# 5lu/Dlv6AVEtjyqfB7jZlFDyyGXKxnMGQZZhZ2r7rubRiAdv+AwvxTi7SjsNKGnB
# M6TmlxhUFv7tR2DpNDqh6t6elo/dVMxlGZNY9cJ61Bt9n+q8A1tr7R7Me8Lc9s1x
# CflaeTRu2MPnOYe+KW4kEBDPkL5GBjO3BYRY5Vztzg+A78M1nVc0Spm9WUCkIeQM
# WZhrri7buB4DnQM3bEx9vIo6N408i1HlpD67opaQAjdg+r8pChKLm/H8F4v0NWF/
# y9gR8ovOJ9S0r8te5UpnrNask8PmFDgvBxdTN0wvj5XzidYcI8tcErbITiM7y83f
# I5tx76IvxZWR16TX4Ruv9k8kNOgGorw0XH2ZgZa/sZKXzJzIFslzE4q6xPxfgL1f
# lKP3t+TJgXFNxwYFSieEY2aYnBEnsIygSmz+OH9G4cDOi40xRPQkeYeAswSQhsky
# hduuKawy7XbMrSPErkL3g0wghhdwktrmLSsYg/JgIcLHO15Lu3ebubP3sBTdTKir
# B8hPlEGLbiDkfGjIDyxH2tWXHXCBgQ76/EPPc+IlrVD7oRoQUUgD6x+9/H/61R4Y
# MrhzqgF0XJPJ+OXJlXhBL9mliQ5veST7V7scJVDbMHppqDGCA9QwggPQAgEBMHgw
# YTELMAkGA1UEBhMCVVMxHjAcBgNVBAoTFU1pY3Jvc29mdCBDb3Jwb3JhdGlvbjEy
# MDAGA1UEAxMpTWljcm9zb2Z0IFB1YmxpYyBSU0EgVGltZXN0YW1waW5nIENBIDIw
# MjACEzMAAABix0PgW5bo0aEAAAAAAGIwDQYJYIZIAWUDBAIBBQCgggEtMBoGCSqG
# SIb3DQEJAzENBgsqhkiG9w0BCRABBDAvBgkqhkiG9w0BCQQxIgQg+8o0nVl/+TTB
# P2ggyp+3vNbtSZE9fNhHVAiVBJxmb3kwgd0GCyqGSIb3DQEJEAIvMYHNMIHKMIHH
# MIGgBCDVNHOUvgIdIdZtjeq1ZqYiUrHSqB08uGvHcuLQ9sxQ8DB8MGWkYzBhMQsw
# CQYDVQQGEwJVUzEeMBwGA1UEChMVTWljcm9zb2Z0IENvcnBvcmF0aW9uMTIwMAYD
# VQQDEylNaWNyb3NvZnQgUHVibGljIFJTQSBUaW1lc3RhbXBpbmcgQ0EgMjAyMAIT
# MwAAAGLHQ+BblujRoQAAAAAAYjAiBCAZ+o98K+g1iSTXLSUs60kkpvJSGdF+Ehoi
# y5EqTM47VDANBgkqhkiG9w0BAQsFAASCAgBkNANdFfBqW3ypKtN0iDD0U1Bm0abR
# G0/RnSlu1KuyaJ8wY5ZEEhnZY/6jItAMp2hqcmR2O+fq/lw5WsbC1TB3egeFDsJ/
# knXbru1bxPbHagd6oZp2DRHBt0Eumi7lGvpC5Vqu3aVPzLFXMuzXqWWEmR8CIWBU
# /WlABCdQy9Kt+WyAaSJ1Gx5zWxa4Yw1ZB/tLeAERWzMKEKUFhz54gOLHy6/0y+PI
# LGg2SOCFgbdkzJz8vEeFDCisvDpb8V4XcpoK86v3c6PLIST5Gb31XDFQSMJj27R2
# k1vLz9xS+LSBKrrfn3Hw6sYwEZW63rorgwwTuQaNhTiYD5MjIlfFr/2OOFcmljKe
# xm5xekxSswUU+Wz+mahypmT5Mm+6u0MOGxZkJ2bt+ZgpT6q9FxXqIyqsWoh/5R+s
# 5cXUEn5GsLFXHxpFyd8H0uT2KK4M/bToZU0u6AiMG3E2SV6/g1qi64QHKqRo1QJk
# qSOkSyWFVURjpb6TKRcyTWz8zi/LLF/fzYMMoPwK1gCyyUOvnUqjm0tMQtbGWxOV
# sEQos2jdO66SSL+7SSPjJps8tIzdV8Rzn2Wf6TeQrqi1EXNuh4y9HlF6t4V2fiCl
# pZdL5070xcat2nDyobVx99kl4Th1Ii93bauXYWDPkBN46k1j3ZX6x5B964Bjlt0x
# gYOXMo1C6MhaQA==
# SIG # End signature block
