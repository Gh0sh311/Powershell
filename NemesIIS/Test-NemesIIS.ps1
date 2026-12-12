<#
.SYNOPSIS
    Maps servers in AD for exposure to CVE-2026-142748 (NemesIIS).

.DESCRIPTION
    Read-only. Run from a management server with a Tier 1 account; uses WinRM against each server.

    For every enabled server in AD the script determines:
      - whether IIS (W3SVC) is present and running
      - whether classic ASP.NET is installed (Web-Asp-Net45 / Web-Asp-Net)
      - which app pools load .NET Framework (managedRuntimeVersion v2.0/v4.0) and host sites
      - the version of System.Web.dll (compare across servers: patched ones share the highest revision)
      - updates installed on or after 2026-12-08, last reboot, and whether a reboot is pending
      - new or modified script files in the sites' folders since 2026-12-02 (possible web shells)

    applicationHost.config is parsed as XML, and only the name, bindings, physical path and
    runtime version fields are extracted. No other configuration values are written out.

    Servers that do not respond to WinRM are listed separately; they are not silently dropped.

.PARAMETER OutputFolder
    Folder for the CSV files. Defaults to the current folder.

.PARAMETER SearchBase
    Optional OU to limit the search to.

.PARAMETER ThrottleLimit
    Maximum number of concurrent WinRM connections. Defaults to 32.

.EXAMPLE
    .\Test-NemesIIS.ps1 -OutputFolder C:\Temp
#>
#Requires -Modules ActiveDirectory
[CmdletBinding()]
param(
    [string]$OutputFolder = (Get-Location).Path,
    [string]$SearchBase,
    [int]$ThrottleLimit = 32
)

$ErrorActionPreference = 'Stop'
$patchDate   = [datetime]'2026-12-08'
$shellDate   = [datetime]'2026-12-02'
$stamp       = Get-Date -Format 'yyyyMMdd-HHmm'

# --- 1. Servers from AD --------------------------------------------------------
$adParam = @{
    Filter     = 'OperatingSystem -like "*Server*" -and Enabled -eq $true'
    Properties = 'OperatingSystem', 'LastLogonTimestamp', 'DNSHostName'
}
if ($SearchBase) { $adParam.SearchBase = $SearchBase }
$adServers = Get-ADComputer @adParam |
    Select-Object Name, DNSHostName, OperatingSystem,
        @{ n = 'LastSeenAD'; e = { [datetime]::FromFileTime($_.LastLogonTimestamp) } }

Write-Host "Found $(@($adServers).Count) enabled servers in AD." -ForegroundColor Cyan

