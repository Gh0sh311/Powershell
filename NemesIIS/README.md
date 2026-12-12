# Test-NemesIIS

A read-only PowerShell script that inventories Windows servers in Active Directory for exposure to
**NemesIIS (CVE-2026-142748)**. It reports which servers are vulnerable, patched but awaiting a
reboot, or fully patched, and flags recently changed web files that may indicate a web shell.

## About the vulnerability

NemesIIS is a critical (CVSS 3.1: 9.8) **unauthenticated remote code execution** vulnerability in
classic **ASP.NET on .NET Framework**, hosted in IIS. Microsoft released the fix on **8 December 2026**.

- **Cause:** code injection (CWE-94) in the ASP.NET runtime compilation pipeline. Specially crafted
  characters in the URL path of an HTTP request end up in the source code that ASP.NET generates and
  compiles, so the server compiles and runs code the attacker supplies.
- **Who is affected:** IIS with ASP.NET on .NET Framework 3.5 or 4.6.2–4.8.1, on Windows Server 2016–2025
  and Windows 10/11. A default IIS site with ASP.NET enabled is enough; no login and no user
  interaction is needed.
- **Not affected:** ASP.NET Core and .NET 5 or later.
- **Windows Server 2012 / 2012 R2:** sources disagree on whether they are affected, and these versions are
  end of life with no public fix. This script treats them as critical when they run classic ASP.NET.
- **Exploitation:** active and widespread. CISA added the CVE to its Known Exploited Vulnerabilities
  (KEV) catalog on 9 December 2026. Reported post-exploitation activity includes theft of ASP.NET
  machine keys, web shells, remote access tools (e.g. Cobalt Strike), cryptominers and persistence.
- **Related issues:** CVE-2026-105519 (IIS, separate patch) and CVE-2026-145705 ("IIS2Bleed", http.sys,
  HTTP/2 and HTTP/3). Patching http.sys alone does **not** fix NemesIIS.

### Remediation

1. Install the December 2026 .NET Framework security update **and** the December 2026 Windows
   cumulative update on every affected server. Look up the KB numbers for your OS in Microsoft's advisory.
2. **Restart the server.** The fix is not active until after a reboot.
3. Hunt for compromise, especially on internet-facing servers that were unpatched after 8 December:
   new or changed `.aspx`/`.ashx`/`.asmx`/`.config`/`.dll` files in web roots, unknown processes
   spawned by `w3wp.exe`, and remote access tools.
4. If you suspect compromise, **rotate ASP.NET machine keys**. Stolen keys stay valid after patching.

## What the script checks

For each enabled server in AD, over WinRM:

| Check | How |
|---|---|
| IIS present and running | `W3SVC` service |
| Classic ASP.NET installed | `Web-Asp-Net45` / `Web-Asp-Net` Windows features |
| App pools and sites using .NET Framework | `managedRuntimeVersion` in `applicationHost.config` |
| Patched or not | File version of `System.Web.dll`, compared with the version that has the fix (see below) |
| Restarted since the update | Exact install time of the latest update from the servicing registry (`Get-HotFix` as fallback), last boot time and pending-reboot registry keys |
| Possible web shells | Script and config files in site folders created or changed since `-ChangedSince` |

The script makes no changes to the servers. Only the name, bindings, physical path and runtime
version are read from `applicationHost.config`; no credentials or other configuration values are
written out.

### How "patched" is decided

A server is patched when `System.Web.dll` for .NET Framework 4.x is at or above the version that
contains the fix:

| .NET Framework | Fixed from `System.Web.dll` version |
|---|---|
| 4.6.2 – 4.7.2 | `4.7.4152.0` |
| 4.8 | `4.8.4813.0` |
| 4.8.1 | `4.8.9366.0` |

These numbers are the fixed versions listed for CVE-2026-142748 in the NIST National Vulnerability
Database (checked 12 December 2026), and they matched what was seen on patched and unpatched
servers when the script was tested. Sources differ for Windows 11 26H2, where one of them reports
`4.8.10011.0`. The result is in the columns `SystemWebFixed` and `SystemWebFixedVersion`.

