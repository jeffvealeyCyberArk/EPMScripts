# DISCLAIMER:
# This is a sample script provided for educational purposes only.
# Use this script at your own risk. The author assumes no liability for any damages or issues caused by its use.

# This script identifies and removes endpoints running agent versions older than a specified version from CyberArk EPM.
# Endpoints with agent versions below the threshold will be listed for review and optionally deleted.

# Compatibility: PowerShell 5.1 and PowerShell 7+

#==============================================================================
# POWERSHELL VERSION DETECTION AND COMPATIBILITY SETUP
#==============================================================================

$PSVersionMajor = $PSVersionTable.PSVersion.Major
$IsPS7OrLater = $PSVersionMajor -ge 7

# Display PowerShell version info
Write-Host ""
Write-Host "PowerShell Version: $($PSVersionTable.PSVersion)" -ForegroundColor Gray
if ($IsPS7OrLater) {
    Write-Host "Running in PowerShell 7+ mode" -ForegroundColor Gray
} else {
    Write-Host "Running in PowerShell 5.x compatibility mode" -ForegroundColor Gray
    
    # PowerShell 5.x requires explicit TLS 1.2 configuration for modern HTTPS endpoints
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    Write-Host "TLS 1.2 enabled for secure connections" -ForegroundColor Gray
}
Write-Host ""

#==============================================================================
# HELPER FUNCTIONS
#==============================================================================

function Invoke-EPMRestMethod {
    <#
    .SYNOPSIS
        Wrapper for Invoke-RestMethod that handles PowerShell 5/7 compatibility.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Uri,
        
        [Parameter(Mandatory = $true)]
        [ValidateSet('GET', 'POST', 'PUT', 'DELETE', 'PATCH')]
        [string]$Method,
        
        [Parameter(Mandatory = $false)]
        [hashtable]$Headers,
        
        [Parameter(Mandatory = $false)]
        [object]$Body,
        
        [Parameter(Mandatory = $false)]
        [switch]$SkipCertificateCheck
    )
    
    $params = @{
        Uri    = $Uri
        Method = $Method
    }
    
    if ($Headers) {
        $params['Headers'] = $Headers
    }
    
    if ($Body) {
        $params['Body'] = $Body
    }
    
    if ($IsPS7OrLater) {
        if ($SkipCertificateCheck) {
            $params['SkipCertificateCheck'] = $true
        }
        return Invoke-RestMethod @params
    }
    else {
        if ($SkipCertificateCheck) {
            $originalCallback = [System.Net.ServicePointManager]::ServerCertificateValidationCallback
            try {
                [System.Net.ServicePointManager]::ServerCertificateValidationCallback = { $true }
                return Invoke-RestMethod @params
            }
            finally {
                [System.Net.ServicePointManager]::ServerCertificateValidationCallback = $originalCallback
            }
        }
        else {
            return Invoke-RestMethod @params
        }
    }
}

function ConvertFrom-SecureStringToPlainText {
    <#
    .SYNOPSIS
        Converts a SecureString to plain text in a cross-platform compatible way.
    #>
    param(
        [Parameter(Mandatory = $true)]
        [System.Security.SecureString]$SecureString
    )
    
    if ($PSVersionTable.PSVersion.Major -ge 7) {
        return ConvertFrom-SecureString -SecureString $SecureString -AsPlainText
    }
    else {
        $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($SecureString)
        try {
            return [Runtime.InteropServices.Marshal]::PtrToStringAuto($bstr)
        }
        finally {
            [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr)
        }
    }
}

function Get-DefaultExportPath {
    <#
    .SYNOPSIS
        Gets a default export path that works cross-platform.
    #>
    param(
        [Parameter(Mandatory = $true)]
        [string]$FileName
    )
    
    $desktopPath = [Environment]::GetFolderPath("Desktop")
    
    if ([string]::IsNullOrWhiteSpace($desktopPath)) {
        if ($env:HOME) {
            $desktopPath = $env:HOME
        }
        elseif ($env:USERPROFILE) {
            $desktopPath = $env:USERPROFILE
        }
        else {
            $desktopPath = (Get-Location).Path
        }
    }
    
    return Join-Path -Path $desktopPath -ChildPath $FileName
}

function Export-ToCsv {
    <#
    .SYNOPSIS
        Exports data to CSV with cross-platform encoding support.
    #>
    param(
        [Parameter(Mandatory = $true)]
        [object[]]$Data,
        
        [Parameter(Mandatory = $true)]
        [string]$Path
    )
    
    if ($PSVersionTable.PSVersion.Major -ge 7) {
        $Data | Export-Csv -Path $Path -NoTypeInformation -Encoding utf8NoBOM
    }
    else {
        $Data | Export-Csv -Path $Path -NoTypeInformation -Encoding UTF8
    }
}

