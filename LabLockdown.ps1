#Requires -Version 5.1
<#
.SYNOPSIS
    Locks down a Windows 11 Pro lab PC so that only administrators can change settings.

.DESCRIPTION
    Run once on each lab PC, as an administrator. What it does:

      * Restrictions for students (every NON-administrator account) are written to the built-in
        "Non-Administrators" local Group Policy. Admin accounts are not affected at all, and the
        restrictions survive the student profile being wiped.
          - Blocks Settings and Control Panel (wallpaper, themes, fonts, sleep, accounts, etc.)
          - Blocks Task Manager, Registry Editor, Event Viewer and other admin consoles
          - Blocks Command Prompt / PowerShell / Terminal (unless -AllowCommandLine)
          - Turns off recent files, Run box and search history
          - Edge/Chrome: clears browsing data on exit, no saved passwords, no browser sign-in/sync
      * Machine-wide settings: sleep/display timeouts, UAC, Activity History and Recall off.
      * Event logs: removes read access for non-admins (admins and "Event Log Readers" keep it).
      * Makes sure no student account (see -StudentAccounts) is a local administrator.
      * Adds a startup task that deletes student profiles, so every restart gives the
        next student a clean PC (no leftover history, downloads, fonts or files).

    Everything it changes is recorded so that "-Remove" can undo it.

.PARAMETER StudentAccounts
    Name patterns (wildcards allowed) of the student sign-in accounts, local or Entra ID.
    Default: 'pines*', 'LabStudent'
    NOTE: restrictions do NOT depend on this list; they reach every non-administrator automatically.
    The list is only used to (a) make sure those accounts are not local administrators and
    (b) decide which profiles the startup task may delete. Admin profiles are never deleted.

.PARAMETER WallpaperPath
    Optional image to force as every student's desktop wallpaper (it is copied onto the PC).

.PARAMETER DisplayOffMinutes
    Minutes until the screen turns off. 0 = never. Default: 15

.PARAMETER SleepMinutes
    Minutes until the PC sleeps. 0 = never. Default: 60

.PARAMETER AllowCommandLine
    Let students use Command Prompt, PowerShell and Terminal (e.g. for programming classes).

.PARAMETER BlockElevationPrompts
    Students never see a "type an admin password" prompt; elevation requests are silently denied.
    Without this switch, an admin can type their credentials over a student's shoulder to approve.

.PARAMETER NoProfileReset
    Don't install the startup task that wipes the student profile.

.PARAMETER Remove
    Undo everything this script changed.

.EXAMPLE
    .\LabLockdown.ps1
.EXAMPLE
    .\LabLockdown.ps1 -WallpaperPath 'E:\school-wallpaper.jpg' -SleepMinutes 30
.EXAMPLE
    .\LabLockdown.ps1 -Remove
#>
[CmdletBinding(DefaultParameterSetName = 'Apply')]
param(
    [Parameter(ParameterSetName = 'Apply')][string[]]$StudentAccounts = @('pines*', 'LabStudent'),
    [Parameter(ParameterSetName = 'Apply')][string]$WallpaperPath,
    [Parameter(ParameterSetName = 'Apply')][ValidateRange(0, 1440)][int]$DisplayOffMinutes = 15,
    [Parameter(ParameterSetName = 'Apply')][ValidateRange(0, 1440)][int]$SleepMinutes = 60,
    [Parameter(ParameterSetName = 'Apply')][switch]$AllowCommandLine,
    [Parameter(ParameterSetName = 'Apply')][switch]$BlockElevationPrompts,
    [Parameter(ParameterSetName = 'Apply')][switch]$NoProfileReset,
    [Parameter(ParameterSetName = 'Remove', Mandatory = $true)][switch]$Remove
)

$ErrorActionPreference = 'Stop'

