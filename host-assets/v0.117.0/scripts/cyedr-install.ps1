#Requires -Version 5.1
<#
.SYNOPSIS
    CyAssure 360 — CyEDR Agent Installer for Windows

.DESCRIPTION
    Installs CyEDR on Windows endpoints:
     • Sysmon64 with cyassure_sysmon_config.xml
     • YARA for on-demand file scanning
     • PowerShell Script Block Logging
     • CyEDR Go agent (Windows service via NSSM or sc.exe)

.PARAMETER Token
    Deployment token (required)

.PARAMETER Platform
    CyAssure 360 platform URL, e.g. https://cy360.example.com (required)

.PARAMETER AssetType
    Asset classification: workstation|server|database|domain_controller|api_gateway|jump_server
    Default: workstation

.PARAMETER Silent
    Non-interactive mode

.PARAMETER WithTray
    Switch: install the CyEDR system-tray app even on non-workstation asset types

.PARAMETER NoTray
    Switch: skip installing the system-tray app

.EXAMPLE
    iex ((New-Object Net.WebClient).DownloadString('https://cy360.example.com/api/edr/installer/win'))

.EXAMPLE
    .\cyedr-install.ps1 -Token "eyJ..." -Platform "https://cy360.example.com"
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory=$true)]
    [string]$Token,

    [Parameter(Mandatory=$true)]
    [string]$Platform,

    [ValidateSet("workstation","server","database","domain_controller","api_gateway","jump_server")]
    [string]$AssetType = "workstation",

    [switch]$WithTray,
    [switch]$NoTray,
    [switch]$Silent,

    # Only "go": the Python agent was retired 2026-10 (the server answers
    # impl=python with 410 Gone). Kept as a parameter so existing install
    # commands passing -Impl go keep working.
    [ValidateSet("go")]
    [string]$Impl = "go"
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"
$ProgressPreference    = "SilentlyContinue"
$script:SysmonRunning = $false

# A profile with a long or dotted name gets an 8.3 TEMP path such as
# C:\Users\DEEPAK~1.BHA\AppData\Local\Temp. Windows PowerShell 5.1's Remove-Item
# refuses that path with an argument error that -ErrorAction doesn't suppress,
# which made a good nssm download look failed and left the service unable to
# start. Use the long form of the same folder.
try { $env:TEMP = (Get-Item -LiteralPath $env:TEMP -ErrorAction Stop).FullName } catch { }

# ── Paths ─────────────────────────────────────────────────────────────────────
$EdrHome   = "C:\Program Files\CyAssure\edr"
$SysmonDir = "C:\Program Files\CyAssure\sysmon"
$LogFile   = "$EdrHome\logs\cyedr_agent.log"
$Platform  = $Platform.TrimEnd("/")
# Separate from $EdrHome on purpose: Set-AntiTamper below strips ALL access for
# BUILTIN\Users on $EdrHome (it holds config.json's enrollment token), which
# would make the tray binary unreadable/unrunnable for a standard user. This
# sibling directory inherits Program Files' default ACL (Users: Read & Execute)
# instead. The agent's IPC token/pipe live in yet another sibling, edr-ipc —
# see ipc_dir's default in agent-go/internal/config — created by the agent
# itself at startup, not by this installer.
$TrayHome  = "C:\Program Files\CyAssure\edr-tray"

# ── Architecture detection ─────────────────────────────────────────────────────
$EdrArch = if ($env:PROCESSOR_ARCHITECTURE -eq "ARM64") { "arm64" } else { "x64" }

# ── Helpers ───────────────────────────────────────────────────────────────────
function Write-CyInfo  { param($m) Write-Host "[CyEDR] $m"  -ForegroundColor Cyan }
function Write-CyOk    { param($m) Write-Host "[CyEDR] $m"  -ForegroundColor Green }
function Write-CyWarn  { param($m) Write-Host "[CyEDR] WARN: $m" -ForegroundColor Yellow }
function Write-CyError { param($m) Write-Host "[CyEDR] ERROR: $m" -ForegroundColor Red; exit 1 }

function Download-File {
    param([string]$Url, [string]$Dest, [hashtable]$Headers = @{})
    $headers = @{ "Authorization" = "Bearer $Token" } + $Headers
    Invoke-WebRequest -Uri $Url -OutFile $Dest -Headers $headers -UseBasicParsing -TimeoutSec 120
}

function Invoke-ApiJson {
    param([string]$Method = "GET", [string]$Uri, [string]$Body = "")
    $headers = @{ "Authorization" = "Bearer $Token"; "Content-Type" = "application/json" }
    if ($Body) {
        return Invoke-RestMethod -Method $Method -Uri $Uri -Headers $headers -Body $Body -UseBasicParsing
    } else {
        return Invoke-RestMethod -Method $Method -Uri $Uri -Headers $headers -UseBasicParsing
    }
}

# ── Admin check ────────────────────────────────────────────────────────────────
function Assert-Admin {
    $id = [System.Security.Principal.WindowsIdentity]::GetCurrent()
    $p  = New-Object System.Security.Principal.WindowsPrincipal($id)
    if (-not $p.IsInRole([System.Security.Principal.WindowsBuiltInRole]::Administrator)) {
        Write-CyError "This script must run as Administrator. Right-click PowerShell → 'Run as Administrator'."
    }
    Write-CyInfo "Running as Administrator — OK"
}