function Compare-AgentVersion {
    <#
    .SYNOPSIS
        Compares two agent version strings.
    .DESCRIPTION
        Returns -1 if Version1 < Version2, 0 if equal, 1 if Version1 > Version2
    #>
    param(
        [Parameter(Mandatory = $true)]
        [string]$Version1,
        
        [Parameter(Mandatory = $true)]
        [string]$Version2
    )
    
    try {
        # Parse versions - handle formats like "24.1.0.123" or "24.1.0"
        $v1Parts = $Version1.Split('.') | ForEach-Object { [int]$_ }
        $v2Parts = $Version2.Split('.') | ForEach-Object { [int]$_ }
        
        # Pad shorter version with zeros
        $maxLength = [Math]::Max($v1Parts.Count, $v2Parts.Count)
        while ($v1Parts.Count -lt $maxLength) { $v1Parts += 0 }
        while ($v2Parts.Count -lt $maxLength) { $v2Parts += 0 }
        
        # Compare each part
        for ($i = 0; $i -lt $maxLength; $i++) {
            if ($v1Parts[$i] -lt $v2Parts[$i]) { return -1 }
            if ($v1Parts[$i] -gt $v2Parts[$i]) { return 1 }
        }
        
        return 0
    }
    catch {
        # If parsing fails, fall back to string comparison
        return [string]::Compare($Version1, $Version2)
    }
}

#==============================================================================
# INTERACTIVE CONFIGURATION
#==============================================================================

Write-Host "============================================" -ForegroundColor Cyan
Write-Host "  EPM Old Agent Version Cleanup Script" -ForegroundColor Cyan
Write-Host "============================================" -ForegroundColor Cyan
Write-Host ""

# Prompt for Set ID
$setId = Read-Host "Enter your EPM Set ID"
if ([string]::IsNullOrWhiteSpace($setId)) {
    Write-Host "Set ID is required. Exiting." -ForegroundColor Red
    exit 1
}

# Prompt for minimum agent version
Write-Host ""
Write-Host "Enter the minimum agent version to KEEP." -ForegroundColor Yellow
Write-Host "Endpoints with agent versions OLDER than this will be marked for deletion." -ForegroundColor Gray
Write-Host "Example formats: 24.1.0, 23.12.0.456, 25.4.0" -ForegroundColor Gray
$minimumVersion = Read-Host "Minimum version to keep"

# Validate version format
if (-not ($minimumVersion -match '^\d+(\.\d+){1,3}$')) {
    Write-Host "Invalid version format. Please use format like 24.1.0 or 24.1.0.123" -ForegroundColor Red
    exit 1
}

Write-Host ""
Write-Host "Cutoff version: $minimumVersion" -ForegroundColor Cyan
Write-Host "Endpoints with agent version BELOW $minimumVersion will be marked for deletion." -ForegroundColor Gray

# Prompt for authentication method
Write-Host ""
Write-Host "Select Authentication Method:" -ForegroundColor Yellow
Write-Host "  [1] Legacy EPM Authentication (username/password)"
Write-Host "  [2] Modern OAuth2 via CyberArk Identity (ISPSS)"
Write-Host ""
$authChoice = Read-Host "Enter choice (1 or 2)"

#==============================================================================
# AUTHENTICATION
#==============================================================================

$headers = New-Object -TypeName 'System.Collections.Generic.Dictionary[[String],[String]]'
$headers.Add("Content-Type", "application/json")

