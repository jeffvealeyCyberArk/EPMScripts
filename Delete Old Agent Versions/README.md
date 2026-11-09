# EPM Delete Old Agent Versions Script

This PowerShell script identifies and removes endpoints running outdated EPM agent versions from your CyberArk Endpoint Privilege Manager (EPM) environment. It provides a safe, interactive workflow with CSV export capabilities and requires explicit confirmation before any deletions.

## Table of Contents

- [Overview](#overview)
- [Prerequisites](#prerequisites)
- [Features](#features)
- [Installation](#installation)
- [Usage](#usage)
  - [Step 1: Run the Script](#step-1-run-the-script)
  - [Step 2: Enter Configuration](#step-2-enter-configuration)
  - [Step 3: Choose Authentication Method](#step-3-choose-authentication-method)
  - [Step 4: Select API Version](#step-4-select-api-version)
  - [Step 5: Review Results](#step-5-review-results)
  - [Step 6: Export to CSV (Optional)](#step-6-export-to-csv-optional)
  - [Step 7: Confirm Deletion](#step-7-confirm-deletion)
- [Authentication Methods](#authentication-methods)
  - [Legacy EPM Authentication](#legacy-epm-authentication)
  - [Modern OAuth2 via CyberArk Identity (ISPSS)](#modern-oauth2-via-cyberark-identity-ispss)
- [API Versions](#api-versions)
- [Version Comparison Logic](#version-comparison-logic)
- [CSV Export Format](#csv-export-format)
- [Rate Limiting](#rate-limiting)
- [Troubleshooting](#troubleshooting)
- [Examples](#examples)
- [Security Considerations](#security-considerations)
- [Disclaimer](#disclaimer)

## Overview

Over time, EPM environments can accumulate endpoints running older agent versions. This script helps you:

1. **Identify** all endpoints with agent versions below a specified threshold
2. **Review** a complete version distribution across your environment
3. **Export** the list of affected endpoints to CSV for review or audit purposes
4. **Delete** outdated endpoint records from EPM (with confirmation)

> **Important:** This script removes endpoint *records* from EPM. It does **not** uninstall the EPM agent from the actual machines.

## Prerequisites

- **PowerShell 5.1** or **PowerShell 7+**
- **EPM Set ID** - Found in the EPM console URL or Set Management
- **API Access** - One of the following:
  - Legacy EPM credentials (username/password)
  - OAuth2 service user configured in CyberArk Identity
- **Permissions** - Your account must have API access and permission to delete endpoints

## Features

| Feature | Description |
|---------|-------------|
| **Dual Authentication** | Supports both Legacy EPM and Modern OAuth2 (ISPSS) authentication |
| **Dual API Support** | Works with Legacy Computers API and Modern Endpoints API |
| **Semantic Versioning** | Properly compares versions like `24.1.0` vs `23.12.0.456` |
| **Version Distribution** | Shows all agent versions in your environment with endpoint counts |
| **CSV Export** | Export affected endpoints before deletion for review/audit |
| **Safe by Default** | Requires explicit "yes" confirmation before any deletion |
| **Progress Reporting** | Real-time feedback during retrieval and deletion |
| **Rate Limit Compliance** | Built-in delays to respect EPM API limits |
| **Cross-Platform** | Works on Windows PowerShell 5.1 and PowerShell 7+ (including macOS/Linux) |

## Installation

1. Download the script file `EPM-DeleteOldAgentVersions.ps1`
2. Place it in a directory of your choice
3. No additional modules or dependencies required

## Usage

### Step 1: Run the Script

**Windows PowerShell:**
```powershell
.\EPM-DeleteOldAgentVersions.ps1
```

**PowerShell 7+ (any platform):**
```powershell
pwsh ./EPM-DeleteOldAgentVersions.ps1
```

### Step 2: Enter Configuration

When prompted, enter:

1. **EPM Set ID** - Your EPM Set identifier
2. **Minimum Version to Keep** - Endpoints with versions *below* this will be marked for deletion

```
============================================
  EPM Old Agent Version Cleanup Script
============================================

Enter your EPM Set ID: 1234567890

Enter the minimum agent version to KEEP.
Endpoints with agent versions OLDER than this will be marked for deletion.
Example formats: 24.1.0, 23.12.0.456, 25.4.0
Minimum version to keep: 24.1.0
```

### Step 3: Choose Authentication Method

Select your authentication method:

```
Select Authentication Method:
  [1] Legacy EPM Authentication (username/password)
  [2] Modern OAuth2 via CyberArk Identity (ISPSS)

Enter choice (1 or 2): 
```

See [Authentication Methods](#authentication-methods) for detailed setup instructions.

### Step 4: Select API Version

Choose the appropriate API for your EPM version:

```
Select API Version:
  [1] Legacy Computers API (deprecated, for older EPM versions)
  [2] Modern Endpoints API (recommended for EPM v25.4+)

Enter choice (1 or 2):
```

### Step 5: Review Results

The script will:
1. Retrieve all endpoints from your EPM Set
2. Analyze agent versions
3. Display a version distribution summary
4. List endpoints that will be deleted

```
Agent Version Distribution:
  23.6.0.789: 45 endpoint(s) [WILL BE DELETED]
  23.12.0.456: 120 endpoint(s) [WILL BE DELETED]
  24.1.0.123: 350 endpoint(s)
  24.6.0.789: 485 endpoint(s)
  25.1.0.234: 200 endpoint(s)

============================================
  OLD AGENT VERSIONS FOUND
============================================

Found 165 endpoint(s) with agent version older than 24.1.0:

  ENDPOINT NAME                  ENDPOINT ID                              AGENT VERSION   LAST CONNECTED
  ------------------------------ ---------------------------------------- --------------- -------------------------
  WORKSTATION-001                abc123-def456-ghi789                     23.6.0.789      2024-01-15 10:30:00
  WORKSTATION-002                xyz789-uvw456-rst123                     23.12.0.456     2024-02-20 14:45:00
  ...
```

### Step 6: Export to CSV (Optional)

Before deletion, you can export the list to CSV:

```
Would you like to export the old version endpoints list to a CSV file?
Export to CSV? (yes/no): yes

Default export path: C:\Users\YourName\Desktop\OldAgentVersions_20241115_143022.csv
Enter CSV file path (press Enter for default):

Successfully exported 165 old version endpoint(s) to: C:\Users\YourName\Desktop\OldAgentVersions_20241115_143022.csv
```

### Step 7: Confirm Deletion

The script requires explicit confirmation:

```
============================================
  WARNING
============================================
This action will permanently remove 165 endpoint(s) from EPM.
These endpoints have agent versions older than 24.1.0.
The EPM agent will NOT be uninstalled from the machines.

Do you want to proceed with deletion? Type 'yes' to confirm: 
```

Type `yes` to proceed or anything else to cancel.

## Authentication Methods

### Legacy EPM Authentication

Use this method if you have direct EPM credentials.

**Required Information:**
- EPM Username
- EPM Password
- Application ID (optional, defaults to "PowerShell-EPM-Script")

**Environment Options:**
- Commercial: `login.epm.cyberark.com`
- US Government: `login.epm.cyberarkgov.cloud`
- Custom URL (for on-premises or other deployments)

### Modern OAuth2 via CyberArk Identity (ISPSS)

Use this method for modern CyberArk Identity Security Platform deployments.

**Prerequisites:**
1. Create a **service user** in Identity Administration
2. Create a **custom OAuth2 web app** for EPM API access
3. Bind the service user to the web app (in the Tokens tab)
4. Assign the service user to an EPM role with API permissions

**Required Information:**
- Identity tenant subdomain (e.g., `abc1234` from `abc1234.id.cyberark.cloud`)
- OAuth app alias (configured in Identity Administration)
- Service user (e.g., `svc-epm-api@mycompany.cyberark.cloud`)
- Service user password
- EPM server name (subdomain from EPM console URL)

## API Versions

| API | Recommended For | Page Size | Notes |
|-----|-----------------|-----------|-------|
| **Legacy Computers API** | EPM versions before v25.4 | 2500 | Deprecated, will be removed in future |
| **Modern Endpoints API** | EPM v25.4 and later | 1000 | Recommended, supports batch deletion |

## Version Comparison Logic

The script uses semantic version comparison:

- Versions are split by `.` and compared numerically
- Shorter versions are padded with zeros (e.g., `24.1` becomes `24.1.0.0`)
- Examples:
  - `23.12.0` < `24.1.0` ✓
  - `24.1.0.100` < `24.1.0.200` ✓
  - `24.1.0` = `24.1.0.0` ✓

Endpoints with **unknown/empty** agent versions are treated as very old and will be included in the deletion list.

## CSV Export Format

The exported CSV includes the following columns:

| Column | Description |
|--------|-------------|
| EndpointName / ComputerName | The hostname of the endpoint |
| EndpointId / AgentId | Unique identifier in EPM |
| AgentVersion | Current agent version (or "(unknown)") |
| LastConnected / LastConnection | Last communication with EPM |
| InstallTime | When the agent was installed |
| ConnectionStatus | Current connection status (Modern API only) |
| Platform | Operating system platform |
| OSName | Operating system name |
| OSVersion | Operating system version |
| PolicyName | Assigned policy (Modern API only) |
| MinimumVersionThreshold | The version threshold you specified |
| Action | Always "DELETE" for exported records |

## Rate Limiting

The EPM API has rate limits (approximately 20 calls per 2 minutes). The script includes:

- **6-second delays** between deletion operations
- **Batch processing** for the Modern API (10 endpoints per batch)
- **Progress reporting** so you can monitor long-running operations

## Troubleshooting

### Authentication Failures

**Legacy Authentication:**
- Verify username and password are correct
- Check that your account has API access enabled
- Ensure the EPM dispatcher URL is correct

**OAuth2 Authentication:**
- Verify the Identity subdomain is correct
- Confirm the app alias matches the web app configuration
- Ensure the service user is bound to the web app in the Tokens tab
- Verify the service user is assigned to an EPM role with appropriate permissions

### No Endpoints Retrieved

- Verify the Set ID is correct
- Ensure your account has permission to view endpoints in the specified Set
- Check network connectivity to the EPM server

### Version Format Errors

- Use formats like `24.1.0` or `24.1.0.123`
- Do not include prefixes like "v" (use `24.1.0`, not `v24.1.0`)

### TLS/SSL Errors (PowerShell 5.1)

The script automatically enables TLS 1.2 for PowerShell 5.1. If you still encounter issues:
- Ensure your system supports TLS 1.2
- Check for proxy or firewall interference

## Examples

### Example 1: Delete All Agents Older Than Version 24.1.0

```
Enter your EPM Set ID: 9876543210
Minimum version to keep: 24.1.0
Enter choice (1 or 2): 2  [OAuth2]
Enter choice (1 or 2): 2  [Modern API]
Export to CSV? (yes/no): yes
Do you want to proceed with deletion? Type 'yes' to confirm: yes
```

### Example 2: Audit Only (No Deletion)

Run the script, export to CSV, then cancel at the confirmation prompt:

```
Export to CSV? (yes/no): yes
Do you want to proceed with deletion? Type 'yes' to confirm: no

Operation cancelled by user.
```

### Example 3: Check Version Distribution Without Deletion

Run the script and review the version distribution output, then cancel:

```
Agent Version Distribution:
  22.1.0.123: 10 endpoint(s) [WILL BE DELETED]
  23.6.0.456: 25 endpoint(s) [WILL BE DELETED]
  24.1.0.789: 150 endpoint(s)
  24.6.0.012: 300 endpoint(s)
  25.1.0.345: 515 endpoint(s)

Do you want to proceed with deletion? Type 'yes' to confirm: no
```

## Security Considerations

1. **Credentials are not stored** - All credentials are cleared from memory after authentication
2. **Secure password entry** - Passwords are entered as SecureString and converted only when needed
3. **Confirmation required** - Deletion requires explicit "yes" confirmation
4. **Audit trail** - Export to CSV before deletion for record-keeping
5. **No agent uninstall** - This script only removes EPM records; agents remain installed on endpoints

## Disclaimer

> **This is a sample script provided for educational purposes only.**
> 
> Use this script at your own risk. The author assumes no liability for any damages or issues caused by its use. Always test in a non-production environment first and ensure you have proper backups and approval before running in production.

---

## Related Scripts

- [EPM-DeleteStaleEndpoints.ps1](../Delete%20Stale%20Endpoints/) - Delete endpoints that haven't connected in X days
- [EPM-DeleteDuplicateEndpoints.ps1](../Delete%20Duplicate%20Endpoints/) - Delete duplicate endpoint records

## Support

For issues or questions:
1. Check the [Troubleshooting](#troubleshooting) section
2. Review CyberArk EPM API documentation
3. Open an issue in this repository