# ── Create directories ─────────────────────────────────────────────────────────
function Initialize-Directories {
    Write-CyInfo "Creating CyEDR directories..."
    foreach ($d in @($EdrHome, "$EdrHome\logs", "$EdrHome\quarantine", "$EdrHome\ioc_cache",
                     "$EdrHome\yara_rules", $SysmonDir)) {
        New-Item -ItemType Directory -Path $d -Force | Out-Null
    }
    # Restrict access to SYSTEM and Administrators only
    $acl = Get-Acl $EdrHome
    $acl.SetAccessRuleProtection($true, $false)
    $rule = New-Object System.Security.AccessControl.FileSystemAccessRule(
        "BUILTIN\Administrators", "FullControl", "ContainerInherit,ObjectInherit", "None", "Allow")
    $acl.AddAccessRule($rule)
    $rule2 = New-Object System.Security.AccessControl.FileSystemAccessRule(
        "NT AUTHORITY\SYSTEM", "FullControl", "ContainerInherit,ObjectInherit", "None", "Allow")
    $acl.AddAccessRule($rule2)
    Set-Acl -Path $EdrHome -AclObject $acl
    Write-CyOk "Directories created"
}

# ── Download standalone CyEDR Go agent binary ────────────────────────────────
# No MSI-first path any more: cyedr-agent-latest-<arch>.msi was produced only
# by the retired Python/PyInstaller packaging, so a stale MSI left on a
# platform would have reinstalled the Python agent.
function Install-EdrBinary {
    param([string]$Arch)
    Write-CyInfo "Downloading CyEDR agent binary ($Arch)..."
    $binDest = "$EdrHome\cyedr-agent.exe"
    # Windows won't overwrite a running executable, so a reinstall over a
    # running agent failed here. Download beside it, stop the service, then
    # swap; the running file can still be renamed aside if it's held open.
    Download-File -Url "$Platform/api/edr/installer/agent-bundle?os=WINDOWS&arch=$Arch&impl=$Impl" `
        -Dest "$binDest.new"
    if (Get-Service -Name "CyEDRAgent" -ErrorAction SilentlyContinue) {
        Stop-Service -Name "CyEDRAgent" -Force -ErrorAction SilentlyContinue
        Start-Sleep -Seconds 3
    }
    if (Test-Path $binDest) {
        Remove-Item "$binDest.old" -Force -ErrorAction SilentlyContinue
        try { Remove-Item $binDest -Force -ErrorAction Stop }
        catch { Rename-Item $binDest "cyedr-agent.exe.old" -Force }
    }
    Move-Item "$binDest.new" $binDest -Force
    Write-CyOk "CyEDR agent binary downloaded → $binDest"
}

# ── Download CyEDR system-tray binary ───────────────────────────────────────────
function Install-TrayBinary {
    param([string]$Arch)
    if ($NoTray) {
        Write-CyInfo "System-tray install skipped (-NoTray)."
        return $null
    }
    if (-not $WithTray -and $AssetType -ne "workstation") {
        Write-CyInfo "System-tray install skipped (asset type '$AssetType' is not workstation; pass -WithTray to force)."
        return $null
    }
    Write-CyInfo "Downloading CyEDR system-tray binary ($Arch)..."
    New-Item -ItemType Directory -Path $TrayHome -Force | Out-Null
    $trayExe = "$TrayHome\cyedr-tray.exe"
    try {
        Download-File -Url "$Platform/api/edr/installer/tray-bundle?os=WINDOWS&arch=$Arch" -Dest $trayExe
        Write-CyOk "System-tray binary downloaded -> $trayExe"
        return $trayExe
    } catch {
        Write-CyWarn "Tray binary not available for WINDOWS/$Arch ($($_.Exception.Message)) — skipping tray install"
        return $null
    }
}

# ── Register tray auto-start for every user, at logon ───────────────────────────
function Install-TrayScheduledTask {
    param([string]$TrayExe)
    Write-CyInfo "Registering CyEDR tray auto-start (any user, at logon)..."
    try {
        Unregister-ScheduledTask -TaskName "CyEDR Tray" -Confirm:$false -ErrorAction SilentlyContinue
        $action    = New-ScheduledTaskAction -Execute $TrayExe
        # No -User on the trigger + a GroupId principal: this fires for ANY
        # user's logon and the task runs in that user's own session/token —
        # not as a fixed service account. Well-known pattern for per-user
        # startup tasks registered once machine-wide.
        $trigger   = New-ScheduledTaskTrigger -AtLogOn
        $principal = New-ScheduledTaskPrincipal -GroupId "S-1-5-32-545" -RunLevel Limited
        $settings  = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable
        Register-ScheduledTask -TaskName "CyEDR Tray" -Action $action -Trigger $trigger `
            -Principal $principal -Settings $settings -Force | Out-Null
        Write-CyOk "Tray scheduled task registered (starts for any user at logon)"
    } catch {
        Write-CyWarn "Could not register tray scheduled task: $_"
    }
}