.NET Framework 3.5 has its own `System.Web.dll` (`2.0.50727.x`), and the script does not assess it.
The fixed version there depends on the Windows version and on which 4.x version is installed
alongside it. NVD lists `2.0.50727.8990`, `.9077` and `.9192`. On Windows Server 2019, for example,
it is `.8990` together with .NET Framework 4.6.2 – 4.7.2 and `.9077` together with 4.8. Compare
the `SystemWeb35Version` column with the NVD entry for your combination.

### Status values

| Status | Meaning |
|---|---|
| `0 No IIS` | IIS is not installed |
| `1 CRITICAL: 2012 or older, no fix available` | Exposed, and the OS has no fix |
| `1 CRITICAL: new web files and not fully patched` | Exposed, recently changed web files were found, and the server is not both patched and restarted. Investigate now. |
| `2 VULNERABLE: System.Web.dll below fixed version` | Exposed and not patched |
| `3 Patched, restart pending or not confirmed` | The fixed file is on disk, but a reboot is pending or the last boot is not after the latest update |
| `4 Patched and restarted` | The fixed file is on disk and the server has been restarted since |
| `5 IIS without classic ASP.NET` | IIS present, but no classic ASP.NET and no .NET Framework app pools in use |
| `6 UNKNOWN: …` | `System.Web.dll` was not found, or the result could not be assessed. Check the server manually. |

A server counts as **exposed** when IIS is installed and at least one of these is true: the classic
ASP.NET feature is installed, a site uses a .NET Framework app pool, or the IIS configuration could
not be read (column `ConfigParsed` is `False`).

## Requirements

- Windows PowerShell 5.1 or PowerShell 7 on the machine running the script.
- The **ActiveDirectory** PowerShell module (RSAT).
- An account with local administrator rights on the target servers.
- WinRM enabled on the targets.

Servers the account cannot reach, such as domain controllers when you run with a lower-tier account,
end up in the no-response file with `ConnectionFailed`. Use `-ExcludeDomainControllers` to leave
them out, and scan them in a separate run with an account that has access.

## Usage

```powershell
# All enabled servers in the domain
.\Test-NemesIIS.ps1 -OutputFolder C:\Temp

# One OU, with fewer concurrent connections
.\Test-NemesIIS.ps1 -SearchBase 'OU=Servers,DC=example,DC=com' -ThrottleLimit 16

# List each server as it finishes
.\Test-NemesIIS.ps1 -OutputFolder C:\Temp -Verbose
```

While the scan runs, a progress bar shows how many servers are done, and names the servers it is
still waiting for when five or fewer remain. A server that hangs does not block the run: when no
server has finished for `-StallTimeoutMinutes`, the remaining servers are abandoned and listed in the
no-response file with the error `ScanTimeout`. Results from all other servers are kept.

| Parameter | Default | Description |
|---|---|---|
| `-OutputFolder` | Current folder | Existing folder for the CSV files |
| `-SearchBase` | Whole domain | OU (distinguished name) to limit the AD search to |
| `-ExcludeDomainControllers` | Off | Skip domain controllers, including read-only ones |
| `-ThrottleLimit` | `32` | Maximum number of concurrent WinRM connections |
| `-StallTimeoutMinutes` | `15` | Give up on the remaining servers when no server has finished for this long |
| `-FileScanTimeoutSeconds` | `120` | Time budget per server for the search for changed web files |
| `-PatchDate` | `2026-12-08` | Updates installed on or after this date are listed and used for the restart check |
| `-ChangedSince` | `2026-12-02` | Web files created or changed on or after this date are reported |

### Output

A summary is shown on screen, and two CSV files are written:

- `NemesIIS-servers-<timestamp>.csv` – one row per server that returned a result, with its status.
  `Target` is the DNS name the script connected to. `ScanWarnings` lists anything that could not be
  read on that server, and `WebFileScanComplete` is `False` when the file search hit its time limit.
- `NemesIIS-no-response-<timestamp>.csv` – servers that returned no result, with the error:
  `ConnectionFailed` (unreachable over WinRM), `ScanTimeout` (abandoned after the stall timeout),
  `NoDNSHostNameInAD`, or the error raised by the scan. Check these servers by other means.

The CSV files contain site names, bindings and file paths. Treat them as sensitive.

### Troubleshooting `ConnectionFailed`

The `ErrorMessage` column in the no-response file holds the full WinRM error. Two Kerberos error
codes are common on web servers, and neither is fixed by retrying or by a longer timeout:

| Error code | Meaning | Typical cause |
|---|---|---|
| `0x80090322` | Wrong target principal | The `HTTP/<server>` service principal name (SPN) is registered on a service account, usually so a web application can use Kerberos authentication. WinRM requests the same SPN and cannot decrypt the ticket. A stale DNS record or a broken domain trust for the machine gives the same code. |
| `0x80090342` | Encryption type not supported | The account that holds the SPN and the domain controllers do not share a Kerberos encryption type, for example an account limited to RC4 in a domain where RC4 is disabled. |

To see which account holds the SPN:

```powershell
setspn -Q HTTP/<server-fqdn>
```

Do not remove an SPN from a service account just to make the scan work. It is normally there on
purpose, and removing it can break sign-in to the web application. Check the server another way
instead. The file version can be read over SMB, which does not use the `HTTP/` SPN:

```powershell
(Get-Item '\\<server-fqdn>\C$\Windows\Microsoft.NET\Framework64\v4.0.30319\System.Web.dll').VersionInfo.FileVersion
```

