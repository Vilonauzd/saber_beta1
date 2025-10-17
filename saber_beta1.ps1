#requires -Version 5.1
<#
.SYNOPSIS
    SaberDeploy‑Cylance – Robust, redundant deployment of CylanceOptics MSI across AD servers.

.DESCRIPTION
    This script copies the CylanceOptics_x64.msi from a UNC location to each target server,
    attempts installation via multiple mechanisms (WinRM, SMB/Admin$, scheduled tasks,
    remote services, WMIC), and logs detailed results. It explicitly handles the ten most
    common failure scenarios with detection, remediation, and fallback logic.

.PARAMETER MsiPath
    UNC path to the CylanceOptics_x64.msi file (required).

.PARAMETER InstallToken
    Cylance PIDKEY token for activation (required).

.PARAMETER UseFQDN
    When set, target names are expanded to FQDN using DomainSuffix.

.PARAMETER DomainSuffix
    Domain suffix used when -UseFQDN is supplied. Default: saracenenergy.local

.PARAMETER SkipPing
    Bypass the initial ping/DNS reachability test.

.PARAMETER SkipWinRM
    Assume WinRM is already enabled and skip the initial check.

.PARAMETER AllowSMB
    Permit SMB/Admin$ fallback methods if WinRM fails.

.PARAMETER TargetsFile
    Path to a plain‑text file containing one target per line. If omitted, a built‑in list is used.

.PARAMETER MaxParallelJobs
    Maximum number of concurrent background jobs (default 5). Set to 1 for fully sequential execution.

.EXAMPLE
    .\SaberDeploy-Cylance.ps1 -MsiPath '\\domain.local\scripts\Cylance\CylanceOptics_x64.msi' `
        -InstallToken 'ABCD-1234-EFGH-5678' -TargetsFile '.\SampleTargets.txt' -AllowSMB

.NOTES
    Author:  Your Name (or team)
    Date:    2025‑10‑17
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory=$true)][ValidateNotNullOrEmpty()][string]$MsiPath,
    [Parameter(Mandatory=$true)][ValidateNotNullOrEmpty()][string]$InstallToken,
    [switch]$UseFQDN,
    [string]$DomainSuffix = "saracenenergy.local",
    [switch]$SkipPing,
    [switch]$SkipWinRM,
    [switch]$AllowSMB,
    [string]$TargetsFile,
    [int]$MaxParallelJobs = 5
)

# -------------------------------------------------------------------------
# Global strict error handling
# -------------------------------------------------------------------------
$ErrorActionPreference = 'Stop'
$PSDefaultParameterValues['*:ErrorAction'] = 'Stop'

# -------------------------------------------------------------------------
# Session logging / output directories
# -------------------------------------------------------------------------
$SessionId   = (Get-Date -Format 'yyyyMMdd_HHmmss')
$BaseDir     = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).Path }
$OutDir      = Join-Path $BaseDir ("SaberDeploy_Cylance_Logs_{0}" -f $SessionId)
$CacheDir    = Join-Path $OutDir "Cache"
New-Item -Path $OutDir   -ItemType Directory -Force | Out-Null
New-Item -Path $CacheDir -ItemType Directory -Force | Out-Null

$TranscriptFile = Join-Path $OutDir "MASTER_Transcript.txt"
try { Start-Transcript -Path $TranscriptFile -Force | Out-Null } catch {}

Write-Host "================================================================================" -ForegroundColor Cyan
Write-Host " SaberDeploy‑Cylance :: $(Get-Date)" -ForegroundColor Cyan
Write-Host " Logs: $OutDir" -ForegroundColor Cyan
Write-Host " MSI : $MsiPath" -ForegroundColor Cyan
Write-Host "================================================================================" -ForegroundColor Cyan

# -------------------------------------------------------------------------
# Default target list (used if no TargetsFile supplied)
# -------------------------------------------------------------------------
$DefaultTargets = @(
    'SE-006','SE-008','SE-013','SE-015','SE-055','SE-066','SE-075','SE-077',
    'SE-099','SE-116','SE-119','SE-120','SE-134','SE-135','SE-141','SE-157',
    'SE-161','SE-162','SE-167','SE-185','SE-186','SE-190','SE-195','SE-203',
    'SE-208','SE-223','SE-232','SE-244','SE-322','SE-332','SE-344','SE-409',
    'SE-421','SE-422','SE-700','SE-701','SE-AUDIT','SE-CHRON','SE-DAYZER',
    'SE-DAYZER2','SEDC','SEFS6','SE-HOU-AD00','SE-HOU-AD01','SE-HOU-ADC00',
    'SE-HOU-DUO','SE-QBOOKS','SEREPL0','SESVN','SEVMDANG','SE-WAKEFIELD1',
    'SE-WIN10','TONYCOMPASSVM','TONYQUICKBOOKS','TRADECONF','VISUALCRON'
)

if ($TargetsFile -and (Test-Path $TargetsFile)) {
    $Targets = Get-Content -LiteralPath $TargetsFile |
        Where-Object { $_ -and $_.Trim() } |
        ForEach-Object { $_.Trim() }
} else {
    $Targets = $DefaultTargets
}
$Targets = $Targets | Sort-Object -Unique

if ($UseFQDN) {
    $Targets = $Targets | ForEach-Object { "{0}.{1}" -f $_, $DomainSuffix }
}

# -------------------------------------------------------------------------
# Helper: Run external commands with logging and error handling
# -------------------------------------------------------------------------
function Invoke-External {
    param(
        [Parameter(Mandatory=$true)][string]$Cmd,
        [Parameter()][string[]]$Args = @(),
        [Parameter(Mandatory=$true)][string]$LogFile
    )
    $proc = Start-Process -FilePath $Cmd -ArgumentList $Args `
        -RedirectStandardOutput "$env:TEMP\cmd.out" `
        -RedirectStandardError  "$env:TEMP\cmd.err" `
        -PassThru -WindowStyle Hidden

    $proc.WaitForExit()
    Get-Content "$env:TEMP\cmd.out","$env:TEMP\cmd.err" |
        Out-File -Append -Encoding UTF8 -FilePath $LogFile

    if ($proc.ExitCode -ne 0) {
        throw "Command `$Cmd $($Args -join ' ')` failed with exit code $($proc.ExitCode). See $LogFile"
    }
}