# ── Install Sysmon ─────────────────────────────────────────────────────────────
function Install-Sysmon {
    Write-CyInfo "Installing Sysmon64..."

    # Download Sysmon from platform (pre-bundled in CyAssure)
    $sysmonExe    = "$SysmonDir\Sysmon64.exe"
    $sysmonConfig = "$SysmonDir\cyassure_sysmon_config.xml"

    try {
        Download-File -Url "$Platform/api/edr/installer/sysmon-exe" -Dest $sysmonExe
    } catch {
        # Fallback: Download from Sysinternals
        Write-CyWarn "Platform Sysmon bundle unavailable — downloading from Sysinternals..."
        Invoke-WebRequest -Uri "https://download.sysinternals.com/files/Sysmon.zip" `
            -OutFile "$SysmonDir\Sysmon.zip" -UseBasicParsing -TimeoutSec 120
        Expand-Archive -Path "$SysmonDir\Sysmon.zip" -DestinationPath $SysmonDir -Force
        Remove-Item "$SysmonDir\Sysmon.zip" -Force
    }

    # Download CyAssure Sysmon config
    try {
        Download-File -Url "$Platform/api/edr/installer/sysmon-config" -Dest $sysmonConfig
    } catch {
        Write-CyWarn "Could not download sysmon config from platform — using embedded config"
        # Minimal embedded config (full config comes from platform)
        @'
<Sysmon schemaversion="4.90">
  <HashAlgorithms>SHA256</HashAlgorithms>
  <CheckRevocation/>
  <EventFiltering>
    <RuleGroup name="" groupRelation="or">
      <ProcessCreate onmatch="exclude">
        <Image condition="is">C:\Windows\System32\svchost.exe</Image>
      </ProcessCreate>
    </RuleGroup>
  </EventFiltering>
</Sysmon>
'@ | Out-File -FilePath $sysmonConfig -Encoding UTF8
    }

    # Install or update Sysmon
    # Sysmon is best-effort: a failure here must not abort the agent install,
    # but it must be reported, because Windows detection depends on it. A native
    # crash doesn't throw, so the exit code and the service state are what count.
    # Sysmon prints its banner on stderr. With this script's
    # ErrorActionPreference=Stop, PowerShell turns that into a terminating
    # error and stops Sysmon part-way, so run it with Continue.
    $prevPref = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try {
        $svc = Get-Service -Name "Sysmon64" -ErrorAction SilentlyContinue
        if ($svc) {
            Write-CyInfo "Updating existing Sysmon config..."
            & $sysmonExe -c $sysmonConfig *> $null
        } else {
            Write-CyInfo "Installing Sysmon64..."
            & $sysmonExe -accepteula -i $sysmonConfig *> $null
        }
        if ($LASTEXITCODE -ne 0) {
            Write-CyWarn "Sysmon64 rejected the CyAssure config (exit $LASTEXITCODE)."
            if (-not (Get-Service -Name "Sysmon64" -ErrorAction SilentlyContinue)) {
                Write-CyWarn "Installing Sysmon64 with its default config instead."
                & $sysmonExe -accepteula -i *> $null
            }
        }
    } catch {
        Write-CyWarn "Sysmon64 install/update failed: $_"
    } finally {
        $ErrorActionPreference = $prevPref
    }

    Start-Sleep -Seconds 2
    $svc = Get-Service -Name "Sysmon64" -ErrorAction SilentlyContinue
    if ($svc -and $svc.Status -eq "Running") {
        $script:SysmonRunning = $true
        Write-CyOk "Sysmon64 is running — event channel: Microsoft-Windows-Sysmon/Operational"
    } else {
        $script:SysmonRunning = $false
        Write-CyWarn "Sysmon64 is NOT running. Process, network and registry detection will not work on this endpoint."
    }
}

# ── Install YARA ───────────────────────────────────────────────────────────────
function Install-Yara {
    Write-CyInfo "Installing YARA..."
    $yaraExe = "$EdrHome\yara64.exe"
    try {
        Download-File -Url "$Platform/api/edr/installer/yara-exe" -Dest $yaraExe
        Write-CyOk "YARA installed from platform"
    } catch {
        Write-CyWarn "YARA download failed — on-demand scanning will be unavailable"
    }
    # yara64.exe needs the Visual C++ runtime, which Windows doesn't ship;
    # without it every scan fails with 0xC0000135 (DLL not found). Install
    # Microsoft's redistributable when it's missing, only if Microsoft signed it.
    if ((Test-Path $yaraExe) -and -not (Test-Path "$env:SystemRoot\System32\vcruntime140.dll")) {
        Write-CyInfo "Installing the Microsoft Visual C++ runtime that YARA needs..."
        $vc = "$env:TEMP\vc_redist.x64.exe"
        try {
            Invoke-WebRequest -Uri "https://aka.ms/vs/17/release/vc_redist.x64.exe" -OutFile $vc -UseBasicParsing -TimeoutSec 180
            $sig = Get-AuthenticodeSignature $vc
            if ($sig.Status -ne "Valid" -or $sig.SignerCertificate.Subject -notmatch "O=Microsoft Corporation") {
                Write-CyWarn "Visual C++ runtime download isn't signed by Microsoft: not installed. CyScan won't run."
            } else {
                $p = Start-Process $vc -ArgumentList "/install", "/quiet", "/norestart" -Wait -PassThru
                if ($p.ExitCode -in 0, 1638, 3010) { Write-CyOk "Visual C++ runtime installed" }
                else { Write-CyWarn "Visual C++ runtime install failed (exit $($p.ExitCode)). CyScan won't run." }
            }
        } catch {
            Write-CyWarn "Could not install the Visual C++ runtime: $_. CyScan won't run until it is installed."
        } finally {
            Remove-Item $vc -Force -ErrorAction SilentlyContinue
        }
    }
    # Download YARA rules, compiled only. Microsoft Defender quarantines the plain
    # rules file (it is full of malware strings), which also raised a high
    # "Defender detected malware" alert about CyEDR's own file on every install.
    # The agent scans with the compiled copy when the plain one is absent, so the
    # plain file is fetched only when the compiled download fails.
    $plainRules    = "$EdrHome\yara_rules\cyassure.yar"
    $compiledRules = "$EdrHome\yara_rules\cyassure.yar.compiled"
    $haveCompiled  = $false
    try {
        Download-File -Url "$Platform/api/edr/installer/yara-rules?format=compiled" -Dest $compiledRules
        # A proxy or sign-in page answers with HTML and a 200. Keeping that would
        # leave CyScan with no usable rules and no sign of it.
        $magic = [Text.Encoding]::ASCII.GetString([IO.File]::ReadAllBytes($compiledRules), 0, 4)
        if ($magic -eq "YARA") {
            $haveCompiled = $true
            # A plain file left by an older install would be used instead of
            # these newer rules once it is edited or touched.
            Remove-Item -LiteralPath $plainRules -Force -ErrorAction SilentlyContinue
        } else {
            Remove-Item -LiteralPath $compiledRules -Force -ErrorAction SilentlyContinue
            Write-CyWarn "Compiled YARA rules download returned something else (a proxy or sign-in page?)"
        }
    } catch {
        Write-CyWarn "Compiled YARA rules download failed"
    }
    if (-not $haveCompiled) {
        try {
            Download-File -Url "$Platform/api/edr/installer/yara-rules" -Dest $plainRules
        } catch {
            Write-CyWarn "YARA rules download failed"
        }
    }
    Start-Sleep -Seconds 3
    if (Test-Path "$EdrHome\yara_rules\cyassure.yar.compiled") {
        Write-CyOk "YARA rules installed (compiled)"
    } elseif (Test-Path "$EdrHome\yara_rules\cyassure.yar") {
        Write-CyOk "YARA rules installed"
    } else {
        Write-CyWarn "No YARA rules on this endpoint (removed by antivirus?): CyScan can't scan"
    }
}

# ── Optional nmap for Network Probe agents ────────────────────────────────────
function Install-Nmap {
    # nmap is only needed when this agent is designated as a Network Probe.
    # Install silently via winget or chocolatey if available; skip otherwise.
    # Each attempt gets 5 minutes: nmap's package runs the Npcap installer,
    # and the free Npcap has no silent mode, so on a machine nobody is looking
    # at it waits for a click forever and the whole agent install hung with it
    # (Windows Server 2022/2025 with chocolatey, Dec 2026).
    $nmapExe = "C:\Program Files (x86)\Nmap\nmap.exe"
    if (Test-Path $nmapExe) {
        Write-CyOk "nmap already installed — Network Probe subnet scan ready"
        return
    }
    Write-CyInfo "Installing nmap (required for Network Probe subnet scan)..."
    $attempts = @()
    $winget = Get-Command winget -ErrorAction SilentlyContinue
    if ($winget) {
        $attempts += ,@('winget', $winget.Source, @('install', '--id', 'Insecure.Nmap', '--silent',
            '--accept-package-agreements', '--accept-source-agreements'))
    }
    $choco = Get-Command choco -ErrorAction SilentlyContinue
    if ($choco) {
        $attempts += ,@('chocolatey', $choco.Source, @('install', 'nmap', '-y', '--no-progress'))
    }
    foreach ($a in $attempts) {
        try {
            $p = Start-Process -FilePath $a[1] -ArgumentList $a[2] -WindowStyle Hidden -PassThru `
                 -RedirectStandardOutput "$env:TEMP\cyedr-nmap.out" -RedirectStandardError "$env:TEMP\cyedr-nmap.err"
            $null = $p.Handle
            if (-not $p.WaitForExit(300000)) {
                & taskkill.exe /T /F /PID $p.Id 2>&1 | Out-Null
                Write-CyWarn "nmap install via $($a[0]) did not finish in 5 minutes (Npcap waits for a click) - stopped it"
                continue
            }
        } catch { continue }
        if (Test-Path $nmapExe) {
            Write-CyOk "nmap installed via $($a[0])"
            return
        }
    }
    Write-CyWarn "nmap not installed — Network Probe subnet scan unavailable. Install manually: https://nmap.org/download.html"
}