switch ($authChoice) {
    "1" {
        #----------------------------------------------------------------------
        # Legacy EPM Direct Authentication
        #----------------------------------------------------------------------
        Write-Host ""
        Write-Host "--- Legacy EPM Authentication ---" -ForegroundColor Yellow
        
        # Prompt for EPM dispatcher URL
        Write-Host ""
        Write-Host "Select EPM Cloud Environment:" -ForegroundColor Yellow
        Write-Host "  [1] Commercial (login.epm.cyberark.com)"
        Write-Host "  [2] US Government (login.epm.cyberarkgov.cloud)"
        Write-Host "  [3] Custom URL"
        $envChoice = Read-Host "Enter choice (1, 2, or 3)"
        
        switch ($envChoice) {
            "1" { $epmDispatcherUrl = "https://login.epm.cyberark.com" }
            "2" { $epmDispatcherUrl = "https://login.epm.cyberarkgov.cloud" }
            "3" { $epmDispatcherUrl = Read-Host "Enter custom EPM dispatcher URL (e.g., https://login.epm.cyberark.com)" }
            default {
                Write-Host "Invalid choice. Using commercial cloud." -ForegroundColor Yellow
                $epmDispatcherUrl = "https://login.epm.cyberark.com"
            }
        }
        
        # Prompt for credentials securely
        $epmLoginUserName = Read-Host "Enter EPM username"
        $epmSecurePassword = Read-Host "Enter EPM password" -AsSecureString
        $epmLoginPassword = ConvertFrom-SecureStringToPlainText -SecureString $epmSecurePassword
        
        $epmLoginApplicationID = Read-Host "Enter Application ID (optional, press Enter to skip)"
        if ([string]::IsNullOrWhiteSpace($epmLoginApplicationID)) {
            $epmLoginApplicationID = "PowerShell-EPM-Script"
        }
        
        Write-Host ""
        Write-Host "Authenticating via Legacy EPM authentication..." -ForegroundColor Cyan
        
        # Escape special characters for JSON
        $escapedUserName = $epmLoginUserName -replace '\\', '\\' -replace '"', '\"'
        $escapedPassword = $epmLoginPassword -replace '\\', '\\' -replace '"', '\"'
        $escapedAppId = $epmLoginApplicationID -replace '\\', '\\' -replace '"', '\"'
        
        $body = @"
{
  "Username": "$escapedUserName",
  "Password": "$escapedPassword",
  "ApplicationID": "$escapedAppId"
}
"@
        try {
            $authResponse = Invoke-EPMRestMethod -Uri "$epmDispatcherUrl/EPM/API/Auth/EPM/Logon" -Method 'POST' -Headers $headers -Body $body
            $loginToken = $authResponse.EPMAuthenticationResult
            $serverInstance = $authResponse.ManagerURL
            $headers.Add("Authorization", "basic $loginToken")
            Write-Host "EPM authentication successful!" -ForegroundColor Green
            
            if ($authResponse.IsPasswordExpired) {
                Write-Host "Warning: Your password has expired. Please update it soon." -ForegroundColor Yellow
            }
        }
        catch {
            Write-Host "EPM authentication failed: $($_.Exception.Message)" -ForegroundColor Red
            exit 1
        }
        finally {
            $epmLoginPassword = $null
            [System.GC]::Collect()
        }
    }
    
    "2" {
        #----------------------------------------------------------------------
        # Modern OAuth2 via CyberArk Identity (ISPSS)
        #----------------------------------------------------------------------
        Write-Host ""
        Write-Host "--- OAuth2 via CyberArk Identity (ISPSS) ---" -ForegroundColor Yellow
        Write-Host ""
        Write-Host "Prerequisites:" -ForegroundColor Cyan
        Write-Host "  - A service user created in Identity Administration"
        Write-Host "  - A custom EPM API web app configured in Identity"
        Write-Host "  - The service user bound to the web app"
        Write-Host "  - The service user assigned to an EPM role with API permissions"
        Write-Host ""
        
        # Prompt for Identity settings
        $identitySubdomain = Read-Host "Enter Identity tenant subdomain (e.g., 'abc1234' from abc1234.id.cyberark.cloud)"
        $identityAppAlias = Read-Host "Enter OAuth app alias (configured in Identity Administration)"
        $identityServiceUser = Read-Host "Enter service user (e.g., svc-epm-api@mycompany.cyberark.cloud)"
        $identitySecurePassword = Read-Host "Enter service user password" -AsSecureString
        $identityServicePassword = ConvertFrom-SecureStringToPlainText -SecureString $identitySecurePassword
        
        $epmServerName = Read-Host "Enter EPM server name (subdomain from EPM console URL, e.g., 'mycompany' from mycompany.epm.cyberark.com)"
        
        Write-Host ""
        Write-Host "Authenticating via OAuth2 (client credentials flow)..." -ForegroundColor Cyan
        
        # Build the OAuth token endpoint URL
        $tokenUrl = "https://$identitySubdomain.id.cyberark.cloud/oauth2/token/$identityAppAlias"
        
        # Create Basic auth header for OAuth request
        $credentialPair = "${identityServiceUser}:${identityServicePassword}"
        $encodedCredentials = [System.Convert]::ToBase64String([System.Text.Encoding]::ASCII.GetBytes($credentialPair))
        
        $oauthHeaders = @{
            "Authorization" = "Basic $encodedCredentials"
            "Content-Type" = "application/x-www-form-urlencoded"
        }
        
        $oauthBody = "grant_type=client_credentials"
        
        try {
            $tokenResponse = Invoke-EPMRestMethod -Uri $tokenUrl -Method 'POST' -Headers $oauthHeaders -Body $oauthBody
            $accessToken = $tokenResponse.access_token
            
            $serverInstance = "https://$epmServerName.epm.cyberark.com"
            $headers.Add("Authorization", "Bearer $accessToken")
            
            Write-Host "OAuth2 authentication successful!" -ForegroundColor Green
            Write-Host "Token expires in $($tokenResponse.expires_in) seconds" -ForegroundColor Gray
        }
        catch {
            Write-Host "OAuth2 authentication failed: $($_.Exception.Message)" -ForegroundColor Red
            Write-Host ""
            Write-Host "Troubleshooting tips:" -ForegroundColor Yellow
            Write-Host "  - Verify the Identity subdomain is correct"
            Write-Host "  - Verify the app alias matches the web app configuration"
            Write-Host "  - Verify the service user credentials"
            Write-Host "  - Ensure the service user is bound to the web app in the Tokens tab"
            Write-Host "  - Ensure the service user is assigned to an EPM role"
            exit 1
        }
        finally {
            $identityServicePassword = $null
            $encodedCredentials = $null
            [System.GC]::Collect()
        }
    }
    
    default {
        Write-Host "Invalid choice. Please run the script again and select 1 or 2." -ForegroundColor Red
        exit 1
    }
}