# -------------------------------------------------------------------------
# Helper: Ping/DNS reachability with exponential back‑off
# -------------------------------------------------------------------------
function Test-HostReachable {
    param(
        [Parameter(Mandatory=$true)][string]$ComputerName,
        [int]$MaxAttempts = 4
    )
    $delay = 2
    for ($i=1; $i -le $MaxAttempts; $i++) {
        if (Test-Connection -ComputerName $ComputerName -Count 1 -Quiet -ErrorAction SilentlyContinue) {
            return $true
        }
        Write-Warning "Ping to $ComputerName failed – retry $i/$MaxAttempts after $delay sec"
        Start-Sleep -Seconds $delay
        $delay *= 2
    }
    return $false
}

# -------------------------------------------------------------------------
# Helper: Future start time for scheduled tasks (default +2 min)
# -------------------------------------------------------------------------
function Get-FutureStartTime {
    param([int]$OffsetSeconds = 120)   # 2 minutes by default
    $t = (Get-Date).AddSeconds($OffsetSeconds)
    return $t.ToString('HH:mm')
}

# -------------------------------------------------------------------------
# Helper: Generic retry wrapper with exponential back‑off
# -------------------------------------------------------------------------
function Invoke-WithRetries {
    param(
        [Parameter(Mandatory=$true)][scriptblock]$ScriptBlock,
        [int]$MaxAttempts = 5,
        [int]$MaxBackoffSec = 20,
        [string]$ActionName = "operation"
    )
    $attempt = 0
    $delay   = 1
    while ($attempt -lt $MaxAttempts) {
        $attempt++
        try { return & $ScriptBlock } catch {
            Write-Warning ("{0} attempt {1}/{2} failed: {3}" -f $ActionName,$attempt,$MaxAttempts,$_.Exception.Message)
            Start-Sleep -Seconds $delay
            $delay = [Math]::Min($delay*2, $MaxBackoffSec)
        }
    }
    throw "All attempts to perform `$ActionName` have failed."
}

# -------------------------------------------------------------------------
# Helper: Test admin$ share accessibility
# -------------------------------------------------------------------------
function Test-AdminShare {
    param([string]$ComputerName)
    try { Test-Path "\\$ComputerName\admin$" } catch { $false }
}

# -------------------------------------------------------------------------
# Helper: Test WinRM connectivity
# -------------------------------------------------------------------------
function Test-WinRM {
    param([string]$ComputerName)
    try {
        Test-WSMan -ComputerName $ComputerName -Authentication Default -ErrorAction Stop | Out-Null
        return $true
    } catch { return $false }
}

# -------------------------------------------------------------------------
# WinRM enablement methods (SCM, Scheduled Task, WMIC, Registry)
# -------------------------------------------------------------------------
function Enable-WinRM-BySCM {
    param([string]$ComputerName)
    try { sc.exe \\$ComputerName config WinRM start= auto | Out-Null } catch {}
    try { sc.exe \\$ComputerName start  WinRM              | Out-Null } catch {}
}