# ── PowerShell Script Block Logging ───────────────────────────────────────────
function Enable-PSLogging {
    Write-CyInfo "Enabling PowerShell Script Block Logging..."
    $regPath = "HKLM:\SOFTWARE\Policies\Microsoft\Windows\PowerShell\ScriptBlockLogging"
    New-Item -Path $regPath -Force | Out-Null
    Set-ItemProperty -Path $regPath -Name "EnableScriptBlockLogging" -Value 1 -Type DWord
    Set-ItemProperty -Path $regPath -Name "EnableScriptBlockInvocationLogging" -Value 1 -Type DWord
    Write-CyOk "PowerShell Script Block Logging enabled (EventID 4104 → channel Microsoft-Windows-PowerShell/Operational)"
}

# ── Write CyEDR config.json ────────────────────────────────────────────────────
function Deploy-Agent {
    Write-CyInfo "Writing CyEDR agent config..."

    # Write config
    $hostname  = $env:COMPUTERNAME
    $agentIp   = (Get-NetIPAddress -AddressFamily IPv4 |
                  Where-Object { $_.InterfaceAlias -notmatch "Loopback" } |
                  Select-Object -First 1).IPAddress
    $cfgObj = @{
        platform_url       = $Platform
        deploy_token       = $Token
        asset_type         = $AssetType
        hostname           = $hostname
        os_type            = "WINDOWS"
        edr_home           = $EdrHome
        poll_interval      = 60
        heartbeat_interval = 60
        telemetry_batch    = 20
        yara_binary        = "$EdrHome\yara64.exe"
        yara_rules         = "$EdrHome\yara_rules\cyassure.yar"
        quarantine_dir     = "$EdrHome\quarantine"
        ioc_cache          = "$EdrHome\ioc_cache\ioc.json"
        log_file           = $LogFile
        sysmon_channel     = "Microsoft-Windows-Sysmon/Operational"
    }
    # Out-File -Encoding UTF8 always prepends a UTF-8 BOM on Windows PowerShell
    # 5.1 (fixed only in PowerShell 7+'s "utf8NoBOM") — Go's encoding/json
    # does not skip a BOM, so cyedr-agent.exe crashed on every launch with
    # "config load failed: invalid character '﻿' looking for beginning
    # of value" (confirmed on genuine Windows 11 x64 hardware, 2026-09-06).
    # [IO.File]::WriteAllText with an explicit BOM-less UTF8Encoding avoids it.
    $cfgJson = $cfgObj | ConvertTo-Json -Depth 5
    [IO.File]::WriteAllText("$EdrHome\config.json", $cfgJson, (New-Object Text.UTF8Encoding $false))

    Write-CyOk "Agent deployed to $EdrHome"
}

