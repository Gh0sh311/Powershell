<#
.SYNOPSIS
    Maps servers in AD for exposure to CVE-2026-142748 (NemesIIS).

.DESCRIPTION
    Read-only. Run from a management server with an account that has administrative rights on the
    target servers; uses WinRM against each server.

    For every enabled server in AD the script determines:
      - whether IIS (W3SVC) is present and running
      - whether classic ASP.NET is installed (Web-Asp-Net45 / Web-Asp-Net)
      - which app pools load .NET Framework (managedRuntimeVersion v2.0/v4.0) and host sites
      - the version of System.Web.dll, and whether it is at or above the version that has the fix
      - updates installed on or after the patch date, last reboot, and whether a reboot is pending
      - new or modified script files in the sites' folders since a given date (possible web shells)

    applicationHost.config is parsed as XML, and only the name, bindings, physical path and
    runtime version fields are extracted. No other configuration values are written out.

    Servers that return no result (unreachable, or the scan failed) are listed in a separate CSV
    file together with the error; they are not silently dropped.

.PARAMETER OutputFolder
    Existing folder for the CSV files. Defaults to the current folder.

.PARAMETER SearchBase
    Optional OU (distinguished name) to limit the AD search to.

.PARAMETER ExcludeDomainControllers
    Skip domain controllers, including read-only ones. Use it when the account running the script
    has no access to them; scan them in a separate run with an account that has.

.PARAMETER ThrottleLimit
    Maximum number of concurrent WinRM connections. Defaults to 32.

.PARAMETER StallTimeoutMinutes
    Give up on the servers still being scanned when no server has finished for this many minutes.
    Results from the servers that did finish are kept, and the abandoned servers are listed in the
    no-response file with the error ScanTimeout. Defaults to 15.

.PARAMETER FileScanTimeoutSeconds
    Time budget per server for the search for changed web files. Site folders with very many files
    (caches, uploads) are not searched to the end; the server then gets WebFileScanComplete = False
    and the file count covers only what was searched. Defaults to 120.

.PARAMETER PatchDate
    Release date of the fix. Updates installed on or after this date are listed, and are used to
    judge whether the server has been restarted since. Whether a server is patched is decided by
    the version of System.Web.dll, not by this date.
    Defaults to 2026-12-08.

.PARAMETER ChangedSince
    Web files created or modified on or after this date are reported as possible web shells.
    Defaults to 2026-12-02.

.EXAMPLE
    .\Test-NemesIIS.ps1 -OutputFolder C:\Temp

    Scans all enabled servers in the domain and writes the CSV files to C:\Temp.

.EXAMPLE
    .\Test-NemesIIS.ps1 -SearchBase 'OU=Servers,DC=example,DC=com' -ThrottleLimit 16

    Scans only servers in the given OU, with at most 16 concurrent connections.

.EXAMPLE
    .\Test-NemesIIS.ps1 -OutputFolder C:\Temp -Verbose

    Also lists each server as it finishes, which helps to find a server that is slow or hangs.

.OUTPUTS
    None. Results are written to two CSV files and a summary is shown on screen.

.NOTES
    Author: Trond Hoiberg

    The CSV files contain site names, bindings and file paths. Treat them as sensitive.

.LINK
    https://msrc.microsoft.com/update-guide/vulnerability/CVE-2026-142748
#>
#Requires -Version 5.1
#Requires -Modules ActiveDirectory
[CmdletBinding()]
param(
    [string]$OutputFolder = (Get-Location).Path,
    [string]$SearchBase,
    [switch]$ExcludeDomainControllers,
    [ValidateRange(1, 256)]
    [int]$ThrottleLimit = 32,
    [ValidateRange(1, 1440)]
    [int]$StallTimeoutMinutes = 15,
    [ValidateRange(5, 3600)]
    [int]$FileScanTimeoutSeconds = 120,
    [datetime]$PatchDate = '2026-12-08',
    [datetime]$ChangedSince = '2026-12-02'
)

$ErrorActionPreference = 'Stop'
$stamp        = Get-Date -Format 'yyyyMMdd-HHmm'