function Enable-WinRM-ByTask {
    param([string]$ComputerName)
    $task = "Saber_EnableWinRM_" + (Get-Random)
    $st   = Get-FutureStartTime 60
    $tr   = 'powershell.exe -NoLogo -NoProfile -WindowStyle Hidden -Command "winrm quickconfig -q"'
    Invoke-External -Cmd 'schtasks' -Args @('/create','/s',$ComputerName,'/sc','once','/st',$st,
        '/ru','SYSTEM','/tn',$task,'/tr',$tr,'/f') -LogFile $log
    Invoke-External -Cmd 'schtasks' -Args @('/run','/s',$ComputerName,'/tn',$task) -LogFile $log
    Start-Sleep -Seconds 6
    Invoke-External -Cmd 'schtasks' -Args @('/delete','/s',$ComputerName,'/tn',$task,'/f') -LogFile $log
}

function Enable-WinRM-ByWMIC {
    param([string]$ComputerName)
    wmic /node:$ComputerName process call create "winrm quickconfig -q" | Out-Null
}

function Enable-WinRM-ByRegistry {
    param([string]$ComputerName)
    reg.exe ADD "\\$ComputerName\HKLM\SYSTEM\CurrentControlSet\Services\WinRM" /v Start /t REG_DWORD /d 2 /f | Out-Null
    try { sc.exe \\$ComputerName start WinRM | Out-Null } catch {}
}