Write-Host ""
Write-Host "Connected to EPM server: $serverInstance" -ForegroundColor Gray
Write-Host ""

#==============================================================================
# API VERSION SELECTION
#==============================================================================

Write-Host "Select API Version:" -ForegroundColor Yellow
Write-Host "  [1] Legacy Computers API (deprecated, for older EPM versions)"
Write-Host "  [2] Modern Endpoints API (recommended for EPM v25.4+)"
Write-Host ""
$apiChoice = Read-Host "Enter choice (1 or 2)"

switch ($apiChoice) {
    "1" {
        #======================================================================
        # LEGACY COMPUTERS API
        #======================================================================
        Write-Host ""
        Write-Host "Using Legacy Computers API..." -ForegroundColor Yellow
        Write-Host "Note: This API is deprecated and will be removed in a future version." -ForegroundColor Gray
        Write-Host ""
        
        # Get Computer list using legacy API
        $pageSize = 2500
        $offset = 0
        $pageNumber = 1
        $computersURI = "$serverInstance/EPM/API/Sets/$setId/Computers?limit=$pageSize"
        $computersList = [System.Collections.Generic.List[object]]::new()
        
        do {
            Write-Host "Getting computers: currently on page $pageNumber"
            $apiResult = $null
            try {
                $apiResult = Invoke-EPMRestMethod -Uri $computersURI -Method 'GET' -Headers $headers
                if ($apiResult.Computers) { $computersList.AddRange([object[]]$apiResult.Computers) }
                if ($apiResult.Computers.Count -eq $pageSize) {
                    $offset += $pageSize
                    $computersURI = "$serverInstance/EPM/API/Sets/$setId/Computers?limit=$pageSize&offset=$offset"
                }
                $pageNumber++
            }
            catch {
                Write-Host "Error retrieving computers: $($_.Exception.Message)" -ForegroundColor Red
                exit 1
            }
        }
        while ($apiResult.Computers.Count -eq $pageSize)
        
        Write-Host "Total computers retrieved: $($computersList.Count)" -ForegroundColor Gray
        Write-Host ""
        
        # Find endpoints with old agent versions
        Write-Host "Analyzing agent versions (looking for versions older than $minimumVersion)..." -ForegroundColor Cyan
        $stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
        
        $result = [System.Collections.Generic.List[object]]::new()
        $processedCount = 0
        $totalCount = $computersList.Count
        $versionCounts = @{}
        
        foreach ($computer in $computersList) {
            $agentVersion = $computer.AgentVersion
            
            # Track version distribution
            if (-not [string]::IsNullOrWhiteSpace($agentVersion)) {
                if (-not $versionCounts.ContainsKey($agentVersion)) {
                    $versionCounts[$agentVersion] = 0
                }
                $versionCounts[$agentVersion]++
                
                # Check if version is older than minimum
                $comparison = Compare-AgentVersion -Version1 $agentVersion -Version2 $minimumVersion
                if ($comparison -lt 0) {
                    $result.Add($computer)
                }
            }
            else {
                # Include endpoints with no version info (treat as very old)
                $result.Add($computer)
                if (-not $versionCounts.ContainsKey("(unknown)")) {
                    $versionCounts["(unknown)"] = 0
                }
                $versionCounts["(unknown)"]++
            }
            
            $processedCount++
            if ($processedCount % 10000 -eq 0) {
                Write-Host "  Processed $processedCount of $totalCount computers..." -ForegroundColor Gray
            }
        }
        
        $stopwatch.Stop()
        Write-Host "  Analysis complete in $([math]::Round($stopwatch.Elapsed.TotalSeconds, 2)) seconds." -ForegroundColor Gray
        Write-Host "  Found $($result.Count) endpoint(s) with agent version older than $minimumVersion." -ForegroundColor Gray
        Write-Host ""
        
        # Display version distribution
        Write-Host "Agent Version Distribution:" -ForegroundColor Cyan
        $sortedVersions = $versionCounts.GetEnumerator() | Sort-Object { 
            if ($_.Key -eq "(unknown)") { "0.0.0.0" } else { $_.Key }
        }
        foreach ($ver in $sortedVersions) {
            $marker = ""
            if ($ver.Key -ne "(unknown)") {
                $comp = Compare-AgentVersion -Version1 $ver.Key -Version2 $minimumVersion
                if ($comp -lt 0) { $marker = " [WILL BE DELETED]" }
            }
            else {
                $marker = " [WILL BE DELETED]"
            }
            $color = if ($marker) { "Yellow" } else { "Gray" }
            Write-Host "  $($ver.Key): $($ver.Value) endpoint(s)$marker" -ForegroundColor $color
        }
        Write-Host ""
        
        # Delete old version endpoints
        if ($result.Count -gt 0) {
            Write-Host "============================================" -ForegroundColor Yellow
            Write-Host "  OLD AGENT VERSIONS FOUND" -ForegroundColor Yellow
            Write-Host "============================================" -ForegroundColor Yellow
            Write-Host ""
            Write-Host "Found $($result.Count) computer(s) with agent version older than ${minimumVersion}:" -ForegroundColor Cyan
            Write-Host ""
            
            $headerLine = "  {0,-30} {1,-40} {2,-15} {3,-25}" -f "COMPUTER NAME", "AGENT ID", "AGENT VERSION", "LAST CONNECTED"
            $separatorLine = "  {0,-30} {1,-40} {2,-15} {3,-25}" -f ("-" * 30), ("-" * 40), ("-" * 15), ("-" * 25)
            Write-Host $headerLine -ForegroundColor White
            Write-Host $separatorLine -ForegroundColor White
            
            $displayLimit = 100
            $displayCount = 0
            foreach ($computer in $result) {
                if ($displayCount -ge $displayLimit) {
                    Write-Host "  ... and $($result.Count - $displayLimit) more old version endpoints (display limited to $displayLimit)" -ForegroundColor Gray
                    break
                }
                $ver = if ([string]::IsNullOrWhiteSpace($computer.AgentVersion)) { "(unknown)" } else { $computer.AgentVersion }
                $lastConn = if ([string]::IsNullOrWhiteSpace($computer.LastConnection)) { "(never)" } else { $computer.LastConnection }
                $dataLine = "  {0,-30} {1,-40} {2,-15} {3,-25}" -f $computer.ComputerName, $computer.AgentId, $ver, $lastConn
                Write-Host $dataLine -ForegroundColor Gray
                $displayCount++
            }
            
            # Prompt for CSV export
            Write-Host ""
            Write-Host "Would you like to export the old version endpoints list to a CSV file?" -ForegroundColor Yellow
            $exportChoice = Read-Host "Export to CSV? (yes/no)"
            
            if ($exportChoice -eq "yes") {
                $defaultPath = Get-DefaultExportPath -FileName "OldAgentVersions_$(Get-Date -Format 'yyyyMMdd_HHmmss').csv"
                Write-Host "Default export path: $defaultPath" -ForegroundColor Gray
                $csvPath = Read-Host "Enter CSV file path (press Enter for default)"
                
                if ([string]::IsNullOrWhiteSpace($csvPath)) {
                    $csvPath = $defaultPath
                }
                
                try {
                    $exportData = $result | Select-Object @{N='ComputerName';E={$_.ComputerName}}, 
                                                          @{N='AgentId';E={$_.AgentId}}, 
                                                          @{N='AgentVersion';E={if ([string]::IsNullOrWhiteSpace($_.AgentVersion)) { "(unknown)" } else { $_.AgentVersion }}},
                                                          @{N='LastConnection';E={$_.LastConnection}},
                                                          @{N='InstallTime';E={$_.InstallTime}},
                                                          @{N='Platform';E={$_.Platform}},
                                                          @{N='OSName';E={$_.OSName}},
                                                          @{N='OSVersion';E={$_.OSVersion}},
                                                          @{N='Status';E={$_.Status}},
                                                          @{N='MinimumVersionThreshold';E={$minimumVersion}},
                                                          @{N='Action';E={'DELETE'}}
                    Export-ToCsv -Data $exportData -Path $csvPath
                    Write-Host "Successfully exported $($result.Count) old version endpoint(s) to: $csvPath" -ForegroundColor Green
                }
                catch {
                    Write-Host "Failed to export CSV: $($_.Exception.Message)" -ForegroundColor Red
                }
            }
            
            Write-Host ""
            Write-Host "============================================" -ForegroundColor Red
            Write-Host "  WARNING" -ForegroundColor Red
            Write-Host "============================================" -ForegroundColor Red
            Write-Host "This action will permanently remove $($result.Count) computer(s) from EPM." -ForegroundColor Red
            Write-Host "These endpoints have agent versions older than $minimumVersion." -ForegroundColor Red
            Write-Host "The EPM agent will NOT be uninstalled from the machines." -ForegroundColor Yellow
            Write-Host ""
            
            $confirmation = Read-Host "Do you want to proceed with deletion? Type 'yes' to confirm"
            
            if ($confirmation -ne "yes") {
                Write-Host ""
                Write-Host "Operation cancelled by user." -ForegroundColor Yellow
                exit 0
            }
            
            Write-Host ""
            Write-Host "Starting deletion process..." -ForegroundColor Cyan
            Write-Host ""
            
            $computersBaseURI = "$serverInstance/EPM/API/Sets/$setId/Computers"
            $totalDeleted = 0
            $totalErrors = 0
            $currentRecord = 0
            
            foreach ($record in $result) {
                $currentRecord++
                $deleteComputerURI = "$computersBaseURI/$($record.AgentId)"
                Write-Host "[$currentRecord/$($result.Count)] Deleting: $($record.ComputerName) (v$($record.AgentVersion))..." -ForegroundColor Cyan
                
                try {
                    $deleteResponse = Invoke-EPMRestMethod -Uri $deleteComputerURI -Method 'DELETE' -Headers $headers
                    $totalDeleted++
                    Write-Host "  [OK] Deleted successfully" -ForegroundColor Green
                }
                catch {
                    $totalErrors++
                    Write-Host "  [ERROR] Failed to delete: $($_.Exception.Message)" -ForegroundColor Red
                }
                
                if ($currentRecord -lt $result.Count) {
                    Start-Sleep -Seconds 6
                }
            }
            
            Write-Host ""
            Write-Host "============================================" -ForegroundColor Cyan
            Write-Host "  DELETION COMPLETE" -ForegroundColor Cyan
            Write-Host "============================================" -ForegroundColor Cyan
            Write-Host ""
            Write-Host "  Total computers deleted: $totalDeleted" -ForegroundColor Green
            if ($totalErrors -gt 0) {
                Write-Host "  Total errors: $totalErrors" -ForegroundColor Yellow
            }
            Write-Host ""
        }
        else {
            Write-Host ""
            Write-Host "============================================" -ForegroundColor Green
            Write-Host "  NO OLD AGENT VERSIONS FOUND" -ForegroundColor Green
            Write-Host "============================================" -ForegroundColor Green
            Write-Host ""
            Write-Host "No computers with agent version older than $minimumVersion found in Set ID: $setId" -ForegroundColor Gray
            Write-Host "Total computers scanned: $($computersList.Count)" -ForegroundColor Gray
            Write-Host ""
        }
    }
    
    "2" {
        #======================================================================
        # MODERN ENDPOINTS API
        #======================================================================
        Write-Host ""
        Write-Host "Using Modern Endpoints API..." -ForegroundColor Green
        Write-Host ""
        
        # Get Endpoint list using new Endpoints API
        $pageSize = 1000
        $offset = 0
        $pageNumber = 1
        $endpointsURI = "$serverInstance/EPM/API/Sets/$setId/Endpoints/search?limit=$pageSize"
        $endpointsList = [System.Collections.Generic.List[object]]::new()
        $searchBody = @{ "filter" = "" } | ConvertTo-Json
        
        do {
            Write-Host "Getting endpoints: currently on page $pageNumber"
            $apiResult = $null
            try {
                $apiResult = Invoke-EPMRestMethod -Uri $endpointsURI -Method 'POST' -Headers $headers -Body $searchBody
                if ($apiResult.Endpoints) {
                    $endpointsList.AddRange([object[]]$apiResult.Endpoints)
                }
                if ($apiResult.Endpoints.Count -eq $pageSize) {
                    $offset += $pageSize
                    $endpointsURI = "$serverInstance/EPM/API/Sets/$setId/Endpoints/search?limit=$pageSize&offset=$offset"
                }
                $pageNumber++
            }
            catch {
                Write-Host "Error retrieving endpoints: $($_.Exception.Message)" -ForegroundColor Red
                exit 1
            }
        }
        while ($apiResult.Endpoints.Count -eq $pageSize)
        
        Write-Host "Total endpoints retrieved: $($endpointsList.Count)" -ForegroundColor Gray
        Write-Host ""
        
        $endpointsDeleteURI = "$serverInstance/EPM/API/Sets/$setId/Endpoints/delete"
        
        # Find endpoints with old agent versions
        Write-Host "Analyzing agent versions (looking for versions older than $minimumVersion)..." -ForegroundColor Cyan
        $stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
        
        $result = [System.Collections.Generic.List[object]]::new()
        $processedCount = 0
        $totalCount = $endpointsList.Count
        $versionCounts = @{}
        
        foreach ($endpoint in $endpointsList) {
            $agentVersion = $endpoint.agentVersion
            
            # Track version distribution
            if (-not [string]::IsNullOrWhiteSpace($agentVersion)) {
                if (-not $versionCounts.ContainsKey($agentVersion)) {
                    $versionCounts[$agentVersion] = 0
                }
                $versionCounts[$agentVersion]++
                
                # Check if version is older than minimum
                $comparison = Compare-AgentVersion -Version1 $agentVersion -Version2 $minimumVersion
                if ($comparison -lt 0) {
                    $result.Add($endpoint)
                }
            }
            else {
                # Include endpoints with no version info (treat as very old)
                $result.Add($endpoint)
                if (-not $versionCounts.ContainsKey("(unknown)")) {
                    $versionCounts["(unknown)"] = 0
                }
                $versionCounts["(unknown)"]++
            }
            
            $processedCount++
            if ($processedCount % 10000 -eq 0) {
                Write-Host "  Processed $processedCount of $totalCount endpoints..." -ForegroundColor Gray
            }
        }
        
        $stopwatch.Stop()
        Write-Host "  Analysis complete in $([math]::Round($stopwatch.Elapsed.TotalSeconds, 2)) seconds." -ForegroundColor Gray
        Write-Host "  Found $($result.Count) endpoint(s) with agent version older than $minimumVersion." -ForegroundColor Gray
        Write-Host ""
        
        # Display version distribution
        Write-Host "Agent Version Distribution:" -ForegroundColor Cyan
        $sortedVersions = $versionCounts.GetEnumerator() | Sort-Object { 
            if ($_.Key -eq "(unknown)") { "0.0.0.0" } else { $_.Key }
        }
        foreach ($ver in $sortedVersions) {
            $marker = ""
            if ($ver.Key -ne "(unknown)") {
                $comp = Compare-AgentVersion -Version1 $ver.Key -Version2 $minimumVersion
                if ($comp -lt 0) { $marker = " [WILL BE DELETED]" }
            }
            else {
                $marker = " [WILL BE DELETED]"
            }
            $color = if ($marker) { "Yellow" } else { "Gray" }
            Write-Host "  $($ver.Key): $($ver.Value) endpoint(s)$marker" -ForegroundColor $color
        }
        Write-Host ""
        
        # Delete old version endpoints
        if ($result.Count -gt 0) {
            Write-Host "============================================" -ForegroundColor Yellow
            Write-Host "  OLD AGENT VERSIONS FOUND" -ForegroundColor Yellow
            Write-Host "============================================" -ForegroundColor Yellow
            Write-Host ""
            Write-Host "Found $($result.Count) endpoint(s) with agent version older than ${minimumVersion}:" -ForegroundColor Cyan
            Write-Host ""
            
            $headerLine = "  {0,-30} {1,-40} {2,-15} {3,-25}" -f "ENDPOINT NAME", "ENDPOINT ID", "AGENT VERSION", "LAST CONNECTED"
            $separatorLine = "  {0,-30} {1,-40} {2,-15} {3,-25}" -f ("-" * 30), ("-" * 40), ("-" * 15), ("-" * 25)
            Write-Host $headerLine -ForegroundColor White
            Write-Host $separatorLine -ForegroundColor White
            
            $displayLimit = 100
            $displayCount = 0
            foreach ($endpoint in $result) {
                if ($displayCount -ge $displayLimit) {
                    Write-Host "  ... and $($result.Count - $displayLimit) more old version endpoints (display limited to $displayLimit)" -ForegroundColor Gray
                    break
                }
                $ver = if ([string]::IsNullOrWhiteSpace($endpoint.agentVersion)) { "(unknown)" } else { $endpoint.agentVersion }
                $lastConn = if ([string]::IsNullOrWhiteSpace($endpoint.lastConnected)) { "(never)" } else { $endpoint.lastConnected }
                $dataLine = "  {0,-30} {1,-40} {2,-15} {3,-25}" -f $endpoint.name, $endpoint.id, $ver, $lastConn
                Write-Host $dataLine -ForegroundColor Gray
                $displayCount++
            }
            
            # Prompt for CSV export
            Write-Host ""
            Write-Host "Would you like to export the old version endpoints list to a CSV file?" -ForegroundColor Yellow
            $exportChoice = Read-Host "Export to CSV? (yes/no)"
            
            if ($exportChoice -eq "yes") {
                $defaultPath = Get-DefaultExportPath -FileName "OldAgentVersions_$(Get-Date -Format 'yyyyMMdd_HHmmss').csv"
                Write-Host "Default export path: $defaultPath" -ForegroundColor Gray
                $csvPath = Read-Host "Enter CSV file path (press Enter for default)"
                
                if ([string]::IsNullOrWhiteSpace($csvPath)) {
                    $csvPath = $defaultPath
                }
                
                try {
                    $exportData = $result | Select-Object @{N='EndpointName';E={$_.name}}, 
                                                          @{N='EndpointId';E={$_.id}}, 
                                                          @{N='AgentVersion';E={if ([string]::IsNullOrWhiteSpace($_.agentVersion)) { "(unknown)" } else { $_.agentVersion }}},
                                                          @{N='LastConnected';E={$_.lastConnected}},
                                                          @{N='InstallTime';E={$_.installTime}},
                                                          @{N='ConnectionStatus';E={$_.connectionStatus}},
                                                          @{N='Platform';E={$_.platform}},
                                                          @{N='OSName';E={$_.osName}},
                                                          @{N='OSVersion';E={$_.osVersion}},
                                                          @{N='PolicyName';E={$_.policyName}},
                                                          @{N='MinimumVersionThreshold';E={$minimumVersion}},
                                                          @{N='Action';E={'DELETE'}}
                    Export-ToCsv -Data $exportData -Path $csvPath
                    Write-Host "Successfully exported $($result.Count) old version endpoint(s) to: $csvPath" -ForegroundColor Green
                }
                catch {
                    Write-Host "Failed to export CSV: $($_.Exception.Message)" -ForegroundColor Red
                }
            }
            
            Write-Host ""
            Write-Host "============================================" -ForegroundColor Red
            Write-Host "  WARNING" -ForegroundColor Red
            Write-Host "============================================" -ForegroundColor Red
            Write-Host "This action will permanently remove $($result.Count) endpoint(s) from EPM." -ForegroundColor Red
            Write-Host "These endpoints have agent versions older than $minimumVersion." -ForegroundColor Red
            Write-Host "The EPM agent will NOT be uninstalled from the machines." -ForegroundColor Yellow
            Write-Host ""
            
            $confirmation = Read-Host "Do you want to proceed with deletion? Type 'yes' to confirm"
            
            if ($confirmation -ne "yes") {
                Write-Host ""
                Write-Host "Operation cancelled by user." -ForegroundColor Yellow
                exit 0
            }
            
            Write-Host ""
            Write-Host "Starting deletion process..." -ForegroundColor Cyan
            Write-Host ""
            
            # Process in batches (max 10 per batch)
            $batchSize = 10
            $batches = [System.Collections.Generic.List[object]]::new()
            for ($i = 0; $i -lt $result.Count; $i += $batchSize) {
                $endIndex = [Math]::Min($i + $batchSize - 1, $result.Count - 1)
                $batch = [System.Collections.Generic.List[object]]::new()
                for ($j = $i; $j -le $endIndex; $j++) {
                    $batch.Add($result[$j])
                }
                $batches.Add($batch)
            }
            
            $totalDeleted = 0
            $totalErrors = 0
            $batchNumber = 1
            foreach ($batch in $batches) {
                # Build filter with OR conditions for each endpoint ID
                $filterConditions = $batch | ForEach-Object { "id EQ `"$($_.id)`"" }
                $filter = $filterConditions -join " OR "
                
                $deleteBody = @{
                    "filter" = $filter
                    "returnIds" = $true
                    "force" = $false
                    "includeAll" = $false
                } | ConvertTo-Json
                
                Write-Host "Processing batch $batchNumber of $($batches.Count) - Deleting $($batch.Count) endpoint(s)..." -ForegroundColor Cyan
                foreach ($endpoint in $batch) {
                    Write-Host "  - $($endpoint.name) (v$($endpoint.agentVersion))" -ForegroundColor Gray
                }
                
                try {
                    $deleteResponse = Invoke-EPMRestMethod -Uri $endpointsDeleteURI -Method 'POST' -Headers $headers -Body $deleteBody
                    
                    if ($deleteResponse.appliedIds) {
                        $totalDeleted += $deleteResponse.appliedIds.Count
                        Write-Host "  [OK] Successfully queued $($deleteResponse.appliedIds.Count) endpoint(s) for deletion" -ForegroundColor Green
                    }
                    
                    if ($deleteResponse.statuses) {
                        $deleteResponse.statuses.PSObject.Properties | ForEach-Object {
                            if ($_.Name -ne "OK" -and $_.Value -gt 0) {
                                $totalErrors += $_.Value
                                Write-Host "  [WARN] $($_.Value) endpoint(s) returned status: $($_.Name)" -ForegroundColor Yellow
                            }
                        }
                    }
                }
                catch {
                    $totalErrors += $batch.Count
                    Write-Host "  [ERROR] Failed to delete batch: $($_.Exception.Message)" -ForegroundColor Red
                }
                
                if ($batchNumber -lt $batches.Count) {
                    Write-Host "  Waiting 6 seconds before next batch (API rate limit)..." -ForegroundColor Gray
                    Start-Sleep -Seconds 6
                }
                $batchNumber++
                Write-Host ""
            }
            
            Write-Host "============================================" -ForegroundColor Cyan
            Write-Host "  DELETION COMPLETE" -ForegroundColor Cyan
            Write-Host "============================================" -ForegroundColor Cyan
            Write-Host ""
            Write-Host "  Total endpoints processed: $totalDeleted" -ForegroundColor Green
            if ($totalErrors -gt 0) {
                Write-Host "  Total errors: $totalErrors" -ForegroundColor Yellow
            }
            Write-Host ""
        }
        else {
            Write-Host ""
            Write-Host "============================================" -ForegroundColor Green
            Write-Host "  NO OLD AGENT VERSIONS FOUND" -ForegroundColor Green
            Write-Host "============================================" -ForegroundColor Green
            Write-Host ""
            Write-Host "No endpoints with agent version older than $minimumVersion found in Set ID: $setId" -ForegroundColor Gray
            Write-Host "Total endpoints scanned: $($endpointsList.Count)" -ForegroundColor Gray
            Write-Host ""
        }
    }
    
    default {
        Write-Host "Invalid choice. Please run the script again and select 1 or 2." -ForegroundColor Red
        exit 1
    }
}