# Fail before the scan, not after it, if the results cannot be saved
if (-not (Test-Path -LiteralPath $OutputFolder -PathType Container)) {
    throw "Output folder not found: $OutputFolder"
}

# --- 1. Servers from AD --------------------------------------------------------
$adParam = @{
    Filter     = 'OperatingSystem -like "*Server*" -and Enabled -eq $true'
    Properties = 'OperatingSystem', 'LastLogonTimestamp', 'DNSHostName', 'PrimaryGroupID'
}
if ($SearchBase) { $adParam.SearchBase = $SearchBase }
$adAll = @(Get-ADComputer @adParam)
if ($ExcludeDomainControllers) {
    # Primary group 516 is Domain Controllers, 521 is Read-only Domain Controllers
    $adKept = @($adAll | Where-Object { $_.PrimaryGroupID -notin 516, 521 })
    Write-Host "Excluded $($adAll.Count - $adKept.Count) domain controller(s)." -ForegroundColor Cyan
    $adAll = $adKept
}
$adServers = @($adAll |
    Select-Object Name, DNSHostName, OperatingSystem,
        @{ n = 'LastSeenAD'; e = { if ($_.LastLogonTimestamp) { [datetime]::FromFileTime($_.LastLogonTimestamp) } } })

$targets = @($adServers.DNSHostName | Where-Object { $_ })
if (-not $targets.Count) {
    Write-Warning 'No enabled servers with a DNS host name were found in AD. Nothing to scan.'
    return
}
Write-Host "Found $($adServers.Count) enabled servers in AD. Scanning $($targets.Count) over WinRM..." -ForegroundColor Cyan