# ── Enroll with platform ───────────────────────────────────────────────────────
function Invoke-Enrollment {
    Write-CyInfo "Enrolling with CyAssure 360 platform..."
    $hostname = $env:COMPUTERNAME
    $agentIp  = (Get-NetIPAddress -AddressFamily IPv4 |
                 Where-Object { $_.InterfaceAlias -notmatch "Loopback" } |
                 Select-Object -First 1).IPAddress

    # Detect default gateway MAC at install time (trusted corporate environment).
    # Seeds network zone auto-learning so the server can auto-suggest approval.
    $gwIp  = ""
    $gwMac = ""
    try {
        $gwIp = (Get-NetRoute -DestinationPrefix "0.0.0.0/0" | Sort-Object RouteMetric |
                 Select-Object -First 1).NextHop
        if ($gwIp) {
            $neighbor = Get-NetNeighbor -IPAddress $gwIp -ErrorAction SilentlyContinue |
                        Select-Object -First 1
            if ($neighbor) {
                $gwMac = $neighbor.LinkLayerAddress.ToUpper().Replace("-", ":")
            }
        }
    } catch {
        Write-CyWarn "Could not detect gateway MAC — zone auto-learning will rely on heartbeat"
    }

    # Matches cyedr-install.sh's HW_UUID (ioreg/machine-id/product_uuid) —
    # the server dedupes/updates an existing agent row by hardware_uuid (then
    # hostname) on re-enrollment; without it, every Windows reinstall was
    # silently creating a duplicate agent row instead of updating the old one.
    $hwUuid = ""
    try {
        $hwUuid = (Get-CimInstance -ClassName Win32_ComputerSystemProduct -ErrorAction Stop).UUID
    } catch {
        Write-CyWarn "Could not detect hardware UUID — hostname will be used for deduplication"
    }

    $body = @{
        deployment_token = $Token
        hostname    = $hostname
        os_type     = "WINDOWS"
        asset_type  = $AssetType
        agent_ip    = "$agentIp"
        version     = "1.0.0"
        gateway_ip  = "$gwIp"
        gateway_mac = "$gwMac"
        hardware_uuid = "$hwUuid"
        build_source = $Impl
    } | ConvertTo-Json

    try {
        $resp = Invoke-ApiJson -Method POST -Uri "$Platform/api/edr/agents/self-enroll" -Body $body
        $agentId = $resp.agent_id
        $enrollToken = $resp.enrollment_token
        if (-not $agentId) { Write-CyError "Enrollment response missing agent_id: $resp" }
        if (-not $enrollToken) { Write-CyError "Enrollment response missing enrollment_token: $resp" }

        # Update config with agent_id AND the per-agent enrollment_token — without the
        # latter, the agent falls back to the shared deploy_token for heartbeat/telemetry
        # auth, which never matches the server's per-agent token and 401s permanently.
        $cfg = Get-Content "$EdrHome\config.json" | ConvertFrom-Json
        $cfg | Add-Member -NotePropertyName "agent_id" -NotePropertyValue $agentId -Force
        $cfg | Add-Member -NotePropertyName "enrollment_token" -NotePropertyValue $enrollToken -Force
        # BOM-less write — see Deploy-Agent's identical fix for why.
        $cfgJson = $cfg | ConvertTo-Json -Depth 5
        [IO.File]::WriteAllText("$EdrHome\config.json", $cfgJson, (New-Object Text.UTF8Encoding $false))

        Write-CyOk "Enrolled — Agent ID: $agentId"
    } catch {
        Write-CyError "Enrollment failed: $_"
    }
}

