#requires -Version 5.1
#requires -RunAsAdministrator
[CmdletBinding()]
param(
    [ValidateSet('Auto','WindowsUpdate','ISO')][string]$Method = 'Auto',
    [string]$IsoPath = '',
    [string]$IsoUrl = '',
    [string]$IsoSha256 = '',
    [switch]$NoAutoReboot,
    [switch]$VerifyOnly
)
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$TargetBuild = 26200
$TargetVersion = '25H2'
$Root = Join-Path $env:ProgramData 'Win11Upgrade'
$Logs = Join-Path $Root 'Logs'
$StatusFile = Join-Path $Root '25H2_upgrade_status.json'
$LogFile = Join-Path $Logs ('Upgrade_' + (Get-Date -Format 'yyyyMMdd_HHmmss') + '.log')
$script:MethodUsed = 'None'
$script:SourceBuild = 0
$script:Mutex = $null
$script:MutexOwned = $false
$script:MountedByUs = $false
$script:MountedPath = ''
$script:Prepared = $false

function Write-Log([string]$Message) {
    $line = '[{0}] {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message
    Write-Host $line
    Add-Content -LiteralPath $LogFile -Value $line -Encoding UTF8
}
function Get-OSInfo {
    $r = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'
    [pscustomobject]@{
        Build = [int]$r.CurrentBuildNumber
        UBR = $r.UBR
        DisplayVersion = $r.DisplayVersion
        Edition = $r.EditionID
        ProductType = (Get-CimInstance Win32_OperatingSystem).ProductType
        OSArchitecture = (Get-CimInstance Win32_OperatingSystem).OSArchitecture
    }
}
function Set-Status([string]$State,[string]$Message) {
    $obj = [ordered]@{
        Computer = $env:COMPUTERNAME
        Timestamp = (Get-Date).ToString('o')
        SourceBuild = $script:SourceBuild
        CurrentBuild = (Get-OSInfo).Build
        TargetBuild = $TargetBuild
        TargetVersion = $TargetVersion
        Method = $script:MethodUsed
        State = $State
        Message = $Message
        Log = $LogFile
    }
    $obj | ConvertTo-Json | Set-Content -LiteralPath $StatusFile -Encoding UTF8
    Write-Log "$State : $Message"
}
function Format-Hex([int]$Code) { '0x{0:X8}' -f $Code }
function Test-PendingReboot {
    $sys = New-Object -ComObject Microsoft.Update.SystemInfo
    return ([bool]$sys.RebootRequired -or
        (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending') -or
        (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired'))
}
function Invoke-WindowsUpdateUpgrade {
    $script:MethodUsed = 'WindowsUpdate'
    Set-Status 'SEARCHING' 'Searching the configured Windows Update source for Windows 11 25H2.'
    $session = New-Object -ComObject Microsoft.Update.Session
    $session.ClientApplicationID = 'Win11Upgrade25H2'
    $searcher = $session.CreateUpdateSearcher()
    $searcher.Online = $true
    # Keep the configured update source (including WSUS); do not override policy.
    $result = $searcher.Search("IsInstalled=0 and IsHidden=0 and Type='Software'")
    if ([int]$result.ResultCode -ne 2) { throw "Windows Update search result: $($result.ResultCode)" }
    $candidates = @()
    for ($i = 0; $i -lt $result.Updates.Count; $i++) {
        $u = $result.Updates.Item($i)
        if ($u.Title -match '^\s*Windows\s+11\s*,?\s*(?:version\s+)?25H2\b' -and
            $u.Title -notmatch '(?i)\b(preview|insider|beta|canary|arm64)\b') {
            $candidates += $u
            Write-Log "Candidate: $($u.Title) [$($u.Identity.UpdateID)]"
        }
    }
    if ($candidates.Count -eq 0) { Write-Log 'No matching feature update offered.'; return $false }
    if ($candidates.Count -ne 1) { throw 'Multiple 25H2 candidates; use verified ISO or review update source.' }
    $update = $candidates[0]
    if ($update.InstallationBehavior.CanRequestUserInput) { throw 'Update may require user input; unattended install aborted.' }
    if (-not $update.EulaAccepted) { $update.AcceptEula() }
    $collection = New-Object -ComObject Microsoft.Update.UpdateColl
    [void]$collection.Add($update)
    if (-not $update.IsDownloaded) {
        Set-Status 'DOWNLOADING' $update.Title
        $downloader = $session.CreateUpdateDownloader()
        $downloader.Updates = $collection
        $download = $downloader.Download()
        if ([int]$download.ResultCode -ne 2 -or -not $update.IsDownloaded) {
            throw "Download result $($download.ResultCode); HRESULT $(Format-Hex $download.HResult)."
        }
    }
    $installer = $session.CreateUpdateInstaller()
    $installer.Updates = $collection
    $installer.AllowSourcePrompts = $false
    $installer.ForceQuiet = $true
    if ($installer.IsBusy -or $installer.RebootRequiredBeforeInstallation) { throw 'Another update is active or a restart is required.' }
    Set-Status 'INSTALLING' $update.Title
    $installed = $installer.Install()
    $item = $installed.GetUpdateResult(0)
    Write-Log "Install result=$($installed.ResultCode); HRESULT=$(Format-Hex $item.HResult); RebootRequired=$($installed.RebootRequired)"
    if ([int]$installed.ResultCode -ne 2 -or [int]$item.ResultCode -ne 2) {
        throw 'Windows Update installation did not report full success. Review logs before retrying.'
    }
    if ($installed.RebootRequired -or $item.RebootRequired) {
        $script:Prepared = $true
        Set-Status 'REBOOT_REQUIRED' 'Feature update installed; reboot needed to finish.'
    } elseif ((Get-OSInfo).Build -eq $TargetBuild) {
        Set-Status 'SUCCESS' 'Target build already active.'
    } else {
        Set-Status 'VERIFY_REQUIRED' 'Windows Update reported success without a restart request; target build not yet active.'
        throw 'Target build is not active; inspect Windows Update before restarting or retrying.'
    }
    return $true
}
function Get-VerifiedIso {
    if ($IsoPath -and $IsoUrl) { throw 'Specify IsoPath OR IsoUrl, not both.' }
    if ($IsoSha256 -notmatch '^[A-Fa-f0-9]{64}$') { throw 'ISO requires a trusted 64-character SHA256 hash.' }
    if ($IsoUrl) {
        $uri = [uri]$IsoUrl
        if (-not $uri.IsAbsoluteUri -or $uri.Scheme -ne 'https') { throw 'IsoUrl must be HTTPS.' }
        $d = Get-CimInstance Win32_LogicalDisk -Filter "DeviceID='D:'" -ErrorAction Stop
        $cacheDrive = if ($d -and $d.DriveType -eq 3 -and $d.FreeSpace -ge 12GB) { 'D:' } else { $env:SystemDrive }
        $cache = Join-Path ($cacheDrive + '\') 'Win11Upgrade'
        New-Item -ItemType Directory -Path $cache -Force | Out-Null
        $path = Join-Path $cache 'Win11_25H2.iso'
        if (-not (Test-Path -LiteralPath $path) -or (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash -ne $IsoSha256) {
            $tmp = Join-Path $cache ('Win11_25H2.' + [guid]::NewGuid().ToString('N') + '.download')
            try {
                Set-Status 'DOWNLOADING_ISO' "Downloading ISO to $cache"
                [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
                Invoke-WebRequest -Uri $IsoUrl -OutFile $tmp -UseBasicParsing
                if ((Get-FileHash -LiteralPath $tmp -Algorithm SHA256).Hash -ne $IsoSha256) { throw 'Downloaded ISO SHA256 mismatch.' }
                Move-Item -LiteralPath $tmp -Destination $path -Force
            } finally { if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force } }
        }
    } elseif ($IsoPath) {
        $path = (Resolve-Path -LiteralPath $IsoPath).ProviderPath
        # Mount a local file. Copy UNC sources locally first.
        if ($path.StartsWith('\\')) {
            $d = Get-CimInstance Win32_LogicalDisk -Filter "DeviceID='D:'"
            $cacheDrive = if ($d -and $d.DriveType -eq 3 -and $d.FreeSpace -ge 12GB) { 'D:' } else { $env:SystemDrive }
            $cache = Join-Path ($cacheDrive + '\') 'Win11Upgrade'
            New-Item -ItemType Directory -Path $cache -Force | Out-Null
            $local = Join-Path $cache 'Win11_25H2.iso'
            if (-not (Test-Path -LiteralPath $local) -or (Get-FileHash -LiteralPath $local -Algorithm SHA256).Hash -ne $IsoSha256) {
                Set-Status 'COPYING_ISO' 'Copying ISO from network share.'
                Copy-Item -LiteralPath $path -Destination $local -Force
            }
            $path = $local
        }
    } else { throw 'No ISO configured. Use -IsoPath or -IsoUrl with -IsoSha256.' }
    if ((Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash -ne $IsoSha256) { throw 'ISO SHA256 mismatch.' }
    Write-Log 'ISO SHA256 verified.'
    return $path
}
function Invoke-IsoUpgrade {
    $script:MethodUsed = 'ISO'
    if (Test-PendingReboot) { throw 'Pending restart before ISO upgrade. Reboot first and rerun.' }
    $path = Get-VerifiedIso
    $disk = Get-DiskImage -ImagePath $path -ErrorAction SilentlyContinue
    if (-not $disk -or -not $disk.Attached) {
        $disk = Mount-DiskImage -ImagePath $path -PassThru
        $script:MountedByUs = $true
        $script:MountedPath = $path
    }
    $volume = @($disk | Get-Volume | Where-Object DriveLetter)
    if ($volume.Count -ne 1) { throw 'Could not resolve ISO drive letter.' }
    $media = $volume[0].DriveLetter + ':\'
    $setup = Join-Path $media 'setup.exe'
    if (-not (Test-Path -LiteralPath $setup -PathType Leaf)) { throw 'setup.exe not found.' }
    $sig = Get-AuthenticodeSignature -LiteralPath $setup
    if ($sig.Status -ne 'Valid' -or $sig.SignerCertificate.Subject -notmatch 'Microsoft Corporation') { throw 'Windows Setup Microsoft signature not valid.' }
    $wim = Join-Path $media 'sources\install.wim'
    if (-not (Test-Path -LiteralPath $wim)) { $wim = Join-Path $media 'sources\install.esd' }
    if (-not (Test-Path -LiteralPath $wim)) { throw 'Install image not found.' }
    $edition = (Get-OSInfo).Edition
    $matching = @()
    foreach ($index in (Get-WindowsImage -ImagePath $wim)) {
        $image = Get-WindowsImage -ImagePath $wim -Index $index.ImageIndex
        if ($image.EditionId -eq $edition -and ([version]$image.Version).Build -eq $TargetBuild -and "$($image.Architecture)" -in @('9','x64','amd64')) { $matching += $image }
    }
    if ($matching.Count -eq 0) { throw "ISO does not contain x64 build $TargetBuild for edition $edition, or DISM could not identify it." }
    $copyLogs = Join-Path $Logs 'SetupCopyLogs'
    New-Item -ItemType Directory -Path $copyLogs -Force | Out-Null
    $common = '/auto upgrade /quiet /eula accept /dynamicupdate enable /noreboot /copylogs "{0}"' -f $copyLogs
    Set-Status 'COMPAT_SCAN' 'Running Windows Setup compatibility scan.'
    $p = Start-Process -FilePath $setup -ArgumentList "$common /compat scanonly" -Wait -PassThru
    $hex = Format-Hex $p.ExitCode
    Write-Log "Compatibility scan exit: $hex"
    if ($hex -ne '0xC1900210') { throw "Compatibility scan did not pass: $hex. Review Panther logs." }
    Set-Status 'INSTALLING' 'Windows Setup in-place upgrade; keep apps and files.'
    $p = Start-Process -FilePath $setup -ArgumentList $common -Wait -PassThru
    $hex = Format-Hex $p.ExitCode
    Write-Log "Setup exit: $hex"
    if ($p.ExitCode -notin @(0,3010)) { throw "Windows Setup failed: $hex. Review Panther logs." }
    $script:Prepared = $true
    Set-Status 'REBOOT_REQUIRED' 'Windows Setup preparation succeeded; reboot needed to finish.'
}

$exitCode = 0
try {
    if (-not [Environment]::Is64BitProcess) { throw 'Run using 64-bit Windows PowerShell.' }
    $script:Mutex = New-Object System.Threading.Mutex($false, 'Global\Win11Upgrade25H2')
    try { $script:MutexOwned = $script:Mutex.WaitOne(0) } catch [System.Threading.AbandonedMutexException] { $script:MutexOwned = $true }
    if (-not $script:MutexOwned) { throw 'Another instance is running.' }
    New-Item -ItemType Directory -Path $Logs -Force | Out-Null
    $os = Get-OSInfo
    $script:SourceBuild = $os.Build
    Write-Log "Windows build=$($os.Build).$($os.UBR); version=$($os.DisplayVersion); edition=$($os.Edition)"
    if ($VerifyOnly) {
        if ($os.Build -eq $TargetBuild) { Set-Status 'SUCCESS' 'Windows 11 25H2 confirmed.' }
        else { Set-Status 'NOT_ON_TARGET' "Current build $($os.Build), expected $TargetBuild."; $exitCode = 1 }
    } elseif ($os.Build -eq $TargetBuild) {
        Set-Status 'SUCCESS' 'Already on Windows 11 25H2.'
    } else {
        if ($os.ProductType -ne 1 -or $os.Build -notin @(19045,22000,22621,22631,26100)) { throw 'Unsupported source OS or build; no changes made.' }
        if ($env:PROCESSOR_ARCHITECTURE -ne 'AMD64') { throw 'This script supports x64 only.' }
        if (Test-PendingReboot) { throw 'A restart is already pending. Reboot first, then rerun.' }
        $sysDrive = Get-CimInstance Win32_LogicalDisk -Filter "DeviceID='$env:SystemDrive'"
        if ($sysDrive.FreeSpace -lt 30GB) { throw 'Less than 30 GB free on system drive. Free disk space first.' }
        Set-Status 'STARTED' "Target Windows 11 $TargetVersion; method=$Method"
        if ($Method -eq 'ISO') { Invoke-IsoUpgrade }
        else {
            # Fallback only when search succeeds but no target is offered.
            # Do not start another installer after a failed or partial WUA operation.
            $found = Invoke-WindowsUpdateUpgrade
            if (-not $found) {
                if ($Method -eq 'Auto' -and ($IsoPath -or $IsoUrl)) {
                    Write-Log 'Using explicitly configured ISO fallback.'
                    Invoke-IsoUpgrade
                } else {
                    Set-Status 'NOT_OFFERED' '25H2 not offered by configured update source. No upgrade installed.'
                    $exitCode = 2
                }
            }
        }
        if ($script:Prepared) {
            if ($NoAutoReboot) { Write-Log 'Manual reboot requested. Do not start another upgrade.' }
            else {
                Set-Status 'REBOOT_SCHEDULED' 'Restart in 60 seconds. Save work now; shutdown /a cancels countdown.'
                & "$env:SystemRoot\System32\shutdown.exe" /r /t 60 /c 'Windows 11 25H2 upgrade - save your work now.'
                if ($LASTEXITCODE -ne 0) { throw "Could not schedule restart; exit $LASTEXITCODE. Upgrade may be pending." }
            }
        }
    }
} catch {
    $exitCode = 1
    $message = $_.Exception.Message
    if ($script:MutexOwned -and (Test-Path -LiteralPath $Logs)) {
        try { Set-Status 'FAILED_OR_NEEDS_REVIEW' $message } catch { Write-Host $message }
    } else { Write-Host $message }
    Write-Host "ERROR: $message" -ForegroundColor Red
} finally {
    # Keep media mounted after successful staging until restart; dismount on earlier failures.
    if ($script:MountedByUs -and -not $script:Prepared) {
        try { Dismount-DiskImage -ImagePath $script:MountedPath -ErrorAction Stop | Out-Null } catch { Write-Warning $_.Exception.Message }
    }
    if ($script:MutexOwned) { $script:Mutex.ReleaseMutex() }
    if ($script:Mutex) { $script:Mutex.Dispose() }
}
exit $exitCode