# -------------------------------------------------------------------------
# SMB remediation (ensure File & Printer Sharing firewall rule is enabled)
# -------------------------------------------------------------------------
function Remediate-SMB {
    param([string]$ComputerName)
    # Ensure Server and Workstation services are set to auto/start
    try { sc.exe \\$ComputerName config LanmanServer start= auto      | Out-Null } catch {}
    try { sc.exe \\$ComputerName start  LanmanServer                   | Out-Null } catch {}
    try { sc.exe \\$ComputerName config LanmanWorkstation start= auto | Out-Null } catch {}
    try { sc.exe \\$ComputerName start  LanmanWorkstation             | Out-Null } catch {}

    $task = "Saber_EnableSMB_" + (Get-Random)
    $st   = Get-FutureStartTime 60
    # Use PowerShell to run netsh with the group name quoted correctly
    $psCmd = "netsh advfirewall firewall set rule group='File and Printer Sharing' new enable='Yes'"
    $tr    = "powershell.exe -NoLogo -NoProfile -WindowStyle Hidden -Command `"$psCmd`""
    Invoke-External -Cmd 'schtasks' -Args @('/create','/s',$ComputerName,'/sc','once','/st',$st,
        '/ru','SYSTEM','/tn',$task,'/tr',$tr,'/f') -LogFile $log
    Invoke-External -Cmd 'schtasks' -Args @('/run','/s',$ComputerName,'/tn',$task) -LogFile $log
    Start-Sleep -Seconds 6
    Invoke-External -Cmd 'schtasks' -Args @('/delete','/s',$ComputerName,'/tn',$task,'/f') -LogFile $log
}

# -------------------------------------------------------------------------
# Verify pending reboot (registry key)
# -------------------------------------------------------------------------
function Test-PendingReboot {
    param([string]$ComputerName)
    try {
        $regPath = "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending"
        $sb = { Test-Path $using:regPath }
        return Invoke-Command -ComputerName $ComputerName -ScriptBlock $sb -ErrorAction SilentlyContinue
    } catch { return $false }
}

# -------------------------------------------------------------------------
# Check free disk space on remote host (requires WinRM or SMB)
# -------------------------------------------------------------------------
function Get-FreeDiskSpaceGB {
    param(
        [Parameter(Mandatory=$true)][string]$ComputerName,
        [ValidateSet('WinRM','SMB')][string]$Method
    )
    if ($Method -eq 'WinRM') {
        $script = {
            (Get-PSDrive -PSProvider FileSystem | Where-Object { $_.Root -eq 'C:\' }).Free / 1GB
        }
        try {
            return Invoke-Command -ComputerName $ComputerName -ScriptBlock $script -ErrorAction Stop
        } catch { return $null }
    } else {
        # SMB – use WMI over DCOM (no WinRM needed)
        try {
            $wmi = Get-WmiObject -Class Win32_LogicalDisk -Filter "DeviceID='C:'" -ComputerName $ComputerName -ErrorAction Stop
            return [math]::Round($wmi.FreeSpace / 1GB,2)
        } catch { return $null }
    }
}

# -------------------------------------------------------------------------
# Cache the MSI locally (once per run) and verify integrity
# -------------------------------------------------------------------------
function Get-LocalCachedMSI {
    param(
        [Parameter(Mandatory=$true)][string]$SourceUNC,
        [Parameter(Mandatory=$true)][string]$CacheDir
    )
    if (-not (Test-Path $SourceUNC)) { throw "MSI not found at UNC: $SourceUNC" }
    $dest = Join-Path $CacheDir "CylanceOptics_x64.msi"

    Invoke-WithRetries -ActionName "cache-copy" -ScriptBlock {
        Copy-Item -LiteralPath $SourceUNC -Destination $dest -Force
        if (-not (Test-Path $dest)) { throw "Cache copy failed" }
        $len = (Get-Item $dest).Length
        if ($len -lt 100KB) { throw "Cached MSI too small ($len bytes)" }
    }

    # Optional: compute SHA256 hash for future integrity checks
    $hash = Get-FileHash -Path $dest -Algorithm SHA256 | Select-Object -ExpandProperty Hash
    Write-Verbose "Cached MSI SHA256: $hash"
    return $dest
}

# -------------------------------------------------------------------------
# Copy MSI via WinRM (session with timeout + job)
# -------------------------------------------------------------------------
function WinRM-CopyMSI {
    param(
        [Parameter(Mandatory=$true)][string]$ComputerName,
        [Parameter(Mandatory=$true)][string]$LocalMSIPath
    )
    $remotePath = "C:\Windows\Temp\CylanceOptics_x64.msi"
    $s = $null
    try {
        $sessionOpts = New-PSSessionOption -OperationTimeoutSec 30 -OpenTimeoutSec 15 -IdleTimeoutSec 60
        $s = New-PSSession -ComputerName $ComputerName -SessionOption $sessionOpts -ErrorAction Stop

        $copyJob = Start-Job -ScriptBlock {
            param($src,$dst,$sess)
            Copy-Item -Path $src -Destination $dst -ToSession $sess -Force -ErrorAction Stop
        } -ArgumentList $LocalMSIPath, $remotePath, $s

        if (Wait-Job $copyJob -Timeout 120) {
            Receive-Job $copyJob -ErrorAction Stop | Out-Null
        } else {
            Stop-Job $copyJob
            throw "Copy‑to‑WinRM timed out after 2 min"
        }
    } finally {
        if ($s) { Remove-PSSession $s }
    }
    return $remotePath
}

# -------------------------------------------------------------------------
# Copy MSI via Admin$ share (SMB)
# -------------------------------------------------------------------------
function SMB-CopyMSI {
    param(
        [Parameter(Mandatory=$true)][string]$ComputerName,
        [Parameter(Mandatory=$true)][string]$LocalMSIPath
    )
    if (-not (Test-AdminShare -ComputerName $ComputerName)) { throw "Admin$ share not reachable on $ComputerName" }
    $dest = "\\$ComputerName\admin$\Temp\CylanceOptics_x64.msi"
    Copy-Item -LiteralPath $LocalMSIPath -Destination $dest -Force
    return $dest
}

# -------------------------------------------------------------------------
# Remote MSI install via WinRM (bounded wait, retry on failure)
# -------------------------------------------------------------------------
function Remote-InstallMSI-WinRM {
    param(
        [Parameter(Mandatory=$true)][string]$ComputerName,
        [Parameter(Mandatory=$true)][string]$RemoteMSI,
        [Parameter(Mandatory=$true)][string]$Token
    )
    $sb = {
        param($RemoteMSI,$Token)
        $log = Join-Path $env:TEMP "Cylance_Install.log"
        if (-not (Test-Path $RemoteMSI)) { throw "MSI missing on remote: $RemoteMSI" }

        $args = "/i `"$RemoteMSI`" /qn /norestart PIDKEY=`"$Token`" /L*V `"$log`""
        $proc = Start-Process -FilePath msiexec.exe -ArgumentList $args -PassThru -WindowStyle Hidden

        $maxWaitSec = 600   # 10 minutes
        $elapsed    = 0
        while (-not $proc.HasExited -and $elapsed -lt $maxWaitSec) {
            Start-Sleep -Seconds 5
            $elapsed += 5
        }
        if (-not $proc.HasExited) {
            Stop-Process -Id $proc.Id -Force
            throw "MSI install timed out after $($maxWaitSec/60) min"
        } elseif ($proc.ExitCode -ne 0) {
            # attempt a reinstall before falling back to scheduled task
            $reArgs = "/i `"$RemoteMSI`" REINSTALL=ALL REINSTALLMODE=vomus /qn /norestart PIDKEY=`"$Token`" /L*V `"$log`""
            $proc2 = Start-Process -FilePath msiexec.exe -ArgumentList $reArgs -PassThru -WindowStyle Hidden
            if ($proc2.ExitCode -ne 0) {
                throw "Reinstall failed, exit code $($proc2.ExitCode)"
            }
        }

        # Give the service a moment to appear
        Start-Sleep -Seconds 5

        $svc = Get-Service |
            Where-Object { $_.Name -eq 'CylanceSvc' -or $_.DisplayName -like '*Cylance*OPTICS*' -or $_.DisplayName -like '*Cylance Optics*' } |
            Select-Object -First 1

        if (-not $svc) { throw "Install completed but Cylance service not found." }
        try {
            if ($svc.Status -ne 'Running') { Start-Service $svc.Name -ErrorAction SilentlyContinue }
        } catch {}
        @{ Service = $svc.Name; Status = $svc.Status }
    }

    Invoke-Command -ComputerName $ComputerName -ScriptBlock $sb -ArgumentList @($RemoteMSI,$Token) -ErrorAction Stop
}

# -------------------------------------------------------------------------
# Fallback installation methods (scheduled task, remote service, WMIC)
# -------------------------------------------------------------------------
function Install-By-ScheduledTaskLocal {
    param(
        [Parameter(Mandatory=$true)][string]$ComputerName,
        [Parameter(Mandatory=$true)][string]$RemoteMSI,
        [Parameter(Mandatory=$true)][string]$Token
    )
    $task = "Saber_Cylance_Local_" + (Get-Random)
    $st   = Get-FutureStartTime 60
    $tr   = "msiexec.exe /i `"$RemoteMSI`" /qn /norestart PIDKEY=`"$Token`" /L*V C:\Windows\Temp\Cylance_Install.log"
    Invoke-External -Cmd 'schtasks' -Args @('/create','/s',$ComputerName,'/sc','once','/st',$st,
        '/ru','SYSTEM','/RL','HIGHEST','/tn',$task,'/tr',$tr,'/f') -LogFile $log
    Invoke-External -Cmd 'schtasks' -Args @('/run','/s',$ComputerName,'/tn',$task) -LogFile $log
    Start-Sleep -Seconds 20
    Invoke-External -Cmd 'schtasks' -Args @('/delete','/s',$ComputerName,'/tn',$task,'/f') -LogFile $log
}