# ---------------------------------------------------------------------------------------------
# Constants
# ---------------------------------------------------------------------------------------------
$DataDir      = Join-Path $env:ProgramData 'LabLockdown'          # admin-only folder
$StateFile    = Join-Path $DataDir 'state.json'                   # what we changed (for -Remove)
$ResetConfig  = Join-Path $DataDir 'reset-config.json'
$ResetScript  = Join-Path $DataDir 'Reset-StudentProfile.ps1'
$LogFile      = Join-Path $DataDir 'LabLockdown.log'
$WallpaperDir = Join-Path $env:SystemRoot 'Web\Wallpaper\LabLockdown' # readable by students
$MlgpoDir     = Join-Path $env:SystemRoot 'System32\GroupPolicyUsers\S-1-5-32-545' # "Non-Administrators" local GPO
$MlgpoBackup  = Join-Path $DataDir 'NonAdminGpoBackup'
$TaskName     = 'LabLockdown - Reset student profile'
$RegistryCSE  = '[{35378EAC-683F-11D2-A89A-00C04FBBCFA2}{D02B1F73-3407-48AE-BA88-E8213C6761F1}]'
$SidAdmins    = 'S-1-5-32-544'
$SidUsers     = 'S-1-5-32-545'

# Event logs that students should not be able to read
$ProtectedLogs = @(
    'Application', 'System', 'Setup', 'Windows PowerShell',
    'Microsoft-Windows-PowerShell/Operational'
)

# ---------------------------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------------------------
function Write-Log {
    param([string]$Message, [ValidateSet('Info', 'Warn', 'Error', 'OK')][string]$Level = 'Info')
    $color = @{ Info = 'Gray'; Warn = 'Yellow'; Error = 'Red'; OK = 'Green' }[$Level]
    Write-Host "[$Level] $Message" -ForegroundColor $color
    if (Test-Path $DataDir) {
        Add-Content -Path $LogFile -Value ("{0:yyyy-MM-dd HH:mm:ss} [{1}] {2}" -f (Get-Date), $Level, $Message)
    }
}

function Test-IsAdmin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    (New-Object Security.Principal.WindowsPrincipal $id).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Get-State {
    if (Test-Path $StateFile) {
        $s = Get-Content $StateFile -Raw | ConvertFrom-Json
        return [pscustomobject]@{
            Registry       = @($s.Registry | Where-Object { $_ })
            EventLogs      = @($s.EventLogs | Where-Object { $_ })
            MlgpoBackedUp  = [bool]$s.MlgpoBackedUp
            Initialized    = $true
        }
    }
    [pscustomobject]@{ Registry = @(); EventLogs = @(); MlgpoBackedUp = $false; Initialized = $false }
}

function Save-State {
    $script:State | ConvertTo-Json -Depth 5 | Set-Content -Path $StateFile -Encoding UTF8
}

# Writes an HKLM value, remembering the original the first time so -Remove can restore it.
function Set-MachineValue {
    param(
        [string]$Path, [string]$Name, $Value,
        [ValidateSet('DWord', 'String')][string]$Type = 'DWord'
    )
    $id = "$Path|$Name"
    if (-not ($script:State.Registry | Where-Object { $_.Id -eq $id })) {
        $existed = $false; $old = $null; $oldType = $null
        if (Test-Path $Path) {
            $key = Get-Item $Path
            if ($key.GetValueNames() -contains $Name) {
                $existed = $true
                $old     = $key.GetValue($Name)
                $oldType = $key.GetValueKind($Name).ToString()
            }
        }
        $script:State.Registry += [pscustomobject]@{
            Id = $id; Path = $Path; Name = $Name; Existed = $existed; OldValue = $old; OldType = $oldType
        }
    }
    if (-not (Test-Path $Path)) { New-Item -Path $Path -Force | Out-Null }
    New-ItemProperty -Path $Path -Name $Name -Value $Value -PropertyType $Type -Force | Out-Null
}

# Builds a Group Policy "Registry.pol" file (the same format gpedit.msc writes).
function New-RegistryPolBytes {
    param([object[]]$Entries)
    $u  = [System.Text.Encoding]::Unicode
    $ms = New-Object System.IO.MemoryStream
    $bw = New-Object System.IO.BinaryWriter($ms)
    $bw.Write([uint32]0x67655250)   # "PReg"
    $bw.Write([uint32]1)            # version
    foreach ($e in $Entries) {
        switch ($e.Type) {
            'DWord'  { $type = 4; $data = [BitConverter]::GetBytes([uint32]$e.Value) }
            'String' { $type = 1; $data = $u.GetBytes([string]$e.Value + [char]0) }
            default  { throw "Unsupported type $($e.Type)" }
        }
        $bw.Write($u.GetBytes('[' + $e.Key + [char]0 + ';' + $e.Name + [char]0 + ';'))
        $bw.Write([uint32]$type)
        $bw.Write($u.GetBytes(';'))
        $bw.Write([uint32]$data.Length)
        $bw.Write($u.GetBytes(';'))
        $bw.Write([byte[]]$data)
        $bw.Write($u.GetBytes(']'))
    }
    $bw.Flush()
    , $ms.ToArray()
}

