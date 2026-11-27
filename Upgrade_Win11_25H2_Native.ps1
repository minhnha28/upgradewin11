#requires -Version 5.1
# Run in elevated 64-bit Windows PowerShell. No WUA Install() and no forced reboot.
[CmdletBinding()]
param(
    [switch]$ScanOnly,
    [switch]$StatusOnly,
    [switch]$PreDownload,
    [switch]$OpenSettings,
    [ValidateRange(0,720)][int]$MonitorMinutes = 0
)
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$root = Join-Path $env:ProgramData 'Win11Upgrade\Native25H2'
$statePath = Join-Path $root 'status.json'
if ($StatusOnly) { $statePath = Join-Path $root 'inspection.json' }
$policy = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate'
$targetPattern = '(?i)\bWindows\s*11\b.*\b25H2\b'
$setupLog = Join-Path $env:SystemDrive '$WINDOWS.~BT\Sources\Panther\setupact.log'
$start = Get-Date
$mutex = $null
$locked = $false
$offered = $null
$downloaded = $null
$targetId = $null

function Get-OSInfo {
    $cv = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'
    [pscustomobject]@{ Build = [int]$cv.CurrentBuild; UBR = $cv.UBR; Version = $cv.DisplayVersion; Edition = $cv.EditionID; InstallationType = $cv.InstallationType }
}
function Write-Log([string]$Message) {
    $line = '[{0}] {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'),$Message
    Write-Host $line
    Add-Content -LiteralPath $script:log -Value $line -Encoding UTF8
}
function Save-State([string]$State,[string]$Message,$Details = $null) {
    $os = Get-OSInfo
    $record = [ordered]@{
        Computer = $env:COMPUTERNAME; Timestamp = (Get-Date).ToString('o');
        State = $State; Message = $Message; CurrentBuild = $os.Build; UBR = $os.UBR;
        CurrentVersion = $os.Version; Edition = $os.Edition; TargetBuild = 26200;
        TargetVersion = '25H2'; OfferedAtScan = $script:offered; DownloadedAtScan = $script:downloaded;
        UpdateId = $script:targetId; Details = $Details; Log = $script:log
    }
    $record | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $statePath -Encoding UTF8
    Write-Log ("{0}: {1}" -f $State,$Message)
}
function Get-Activity {
    $busy = $null; $reboot = $null
    try { $busy = (New-Object -ComObject Microsoft.Update.Session).CreateUpdateInstaller().IsBusy } catch {}
    try { $reboot = (New-Object -ComObject Microsoft.Update.SystemInfo).RebootRequired } catch {}
    $proc = @(Get-Process -Name SetupHost,SetupPrep,SetupPlatform,WindowsUpdateBox -ErrorAction SilentlyContinue | Select-Object -ExpandProperty ProcessName -Unique)
    $progress = $null
    try { $progress = (Get-ItemProperty 'HKLM:\SYSTEM\Setup\MoSetup\Volatile' -ErrorAction Stop).SetupProgress } catch {}
    $last = $null; $size = $null
    if (Test-Path -LiteralPath $setupLog) {
        $item = Get-Item -LiteralPath $setupLog -Force
        $last = $item.LastWriteTime.ToString('o'); $size = $item.Length
    }
    [pscustomobject]@{ InstallerBusy = $busy; RebootRequired = $reboot; SetupProcesses = $proc; SetupProgressRaw = $progress; SetupLogLastWrite = $last; SetupLogBytes = $size }
}
function Get-TargetHistory {
    try {
        $s = (New-Object -ComObject Microsoft.Update.Session).CreateUpdateSearcher()
        $n = $s.GetTotalHistoryCount()
        if ($n -gt 0) {
            $s.QueryHistory(0,[Math]::Min(100,$n)) | Where-Object { $_.Title -match $targetPattern } | Select-Object -First 5 Date,Title,ResultCode,@{N='HResult';E={'0x{0:X8}' -f $_.HResult}}
        }
    } catch { Write-Log ('History unavailable: ' + $_.Exception.Message) }
}
function Get-TargetEvents {
    Get-WinEvent -FilterHashtable @{LogName='Microsoft-Windows-WindowsUpdateClient/Operational'; StartTime=(Get-Date).AddHours(-24)} -MaxEvents 300 -ErrorAction SilentlyContinue |
        Where-Object { ($_.ToXml() -match $targetPattern) -or ($script:targetId -and $_.ToXml() -match [regex]::Escape($script:targetId)) } |
        Select-Object -First 8 TimeCreated,Id,Message
}
function Show-Status {
    $os = Get-OSInfo
    $activity = Get-Activity
    $state = 'NO_ACTIVE_UPGRADE_OBSERVED'
    $message = 'No active setup observed. Check Windows Update UI and history.'
    if ($os.Build -eq 26200 -and $os.Version -eq '25H2') { $state='SUCCESS'; $message='Windows 11 25H2 verified.' }
    elseif ($os.Build -ge 22000) { $state='OTHER_WINDOWS11'; $message='Windows 11 detected; no downgrade attempted.' }
    elseif ($activity.SetupProcesses.Count -gt 0 -or $activity.InstallerBusy -eq $true) { $state='ACTIVITY_OBSERVED'; $message='Update activity detected; not proof of target progress.' }
    elseif ($activity.RebootRequired -eq $true) { $state='REBOOT_PENDING'; $message='WUA reports a reboot for one or more updates. Use Windows Update restart action.' }
    elseif ($null -eq $activity.InstallerBusy -or $null -eq $activity.RebootRequired) { $state='STATUS_INCOMPLETE'; $message='Some update status could not be read.' }
    Save-State $state $message $activity
    $activity | Format-List | Out-Host
    return $state
}
function Invoke-Uso([string]$Action) {
    $exe = Join-Path $env:windir 'System32\UsoClient.exe'
    if (-not (Test-Path -LiteralPath $exe)) { throw 'UsoClient.exe is unavailable.' }
    Start-Process -FilePath $exe -ArgumentList $Action -WindowStyle Hidden | Out-Null
    Write-Log "UsoClient $Action requested (best effort; not a success confirmation)."
}
function Show-Settings {
    if ([System.Security.Principal.WindowsIdentity]::GetCurrent().IsSystem -or (Get-Process -Id $PID).SessionId -eq 0) {
        Write-Log 'Session 0/SYSTEM: open Settings from the signed-in user desktop instead.'
    } else { Start-Process 'ms-settings:windowsupdate' }
}