function Install-By-RemoteServiceLocal {
    param(
        [Parameter(Mandatory=$true)][string]$ComputerName,
        [Parameter(Mandatory=$true)][string]$RemoteMSI,
        [Parameter(Mandatory=$true)][string]$Token
    )
    $svc = "SaberCyl" + (Get-Random)
    $bin = "cmd.exe /c msiexec.exe /i `"$RemoteMSI`" /qn /norestart PIDKEY=`"$Token`" /L*V C:\Windows\Temp\Cylance_Install.log & sc delete $svc"
    Invoke-External -Cmd 'sc.exe' -Args @('\\',$ComputerName,'create',$svc,'binPath=',$bin,'start=','demand') -LogFile $log
    Invoke-External -Cmd 'sc.exe' -Args @('\\',$ComputerName,'start',$svc) -LogFile $log
    Start-Sleep -Seconds 20
    Invoke-External -Cmd 'sc.exe' -Args @('\\',$ComputerName,'delete',$svc) -LogFile $log
}

function Install-By-WMICLocal {
    param(
        [Parameter(Mandatory=$true)][string]$ComputerName,
        [Parameter(Mandatory=$true)][string]$RemoteMSI,
        [Parameter(Mandatory=$true)][string]$Token
    )
    $cmd = "msiexec.exe /i `"$RemoteMSI`" /qn /norestart PIDKEY=`"$Token`" /L*V C:\Windows\Temp\Cylance_Install.log"
    wmic /node:$ComputerName process call create "$cmd" | Out-Null
}

# -------------------------------------------------------------------------
# Verify Cylance service post‑install
# -------------------------------------------------------------------------
function Verify-CylanceService {
    param([string]$ComputerName)
    try {
        $svc = Invoke-Command -ComputerName $ComputerName -ScriptBlock {
            Get-Service |
                Where-Object { $_.Name -eq 'CylanceSvc' -or $_.DisplayName -like '*Cylance*PROTECT*' -or $_.DisplayName -like '*Cylance Optics*' } |
                Select-Object -First 1
        } -ErrorAction Stop

        if ($svc) {
            try { if ($svc.Status -ne 'Running') { Start-Service -Name $svc.Name -ErrorAction SilentlyContinue } } catch {}
            return @{ Name = $svc.Name; Status = $svc.Status }
        } else {
            return $null
        }
    } catch { return $null }
}