# --- 2. What runs on each server ---------------------------------------------
$check = {
    param($PatchDate, $ChangedSince, $FileScanTimeoutSeconds)

    # Progress bars from cmdlets on the server would otherwise be relayed to the caller's window
    $ProgressPreference = 'SilentlyContinue'

    # Counts script and config files created or modified since a date, and returns the ten
    # newest. Site folders can hold millions of files (caches, uploads), so the walk streams
    # one folder at a time, keeps only the matches, and stops when the time budget is spent.
    function Find-ChangedWebFile {
        param([string[]]$Path, [datetime]$Since, [int]$TimeoutSeconds)

        $ext = @{ '.aspx' = 1; '.ashx' = 1; '.asmx' = 1; '.asax' = 1; '.asp' = 1; '.cshtml' = 1; '.config' = 1; '.dll' = 1 }

        # Drop folders that lie inside another folder on the list, so nothing is walked twice
        $roots = @()
        foreach ($p in ($Path | Where-Object { $_ } | ForEach-Object { $_.TrimEnd('\') } | Sort-Object Length, { $_ } -Unique)) {
            $inside = $false
            foreach ($r in $roots) {
                if ($p -eq $r -or $p.StartsWith($r + '\', [StringComparison]::OrdinalIgnoreCase)) { $inside = $true; break }
            }
            if (-not $inside) { $roots += $p }
        }

        $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
        $complete = $true
        $count    = 0
        $seen     = 0
        $hits     = New-Object System.Collections.ArrayList
        $stack    = New-Object System.Collections.Stack
        foreach ($r in $roots) { if ([System.IO.Directory]::Exists($r)) { $stack.Push($r) } }

        :walk while ($stack.Count) {
            try {
                $dir = New-Object System.IO.DirectoryInfo ([string]$stack.Pop())
                foreach ($f in $dir.EnumerateFiles()) {
                    $seen++
                    if (($seen % 2000) -eq 0 -and (Get-Date) -gt $deadline) { $complete = $false; break walk }
                    if ($ext.ContainsKey($f.Extension) -and ($f.LastWriteTime -ge $Since -or $f.CreationTime -ge $Since)) {
                        $count++
                        [void]$hits.Add([pscustomobject]@{ Path = $f.FullName; Time = $f.LastWriteTime })
                        if ($hits.Count -ge 500) {
                            $top = @($hits | Sort-Object Time -Descending | Select-Object -First 10)
                            $hits.Clear(); $hits.AddRange($top)
                        }
                    }
                }
                foreach ($d in $dir.EnumerateDirectories()) {
                    # Junctions and symbolic links are skipped; they can point anywhere or loop
                    if (-not ($d.Attributes -band [System.IO.FileAttributes]::ReparsePoint)) { $stack.Push($d.FullName) }
                }
            } catch { }   # access denied, path too long, or a folder that disappeared
            if ((Get-Date) -gt $deadline -and $stack.Count) { $complete = $false; break }
        }

        [pscustomobject]@{
            Count    = $count
            Complete = $complete
            Sample   = @($hits | Sort-Object Time -Descending | Select-Object -First 10)
        }
    }

    # OS details come from CIM. The query can fail for transient reasons, so it is tried twice,
    # and the registry and the system uptime counter are the fallback.
    $warn = @()
    $os   = $null
    foreach ($attempt in 1, 2) {
        try { $os = Get-CimInstance Win32_OperatingSystem -ErrorAction Stop; break }
        catch { if ($attempt -eq 2) { $warn += "OS query failed: $($_.Exception.Message)" } else { Start-Sleep -Seconds 2 } }
    }
    $cv   = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -ErrorAction SilentlyContinue
    $boot = if ($os) { $os.LastBootUpTime }
            else { (Get-Date).AddSeconds(-[Diagnostics.Stopwatch]::GetTimestamp() / [Diagnostics.Stopwatch]::Frequency) }
    $w3   = Get-Service W3SVC -ErrorAction SilentlyContinue

    $res = [ordered]@{
        Server               = $env:COMPUTERNAME
        OS                   = if ($os) { $os.Caption } else { "$($cv.ProductName)" }
        OSBuild              = if ($os) { $os.Version } else { [Environment]::OSVersion.Version.ToString(3) }
        IIS                  = [bool]$w3
        IISStatus            = if ($w3) { [string]$w3.Status } else { '' }
        ClassicAspNet        = $false
        ConfigParsed         = $false
        FrameworkPools       = ''
        FrameworkSites       = ''
        Bindings             = ''
        SystemWebVersion     = ''
        SystemWeb35Version   = ''
        NetFxRelease         = ''
        KBsSincePatchDate    = ''
        LatestKBDate         = $null
        LatestUpdateInstalled = $null
        LastBoot             = $boot
        RebootedAfterUpdate  = $false
        RebootPending        = $false
        RebootPendingSignals = ''
        NewWebFiles          = 0
        NewWebFilesSample    = ''
        WebFileScanComplete  = $true
        ScanWarnings         = $warn -join '; '
    }

    if (-not $w3) { return [pscustomobject]$res }

    # Classic ASP.NET as a Windows feature
    try {
        $f = Get-WindowsFeature Web-Asp-Net45, Web-Asp-Net -ErrorAction Stop | Where-Object Installed
        $res.ClassicAspNet = [bool]$f
    } catch { }

    # System.Web.dll and .NET Framework version. The numeric parts are used because the
    # FileVersion string can carry a build suffix that does not parse as a version.
    foreach ($clr in @{ Field = 'SystemWebVersion'; Folder = 'v4.0.30319' }, @{ Field = 'SystemWeb35Version'; Folder = 'v2.0.50727' }) {
        $sw = Join-Path $env:windir "Microsoft.NET\Framework64\$($clr.Folder)\System.Web.dll"
        if (Test-Path $sw) {
            $vi = (Get-Item $sw).VersionInfo
            $res[$clr.Field] = '{0}.{1}.{2}.{3}' -f $vi.FileMajorPart, $vi.FileMinorPart, $vi.FileBuildPart, $vi.FilePrivatePart
        }
    }
    try {
        $res.NetFxRelease = (Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\NET Framework Setup\NDP\v4\Full' -Name Release -ErrorAction Stop).Release
    } catch { }

    # Updates installed on or after the patch date. The boot time is compared here, on the
    # server, so that time zone differences to the machine running the script do not matter.
    $hfErr = $null
    $hf = @(Get-HotFix -ErrorAction SilentlyContinue -ErrorVariable hfErr | Where-Object { $_.InstalledOn -and $_.InstalledOn -ge $PatchDate })
    if ($hfErr) { $warn += "Update list could not be read: $($hfErr[0].Exception.Message)" }
    if ($hf.Count) {
        $res.KBsSincePatchDate   = ($hf.HotFixID | Sort-Object -Unique) -join ','
        $res.LatestKBDate        = ($hf.InstalledOn | Measure-Object -Maximum).Maximum
        $res.RebootedAfterUpdate = [bool]($res.LastBoot -and $res.LastBoot -gt $res.LatestKBDate)
    }

    # Get-HotFix only has day precision, so an update installed later on the day of the last boot
    # looks restarted. The servicing registry has the exact install time and is preferred when readable.
    # Servicing stack updates never need a restart and are skipped. Windows may stamp an update a few
    # minutes after the boot that completes it, hence the grace period.
    $pkgPending = $false
    try {
        $pkgTime = $null
        $pk = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey('SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\Packages')
        foreach ($n in $pk.GetSubKeyNames()) {
            if ($n -notlike 'Package_for_*' -or $n -like 'Package_for_ServicingStack*') { continue }
            $s = $pk.OpenSubKey($n)
            $hi = $s.GetValue('InstallTimeHigh'); $lo = $s.GetValue('InstallTimeLow'); $state = $s.GetValue('CurrentState')
            $s.Close()
            if ($state -in 5, 96, 101) { $pkgPending = $true }                    # uninstall pending, install pending, partially installed
            if ($state -ne 112 -or $null -eq $hi -or $null -eq $lo) { continue }   # 112 = installed
            $t = [datetime]::FromFileTime(([int64]$hi -shl 32) -bor [int64][BitConverter]::ToUInt32([BitConverter]::GetBytes([int]$lo), 0))
            if ($t -ge $PatchDate -and (-not $pkgTime -or $t -gt $pkgTime)) { $pkgTime = $t }
        }
        $pk.Close()
        if ($pkgTime) {
            $res.LatestUpdateInstalled = $pkgTime
            $res.RebootedAfterUpdate   = [bool]($res.LastBoot -and $res.LastBoot.AddMinutes(30) -gt $pkgTime)
        }
    } catch { $warn += "Exact update install time could not be read: $($_.Exception.Message)" }

    # Is a reboot pending?
    # Only the servicing signals count as a pending reboot. PendingFileRenameOperations is
    # recorded for information: antivirus and other software set it routinely, also right after a boot.
    $signals = @()
    if (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending') { $signals += 'ComponentServicing' }
    if (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired') { $signals += 'WindowsUpdate' }
    if ($pkgPending) { $signals += 'ServicingPackage' }
    $res.RebootPending = [bool]$signals.Count
    try {
        $pfr = (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager' -Name PendingFileRenameOperations -ErrorAction Stop).PendingFileRenameOperations
        if ($pfr) { $signals += 'FileRename' }
    } catch { }
    $res.RebootPendingSignals = $signals -join ','

    # applicationHost.config: only name, bindings, path and runtime version
    $cfgPath = Join-Path $env:windir 'System32\inetsrv\config\applicationHost.config'
    $paths   = @()

    # Web farms: with shared configuration IIS ignores the local file and reads the one on the share.
    # A remote session usually cannot reach that share, so the config then counts as unread.
    try {
        [xml]$redir = Get-Content (Join-Path $env:windir 'System32\inetsrv\config\redirection.config') -Raw -ErrorAction Stop
        $cr = $redir.configuration.configurationRedirection
        if ($cr.enabled -eq 'true' -and $cr.path) {
            $cfgPath = Join-Path ([Environment]::ExpandEnvironmentVariables($cr.path)) 'applicationHost.config'
            $warn += "IIS shared configuration is in use: $cfgPath"
        }
    } catch { }

    try {
        [xml]$cfg = Get-Content $cfgPath -Raw -ErrorAction Stop
        $ap   = $cfg.configuration.'system.applicationHost'.applicationPools
        $def  = $ap.applicationPoolDefaults.managedRuntimeVersion
        if ($null -eq $def) { $def = 'v4.0' }

        $poolRt = @{}
        foreach ($p in $ap.add) {
            $rt = $p.managedRuntimeVersion
            if ($null -eq $rt) { $rt = $def }
            $poolRt[$p.name] = $rt
        }

        $siteDefPool = $cfg.configuration.'system.applicationHost'.sites.applicationDefaults.applicationPool
        if (-not $siteDefPool) { $siteDefPool = 'DefaultAppPool' }

        $fwPools = @{}
        $fwSites = @()
        $bind    = @()
        foreach ($s in $cfg.configuration.'system.applicationHost'.sites.site) {
            $siteFw = $false
            foreach ($app in $s.application) {
                $pool = $app.applicationPool
                if (-not $pool) { $pool = $siteDefPool }
                if ($poolRt[$pool] -like 'v*') { $siteFw = $true; $fwPools[$pool] = $poolRt[$pool] }
                foreach ($vd in $app.virtualDirectory) {
                    if ($vd.physicalPath) { $paths += [Environment]::ExpandEnvironmentVariables($vd.physicalPath) }
                }
            }
            if ($siteFw) { $fwSites += $s.name }
            foreach ($b in $s.bindings.binding) { $bind += "$($b.protocol)/$($b.bindingInformation)" }
        }
        $res.FrameworkPools = ($fwPools.GetEnumerator() | ForEach-Object { "$($_.Key)=$($_.Value)" }) -join '; '
        $res.FrameworkSites = $fwSites -join '; '
        $res.Bindings       = ($bind | Sort-Object -Unique) -join '; '
        $res.ConfigParsed   = $true
    } catch { $warn += "IIS configuration could not be read: $($_.Exception.Message)" }

    # New or modified script files in the sites' folders
    $scan = Find-ChangedWebFile -Path $paths -Since $ChangedSince -TimeoutSeconds $FileScanTimeoutSeconds
    $res.NewWebFiles         = $scan.Count
    $res.NewWebFilesSample   = ($scan.Sample | ForEach-Object { "$($_.Path) [$($_.Time.ToString('yyyy-MM-dd HH:mm'))]" }) -join ' | '
    $res.WebFileScanComplete = $scan.Complete
    if (-not $scan.Complete) { $warn += "Web file search stopped at the time limit of $FileScanTimeoutSeconds s" }
    $res.ScanWarnings        = $warn -join '; '

    [pscustomobject]$res
}

# The scan runs as a job with one child job per server, so that progress can be shown per
# server and a server that hangs cannot block the run or cost the results from the others.
$job = Invoke-Command -ComputerName $targets -ScriptBlock $check -ArgumentList $PatchDate, $ChangedSince, $FileScanTimeoutSeconds `
    -ThrottleLimit $ThrottleLimit -SessionOption (New-PSSessionOption -OpenTimeout 30000) `
    -AsJob -JobName "NemesIIS-$stamp"

$activity   = 'Scanning servers over WinRM'
$announced  = @{}
$timedOut   = @()
$lastChange = Get-Date
$lastDone   = -1
while ($true) {
    $waiting = @($job.ChildJobs | Where-Object { $_.State -in 'NotStarted', 'Running' })
    $done    = @($job.ChildJobs | Where-Object { $_.State -notin 'NotStarted', 'Running' })
    foreach ($c in $done) {
        if (-not $announced.ContainsKey($c.Location)) {
            $announced[$c.Location] = $true
            Write-Verbose "$($c.Location): $($c.State)"
        }
    }
    if (-not $waiting.Count) { break }
    if ($done.Count -ne $lastDone) { $lastDone = $done.Count; $lastChange = Get-Date }

    $running = @($waiting | Where-Object { $_.State -eq 'Running' } | ForEach-Object Location)
    $current = if ($running.Count -and $running.Count -le 5) { "Waiting for: $($running -join ', ')" }
               else { "$($running.Count) servers in progress" }
    Write-Progress -Activity $activity -Status "$($done.Count) of $($targets.Count) servers done" `
        -CurrentOperation $current -PercentComplete (100 * $done.Count / $targets.Count)

    if (((Get-Date) - $lastChange).TotalMinutes -ge $StallTimeoutMinutes) {
        $timedOut = @($waiting | ForEach-Object Location)
        Write-Warning "No server has finished for $StallTimeoutMinutes minute(s). Giving up on: $($timedOut -join ', ')"
        Stop-Job -Job $job
        break
    }
    Start-Sleep -Seconds 2
}
Write-Progress -Activity $activity -Completed

# Error per server, read from the child jobs before Receive-Job empties them
$errByTarget = @{}
foreach ($c in $job.ChildJobs) {
    $reason = $c.JobStateInfo.Reason
    $errByTarget[$c.Location] =
        if ($c.Location -in $timedOut) {
            [pscustomobject]@{ Id = 'ScanTimeout'; Message = "No result within the stall timeout of $StallTimeoutMinutes minute(s)" }
        } elseif ($reason) {
            $id = if ($reason -is [System.Management.Automation.Remoting.PSRemotingTransportException]) { 'ConnectionFailed' } else { $reason.GetType().Name }
            [pscustomobject]@{ Id = $id; Message = $reason.Message }
        } elseif ($c.Error.Count) {
            [pscustomobject]@{ Id = $c.Error[0].FullyQualifiedErrorId; Message = $c.Error[0].Exception.Message }
        }
}

# Target is the name the connection was made to; it is what ties a result back to AD.
$results = @(Receive-Job -Job $job -ErrorAction SilentlyContinue |
    Select-Object *, @{ n = 'Target'; e = { $_.PSComputerName } } -ExcludeProperty PSComputerName, RunspaceId, PSShowComputerName)
Remove-Job -Job $job -Force

# --- 3. Assessment ------------------------------------------------------------
# Everything below must tolerate missing values: a result with an empty field must never
# stop the run and cost the results from the other servers.

# Lowest System.Web.dll (.NET Framework 4.x) version that contains the fix, per servicing line.
# The numbers are those reported for the 2026-12-08 updates; check them against Microsoft's
# advisory (see README) before relying on them. .NET Framework 3.5 is serviced separately and
# is not assessed here.
function Get-FixedSystemWebVersion {
    param([version]$Version)
    if     ($Version -lt [version]'4.8')        { [version]'4.7.4152.0' }   # .NET Framework 4.6.2 - 4.7.2
    elseif ($Version -lt [version]'4.8.9000.0') { [version]'4.8.4813.0' }   # .NET Framework 4.8
    else                                        { [version]'4.8.9366.0' }   # .NET Framework 4.8.1
}

$assessed = foreach ($r in $results) {
    $status  = '6 UNKNOWN: assessment failed'
    $fixedAt = $null
    $isFixed = ''
    try {
        # A server whose IIS configuration could not be read is treated as exposed, not as safe.
        $exposed   = $r.IIS -and ($r.ClassicAspNet -or $r.FrameworkPools -or -not $r.ConfigParsed)

        # Patched means the file on disk has the fix. Installed updates are only used to judge
        # whether the server has been restarted since, so that the fixed file is the one in use.
        $version   = $r.SystemWebVersion -as [version]
        if ($version) {
            $fixedAt = Get-FixedSystemWebVersion $version
            $isFixed = $version -ge $fixedAt
        }
        $patched   = $isFixed -eq $true
        $rebooted  = $patched -and $r.RebootedAfterUpdate -and -not $r.RebootPending

        $status = if (-not $r.IIS) { '0 No IIS' }
            elseif (-not $exposed) { '5 IIS without classic ASP.NET' }
            elseif ($r.OS -match '2008|2012') { '1 CRITICAL: 2012 or older, no fix available' }
            elseif ($r.NewWebFiles -gt 0 -and -not $rebooted) { '1 CRITICAL: new web files and not fully patched' }
            elseif (-not $version) { '6 UNKNOWN: System.Web.dll version not found' }
            elseif (-not $patched) { '2 VULNERABLE: System.Web.dll below fixed version' }
            elseif (-not $rebooted) { '3 Patched, restart pending or not confirmed' }
            else { '4 Patched and restarted' }
    } catch {
        Write-Warning "Could not assess $($r.Target): $($_.Exception.Message)"
    }

    $r | Add-Member -NotePropertyName Status -NotePropertyValue $status -PassThru |
         Add-Member -NotePropertyName SystemWebFixed -NotePropertyValue $isFixed -PassThru |
         Add-Member -NotePropertyName SystemWebFixedVersion -NotePropertyValue "$fixedAt" -PassThru
}

# Servers without a result
$noResult = foreach ($s in ($adServers | Where-Object { -not $_.DNSHostName -or $_.DNSHostName -notin $results.Target })) {
    $e = if ($s.DNSHostName) { $errByTarget[$s.DNSHostName] }
    [pscustomobject]@{
        Name            = $s.Name
        DNSHostName     = $s.DNSHostName
        OperatingSystem = $s.OperatingSystem
        LastSeenAD      = $s.LastSeenAD
        Error           = if (-not $s.DNSHostName) { 'NoDNSHostNameInAD' } elseif ($e) { $e.Id } else { '' }
        ErrorMessage    = if ($e) { "$($e.Message)" -replace '\s+', ' ' } else { '' }
    }
}

# --- 4. Output ----------------------------------------------------------------
$csv1 = Join-Path $OutputFolder "NemesIIS-servers-$stamp.csv"
$csv2 = Join-Path $OutputFolder "NemesIIS-no-response-$stamp.csv"
$assessed | Sort-Object Status, Server | Export-Csv $csv1 -NoTypeInformation -Encoding UTF8
$noResult | Sort-Object Name           | Export-Csv $csv2 -NoTypeInformation -Encoding UTF8

Write-Host "`nSummary" -ForegroundColor Cyan
$assessed | Group-Object Status | Sort-Object Name | Format-Table Count, Name -AutoSize | Out-Host

$action = @($assessed | Where-Object { $_.Status -match '^[1236]' } | Sort-Object Status, Server)
if ($action.Count) {
    Write-Host 'Servers requiring action:' -ForegroundColor Yellow
    # Site names are in the CSV file; a long list here would push the last columns off the screen
    $action | Format-Table Status, Server, @{ n = 'OS'; e = { $_.OS -replace '^(Microsoft )?Windows ', '' } },
        @{ n = 'Sites'; e = { if ($_.FrameworkSites) { @($_.FrameworkSites -split '; ').Count } else { 0 } } }, NewWebFiles,
        @{ n = 'LastBoot'; e = { if ($_.LastBoot) { ([datetime]$_.LastBoot).ToString('yyyy-MM-dd HH:mm') } } } -AutoSize -Wrap | Out-Host
} else {
    Write-Host 'No responding servers require action.' -ForegroundColor Green
}

$partial = @($assessed | Where-Object { $_.IIS -and -not $_.WebFileScanComplete })
if ($partial.Count) {
    Write-Host "Web file search stopped at the time limit on $($partial.Count) server(s): $($partial.Server -join ', '). Their NewWebFiles count is incomplete." -ForegroundColor Yellow
}

# A web shell planted before patching survives the patch, so these stay visible although their status is fine
$changed = @($assessed | Where-Object { $_.Status -match '^[45]' -and [int]$_.NewWebFiles -gt 0 })
if ($changed.Count) {
    $list = ($changed | Sort-Object Server | ForEach-Object { "$($_.Server) ($($_.NewWebFiles))" }) -join ', '
    Write-Host "Web files changed since $($ChangedSince.ToString('yyyy-MM-dd')) on $($changed.Count) server(s) not listed above: $list. Confirm that the files in NewWebFilesSample are expected." -ForegroundColor Yellow
}

$net35 = @($assessed | Where-Object { $_.FrameworkPools -match '=v2\.0' })
if ($net35.Count) {
    Write-Host "App pools on .NET Framework 2.0/3.5 are in use on $($net35.Count) server(s): $($net35.Server -join ', '). The fix for .NET Framework 3.5 is not assessed; verify it separately." -ForegroundColor Yellow
}

$noResultCount = @($noResult).Count
if ($noResultCount) {
    Write-Host "No result from $noResultCount server(s) (unreachable or scan failed). These must be checked by other means." -ForegroundColor Yellow
}
Write-Host "`nCSV: $csv1`nCSV: $csv2"