function New-PolDWord  ($Key, $Name, $Value) { [pscustomobject]@{ Key = $Key; Name = $Name; Type = 'DWord';  Value = $Value } }
function New-PolString ($Key, $Name, $Value) { [pscustomobject]@{ Key = $Key; Name = $Name; Type = 'String'; Value = $Value } }

function Get-ChannelAccess {
    param([string]$LogName)
    $ErrorActionPreference = 'Continue'
    $line = & cmd.exe /c "wevtutil gl `"$LogName`" 2>nul" | Where-Object { $_ -match '^\s*channelAccess:' } | Select-Object -First 1
    if (-not $line) { return $null }
    ($line -replace '^\s*channelAccess:\s*', '').Trim()
}

# ---------------------------------------------------------------------------------------------
# Student (non-admin) policy: everything here applies ONLY to non-administrator accounts
# ---------------------------------------------------------------------------------------------
function Get-StudentPolicyEntries {
    $explorer = 'Software\Microsoft\Windows\CurrentVersion\Policies\Explorer'
    $system   = 'Software\Microsoft\Windows\CurrentVersion\Policies\System'
    $desktop  = 'Software\Microsoft\Windows\CurrentVersion\Policies\ActiveDesktop'
    $winExp   = 'Software\Policies\Microsoft\Windows\Explorer'
    $winSys   = 'Software\Policies\Microsoft\Windows\System'
    $edge     = 'Software\Policies\Microsoft\Edge'
    $chrome   = 'Software\Policies\Google\Chrome'

    $e = New-Object System.Collections.Generic.List[object]

    # --- Wallpaper, themes, appearance ---------------------------------------------------
    $e.Add((New-PolDWord $desktop 'NoChangingWallPaper' 1))
    $e.Add((New-PolDWord $explorer 'NoThemesTab' 1))
    $e.Add((New-PolDWord $system 'NoDispAppearancePage' 1))
    $e.Add((New-PolDWord $system 'NoDispScrSavPage' 1))
    if ($script:WallpaperTarget) {
        $e.Add((New-PolString $system 'Wallpaper' $script:WallpaperTarget))
        $e.Add((New-PolString $system 'WallpaperStyle' '4'))   # 4 = Fill
    }

    # --- Settings app + Control Panel (fonts, sleep, display, accounts, apps, ...) --------
    $e.Add((New-PolDWord $explorer 'NoControlPanel' 1))

    # --- Admin and system tools -----------------------------------------------------------
    $e.Add((New-PolDWord $system 'DisableTaskMgr' 1))
    $e.Add((New-PolDWord $system 'DisableRegistryTools' 1))
    $e.Add((New-PolDWord $system 'DisableChangePassword' 1))   # no "Change a password" on Ctrl+Alt+Del

    $blocked = @(
        'regedit.exe', 'mmc.exe', 'eventvwr.exe', 'perfmon.exe', 'resmon.exe', 'msconfig.exe',
        'msinfo32.exe', 'fontview.exe', 'control.exe', 'SystemSettingsAdminFlows.exe'
    )
    if (-not $AllowCommandLine) {
        $e.Add((New-PolDWord $winSys 'DisableCMD' 2))   # 2 = no prompt, but scripts still run
        $blocked += 'cmd.exe', 'powershell.exe', 'powershell_ise.exe', 'pwsh.exe', 'wt.exe', 'WindowsTerminal.exe'
    }
    $e.Add((New-PolDWord $explorer 'DisallowRun' 1))
    $e.Add((New-PolString "$explorer\DisallowRun" '**delvals.' ' '))
    for ($i = 0; $i -lt $blocked.Count; $i++) {
        $e.Add((New-PolString "$explorer\DisallowRun" ([string]($i + 1)) $blocked[$i]))
    }

    # --- Recent files, Run box, search history --------------------------------------------
    $e.Add((New-PolDWord $explorer 'NoRecentDocsHistory' 1))
    $e.Add((New-PolDWord $explorer 'ClearRecentDocsOnExit' 1))
    $e.Add((New-PolDWord $explorer 'NoRun' 1))
    $e.Add((New-PolDWord $explorer 'NoStartMenuMFUprogramsList' 1))
    $e.Add((New-PolDWord $winExp 'DisableSearchBoxSuggestions' 1))
    $e.Add((New-PolDWord $winExp 'HideRecentlyAddedApps' 1))

    # --- Microsoft Edge -------------------------------------------------------------------
    $e.Add((New-PolDWord $edge 'ClearBrowsingDataOnExit' 1))
    $e.Add((New-PolDWord $edge 'PasswordManagerEnabled' 0))
    $e.Add((New-PolDWord $edge 'AutofillAddressEnabled' 0))
    $e.Add((New-PolDWord $edge 'AutofillCreditCardEnabled' 0))
    $e.Add((New-PolDWord $edge 'BrowserSignin' 0))
    $e.Add((New-PolDWord $edge 'SyncDisabled' 1))
    $e.Add((New-PolDWord $edge 'BrowserAddProfileEnabled' 0))
    $e.Add((New-PolDWord $edge 'HideFirstRunExperience' 1))

    # --- Google Chrome (harmless if Chrome isn't installed) -------------------------------
    $e.Add((New-PolDWord $chrome 'PasswordManagerEnabled' 0))
    $e.Add((New-PolDWord $chrome 'AutofillAddressEnabled' 0))
    $e.Add((New-PolDWord $chrome 'AutofillCreditCardEnabled' 0))
    $e.Add((New-PolDWord $chrome 'BrowserSignin' 0))
    $e.Add((New-PolDWord $chrome 'SyncDisabled' 1))
    $e.Add((New-PolString "$chrome\ClearBrowsingDataOnExitList" '**delvals.' ' '))
    $clear = 'browsing_history', 'download_history', 'cookies_and_other_site_data',
             'cached_images_and_files', 'password_signin', 'autofill', 'site_settings', 'hosted_app_data'
    for ($i = 0; $i -lt $clear.Count; $i++) {
        $e.Add((New-PolString "$chrome\ClearBrowsingDataOnExitList" ([string]($i + 1)) $clear[$i]))
    }

    $e.ToArray()
}

function Set-NonAdminGpo {
    param([object[]]$Entries)
    $userDir = Join-Path $MlgpoDir 'User'
    New-Item -Path $userDir -ItemType Directory -Force | Out-Null
    [System.IO.File]::WriteAllBytes((Join-Path $userDir 'Registry.pol'), (New-RegistryPolBytes $Entries))

    # Bump the user version in gpt.ini so Windows notices the change
    $gpt = Join-Path $MlgpoDir 'gpt.ini'
    [int64]$ver = 0
    if (Test-Path $gpt) {
        $m = Select-String -Path $gpt -Pattern '^\s*Version\s*=\s*(\d+)' | Select-Object -First 1
        if ($m) { $ver = [int64]$m.Matches[0].Groups[1].Value }
    }
    $userVer = (($ver -shr 16) -band 0xFFFF) + 1
    $newVer  = ($userVer -shl 16) -bor ($ver -band 0xFFFF)
    Set-Content -Path $gpt -Encoding ASCII -Value @(
        '[General]'
        "gPCUserExtensionNames=$RegistryCSE"
        "Version=$newVer"
    )
}

# ---------------------------------------------------------------------------------------------
# Profile reset (runs at every startup as SYSTEM)
# ---------------------------------------------------------------------------------------------
$ResetScriptBody = @'
# Installed by LabLockdown. Runs at startup as SYSTEM and deletes the shared student profile,
# so each restart gives the next student a clean slate. Admin profiles are never touched.
$ErrorActionPreference = 'Continue'
$log = Join-Path $PSScriptRoot 'ProfileReset.log'
function Log($m) { Add-Content -Path $log -Value ("{0:yyyy-MM-dd HH:mm:ss} {1}" -f (Get-Date), $m) }

$cfg = Get-Content (Join-Path $PSScriptRoot 'reset-config.json') -Raw | ConvertFrom-Json
$patterns = @($cfg.StudentAccounts)

# Names to test for a profile: folder name (pines01 or pines01.DIVINEACADEMY) and account name
# (AzureAD\pines01@divineacademy.com -> pines01), so it works for local and Entra ID accounts.
function Get-ProfileNames($p) {
    $leaf  = Split-Path $p.LocalPath -Leaf
    $names = @($leaf, ($leaf -replace '\..*$', ''))
    try {
        $acct = (New-Object Security.Principal.SecurityIdentifier $p.SID).Translate([Security.Principal.NTAccount]).Value
        $names += (($acct -split '\\')[-1] -replace '@.*$', '')
    } catch { }
    $names | Where-Object { $_ } | Select-Object -Unique
}

# Only real user accounts: local (S-1-5-21-...) or Entra ID (S-1-12-1-...)
$profiles = @(Get-CimInstance Win32_UserProfile |
    Where-Object { -not $_.Special -and $_.SID -match '^S-1-(5-21|12-1)-' })
$targets = @($profiles | Where-Object {
    $names = Get-ProfileNames $_
    @($patterns | Where-Object { $pat = $_; @($names | Where-Object { $_ -like $pat }).Count -gt 0 }).Count -gt 0
})

# Safety net: never delete a profile whose account is a local administrator
$adminSids = @()
try {
    $grp = [ADSI]"WinNT://$env:COMPUTERNAME/$((New-Object Security.Principal.SecurityIdentifier 'S-1-5-32-544').Translate([Security.Principal.NTAccount]).Value.Split('\')[-1]),group"
    foreach ($m in $grp.Invoke('Members')) {
        try {
            $bytes = $m.GetType().InvokeMember('objectSid', 'GetProperty', $null, $m, $null)
            if ($bytes) { $adminSids += (New-Object Security.Principal.SecurityIdentifier($bytes, 0)).Value }
        } catch { }
    }
} catch { Log "Could not read Administrators group: $_" }

foreach ($p in $targets) {
    if ($adminSids -contains $p.SID) { Log "SKIP $($p.LocalPath): account is an administrator"; continue }
    if ($p.Loaded) { Log "SKIP $($p.LocalPath): profile is in use"; continue }
    try {
        Remove-CimInstance -InputObject $p -ErrorAction Stop
        Log "Deleted profile $($p.LocalPath)"
    } catch { Log "FAILED to delete $($p.LocalPath): $_" }
}
if (-not $targets) { Log "No student profiles to delete" }

# Keep the log small
if ((Test-Path $log) -and (Get-Item $log).Length -gt 512KB) {
    Get-Content $log -Tail 500 | Set-Content $log
}
'@

function Install-ProfileReset {
    param([string[]]$Patterns)
    [pscustomobject]@{ StudentAccounts = @($Patterns) } |
        ConvertTo-Json | Set-Content -Path $ResetConfig -Encoding UTF8
    Set-Content -Path $ResetScript -Value $ResetScriptBody -Encoding UTF8

    $action    = New-ScheduledTaskAction -Execute 'powershell.exe' `
                   -Argument "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$ResetScript`""
    $trigger   = New-ScheduledTaskTrigger -AtStartup
    $principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
    $settings  = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
                   -ExecutionTimeLimit (New-TimeSpan -Minutes 30)
    Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Principal $principal `
        -Settings $settings -Description 'Deletes student profiles at startup (LabLockdown).' -Force | Out-Null
}

# =============================================================================================
# Main
# =============================================================================================
if (-not (Test-IsAdmin)) {
    Write-Host 'Please run this script as an administrator (right-click > Run as administrator).' -ForegroundColor Red
    exit 1
}

# ---------------------------------------------------------------------------------------------
# REMOVE
# ---------------------------------------------------------------------------------------------
if ($Remove) {
    if (-not (Test-Path $StateFile)) {
        Write-Log 'No LabLockdown state found on this PC; nothing to undo.' 'Warn'
        exit 0
    }
    $script:State = Get-State

    Write-Log 'Restoring machine settings...'
    foreach ($r in $State.Registry) {
        try {
            if ($r.Existed) {
                New-ItemProperty -Path $r.Path -Name $r.Name -Value $r.OldValue -PropertyType $r.OldType -Force | Out-Null
            } else {
                Remove-ItemProperty -Path $r.Path -Name $r.Name -ErrorAction SilentlyContinue
            }
        } catch { Write-Log "Could not restore $($r.Id): $_" 'Warn' }
    }

    Write-Log 'Restoring event log permissions...'
    foreach ($l in $State.EventLogs) {
        & wevtutil.exe sl "$($l.Log)" "/ca:$($l.OriginalSddl)"
        if ($LASTEXITCODE -ne 0) { Write-Log "Could not restore permissions on '$($l.Log)'" 'Warn' }
    }

    Write-Log 'Removing student (Non-Administrators) policy...'
    if (Test-Path $MlgpoDir) { Remove-Item $MlgpoDir -Recurse -Force }
    if ($State.MlgpoBackedUp -and (Test-Path $MlgpoBackup)) {
        Copy-Item -Path $MlgpoBackup -Destination $MlgpoDir -Recurse -Force
        Write-Log 'Restored the previous Non-Administrators policy.'
    }

    Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction SilentlyContinue
    if (Test-Path $WallpaperDir) { Remove-Item $WallpaperDir -Recurse -Force }

    & gpupdate.exe /force | Out-Null
    Write-Host ''
    Write-Log 'LabLockdown removed. Restart the PC. (The student account itself was left in place.)' 'OK'
    Remove-Item $DataDir -Recurse -Force -ErrorAction SilentlyContinue
    exit 0
}

# ---------------------------------------------------------------------------------------------
# APPLY
# ---------------------------------------------------------------------------------------------

# 1. Admin-only working folder (students must not be able to edit the SYSTEM startup script)
New-Item -Path $DataDir -ItemType Directory -Force | Out-Null
& icacls.exe "$DataDir" /inheritance:r /grant:r '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F' | Out-Null
if ($LASTEXITCODE -ne 0) { throw "Could not secure $DataDir" }
Write-Log "=== LabLockdown apply started on $env:COMPUTERNAME ==="
$script:State = Get-State
if (-not $State.Initialized) {
    if (Test-Path $MlgpoDir) {
        Write-Log "An existing Non-Administrators local policy was found. Backing it up to $MlgpoBackup; it will be replaced." 'Warn'
        Copy-Item -Path $MlgpoDir -Destination $MlgpoBackup -Recurse -Force
        $State.MlgpoBackedUp = $true
    }
    Save-State
}

# 2. Student accounts: none of them may be a local administrator
function Test-StudentName([string]$Name) {
    $short = ($Name -split '\\')[-1] -replace '@.*$', ''   # AzureAD\pines01@school.com -> pines01
    foreach ($pat in $StudentAccounts) { if ($short -like $pat) { return $true } }
    $false
}
$adminGroup = (New-Object Security.Principal.SecurityIdentifier $SidAdmins).Translate([Security.Principal.NTAccount]).Value.Split('\')[-1]
$netOut = @(& cmd.exe /c "net localgroup `"$adminGroup`" 2>nul")
$dash = 0..($netOut.Count - 1) | Where-Object { $netOut[$_] -match '^-{5,}' } | Select-Object -First 1
if ($null -ne $dash) {
    $members = @($netOut[($dash + 1)..($netOut.Count - 1)] | Where-Object { $_.Trim() } | Select-Object -SkipLast 1)
    foreach ($m in $members) {
        $m = $m.Trim()
        if (Test-StudentName $m) {
            & cmd.exe /c "net localgroup `"$adminGroup`" `"$m`" /delete >nul 2>&1"
            if ($LASTEXITCODE -eq 0) { Write-Log "Removed student account '$m' from Administrators." 'Warn' }
            else { Write-Log "Student account '$m' is in Administrators and could not be removed. Remove it by hand!" 'Error' }
        }
    }
    Write-Log "Checked Administrators group: no student accounts left in it." 'OK'
} else {
    Write-Log 'Could not read the Administrators group; check it by hand.' 'Warn'
}

# Local student accounts (e.g. LabStudent) must not be able to change the shared password
foreach ($u in @(Get-LocalUser | Where-Object { Test-StudentName $_.Name })) {
    Set-LocalUser -Name $u.Name -PasswordNeverExpires $true -UserMayChangePassword $false
    Write-Log "Local account '$($u.Name)': password can only be changed by an admin." 'OK'
}

# 3. Optional wallpaper
$script:WallpaperTarget = $null
if ($WallpaperPath) {
    if (-not (Test-Path $WallpaperPath -PathType Leaf)) { throw "Wallpaper not found: $WallpaperPath" }
    New-Item -Path $WallpaperDir -ItemType Directory -Force | Out-Null
    $script:WallpaperTarget = Join-Path $WallpaperDir ('wallpaper' + [IO.Path]::GetExtension($WallpaperPath))
    Copy-Item -Path $WallpaperPath -Destination $script:WallpaperTarget -Force
    Write-Log "Wallpaper copied to $($script:WallpaperTarget)" 'OK'
}

# 4. Machine-wide settings
Write-Log 'Applying machine settings...'
$power = 'HKLM:\SOFTWARE\Policies\Microsoft\Power\PowerSettings'
foreach ($scheme in 'ACSettingIndex', 'DCSettingIndex') {
    Set-MachineValue "$power\3C0BC021-C8A8-4E07-A973-6B14CBCB2B7E" $scheme ($DisplayOffMinutes * 60) # display off
    Set-MachineValue "$power\29F6C1DB-86DA-48C5-9FDB-F2B67B1F44DA" $scheme ($SleepMinutes * 60)      # sleep
    Set-MachineValue "$power\9D7815A6-7EE4-497E-8888-515A05F02364" $scheme 0                         # hibernate: never
    Set-MachineValue "$power\0E796BDB-100D-47D6-A2D5-F7D2DAA51F51" $scheme 1                         # password on wake
}

$uac = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System'
Set-MachineValue $uac 'EnableLUA' 1
Set-MachineValue $uac 'PromptOnSecureDesktop' 1
Set-MachineValue $uac 'ConsentPromptBehaviorUser' $(if ($BlockElevationPrompts) { 0 } else { 3 })

$winSys = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\System'
Set-MachineValue $winSys 'EnableActivityFeed' 0
Set-MachineValue $winSys 'PublishUserActivities' 0
Set-MachineValue $winSys 'UploadUserActivities' 0

$ai = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsAI'
Set-MachineValue $ai 'AllowRecallEnablement' 0
Set-MachineValue $ai 'DisableAIDataAnalysis' 1

# Browsers must really close for "clear data on exit" to work
Set-MachineValue 'HKLM:\SOFTWARE\Policies\Microsoft\Edge' 'StartupBoostEnabled' 0
Set-MachineValue 'HKLM:\SOFTWARE\Policies\Microsoft\Edge' 'BackgroundModeEnabled' 0
Set-MachineValue 'HKLM:\SOFTWARE\Policies\Google\Chrome' 'BackgroundModeEnabled' 0
Save-State
Write-Log 'Machine settings applied.' 'OK'

# 5. Event logs: non-admins keep write access (apps need it) but lose read/clear
Write-Log 'Restricting event log access...'
$evaluator = [System.Text.RegularExpressions.MatchEvaluator] {
    param($m)
    $mask = [Convert]::ToInt32($m.Groups[1].Value, 16) -band 0x2
    if ($mask) { '(A;;0x{0:x};;;{1})' -f $mask, $m.Groups[2].Value } else { '' }
}
$aceRegex = '\(A;;(0x[0-9A-Fa-f]+);;;(IU|BU|AU|WD|S-1-5-3|S-1-5-4|S-1-5-11|S-1-5-32-545|S-1-1-0)\)'
foreach ($log in $ProtectedLogs) {
    $current = Get-ChannelAccess $log
    if (-not $current) { Write-Log "Event log '$log' not found; skipped." 'Warn'; continue }
    if (-not ($State.EventLogs | Where-Object { $_.Log -eq $log })) {
        $State.EventLogs += [pscustomobject]@{ Log = $log; OriginalSddl = $current }
        Save-State
    }
    $new = [regex]::Replace($current, $aceRegex, $evaluator)
    if ($new -ne $current) {
        & wevtutil.exe sl "$log" "/ca:$new"
        if ($LASTEXITCODE -ne 0) { Write-Log "Could not update '$log'" 'Warn' } else { Write-Log "Locked '$log'" }
    }
}
Write-Log 'Event logs restricted to administrators and Event Log Readers.' 'OK'

# 6. Student restrictions via the Non-Administrators local Group Policy
Write-Log 'Writing student (Non-Administrators) policy...'
Set-NonAdminGpo -Entries (Get-StudentPolicyEntries)
Write-Log 'Student policy written.' 'OK'

# 7. Profile reset at startup
if ($NoProfileReset) {
    Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction SilentlyContinue
    Write-Log 'Profile reset task not installed (-NoProfileReset).' 'Warn'
} else {
    Install-ProfileReset -Patterns $StudentAccounts
    Write-Log ("Startup task installed: profiles matching {0} are wiped at every restart." -f ($StudentAccounts -join ', ')) 'OK'
}

Save-State
& gpupdate.exe /force | Out-Null

Write-Host ''
Write-Log "Done. Restart $env:COMPUTERNAME, then sign in as a student account to test." 'OK'
Write-Host "Log: $LogFile"