# --- 2. What runs on each server ---------------------------------------------
$check = {
    param($PatchDate, $ShellDate)

    $os   = Get-CimInstance Win32_OperatingSystem
    $w3   = Get-Service W3SVC -ErrorAction SilentlyContinue

    $res = [ordered]@{
        Server              = $env:COMPUTERNAME
        OS                  = $os.Caption
        OSBuild             = $os.Version
        IIS                 = [bool]$w3
        IISStatus           = if ($w3) { [string]$w3.Status } else { '' }
        ClassicAspNet       = $false
        FrameworkPools      = ''
        FrameworkSites      = ''
        Bindings            = ''
        SystemWebVersion    = ''
        NetFxRelease        = ''
        KBsSincePatchDate   = ''
        LatestKBDate        = $null
        LastBoot            = $os.LastBootUpTime
        RebootPending       = $false
        NewWebFiles         = 0
        NewWebFilesSample   = ''
    }

    if (-not $w3) { return [pscustomobject]$res }

    # Classic ASP.NET as a Windows feature
    try {
        $f = Get-WindowsFeature Web-Asp-Net45, Web-Asp-Net -ErrorAction Stop | Where-Object Installed
        $res.ClassicAspNet = [bool]$f
    } catch { }

    # System.Web.dll and .NET Framework version
    $sw = Join-Path $env:windir 'Microsoft.NET\Framework64\v4.0.30319\System.Web.dll'
    if (Test-Path $sw) { $res.SystemWebVersion = (Get-Item $sw).VersionInfo.FileVersion }
    try {
        $res.NetFxRelease = (Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\NET Framework Setup\NDP\v4\Full' -Name Release -ErrorAction Stop).Release
    } catch { }

    # Updates installed on or after the patch date
    $hf = @(Get-HotFix -ErrorAction SilentlyContinue | Where-Object { $_.InstalledOn -and $_.InstalledOn -ge $PatchDate })
    if ($hf.Count) {
        $res.KBsSincePatchDate = ($hf.HotFixID | Sort-Object -Unique) -join ','
        $res.LatestKBDate      = ($hf.InstalledOn | Measure-Object -Maximum).Maximum
    }

    # Is a reboot pending?
    $pending = (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending') -or
               (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired')
    try {
        $pfr = (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager' -Name PendingFileRenameOperations -ErrorAction Stop).PendingFileRenameOperations
        if ($pfr) { $pending = $true }
    } catch { }
    $res.RebootPending = $pending

    # applicationHost.config: only name, bindings, path and runtime version
    $cfgPath = Join-Path $env:windir 'System32\inetsrv\config\applicationHost.config'
    $paths   = @()
    if (Test-Path $cfgPath) {
        [xml]$cfg = Get-Content $cfgPath -Raw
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
    }

    # New or modified script files in the sites' folders
    $new = @()
    foreach ($path in ($paths | Sort-Object -Unique)) {
        if (-not (Test-Path $path)) { continue }
        $new += Get-ChildItem $path -Recurse -File -Include *.aspx, *.ashx, *.asmx, *.asax, *.asp, *.cshtml, *.config, *.dll -ErrorAction SilentlyContinue |
                Where-Object { $_.LastWriteTime -ge $ShellDate -or $_.CreationTime -ge $ShellDate }
    }
    $res.NewWebFiles       = $new.Count
    $res.NewWebFilesSample = ($new | Sort-Object LastWriteTime -Descending | Select-Object -First 10 |
                              ForEach-Object { "$($_.FullName) [$($_.LastWriteTime.ToString('yyyy-MM-dd HH:mm'))]" }) -join ' | '

    [pscustomobject]$res
}

$targets = $adServers.DNSHostName | Where-Object { $_ }
$errs = $null
$results = Invoke-Command -ComputerName $targets -ScriptBlock $check -ArgumentList $patchDate, $shellDate `
    -ThrottleLimit $ThrottleLimit -ErrorAction SilentlyContinue -ErrorVariable errs |
    Select-Object * -ExcludeProperty PSComputerName, RunspaceId, PSShowComputerName

# --- 3. Assessment ------------------------------------------------------------
$highestSystemWeb = @{}
foreach ($g in ($results | Where-Object SystemWebVersion | Group-Object { $_.OSBuild.Split('.')[2] })) {
    $highestSystemWeb[$g.Name] = ($g.Group.SystemWebVersion | ForEach-Object { [version]($_ -split ' ')[0] } | Measure-Object -Maximum).Maximum
}

$assessed = foreach ($r in $results) {
    $exposed   = $r.IIS -and ($r.ClassicAspNet -or $r.FrameworkPools)
    $patched   = [bool]$r.KBsSincePatchDate
    $rebooted  = $patched -and $r.LastBoot -gt $r.LatestKBDate -and -not $r.RebootPending

    $status = if (-not $r.IIS) { '0 No IIS' }
        elseif (-not $exposed) { '5 IIS without classic ASP.NET' }
        elseif ($r.OS -match '2008|2012') { '1 CRITICAL: 2012 or older, no fix available' }
        elseif ($r.NewWebFiles -gt 0 -and -not $rebooted) { '1 CRITICAL: new web files and not fully patched' }
        elseif (-not $patched) { '2 VULNERABLE: no update since 2026-12-08' }
        elseif (-not $rebooted) { '3 Patched, reboot pending' }
        else { '4 Patched and rebooted' }

    $build = $r.OSBuild.Split('.')[2]
    $swMatch = ''
    if ($r.SystemWebVersion -and $highestSystemWeb.ContainsKey($build)) {
        $swMatch = ([version]($r.SystemWebVersion -split ' ')[0]) -eq $highestSystemWeb[$build]
    }

    $r | Add-Member -NotePropertyName Status -NotePropertyValue $status -PassThru |
         Add-Member -NotePropertyName SystemWebHighestForBuild -NotePropertyValue $swMatch -PassThru
}

$noResponse = $adServers | Where-Object { $_.DNSHostName -notin $results.Server -and $_.Name -notin $results.Server } |
    Select-Object Name, DNSHostName, OperatingSystem, LastSeenAD,
        @{ n = 'Error'; e = { $n = $_.DNSHostName; ($errs | Where-Object { $_.TargetObject -eq $n } | Select-Object -First 1).FullyQualifiedErrorId } }

# --- 4. Output ----------------------------------------------------------------
$csv1 = Join-Path $OutputFolder "NemesIIS-servers-$stamp.csv"
$csv2 = Join-Path $OutputFolder "NemesIIS-no-response-$stamp.csv"
$assessed   | Sort-Object Status, Server | Export-Csv $csv1 -NoTypeInformation -Encoding UTF8
$noResponse | Sort-Object Name           | Export-Csv $csv2 -NoTypeInformation -Encoding UTF8

Write-Host "`nSummary" -ForegroundColor Cyan
$assessed | Group-Object Status | Sort-Object Name | Format-Table Count, Name -AutoSize

Write-Host 'Servers requiring action (status 1-3):' -ForegroundColor Yellow
$assessed | Where-Object { $_.Status -match '^[123]' } | Sort-Object Status, Server |
    Format-Table Status, Server, OS, FrameworkSites, NewWebFiles, LastBoot -AutoSize -Wrap

Write-Host "No WinRM response: $(@($noResponse).Count). These must be checked by other means." -ForegroundColor Yellow
Write-Host "`nCSV: $csv1`nCSV: $csv2"