# -------------------------------------------------------------------------
# Check time synchronization (warn if offset > 2 min)
# -------------------------------------------------------------------------
function Test-TimeSync {
    param([string]$ComputerName)
    try {
        $remoteTime = Invoke-Command -ComputerName $ComputerName -ScriptBlock { Get-Date } -ErrorAction Stop
        $localTime  = Get-Date
        $offsetSec  = [Math]::Abs(($remoteTime - $localTime).TotalSeconds)
        return $offsetSec -le 120   # true if within 2 minutes
    } catch { return $false }
}

# -------------------------------------------------------------------------
# Worker function – processes a single target
# -------------------------------------------------------------------------
$Worker = {
    param(
        [string]$ComputerName,
        [string]$LocalCachedMSI,
        [string]$OutDir,
        [switch]$SkipPing,
        [switch]$SkipWinRM,
        [switch]$AllowSMB,
        [string]$InstallToken
    )

    $log = Join-Path $OutDir ("{0}.log" -f $ComputerName)
    $result = [ordered]@{
        Computer          = $ComputerName
        Reachable         = $false
        WinRMInitially    = $false
        WinRMFinally      = $false
        SMBReachable      = $false
        TimeSyncOK        = $false
        DiskSpaceGB       = $null
        PathUsed          = $null
        ServiceName       = $null
        ServiceState      = $null
        Result            = 'Failed'
        Error             = $null
        StartedAt         = (Get-Date)
        FinishedAt        = $null
    }

    Write-Host "[>] $ComputerName :: starting" -ForegroundColor Cyan
    "==== $ComputerName :: Start $(Get-Date) ====" | Out-File -FilePath $log -Append -Encoding UTF8

    try {
        # -------------------------------------------------------------
        # 1. DNS / Ping reachability (scenario #1)
        # -------------------------------------------------------------
        if (-not $SkipPing) {
            $online = Test-HostReachable -ComputerName $ComputerName
        } else {
            $online = $true
        }
        $result.Reachable = [bool]$online
        if (-not $online) { throw "Ping/unreachable" }

        # -------------------------------------------------------------
        # 2. Time sync check (scenario #10)
        # -------------------------------------------------------------
        $timeOK = Test-TimeSync -ComputerName $ComputerName
        $result.TimeSyncOK = $timeOK
        if (-not $timeOK) {
            Write-Warning "Clock skew > 2 min on $ComputerName – scheduled tasks may misfire."
        }

        # -------------------------------------------------------------
        # 3. Disk space check (scenario #9)
        # -------------------------------------------------------------
        $freeGB = Get-FreeDiskSpaceGB -ComputerName $ComputerName -Method ($SkipWinRM ? 'SMB' : 'WinRM')
        $result.DiskSpaceGB = $freeGB
        if ($null -eq $freeGB) {
            Write-Warning "Unable to determine free disk space on $ComputerName."
        } elseif ($freeGB -lt 1.5) {   # require at least ~1 GB free (MSI ~300 MB)
            throw "Insufficient free disk space on ${ComputerName}: ${freeGB}GB"
        }

        # -------------------------------------------------------------
        # 4. Pending reboot detection (scenario #7)
        # -------------------------------------------------------------
        if (Test-PendingReboot -ComputerName $ComputerName) {
            Write-Warning "Pending reboot detected on $ComputerName – attempting to trigger reboot."
            try { Restart-Computer -ComputerName $ComputerName -Force -ErrorAction Stop } catch {}
            throw "Reboot required before proceeding"
        }

        # -------------------------------------------------------------
        # 5. Initial WinRM test (scenario #2)
        # -------------------------------------------------------------
        $winrmOK = $true
        if (-not $SkipWinRM) {
            $winrmOK = Test-WinRM -ComputerName $ComputerName
        }
        $result.WinRMInitially = $winrmOK

        # -------------------------------------------------------------
        # 6. Try direct WinRM copy + install (primary path)
        # -------------------------------------------------------------
        if ($winrmOK) {
            try {
                $remotePath = WinRM-CopyMSI -ComputerName $ComputerName -LocalMSIPath $LocalCachedMSI
                $info = Remote-InstallMSI-WinRM -ComputerName $ComputerName -RemoteMSI $remotePath -Token $InstallToken
                $result.PathUsed      = "WinRM"
                $result.ServiceName   = $info.Service
                $result.ServiceState  = $info.Status
                $result.Result        = 'Success'
                return [pscustomobject]$result
            } catch {
                "Direct WinRM copy/install failed: $($_.Exception.Message)" | Out-File -FilePath $log -Append
            }
        }

        # -------------------------------------------------------------
        # 7. Enable WinRM via multiple mechanisms (scenario #2)
        # -------------------------------------------------------------
        Write-Host "Attempting to enable WinRM on $ComputerName..." -ForegroundColor Yellow
        Enable-WinRM-BySCM -ComputerName $ComputerName
        Start-Sleep -Seconds 3

        if (-not (Test-WinRM -ComputerName $ComputerName)) {
            Enable-WinRM-ByTask -ComputerName $ComputerName
            Start-Sleep -Seconds 6
        }
        if (-not (Test-WinRM -ComputerName $ComputerName)) {
            Enable-WinRM-ByWMIC -ComputerName $ComputerName
            Start-Sleep -Seconds 3
        }
        if (-not (Test-WinRM -ComputerName $ComputerName)) {
            Enable-WinRM-ByRegistry -ComputerName $ComputerName
            Start-Sleep -Seconds 3
        }

        $winrmOK2 = Test-WinRM -ComputerName $ComputerName
        $result.WinRMFinally = $winrmOK2

        if ($winrmOK2) {
            try {
                $remotePath = WinRM-CopyMSI -ComputerName $ComputerName -LocalMSIPath $LocalCachedMSI
                $info = Remote-InstallMSI-WinRM -ComputerName $ComputerName -RemoteMSI $remotePath -Token $InstallToken
                $result.PathUsed      = "WinRM (after enable)"
                $result.ServiceName   = $info.Service
                $result.ServiceState  = $info.Status
                $result.Result        = 'Success'
                return [pscustomobject]$result
            } catch {
                "WinRM copy/install after enable failed: $($_.Exception.Message)" | Out-File -FilePath $log -Append
            }
        }

        # -------------------------------------------------------------
        # 8. SMB remediation (scenario #3) – ensure admin$ reachable
        # -------------------------------------------------------------
        Write-Host "Remediating SMB on $ComputerName..." -ForegroundColor Yellow
        Remediate-SMB -ComputerName $ComputerName
        Start-Sleep -Seconds 3

        $smbOK = Test-AdminShare -ComputerName $ComputerName
        $result.SMBReachable = [bool]$smbOK

        # -------------------------------------------------------------
        # 9. Retry WinRM after SMB remediation (some firewalls block WinRM until SMB is open)
        # -------------------------------------------------------------
        if ($smbOK) {
            $winrmAfterSMB = Test-WinRM -ComputerName $ComputerName
            if ($winrmAfterSMB) {
                try {
                    $remotePath = WinRM-CopyMSI -ComputerName $ComputerName -LocalMSIPath $LocalCachedMSI
                    $info = Remote-InstallMSI-WinRM -ComputerName $ComputerName -RemoteMSI $remotePath -Token $InstallToken
                    $result.PathUsed      = "WinRM (after SMB remediation)"
                    $result.ServiceName   = $info.Service
                    $result.ServiceState  = $info.Status
                    $result.Result        = 'Success'
                    return [pscustomobject]$result
                } catch {
                    "WinRM copy/install after SMB remediation failed: $($_.Exception.Message)" | Out-File -FilePath $log -Append
                }
            }
        }

        # -------------------------------------------------------------
        # 10. SMB fallback (scenario #4, #5, #6)
        # -------------------------------------------------------------
        if ($AllowSMB) {
            Write-Host "Attempting SMB Admin$ copy on $ComputerName..." -ForegroundColor Yellow
            try {
                $adminPath = SMB-CopyMSI -ComputerName $ComputerName -LocalMSIPath $LocalCachedMSI
                $remoteLocal = "C:\Windows\Temp\CylanceOptics_x64.msi"

                # Try WMI process creation first (scenario #6)
                try {
                    $cmd = "msiexec.exe /i `"$remoteLocal`" /qn /norestart PIDKEY=`"$InstallToken`" /L*V C:\Windows\Temp\Cylance_Install.log"
                    wmic /node:$ComputerName process call create "$cmd" | Out-Null
                    Start-Sleep -Seconds 12
                } catch {
                    "WMI install failed: $($_.Exception.Message)" | Out-File -FilePath $log -Append

                    # Scheduled Task fallback (scenario #5)
                    try {
                        Install-By-ScheduledTaskLocal -ComputerName $ComputerName -RemoteMSI $remoteLocal -Token $InstallToken
                    } catch {
                        "Scheduled task install failed: $($_.Exception.Message)" | Out-File -FilePath $log -Append

                        # Remote Service fallback (scenario #4)
                        try {
                            Install-By-RemoteServiceLocal -ComputerName $ComputerName -RemoteMSI $remoteLocal -Token $InstallToken
                        } catch {
                            "Remote service install failed: $($_.Exception.Message)" | Out-File -FilePath $log -Append

                            # WMIC fallback (scenario #3)
                            try {
                                Install-By-WMICLocal -ComputerName $ComputerName -RemoteMSI $remoteLocal -Token $InstallToken
                            } catch {
                                "WMIC install failed: $($_.Exception.Message)" | Out-File -FilePath $log -Append
                            }
                        }
                    }
                }

                # Verify service after any of the above attempts
                $svc = Verify-CylanceService -ComputerName $ComputerName
                if ($svc) {
                    $result.PathUsed      = "SMB + fallback methods"
                    $result.ServiceName   = $svc.Name
                    $result.ServiceState  = $svc.Status
                    $result.Result        = 'Success'
                    return [pscustomobject]$result
                } else {
                    throw "Cylance service not detected after SMB install attempts."
                }
            } catch {
                "SMB fallback path failed: $($_.Exception.Message)" | Out-File -FilePath $log -Append
            }
        }

        # -------------------------------------------------------------
        # 11. If we reach here, all methods have been exhausted
        # -------------------------------------------------------------
        throw "All deployment methods exhausted – deployment failed for $ComputerName."
    } catch {
        $result.Error = $_.Exception.Message
        return [pscustomobject]$result
    } finally {
        $result.FinishedAt = Get-Date
        ($result | ConvertTo-Json -Depth 6) | Out-File -FilePath $log -Append -Encoding UTF8

        $color = if ($result.Result -eq 'Success') { 'Green' } else { 'Red' }
        Write-Host "[<] $ComputerName :: $($result.Result) via $($result.PathUsed) :: $($result.Error)" -ForegroundColor $color
    }
}

