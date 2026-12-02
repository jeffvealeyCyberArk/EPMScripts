# Idira EPM SSL Inspection Tester

Scripts to detect SSL/TLS inspection on Idira Endpoint Privilege Manager (EPM) service URLs. This tool helps identify if your organization's proxy or firewall is performing SSL decryption on EPM traffic, which can cause agent communication issues.

**Available Scripts:**
- `Test-EPM-SSLInspection.ps1` — PowerShell script for Windows, macOS, and Linux (supports PowerShell 5.1 and 7.x)
- `Test-EPM-SSLInspection.sh` — Bash script for macOS/Linux

## 📋 Table of Contents

- [Overview](#overview)
- [Why SSL Inspection Matters](#why-ssl-inspection-matters)
- [Prerequisites](#prerequisites)
- [Installation](#installation)
- [Usage](#usage)
  - [Interactive Mode](#interactive-mode)
  - [Command Line Mode](#command-line-mode)
- [Understanding the Results](#understanding-the-results)
- [Supported Regions](#supported-regions)
- [Troubleshooting](#troubleshooting)
- [References](#references)

## Overview

The EPM SSL Inspection Tester checks SSL certificates for Idira EPM service URLs and reports:

- **Certificate Subject** - Who the certificate was issued to
- **Certificate Issuer** - The Certificate Authority (CA) that signed the certificate
- **Expiration Date** - When the certificate expires
- **SSL Inspection Status** - Whether SSL inspection is likely occurring

## Why SSL Inspection Matters

Idira EPM requires secure, unmodified TLS connections between endpoints and the EPM cloud service. According to [Idira's documentation](https://docs.cyberark.com/epm/latest/en/content/installation/network-setup.htm):

> Bypass SSL inspection for destinations used by the new endpoint management service, including the EPM service URLs. Do not terminate or re-sign the TLS session used for endpoint management service communication.

If SSL inspection is occurring, you may experience:

- Agent registration failures
- Policy update issues
- Real-time communication problems
- Certificate validation errors

### Expected Certificate Issuers

| URL Type | Expected Issuer |
|----------|-----------------|
| Tenant URLs (`*.epm.cyberark.com`) | Cloudflare Inc, Google Trust Services |
| S3/Download URLs | Amazon |
| Agent Communication URLs | Amazon |

If you see a different issuer (e.g., your organization's internal CA, Palo Alto Networks, Zscaler, etc.), SSL inspection is likely occurring.

## Prerequisites

### Windows (PowerShell 5.1)
- **Windows PowerShell 5.1** (built into Windows 10/11 and Windows Server 2016+)
- Network access to Idira EPM URLs (port 443)
- No special permissions required, unless PowerShell is running in [Constrained Language Mode](#constrained-language-mode) (see Troubleshooting)

### Cross-Platform (PowerShell 7.x)
- **PowerShell 7.x** ([Download here](https://github.com/PowerShell/PowerShell/releases))
- Available on Windows, macOS, and Linux
- Network access to Idira EPM URLs (port 443)
- No special permissions required, unless PowerShell is running in [Constrained Language Mode](#constrained-language-mode) (see Troubleshooting)

### macOS/Linux (Bash)
- **Bash** shell
- **curl** (pre-installed on most systems)
- Network access to Idira EPM URLs (port 443)
- No special permissions required

## PowerShell Version Differences

The PowerShell script automatically detects your PowerShell version and uses the appropriate method for certificate retrieval:

| PowerShell Version | Certificate Retrieval Method | Platform Support |
|--------------------|------------------------------|------------------|
| **5.1** (Windows PowerShell) | `HttpWebRequest` + `ServicePoint.Certificate` | Windows only |
| **7.x** (PowerShell Core) | `TcpClient` + `SslStream` | Windows, macOS, Linux |

### Why Different Methods?

- **PowerShell 5.1** uses the legacy `HttpWebRequest` class which provides easy access to SSL certificates via `ServicePoint.Certificate`.
- **PowerShell 7.x** runs on .NET Core/5+, where `ServicePoint` behavior changed. The script uses `TcpClient` and `SslStream` with a compiled C# callback to reliably retrieve certificates across all platforms.

Both methods produce identical results — the script handles this automatically. When you run the script, it displays which method is being used:

```
  Running on: PowerShell 7.4 (using TcpClient/SslStream)
```

or

```
  Running on: PowerShell 5.1 (using HttpWebRequest)
```

## Installation

### Windows (PowerShell 5.1 or 7.x)

1. Download the script:
   ```powershell
   # Clone the repository
   git clone https://github.com/jeffvealeyCyberArk/EPMScripts.git
   
   # Or download just the script
   Invoke-WebRequest -Uri "https://raw.githubusercontent.com/jeffvealeyCyberArk/EPMScripts/main/SSL%20Inspection/Test-EPM-SSLInspection.ps1" -OutFile "Test-EPM-SSLInspection.ps1"
   ```

2. Unblock the script (if downloaded from the internet):
   ```powershell
   Unblock-File -Path ".\Test-EPM-SSLInspection.ps1"
   ```

### macOS/Linux (PowerShell 7.x)

1. Install PowerShell 7 if not already installed:
   ```bash
   # macOS (using Homebrew)
   brew install powershell/tap/powershell
   
   # Ubuntu/Debian
   sudo apt-get update && sudo apt-get install -y powershell
   
   # RHEL/CentOS/Fedora
   sudo dnf install powershell
   ```

2. Download the script:
   ```bash
   git clone https://github.com/jeffvealeyCyberArk/EPMScripts.git
   ```

3. Run with PowerShell:
   ```bash
   pwsh "./SSL Inspection/Test-EPM-SSLInspection.ps1"
   ```

### macOS/Linux (Bash Alternative)

1. Download the script:
   ```bash
   # Clone the repository
   git clone https://github.com/jeffvealeyCyberArk/EPMScripts.git
   
   # Or download just the script
   curl -O https://raw.githubusercontent.com/jeffvealeyCyberArk/EPMScripts/main/SSL%20Inspection/Test-EPM-SSLInspection.sh
   ```

2. Make the script executable:
   ```bash
   chmod +x Test-EPM-SSLInspection.sh
   ```

## Usage

### Interactive Mode

Simply run the script without parameters for a guided experience:

**Windows (PowerShell 5.1):**
```powershell
.\Test-EPM-SSLInspection.ps1
```

**Windows/macOS/Linux (PowerShell 7.x):**
```powershell
pwsh -File .\Test-EPM-SSLInspection.ps1
# Or if already in a pwsh session:
.\Test-EPM-SSLInspection.ps1
```

**macOS/Linux (Bash):**
```bash
./Test-EPM-SSLInspection.sh
```

You'll see the main menu:

```
  ╔════════════════════════════════════════════════════════════╗
  ║            Idira EPM SSL Inspection Tester                 ║
  ╠════════════════════════════════════════════════════════════╣
  ║  This tool checks SSL certificates for EPM service URLs    ║
  ║  to detect if SSL inspection/decryption is occurring.      ║
  ╚════════════════════════════════════════════════════════════╝

  How would you like to test?

    [1] Select a region
        Test all URLs for a specific region

    [2] Enter a specific server
        Test a single tenant server (e.g., NA123, EU140)
```

#### Option 1: Select a Region

Choose this option to test all EPM URLs for a specific region. This includes:
- All tenant server URLs for that region
- S3/download URLs
- Agent communication URLs

```
  Select your EPM region:

     [1] AU - Australia (8 URLs)
     [2] BR - Brazil (5 URLs)
     [3] CA - Canada (9 URLs)
     [4] CH - Switzerland (5 URLs)
     [5] AE - UAE (4 URLs)
     [6] EU - Germany/EU (27 URLs)
     [7] IL - Israel (5 URLs)
     [8] IN - India (9 URLs)
     [9] IT - Italy (8 URLs)
    [10] JP - Japan (7 URLs)
    [11] SG - Singapore (8 URLs)
    [12] UK - United Kingdom (10 URLs)
    [13] NA - USA (North America) (78 URLs)
    [14] FED - US Federal (GovCloud) (4 URLs)

  Enter selection (1-14 or region code): _
```

#### Option 2: Enter a Specific Server

If you know your specific EPM tenant server (visible in your EPM console URL), enter it directly:

```
  Enter your specific EPM server:

  Format: <Region><Number>
  Examples: NA123, EU140, AU126, UK149, SVC107, SVC8

  Valid region prefixes:
    NA, EU, AU, BR, CA, CH, IL, IN, IT, JP, SG, UK, SVC

  Enter server name: NA123
```

This will test:
1. Your specific tenant URL (e.g., `https://NA123.epm.cyberark.com`)
2. The regional login URL
3. S3/download URLs for your region
4. Agent communication URLs for your region

### Command Line Mode

For automation or scripting, specify the region directly:

**Windows (PowerShell 5.1):**
```powershell
# Test a specific region
.\Test-EPM-SSLInspection.ps1 -Region NA

# Test EU region
.\Test-EPM-SSLInspection.ps1 -Region EU
```

**Windows/macOS/Linux (PowerShell 7.x):**
```powershell
# Test a specific region
pwsh -File .\Test-EPM-SSLInspection.ps1 -Region NA

# Or from within a pwsh session
.\Test-EPM-SSLInspection.ps1 -Region EU
```

**macOS/Linux (Bash):**

The bash script runs interactively. Simply launch it and select your region or enter a specific server name when prompted:
```bash
./Test-EPM-SSLInspection.sh
```

## Understanding the Results

### Sample Output

```
================================================
  Testing Server: NA123
  Region: USA (NA)
================================================

[Tenant URL - Specific Server]
  Testing: https://NA123.epm.cyberark.com

================================================================
  SSL INSPECTION TEST RESULTS
  Region: Server: NA123 (USA)
================================================================

--------------------------------------------------
URL:            https://NA123.epm.cyberark.com
Type:           Tenant
Subject:        CN=epm.cyberark.com, O="Idira Software Ltd.", L=Petah Tikva, C=IL
Issuer:         CN=Cloudflare Inc ECC CA-3, O="Cloudflare, Inc.", C=US
Expires:        2025-07-15 23:59:59
SSL Inspection: Not Detected
```

### Result Fields

| Field | Description |
|-------|-------------|
| **URL** | The EPM service URL that was tested |
| **Type** | URL category (Tenant, S3/Downloads, Agent) |
| **Subject** | The entity the certificate was issued to |
| **Issuer** | The Certificate Authority that signed the certificate |
| **Expires** | Certificate expiration date |
| **SSL Inspection** | Detection status (see below) |

### SSL Inspection Status

| Status | Meaning | Action |
|--------|---------|--------|
| ✅ **Not Detected** | Certificate issuer matches expected CAs | No action needed |
| ❌ **LIKELY DETECTED** | Certificate issuer is unexpected | Configure SSL bypass |

### Exporting Results

After testing, you'll be prompted to export results to CSV:

```
  Export results to CSV? (Y/N): Y
  Results exported to: EPM_SSL_Inspection_Results_NA123_20260930_173000.csv
```

The CSV includes all test data for documentation or further analysis.

## Supported Regions

| Code | Region | Login URL |
|------|--------|-----------|
| AU | Australia | au.epm.cyberark.com |
| BR | Brazil | br.epm.cyberark.com |
| CA | Canada | ca.epm.cyberark.com |
| CH | Switzerland | ch.epm.cyberark.com |
| AE | UAE | ae.epm.cyberark.com |
| EU | Germany/EU | eu.epm.cyberark.com |
| IL | Israel | il.epm.cyberark.com |
| IN | India | in.epm.cyberark.com |
| IT | Italy | it.epm.cyberark.com |
| JP | Japan | jp.epm.cyberark.com |
| SG | Singapore | sg.epm.cyberark.com |
| UK | United Kingdom | uk.epm.cyberark.com |
| NA | USA | login.epm.cyberark.com |
| FED | US Federal | login.epm.cyberarkgov.cloud |

## Troubleshooting

### SSL Inspection Detected

If SSL inspection is detected, work with your network/security team to:

1. **Add SSL bypass rules** for the following domains:
   - `*.epm.cyberark.com`
   - `agents-*.epm.cyberark.com`
   - `files-*.epm.cyberark.com`
   - `epm-downloads*.s3.*.amazonaws.com`

2. **For US Federal environments**, also bypass:
   - `*.epm.cyberarkgov.cloud`
   - `*.iot.us-gov-west-1.amazonaws.com`

### Connection Errors

If you see connection errors:

1. **Check network connectivity** - Ensure port 443 is open to EPM URLs
2. **Check proxy settings** - The script uses system proxy settings
3. **Check firewall rules** - Verify EPM URLs are allowed

### Constrained Language Mode

If PowerShell is running in **Constrained Language Mode** (enforced by AppLocker or Windows Defender Application Control policies), the PowerShell script cannot run the test and stops with this error:

```
ERROR: PowerShell is running in ConstrainedLanguage mode.  A workaround is to run this script as an elevated script
```

**Why it happens:** The script reads each server's SSL certificate using .NET classes (`HttpWebRequest` on PowerShell 5.1, `TcpClient`/`SslStream` on PowerShell 7.x). Constrained Language Mode blocks these, and PowerShell has no built-in cmdlet that exposes the certificate issuer. Without the check, you may see errors such as:

```
Cannot convert value to type "System.Management.Automation.LanguagePrimitives+InternalPSCustomObject". Only core types are supported in this language mode.
Cannot create type. Only core types are supported in this language mode.
```

**Workaround:** Run the script as an elevated script (PowerShell started with **Run as administrator**). Elevated sessions are often exempt from the policy. If it still reports ConstrainedLanguage mode, run the script from a machine or session that is not under the policy, or ask your security team to allow-list it. The Bash script (`Test-EPM-SSLInspection.sh`) is not affected.

To check the current mode:

```powershell
$ExecutionContext.SessionState.LanguageMode
```

`FullLanguage` means the script can run. `ConstrainedLanguage` means it cannot.

### Script Execution Policy

**Windows (PowerShell 5.1):**

If you receive an execution policy error:

```powershell
# Option 1: Run with bypass for this session
powershell -ExecutionPolicy Bypass -File .\Test-EPM-SSLInspection.ps1

# Option 2: Unblock the specific file
Unblock-File -Path .\Test-EPM-SSLInspection.ps1
```

**Windows/macOS/Linux (PowerShell 7.x):**

PowerShell 7 on non-Windows platforms typically has a more permissive execution policy by default. If needed:

```powershell
# Run with bypass
pwsh -ExecutionPolicy Bypass -File .\Test-EPM-SSLInspection.ps1
```

**macOS/Linux (Bash):**

If you receive a permission denied error:

```bash
# Make the script executable
chmod +x Test-EPM-SSLInspection.sh

# Then run it
./Test-EPM-SSLInspection.sh
```

### PowerShell 7 on macOS/Linux Notes

- The PowerShell script works identically on all platforms when using PowerShell 7.x
- Certificate retrieval uses `TcpClient`/`SslStream` which is fully cross-platform
- All features including CSV export work the same across Windows, macOS, and Linux
- If you encounter SSL/TLS errors on older Linux distributions, ensure your system's CA certificates are up to date:
  ```bash
  # Ubuntu/Debian
  sudo apt-get update && sudo apt-get install ca-certificates
  
  # RHEL/CentOS/Fedora
  sudo dnf update ca-certificates
  ```

## References

- [Idira EPM Network Setup Documentation](https://docs.cyberark.com/epm/latest/en/content/installation/network-setup.htm)
- [Idira EPM Service URLs by Region](https://docs.cyberark.com/epm/latest/en/content/installation/network-setup.htm#ServiceURLsforaspecificregion)
- [Required Root Certificates for EPM](https://docs.cyberark.com/epm/latest/en/content/installation/network-setup.htm#Networkprerequisites)

## License

This script is provided as-is for troubleshooting purposes. Use at your own discretion.

## Contributing

Contributions are welcome! Please submit issues or pull requests for:
- New region support
- Bug fixes
- Documentation improvements
