# Test-NemesIIS

A read-only PowerShell script that inventories Windows servers in Active Directory for exposure to
**NemesIIS (CVE-2026-142748)**, and reports which servers are vulnerable, patched but awaiting a
reboot, or fully patched. It also flags recently changed web files that may indicate a web shell.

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
| `System.Web.dll` version | File version, compared with the highest version seen on the same OS build |
| Updates since the patch date | `Get-HotFix`, installed on or after 2026-12-08 |
| Reboot status | Last boot time and pending-reboot registry keys |
| Possible web shells | Script and config files in site folders created or changed since 2026-12-02 |

Only the name, bindings, physical path and runtime version are read from `applicationHost.config`.
No credentials or other configuration values are written out.

### Status values

| Status | Meaning |
|---|---|
| `0 No IIS` | IIS is not installed |
| `1 CRITICAL: 2012 or older, no fix available` | Exposed, and the OS has no fix |
| `1 CRITICAL: new web files and not fully patched` | Exposed, not fully patched, and recently changed web files were found. Investigate now. |
| `2 VULNERABLE: no update since 2026-12-08` | Exposed and not patched |
| `3 Patched, reboot pending` | Update installed, but the server has not been restarted |
| `4 Patched and rebooted` | Update installed and active |
| `5 IIS without classic ASP.NET` | IIS present, but no classic ASP.NET or .NET Framework app pools |

## Requirements

- Run from a management server with the **ActiveDirectory** PowerShell module (RSAT).
- An account with local admin rights on the target servers (e.g. a Tier 1 admin account).
- WinRM enabled on the targets. Servers that do not respond are written to a separate CSV file. Check
  those servers by other means.

## Usage

```powershell
.\Test-NemesIIS.ps1 -OutputFolder C:\Temp
.\Test-NemesIIS.ps1 -SearchBase 'OU=Servers,DC=example,DC=com' -ThrottleLimit 16
```

The script writes two CSV files:

- `NemesIIS-servers-<timestamp>.csv` – all servers that responded, with their status
- `NemesIIS-no-response-<timestamp>.csv` – servers that did not respond over WinRM, with the error

## Limitations

- **Patch detection is a heuristic.** Any update installed on or after 2026-12-08 counts as "patched".
  Confirm with the `SystemWebVersion` and `SystemWebHighestForBuild` columns and the KB numbers in
  Microsoft's advisory.
- **The web-shell check is timestamp-based.** Attackers can change timestamps, and normal deployments
  also show up. Treat hits as leads to investigate, not as proof.
- The script does not check for CVE-2026-105519 or CVE-2026-145705 separately.

## Sources

Primary:

- Microsoft Security Response Center – [CVE-2026-142748 Security Update Guide](https://msrc.microsoft.com/update-guide/vulnerability/CVE-2026-142748)
- CISA – [Known Exploited Vulnerabilities Catalog](https://www.cisa.gov/known-exploited-vulnerabilities-catalog)
- UK NCSC – [Active exploitation of vulnerability affecting Microsoft .NET Framework ASP.NET](https://ncsc.gov.uk/news/active-exploitation-of-vulnerability-affecting-microsoft-net-framework-aspnet)
- Searchlight Cyber (researchers who reported the flaw) – [NemesIIS: Pre-Authentication RCE in Microsoft IIS and ASP.NET Framework](https://www.slcyber.io/research/nemesiis)

Analysis and threat intelligence:

- Palo Alto Networks Unit 42 – [NemesIIS: Critical Unauthenticated Vulnerabilities in Microsoft IIS, ASP.NET Actively Exploited](https://unit42.paloaltonetworks.com/nemesiis-cve-2026-142748/)
- Cisco Talos – [CVE-2026-142748 (NemesIIS) and CVE-2026-145705 (IIS2Bleed)](https://blog.talosintelligence.com/cve-2026-142748-nemesiis-exploitation/)
- Huntress – [Exploitation of NemesIIS Targets IIS Servers Running ASP.NET](https://www.huntress.com/blog/nemesiis-exploitation-iis-aspnet)
- Tenable – [NemesIIS FAQ: Remote Code Execution in Microsoft IIS ASP.NET Framework](https://www.tenable.com/blog/cve-2026-142748-nemesiis-faq-remote-code-execution-in-microsoft-iis-asp-net-framework)
- Qualys – [NemesIIS: Find and Fix Exploited ASP.NET Servers Now](https://blog.qualys.com/vulnerabilities-threat-research/2026/12/09/nemesiis-cve-2026-142748-find-and-fix-exploited-asp-net-servers-now)
- University of Toronto Information Security – [Security advisory: Critical RCE in Microsoft IIS and ASP.NET (NemesIIS)](https://security.utoronto.ca/advisories/critical-rce-in-microsoft-iis-and-asp-net-nemesiis/)

Details have changed quickly since disclosure. Always check the MSRC advisory for current affected
versions, KB numbers and exploitation status.

## Disclaimer

Provided as-is, without warranty. The script is read-only, but test it in your own environment before
relying on its results.