# -------------------------------------------------------------------------
# Pre‑flight: cache MSI locally once
# -------------------------------------------------------------------------
$CachedMSI = Get-LocalCachedMSI -SourceUNC $MsiPath -CacheDir $CacheDir

# -------------------------------------------------------------------------
# Parallel / sequential execution driver
# -------------------------------------------------------------------------
$Results = @()
$JobList = @()
$ActiveJobs = 0

foreach ($cn in $Targets) {
    # Throttle parallel jobs if MaxParallelJobs > 1
    while ($ActiveJobs -ge $MaxParallelJobs) {
        $finished = Wait-Job -Any -Timeout 5
        if ($finished) {
            foreach ($j in Get-Job | Where-Object { $_.State -ne 'Running' }) {
                $res = Receive-Job $j -ErrorAction SilentlyContinue
                if ($null -ne $res) { $Results += $res }
                Remove-Job $j
                $ActiveJobs--
            }
        } else {
            Start-Sleep -Seconds 2
        }
    }

    # Launch a new job for the target
    $job = Start-Job -ScriptBlock $Worker -ArgumentList @(
        $cn, $CachedMSI, $OutDir,
        $SkipPing, $SkipWinRM, $AllowSMB, $InstallToken
    )
    $JobList += $job
    $ActiveJobs++
}