Compare the result with the table under [How "patched" is decided](#how-patched-is-decided). This
only shows whether the file is patched. For the restart check and the web file search, run the
checks locally on the server.

## Limitations

- **The fixed version numbers are built into the script.** They were checked against the NIST
  National Vulnerability Database, not against a Microsoft file list. If Microsoft publishes other
  numbers, or releases a later fix, the table in the script must be updated.
- **.NET Framework 3.5 is not assessed.** Its `System.Web.dll` version is recorded in
  `SystemWeb35Version`, and the script names the servers that run app pools on .NET 2.0/3.5, but the
  status only reflects .NET Framework 4.x. Verify the 3.5 update separately on those servers, see
  [How "patched" is decided](#how-patched-is-decided).
- **The restart check looks at updates in general, not only the .NET Framework update.** The last
  boot is compared with the exact install time of the latest servicing package installed on or after
  `-PatchDate` (column `LatestUpdateInstalled`). Any later update, also one that needs no restart,
  therefore gives status 3, and so does a pending reboot caused by another update. Status 3 means
  "confirm the restart", not "certainly not restarted". If the servicing registry cannot be read, the
  script falls back to `Get-HotFix`, which only has day precision.
  Servicing stack updates are ignored, and an update stamped up to 30 minutes after the last boot
  counts as completed by that boot, because Windows may record the time when the restart finishes the
  installation. Only the Component Based Servicing and Windows Update reboot flags, and servicing
  packages in a pending state (`ServicingPackage`), count as a pending reboot.
  Pending file renames are listed in `RebootPendingSignals` as `FileRename` but do not affect the
  status, because antivirus and other software set them routinely.
- **Exposure is assessed conservatively.** A default IIS installation has a .NET Framework app pool even
  when ASP.NET is not installed, so some servers are reported as exposed that are not.
- **IIS shared configuration (web farms) is only partly supported.** The script detects it and tries
  to read the shared `applicationHost.config`. A remote session usually cannot reach that share, and
  the server is then treated as exposed with `ConfigParsed` set to `False` and a note in
  `ScanWarnings`. Its sites and web files are not checked. The patch status is not affected.
- **The web-shell check is timestamp-based.** Attackers can change timestamps, and normal deployments
  also show up. Treat hits as leads to investigate, not as proof. Site content on network shares is
  not scanned, and junctions and symbolic links are not followed. A web shell planted before patching
  survives the patch, so patched servers with changed web files are listed in a separate line below
  the action table.
- **The web-shell check has a time budget.** Site folders with very many files (caches, uploads) are
  not searched to the end. Such servers get `WebFileScanComplete = False`, and their file count covers
  only the part that was searched. Raise `-FileScanTimeoutSeconds` to search further.
- **Only the 64-bit `System.Web.dll` is read.** Windows clients, including Windows 11 releases with
  their own fixed version, are outside the scope of the script.
- The script does not check for CVE-2026-105519 or CVE-2026-145705.

## Sources

Primary:

- Microsoft Security Response Center – [CVE-2026-142748 Security Update Guide](https://msrc.microsoft.com/update-guide/vulnerability/CVE-2026-142748)
- NIST National Vulnerability Database – [CVE-2026-142748](https://nvd.nist.gov/vuln/detail/CVE-2026-142748) (CVSS score and fixed versions per product)
- CISA – [Known Exploited Vulnerabilities Catalog](https://www.cisa.gov/known-exploited-vulnerabilities-catalog)
- UK NCSC – [Active exploitation of vulnerability affecting Microsoft .NET Framework ASP.NET](https://www.ncsc.gov.uk/news/active-exploitation-of-vulnerability-affecting-microsoft-net-framework-aspnet)
- Searchlight Cyber (researchers who reported the flaw) – [NemesIIS: Pre-Authentication RCE in Microsoft IIS and ASP.NET Framework](https://www.slcyber.io/research/nemesiis)

Analysis and threat intelligence:

- Palo Alto Networks Unit 42 – [NemesIIS: Critical Unauthenticated Vulnerabilities in Microsoft IIS, ASP.NET Actively Exploited](https://unit42.paloaltonetworks.com/nemesiis-cve-2026-142748/)
- Cisco Talos – [CVE-2026-142748 (NemesIIS) and CVE-2026-145705 (IIS2Bleed)](https://blog.talosintelligence.com/cve-2026-142748-nemesiis-exploitation/)
- Huntress – [Exploitation of NemesIIS Targets IIS Servers Running ASP.NET](https://www.huntress.com/blog/nemesiis-exploitation-iis-aspnet)
- Tenable – [NemesIIS FAQ: Remote Code Execution in Microsoft IIS ASP.NET Framework](https://www.tenable.com/blog/cve-2026-142748-nemesiis-faq-remote-code-execution-in-microsoft-iis-asp-net-framework)
- Qualys – [NemesIIS: Find and Fix Exploited ASP.NET Servers Now](https://blog.qualys.com/vulnerabilities-threat-research/2026/12/09/nemesiis-cve-2026-142748-find-and-fix-exploited-asp-net-servers-now)
- Centre for Cybersecurity Belgium – [Warning: Critical Vulnerabilities in Microsoft IIS, ASP.NET and HTTP.sys](https://ccb.belgium.be/advisories/warning-critical-vulnerabilities-microsoft-iis-aspnet-and-httpsys-patch-immediately)
- nemesiis.org – [Fixed builds, patch checker, detection](https://nemesiis.org/) (first source for the fixed `System.Web.dll` versions, later checked against NVD)
- University of Toronto Information Security – [Security advisory: Critical RCE in Microsoft IIS and ASP.NET (NemesIIS)](https://security.utoronto.ca/advisories/critical-rce-in-microsoft-iis-and-asp-net-nemesiis/)

Details have changed quickly since disclosure. Always check the MSRC advisory for current affected
versions, KB numbers and exploitation status.

## License

Released under the [MIT License](LICENSE).

## Disclaimer

Provided as-is, without warranty. The script is read-only, but test it in your own environment before
relying on its results.