try {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($id)
    if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { throw 'Run as administrator or SYSTEM.' }
    if (-not [Environment]::Is64BitProcess) { throw 'Run 64-bit Windows PowerShell.' }
    if ($ScanOnly -and $PreDownload) { throw 'ScanOnly and PreDownload cannot be combined.' }
    New-Item -Path $root -ItemType Directory -Force | Out-Null
    $script:log = Join-Path $root ('Native_{0:yyyyMMdd_HHmmss}_{1}.log' -f $start,$PID)
    if (-not $StatusOnly) {
        $mutex = New-Object System.Threading.Mutex($false,'Global\Win11Native25H2')
        try { $locked = $mutex.WaitOne(0) } catch [System.Threading.AbandonedMutexException] { $locked = $true }
        if (-not $locked) { throw 'Another instance is running. Use StatusOnly to inspect.' }
    }
    $os = Get-OSInfo
    Write-Log "Build=$($os.Build).$($os.UBR); Version=$($os.Version); Edition=$($os.Edition); User=$($id.Name)"
    if ($StatusOnly) {
        # Recover target ID for filtering events; do not trigger scan or change policy.
        $previous = Join-Path $root 'status.json'
        if (Test-Path $previous) { try { $old = Get-Content $previous -Raw | ConvertFrom-Json; $script:targetId=$old.UpdateId; $script:offered=$old.OfferedAtScan; $script:downloaded=$old.DownloadedAtScan } catch {} }
        $null = Show-Status
        Write-Host "`n=== TARGET HISTORY ==="; Get-TargetHistory | Format-List | Out-Host
        Write-Host "`n=== TARGET EVENTS ==="; Get-TargetEvents | Format-List | Out-Host
        if ($OpenSettings) { Show-Settings }
        exit 0
    }
    if ($os.Build -eq 26200 -and $os.Version -eq '25H2') { Save-State 'SUCCESS' 'Already on Windows 11 25H2.'; exit 0 }
    if ($os.Build -ge 22000) { Save-State 'SKIPPED' 'Already on Windows 11; script is for Windows 10 22H2 only.'; exit 0 }
    if ($os.Build -ne 19045 -or $os.InstallationType -ne 'Client') { throw 'Only Windows 10 22H2 client build 19045 is supported.' }
    if ($os.Edition -notin @('Professional','ProfessionalN','ProfessionalEducation','ProfessionalEducationN','ProfessionalWorkstation','ProfessionalWorkstationN','Enterprise','EnterpriseN','Education','EducationN')) { throw 'This edition is not in the supported deployment list.' }
    $cpu = @(Get-CimInstance Win32_Processor)
    $ram = (Get-CimInstance Win32_ComputerSystem).TotalPhysicalMemory
    $free = (Get-CimInstance Win32_LogicalDisk -Filter "DeviceID='$env:SystemDrive'").FreeSpace
    Write-Log ('CPU={0}; RAM={1:N2} GiB; OS free={2:N2} GiB' -f (($cpu | Select-Object -ExpandProperty Name) -join '; '),($ram/1GB),($free/1GB))
    if (@($cpu | Where-Object {$_.Architecture -ne 9}).Count -gt 0 -or $cpu.Count -eq 0) { throw 'Only x64 processors are supported by this script.' }
    # A small tolerance accounts for firmware-reserved RAM on nominal 4 GB systems.
    if ($ram -lt 3.5GB) { throw 'Insufficient reported physical memory.' }
    if ($free -lt 30GB) { throw 'Less than 30 GiB free on OS volume (deployment safety threshold).' }
    try {
        $tpm = Get-Tpm
        $spec = (Get-CimInstance -Namespace root\CIMV2\Security\MicrosoftTpm -ClassName Win32_Tpm).SpecVersion
        Write-Log "TPM present=$($tpm.TpmPresent); ready=$($tpm.TpmReady); spec=$spec"
        if (-not $tpm.TpmPresent -or $spec -notmatch '^2\.0(?:,|$)') { throw 'TPM 2.0 not detected.' }
    } catch { throw ('TPM precheck: ' + $_.Exception.Message) }
    try { $secure = Confirm-SecureBootUEFI; Write-Log "Secure Boot enabled=$secure"; if (-not $secure) { Write-Log 'WARNING: Secure Boot disabled; Windows Update determines actual eligibility.' } }
    catch { Write-Log ('WARNING: Secure Boot could not be queried: ' + $_.Exception.Message) }
    Write-Log 'CPU model support, graphics, firmware and safeguard holds are evaluated by Windows Update; no bypass.'
    $activity = Get-Activity
    if ($null -eq $activity.InstallerBusy -or $null -eq $activity.RebootRequired -or $activity.InstallerBusy -or $activity.RebootRequired -or $activity.SetupProcesses.Count -gt 0) {
        Save-State 'DEFERRED' 'Update active, restart pending, or status unknown. Finish current updates before retrying.' $activity; exit 3
    }
    $p = Get-ItemProperty $policy -ErrorAction SilentlyContinue
    $au = Get-ItemProperty (Join-Path $policy 'AU') -ErrorAction SilentlyContinue
    if ($au.UseWUServer -eq 1 -or $p.DoNotConnectToWindowsUpdateInternetLocations -eq 1 -or $p.SetPolicyDrivenUpdateSourceForFeatureUpdates -eq 1 -or $au.NoAutoUpdate -eq 1 -or $p.DisableWindowsUpdateAccess -eq 1) {
        Save-State 'POLICY_BLOCKED' 'Managed update source or update restriction detected; coordinate with policy administrator. No source override.'; exit 4
    }
    # Back up the prior values only; never import an entire policy tree automatically.
    $backup = [ordered]@{}
    foreach ($name in @('ProductVersion','TargetReleaseVersion','TargetReleaseVersionInfo')) {
        $exists = $null -ne $p -and $null -ne $p.PSObject.Properties[$name]
        $value = $null; $kind = $null
        if ($exists) { $value = $p.$name; $kind = (Get-Item $policy).GetValueKind($name).ToString() }
        $backup[$name] = @{ Exists=$exists; Value=$value; Kind=$kind }
    }
    $backup | ConvertTo-Json -Depth 4 | Set-Content (Join-Path $root ('policy_before_{0:yyyyMMdd_HHmmss}_{1}.json' -f $start,$PID)) -Encoding UTF8
    $changed = ($p.ProductVersion -ne 'Windows 11' -or $p.TargetReleaseVersion -ne 1 -or $p.TargetReleaseVersionInfo -ne '25H2')
    New-Item -Path $policy -Force | Out-Null
    New-ItemProperty $policy -Name ProductVersion -Value 'Windows 11' -PropertyType String -Force | Out-Null
    New-ItemProperty $policy -Name TargetReleaseVersion -Value 1 -PropertyType DWord -Force | Out-Null
    New-ItemProperty $policy -Name TargetReleaseVersionInfo -Value '25H2' -PropertyType String -Force | Out-Null
    Write-Log 'Target policy configured. Domain GPO/MDM may overwrite it.'
    if ($changed) {
        $check = Get-Activity
        if ($check.InstallerBusy -ne $false -or $check.RebootRequired -ne $false -or $check.SetupProcesses.Count -gt 0) { Save-State 'DEFERRED' 'Update activity changed; service not restarted.' $check; exit 3 }
        if ((Get-Service wuauserv).Status -eq 'Running') { Restart-Service wuauserv -Force } else { Start-Service wuauserv }
    } elseif ((Get-Service wuauserv).Status -ne 'Running') { Start-Service wuauserv }
    Save-State 'SEARCHING' 'Searching Windows Update online for Windows 11 25H2.'
    $session = New-Object -ComObject Microsoft.Update.Session
    $session.ClientApplicationID = 'Win11Native25H2'
    $searcher = $session.CreateUpdateSearcher()
    $searcher.ServerSelection = 2
    $searcher.Online = $true
    $result = $searcher.Search("IsInstalled=0 and IsHidden=0 and Type='Software'")
    Write-Log "Search ResultCode=$($result.ResultCode); Count=$($result.Updates.Count)"
    if ($result.ResultCode -ne 2) { throw 'Windows Update search did not return full success.' }
    $candidates = @($result.Updates | Where-Object { $_.Title -match $targetPattern -and $_.Title -notmatch '(?i)preview|insider' })
    $script:offered = $candidates.Count -gt 0
    if (-not $offered) { Save-State 'NOT_OFFERED' '25H2 not offered; do not bypass safeguard holds. Check GPO, compatibility and Windows Update UI.'; if ($OpenSettings) { Show-Settings }; exit 2 }
    if ($candidates.Count -ne 1) { Save-State 'NEEDS_REVIEW' 'Multiple matching updates; no installation requested.'; exit 5 }
    $update = $candidates[0]
    $script:targetId = $update.Identity.UpdateID
    $script:downloaded = [bool]$update.IsDownloaded
    Save-State 'OFFERED' "$($update.Title); downloaded=$downloaded; ID=$targetId"
    if ($ScanOnly) { if ($OpenSettings) { Show-Settings }; exit 0 }
    if ($PreDownload -and -not $downloaded) {
        Save-State 'PREDOWNLOADING' 'Downloading target only through WUA; this call can take time.'
        if (-not $update.EulaAccepted) { $update.AcceptEula() }
        $collection = New-Object -ComObject Microsoft.Update.UpdateColl
        $null = $collection.Add($update)
        $downloader = $session.CreateUpdateDownloader()
        $downloader.Updates = $collection
        $downloadResult = $downloader.Download()
        $itemResult = $downloadResult.GetUpdateResult(0)
        Write-Log ('Download result={0}; item={1}; HRESULT=0x{2:X8}' -f $downloadResult.ResultCode,$itemResult.ResultCode,$itemResult.HResult)
        $script:downloaded = [bool]$update.IsDownloaded
        if ($downloadResult.ResultCode -ne 2 -or $itemResult.ResultCode -ne 2 -or -not $downloaded) { throw 'Target download not confirmed successful.' }
    }
    $current = Get-ItemProperty $policy
    if ($current.ProductVersion -ne 'Windows 11' -or $current.TargetReleaseVersion -ne 1 -or $current.TargetReleaseVersionInfo -ne '25H2') { throw 'Target policy changed during scan; no install trigger sent.' }
    $check = Get-Activity
    if ($check.InstallerBusy -ne $false -or $check.RebootRequired -ne $false -or $check.SetupProcesses.Count -gt 0) { Save-State 'DEFERRED' 'Update activity now detected; no duplicate installation trigger.' $check; exit 3 }
    # UsoClient is undocumented and may affect other eligible updates. It is not a target-specific installer.
    Invoke-Uso 'StartScan'
    Start-Sleep -Seconds 5
    Invoke-Uso 'StartDownload'
    Start-Sleep -Seconds 5
    $check = Get-Activity
    if ($check.InstallerBusy -eq $false -and $check.RebootRequired -eq $false -and $check.SetupProcesses.Count -eq 0) { Invoke-Uso 'StartInstall' }
    else { Write-Log 'Skipping StartInstall: update activity, restart or unknown status.' }
    Save-State 'REQUESTED' 'Native update actions requested. Actual installation is not confirmed; click Install in Settings if required.'
    if ($OpenSettings) { Show-Settings }
    if ($MonitorMinutes -gt 0) {
        $until = (Get-Date).AddMinutes($MonitorMinutes)
        do {
            $state = Show-Status
            if ($state -eq 'SUCCESS' -or $state -eq 'OTHER_WINDOWS11' -or $state -eq 'REBOOT_PENDING') { break }
            if ((Get-Date).AddSeconds(30) -gt $until) { break }
            Start-Sleep -Seconds 30
        } while ((Get-Date) -lt $until)
        Write-Log 'Monitoring finished. No forced reboot; Windows Update controls restart.'
    }
    Write-Log 'Exit 0 means request/check completed, not that the OS upgrade succeeded. Use -StatusOnly after reboot.'
    exit 0
} catch {
    if ($script:log -and ($locked -or $StatusOnly)) { try { Save-State 'ERROR' $_.Exception.Message } catch { Write-Warning $_.Exception.Message } }
    Write-Error -Message $_.Exception.Message -ErrorAction Continue
    exit 1
} finally {
    if ($locked -and $mutex) { $mutex.ReleaseMutex() }
    if ($mutex) { $mutex.Dispose() }
}