# Wait for any remaining jobs
while ($ActiveJobs -gt 0) {
    $finished = Wait-Job -Any -Timeout 5
    foreach ($j in Get-Job | Where-Object { $_.State -ne 'Running' }) {
        $res = Receive-Job $j -ErrorAction SilentlyContinue
        if ($null -ne $res) { $Results += $res }
        Remove-Job $j
        $ActiveJobs--
    }
}

# -------------------------------------------------------------------------
# Summary CSV output
# -------------------------------------------------------------------------
$csvPath = Join-Path $OutDir "Summary.csv"
$Results | Sort-Object Computer |
    Select-Object Computer, Reachable, WinRMInitially, WinRMFinally,
                  SMBReachable, TimeSyncOK, DiskSpaceGB,
                  PathUsed, ServiceName, ServiceState, Result, Error,
                  StartedAt, FinishedAt |
    Export-Csv -Path $csvPath -NoTypeInformation -Encoding UTF8

Write-Host "================================================================================" -ForegroundColor Green
Write-Host ("Done. Summary CSV: {0}" -f $csvPath) -ForegroundColor Green
Write-Host "Logs are available in: $OutDir" -ForegroundColor Green
Write-Host "================================================================================" -ForegroundColor Green

try { Stop-Transcript | Out-Null } catch {}

# ==============================
# File: README.md
# ==============================