# ── Install Windows Service ────────────────────────────────────────────────────
function Install-WindowsService {
    Write-CyInfo "Installing CyEDR Windows service..."

    $agentExe    = "$EdrHome\cyedr-agent.exe"
    $svcName     = "CyEDRAgent"
    $displayName = "CyAssure 360 EDR Agent"
    $description = "CyAssure 360 endpoint detection and response agent"

    # Remove existing service if present
    $existing = Get-Service -Name $svcName -ErrorAction SilentlyContinue
    if ($existing) {
        Stop-Service -Name $svcName -Force -ErrorAction SilentlyContinue
        sc.exe delete $svcName | Out-Null
        Start-Sleep -Seconds 2
    }

    # Skip service creation if one is still registered (e.g. the delete above
    # is pending until handles close)
    $afterMsi = Get-Service -Name $svcName -ErrorAction SilentlyContinue
    if ($afterMsi) {
        Write-CyOk "Service '$svcName' already present"
        return
    }

    # Try NSSM first (proper service wrapper), fallback to sc.exe/New-Service.
    #
    # NSSM is not optional cosmetics here — cyedr-agent.exe (the Go agent)
    # implements no native Windows Service Control Manager
    # protocol at all (no StartServiceCtrlDispatcher). Confirmed on genuine
    # Windows 11 x64 hardware (2026-09-06): registering the bare exe directly
    # via sc.exe/New-Service creates a service that times out 30s after every
    # start attempt (System log Event ID 7009, "timeout waiting for the
    # service to connect") because the process never checks in with the SCM
    # — it just runs as an ordinary console program and is killed. NSSM
    # bridges an arbitrary console exe to the SCM's expected protocol; without
    # it, the "service" this installer creates can never actually run.
    #
    # 2026-11-17: the agent now speaks the SCM protocol itself
    # (agent-go cmd/cyedr-agent/service_windows.go), so the New-Service
    # fallback below works when nssm can't be fetched (Cy360's copy behind an
    # old IAP rule, nssm.cc answering 503 to cloud addresses). nssm stays
    # first: an older agent binary still needs it.
    $nssmCmd = Get-Command "nssm" -ErrorAction SilentlyContinue
    $nssmExe = if ($nssmCmd) { $nssmCmd.Source } else { $null }
    $nssmDir  = "C:\Program Files\CyAssure\nssm"
    $wantArch = if ([Environment]::Is64BitOperatingSystem) { "win64" } else { "win32" }
    if (-not $nssmExe) {
        # Reuse the copy an earlier install left. Extracting over it fails with
        # "access denied" while that nssm.exe is still running the old service.
        $nssmExe = Get-ChildItem -LiteralPath $nssmDir -Filter "nssm.exe" -Recurse -ErrorAction SilentlyContinue |
            Where-Object { $_.DirectoryName -match $wantArch } |
            Select-Object -First 1 -ExpandProperty FullName
        if ($nssmExe) { Write-CyOk "Using nssm from an earlier install: $nssmExe" }
    }
    if (-not $nssmExe) {
        Write-CyInfo "nssm not found locally — downloading (required for cyedr-agent.exe to run as a real Windows service)..."
        try {
            # Cy360 serves the official nssm 2.24 zip; nssm.cc is only the
            # fallback (it answered 503 on 2026-11-08). Either copy must be the
            # official zip: it runs the agent as SYSTEM.
            $nssmZip = "$env:TEMP\nssm.zip"
            $nssmSha = "727D1E42275C605E0F04ABA98095C38A8E1E46DEF453CDFFCE42869428AA6743"
            $nssmOk = $false
            try {
                Download-File -Url "$Platform/api/edr/installer/nssm" -Dest $nssmZip
                $nssmOk = (Get-FileHash -LiteralPath $nssmZip -Algorithm SHA256).Hash -eq $nssmSha
            } catch { }
            if (-not $nssmOk) {
                Invoke-WebRequest -Uri "https://nssm.cc/release/nssm-2.24.zip" -OutFile $nssmZip -UseBasicParsing -TimeoutSec 120
                if ((Get-FileHash -LiteralPath $nssmZip -Algorithm SHA256).Hash -ne $nssmSha) {
                    Remove-Item -LiteralPath $nssmZip -Force -ErrorAction SilentlyContinue
                    throw "the nssm download isn't the official nssm 2.24 zip (SHA-256 mismatch)"
                }
            }
            Expand-Archive -LiteralPath $nssmZip -DestinationPath $nssmDir -Force
            Remove-Item -LiteralPath $nssmZip -Force -ErrorAction SilentlyContinue
            $nssmExe = Get-ChildItem -LiteralPath $nssmDir -Filter "nssm.exe" -Recurse -ErrorAction SilentlyContinue |
                Where-Object { $_.DirectoryName -match $wantArch } |
                Select-Object -First 1 -ExpandProperty FullName
            if ($nssmExe) {
                Write-CyOk "nssm downloaded: $nssmExe"
            } else {
                Write-CyWarn "nssm.zip did not contain a $wantArch\nssm.exe — registering the agent as a native Windows service instead (agents from 2026-11-17 answer the service manager themselves)"
            }
        } catch {
            Write-CyWarn "Could not download nssm ($($_.Exception.Message)) — registering the agent as a native Windows service instead (agents from 2026-11-17 answer the service manager themselves)"
        }
    }

    if ($nssmExe) {
        Write-CyInfo "Using NSSM to create service..."
        # Pass a bare relative filename, not the quoted absolute path.
        # Confirmed on genuine Windows 11 x64 hardware (2026-09-06):
        # PowerShell's argument marshalling to nssm.exe (a native process
        # invoked via `&`) silently drops embedded literal double-quotes
        # around "--config `"$EdrHome\config.json`"" before nssm ever sees
        # them — `nssm get <svc> AppParameters` came back as the unquoted
        # `--config C:\Program Files\CyAssure\edr\config.json`, so the agent
        # received "C:\Program" as its whole --config value (space-truncated)
        # and exited immediately (`config load failed: open C:\Program`),
        # which NSSM then endlessly restart-looped. AppDirectory is already
        # set to $EdrHome below, so a bare relative filename needs no
        # quoting at all and sidesteps this whole class of bug.
        & $nssmExe install $svcName $agentExe "--config config.json"
        & $nssmExe set $svcName DisplayName  $displayName
        & $nssmExe set $svcName Description  $description
        & $nssmExe set $svcName AppDirectory $EdrHome
        # Not the agent's own log: the agent rotates that file, and Windows
        # can't rename it while NSSM holds it open. NSSM only ever gets crash
        # output here.
        & $nssmExe set $svcName AppStdout    "$EdrHome\logs\cyedr_service.log"
        & $nssmExe set $svcName AppStderr    "$EdrHome\logs\cyedr_service.log"
        & $nssmExe set $svcName Start        SERVICE_AUTO_START
        & $nssmExe set $svcName AppRestartDelay 10000
    } else {
        # sc.exe's own hand-rolled command-line parser cannot reliably take a
        # binPath value with embedded spaces from PowerShell's argument
        # passing — confirmed on genuine Windows 11 x64 hardware (2026-09-06):
        # `sc.exe create ... binPath= "<path with spaces>" ...` returned exit
        # code 1639 (ERROR_INVALID_COMMAND_LINE) and printed sc.exe's own
        # USAGE text, meaning it never parsed ANY of the key=value pairs —
        # so no service was ever actually registered via this fallback path,
        # for either agent, on any real Windows box before this fix.
        # New-Service (built into Windows PowerShell 5.1) takes
        # -BinaryPathName as a real parameter and handles the quoting itself.
        $binPath = "`"$agentExe`" --config `"$EdrHome\config.json`""
        try {
            New-Service -Name $svcName -BinaryPathName $binPath -DisplayName $displayName `
                -Description $description -StartupType Automatic -ErrorAction Stop | Out-Null
        } catch {
            Write-CyError "Failed to create Windows service: $_"
        }
        sc.exe failure $svcName reset= 86400 actions= restart/10000/restart/30000/restart/60000 | Out-Null
    }

    sc.exe config $svcName start= delayed-auto | Out-Null
    Write-CyOk "Windows service '$svcName' created"
}

# ── Anti-tamper: protect CyEDR files ──────────────────────────────────────────
function Set-AntiTamper {
    Write-CyInfo "Applying anti-tamper protections..."

    # Only SYSTEM and administrators get in: config.json holds the enrollment
    # token. No Deny entry for Users: administrators belong to Users and a Deny
    # beats their Allow, which stopped an administrator running the documented
    # recovery command (--release-isolation) with "Access is denied".
    $acl = Get-Acl $EdrHome
    $acl.SetAccessRuleProtection($true, $false)
    foreach ($rule in @($acl.Access)) { [void]$acl.RemoveAccessRule($rule) }
    foreach ($who in @("NT AUTHORITY\SYSTEM", "BUILTIN\Administrators")) {
        $allow = New-Object System.Security.AccessControl.FileSystemAccessRule(
            $who, "FullControl", "ContainerInherit,ObjectInherit", "None", "Allow")
        $acl.AddAccessRule($allow)
    }
    Set-Acl -Path $EdrHome -AclObject $acl

    # Windows Event Log: log CyEDR service tamper attempts
    # Rule ID 101031 reserved for service-stop tamper detection (historical —
    # cy_cust_rules.xml that would have fired on it was removed 2026-07-27,
    # see CLAUDE.md; no rule currently consumes this event)
    Write-CyOk "Anti-tamper ACLs applied"
}

# ── Start service ──────────────────────────────────────────────────────────────
function Start-CyEDRService {
    Write-CyInfo "Starting CyEDR agent service..."
    Start-Service -Name "CyEDRAgent" -ErrorAction SilentlyContinue
    Start-Sleep -Seconds 3
    $svc = Get-Service -Name "CyEDRAgent" -ErrorAction SilentlyContinue
    if ($svc -and $svc.Status -eq "Running") {
        Write-CyOk "CyEDRAgent service is running"
    } else {
        Write-CyWarn "Service may not be running — check: Get-EventLog Application -Source CyEDRAgent"
    }
}

# ── Summary ────────────────────────────────────────────────────────────────────
function Show-Summary {
    Write-Host ""
    Write-Host "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━" -ForegroundColor Green
    Write-Host " CyEDR Agent Installation Complete                    " -ForegroundColor Green
    Write-Host "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━" -ForegroundColor Green
    Write-Host ""
    Write-Host "  Platform:   $Platform"
    Write-Host "  Agent home: $EdrHome"
    Write-Host "  Logs:       $LogFile"
    Write-Host ""
    Write-Host "  Status: Get-Service CyEDRAgent" -ForegroundColor Cyan
    Write-Host ""
    if ($script:SysmonRunning) {
        Write-Host "  Sysmon is active: Microsoft-Windows-Sysmon/Operational" -ForegroundColor Cyan
    } else {
        Write-Host "  Sysmon is NOT running: most Windows detection is off. Check Event Viewer > Application." -ForegroundColor Yellow
    }
    if (Test-Path "$TrayHome\cyedr-tray.exe") {
        Write-Host ""
        Write-Host "  Tray:       $TrayHome\cyedr-tray.exe (starts automatically at next logon, any user)" -ForegroundColor Cyan
        # Printed here permanently, not only inside the tray's dialogs — by the
        # time someone needs this, the tray may be showing the unreachable/red
        # state and this may be the only place it's written down.
        Write-Host "  Restart if stopped: use `"Start CyEDR...`" in the tray menu" -ForegroundColor Cyan
        Write-Host "              (asks for the CyEDR admin password, then a Windows UAC prompt)" -ForegroundColor Cyan
        Write-Host "              or from an elevated/Administrator PowerShell:" -ForegroundColor Cyan
        Write-Host "              sc start CyEDRAgent" -ForegroundColor Cyan
    }
    Write-Host "  Next: View endpoint in CyAssure 360 > Endpoint Fleet" -ForegroundColor Yellow
    Write-Host ""
}

# ── Main ───────────────────────────────────────────────────────────────────────
Write-Host ""
Write-Host "  ██████╗██╗   ██╗     ███████╗██████╗ ██████╗ " -ForegroundColor Blue
Write-Host " ██╔════╝╚██╗ ██╔╝     ██╔════╝██╔══██╗██╔══██╗" -ForegroundColor Blue
Write-Host " ██║      ╚████╔╝      █████╗  ██║  ██║██████╔╝" -ForegroundColor Blue
Write-Host " ╚██████╗   ██║███████╗███████╗██████╔╝██║  ██║" -ForegroundColor Blue
Write-Host "  ╚═════╝   ╚╝╚══════╝╚══════╝╚═════╝ ╚═╝  ╚═╝" -ForegroundColor Blue
Write-Host ""
Write-Host "  CyAssure 360 — CyEDR Endpoint Defense  |  FROM SIGNALS TO STRENGTH" -ForegroundColor Cyan
Write-Host "  Arch: $EdrArch" -ForegroundColor DarkGray
Write-Host ""

Assert-Admin
Initialize-Directories
Install-EdrBinary -Arch $EdrArch
Install-Sysmon
Install-Yara
Install-Nmap
Enable-PSLogging
Deploy-Agent
# Invoke-Enrollment must run before Set-AntiTamper: enrollment writes
# agent_id/enrollment_token back into config.json, but Set-AntiTamper denies
# Write/Delete/Modify on $EdrHome for BUILTIN\Users — a group the installing
# account belongs to even when it's also a local Administrator (NTFS DENY
# ACEs apply regardless of admin membership). Reversed, every real install
# failed enrollment with "Access to the path ... config.json is denied"
# (confirmed on genuine Windows 11 x64 hardware, 2026-09-06 — the first time
# this installer had ever actually run against real Windows).
Invoke-Enrollment
Set-AntiTamper
Install-WindowsService
$TrayExePath = Install-TrayBinary -Arch $EdrArch
if ($TrayExePath) { Install-TrayScheduledTask -TrayExe $TrayExePath }
Start-CyEDRService
Show-Summary

# SIG # Begin signature block
# MIItlgYJKoZIhvcNAQcCoIIthzCCLYMCAQExDzANBglghkgBZQMEAgEFADB5Bgor
# BgEEAYI3AgEEoGswaTA0BgorBgEEAYI3AgEeMCYCAwEAAAQQH8w7YFlLCE63JNLG
# KX7zUQIBAAIBAAIBAAIBAAIBADAxMA0GCWCGSAFlAwQCAQUABCCXeFykYQIpT0pK
# PT6iXZ9EhYGigJSqo4wtbAtHr3hA26CCFV4wggaMMIIEdKADAgECAhMzABCT3Csr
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
# BCANDTUYcmzhLkODhtYae/ZxYsP7Fqjq7AAZFxbIXTHRHzBNBgorBgEEAYI3AgEM
# MT8wPaAkgCIAQwB5AEUARABSACAAYgB5ACAAQwB5AEEAcwBzAHUAcgBloRWAE2h0
# dHBzOi8vY3lhc3N1cmUuZXUwDQYJKoZIhvcNAQEBBQAEggGAYKVvWTFE+Olgw6bX
# y8A65RJzbob6EyXEVoAsXfXPifZJ+ynB3a72fXNgoWiPzPSBcb2oxlttAwMP3PgV
# m/yoA+xqmOKZ9ssFB4wddKksPqAVGVE4ZerawK8ZVvhqiFinml6HCYY8jwPix5UE
# a6mCMRxqt5tv7uK8utxtDfCCxUdEsEHVccY6Rmnav2OcXAk6/YvZhVMKCss1qSEi
# iyJ9vouJrsNQn7OJj+r3kxqkE4jSIZJtSRuz/YwtC70xeuuJ4kao996QWsE3Psde
# FsCC1LkSa66iqCmfJQUPPas/XNjBFShwzesBVM1HP/S76/iDI669R+GbMp5HzCdb
# LfESG89IEfukv+hajn7ljW6CWsu2THaldtDitKC1ygei7rUAO+NtzJOQlnEWqO9a
# yYEETf3OkGfwbKK7Eg09cZ/0HNRrhBWK2CIww2Qu+R+dhKdebGEY/u7g1QFJ78Md
# HLhAAvMIjsu9qy9uCP3fqgKtA2ZTnb/OQrlY1OHkV0OsmuFSoYIUsjCCFK4GCisG
# AQQBgjcDAwExghSeMIIUmgYJKoZIhvcNAQcCoIIUizCCFIcCAQMxDzANBglghkgB
# ZQMEAgEFADCCAWoGCyqGSIb3DQEJEAEEoIIBWQSCAVUwggFRAgEBBgorBgEEAYRZ
# CgMBMDEwDQYJYIZIAWUDBAIBBQAEIAhpUTAxdUJc5Im9SujtkSHX0RqTtXVnRa//
# 2y9XwahjAgZrKYuVVu0YEzIwMjYxMjI0MTM1NTExLjIyMlowBIACAfSggemkgeYw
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
# SIb3DQEJAzENBgsqhkiG9w0BCRABBDAvBgkqhkiG9w0BCQQxIgQgm7ki8T1aSDs2
# dycmlGP3j6jDhTQbwdt4oO4l0tqMOUYwgd0GCyqGSIb3DQEJEAIvMYHNMIHKMIHH
# MIGgBCDVNHOUvgIdIdZtjeq1ZqYiUrHSqB08uGvHcuLQ9sxQ8DB8MGWkYzBhMQsw
# CQYDVQQGEwJVUzEeMBwGA1UEChMVTWljcm9zb2Z0IENvcnBvcmF0aW9uMTIwMAYD
# VQQDEylNaWNyb3NvZnQgUHVibGljIFJTQSBUaW1lc3RhbXBpbmcgQ0EgMjAyMAIT
# MwAAAGLHQ+BblujRoQAAAAAAYjAiBCAZ+o98K+g1iSTXLSUs60kkpvJSGdF+Ehoi
# y5EqTM47VDANBgkqhkiG9w0BAQsFAASCAgBH1iehyP5VputNCzynWuuA2nsbcPXl
# c7VgXIQr6yegxxl7/1sefdkAFrJZaWwf509ez2Vp4cDZno5KLyNs3y2Iz3h3Wc72
# kJlP8LIXY2ug+fHqpVyZY4LCLIy1bPn/m4mxvcXMspyjAgdSvyGPo+pT5zzW4PZZ
# SU6yXh9Ssr+OEjsvHculjBDFw8ZGDRr/drrH3LU/qPWzpYWPhI9R8BSTTegiX2IF
# /Z03T1UyL4JESf0FQvq6IV06T0xDkMIyMVsLdJY28mM4aZlwtE29zxNcgJlShNCv
# 8eBBZY8vh+07ByL+uLQqpDfcWj26+Xkg7N31QF3ajrtOuLdzOYPkQ7L4UCLTxd01
# QYhEvB3NCPQz8d6iiqMzuKw6TgrvdU5FD7LiwbLpxmSubzJcmna3dXJrFvIdpj70
# HJcuVLLlqpmW8IyArgIWRyZTt3e1csws/Bk/jc8y0jiLVr1rDvZiw/VlCE/2NqNC
# oFl4KEI0JXXOA/VgjKW21jgK4V68/SWg9Dqqa9pfSUwYIVZtkU1P8Ov3xuTFzmap
# bmPoBuamYKRoGAYSp8FJIQETZwB7TsluE5e60rehJLtbIlhKsaWTYZ+O9klulqIS
# m6lHZJzQ2rN0kqbLRn4TbJB7JudxdewLqyK1QyPRKi9DtqzWyObUwVLqgznRuTha
# eyaRmWQgSHHGdQ==
# SIG # End signature block
