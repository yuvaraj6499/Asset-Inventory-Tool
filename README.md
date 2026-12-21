[README.md](https://github.com/user-attachments/files/36667996/README.md)
# Windows IT Inventory Tool

The tool provides a localhost-only web interface and a PowerShell inventory engine for read-only, agentless endpoint collection over WinRM. It supports duplicate-free computer lists, application profiles, OS and update details, CPU/RAM, storage, network, services, security and health checks, controlled parallel scanning, live progress, cancellation, diagnostics, and timestamped CSV/JSON/HTML/Excel reports.

## Requirements

- Windows PowerShell 5.1 or later.
- WinRM/PowerShell remoting enabled and approved on target computers.
- Permission to run read-only remote commands on the targets.
- Network name resolution and firewall access from the administration computer.
- No additional software or internet access is required.

## Start the tool

Open Windows PowerShell in this folder and run:

```powershell
.\Start-InventoryTool.ps1
```

The script opens `http://127.0.0.1:8765/`. The service is not exposed to other network systems. To choose another local port:

```powershell
.\Start-InventoryTool.ps1 -Port 8877
```

The script does not install agents, change the execution policy, or reconfigure WinRM. Press `Ctrl+C` to stop it. If policy blocks the script, use the organization's approved signing or script-approval process.

## Application definitions

Edit `config\applications.json` to add applications without changing the PowerShell source. Supported match types are:

- `contains`: case-insensitive partial name match.
- `exact`: case-insensitive full name match.
- `regex`: case-insensitive regular-expression name match. Keep expressions specific and review them carefully.

Publisher filters are optional case-insensitive substring matches.

```json
{
  "id": "example-agent",
  "displayName": "Example Agent",
  "enabled": true,
  "matchType": "contains",
  "names": ["Example Agent"],
  "publishers": ["Example Corporation"]
}
```

## Workflow

1. Start the local tool.
2. Import `Computers.txt` or paste computer names.
3. Select one or more configured applications.
4. Optionally add a one-scan custom application or select all installed applications.
5. Optionally enable **Find similar application names**. When no configured name matches, up to five close application names are highlighted for review.
6. Start the scan and monitor progress.
7. Download timestamped CSV or JSON reports from the Reports page.

The results table provides independent filters for computer, application, status,
and publisher, plus a full-text search. Select any column heading to sort ascending
or descending by that field.

Reports and logs are written beneath `Results\`. Runtime state is written beneath `.runtime\` and is not a report.

## Status values

- `Installed`: one matching registry entry was found.
- `Multiple Matches`: more than one matching entry was found; all matches are reported.
- `Similar Name Found`: no configured name matched, but one or more close installed names were suggested.
- `Not Installed`: the client responded, but no matching entry was found.
- `Access Denied`: authentication or authorization failed.
- `Connection Failed`: DNS, WinRM, network, or timeout failure.
- `Query Failed`: the query itself failed for another reason.

## Report formats

- CSV: normalized rows suitable for further processing.
- JSON: complete structured scan data.
- HTML: self-contained readable report.
- Excel (`.xls`): self-contained SpreadsheetML workbook with a Summary worksheet and a separate worksheet for each category. It requires no PowerShell Excel module and opens in Microsoft Excel.

The Reports page groups all files from one scan into a single row.

## Security notes

- Requests are accepted only by the configured loopback address.
- Cross-origin browser requests are rejected.
- There are no stored or hardcoded administrator credentials.
- The remote query reads uninstall registry entries from target computers.
- No client configuration, application, or execution-policy setting is modified.
- Do not expose the listener through a reverse proxy without adding authentication, authorization, TLS, input limits, auditing, and a managed service account.
