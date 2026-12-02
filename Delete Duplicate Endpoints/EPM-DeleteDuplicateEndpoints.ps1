# DISCLAIMER:
# This is a sample script provided for educational purposes only.
# Use this script at your own risk. The author assumes no liability for any damages or issues caused by its use.

# This script identifies and removes duplicate agents based on their computer name. It selects agents with older install dates compared to the most recent one within each group and deletes them by executing API calls.

#Requires -Version 5.1

# Script starts here...

#==============================================================================
# HELPER FUNCTIONS (PowerShell 7 Cross-Platform Support)
#==============================================================================

function ConvertFrom-SecureStringToPlainText {
    <#
    .SYNOPSIS
        Converts a SecureString to plain text in a cross-platform compatible way.
    .DESCRIPTION
        Works on both Windows PowerShell 5.1 and PowerShell 7+ (including macOS/Linux).
    #>
    param(
        [Parameter(Mandatory = $true)]
        [System.Security.SecureString]$SecureString
    )
    
    if ($PSVersionTable.PSVersion.Major -ge 7) {
        # PowerShell 7+ has a built-in method
        return ConvertFrom-SecureString -SecureString $SecureString -AsPlainText
    }
    else {
        # Windows PowerShell 5.1 method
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
    .DESCRIPTION
        Returns Desktop path on Windows, or home directory on macOS/Linux if Desktop is unavailable.
    #>
    param(
        [Parameter(Mandatory = $true)]
        [string]$FileName
    )
    
    $desktopPath = [Environment]::GetFolderPath("Desktop")
    
    if ([string]::IsNullOrWhiteSpace($desktopPath)) {
        # Fallback for non-Windows or when Desktop folder doesn't exist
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
    .DESCRIPTION
        Uses appropriate UTF8 encoding for both Windows PowerShell and PowerShell 7+.
    #>
    param(
        [Parameter(Mandatory = $true)]
        [object[]]$Data,
        
        [Parameter(Mandatory = $true)]
        [string]$Path
    )
    
    if ($PSVersionTable.PSVersion.Major -ge 7) {
        # PowerShell 7+ - use utf8NoBOM for better cross-platform compatibility
        $Data | Export-Csv -Path $Path -NoTypeInformation -Encoding utf8NoBOM
    }
    else {
        # Windows PowerShell 5.1
        $Data | Export-Csv -Path $Path -NoTypeInformation -Encoding UTF8
    }
}

#==============================================================================
# INTERACTIVE CONFIGURATION
#==============================================================================

# Display PowerShell version info
Write-Host "============================================" -ForegroundColor Cyan
Write-Host "  EPM Duplicate Endpoint Cleanup Script" -ForegroundColor Cyan
Write-Host "============================================" -ForegroundColor Cyan
Write-Host ""
Write-Host "PowerShell Version: $($PSVersionTable.PSVersion)" -ForegroundColor Gray
Write-Host "Platform: $($PSVersionTable.Platform ?? 'Windows')" -ForegroundColor Gray
Write-Host ""

# Prompt for Set ID
$setId = Read-Host "Enter your EPM Set ID"
if ([string]::IsNullOrWhiteSpace($setId)) {
    Write-Host "Set ID is required. Exiting." -ForegroundColor Red
    exit 1
}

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

$headers = New-Object "System.Collections.Generic.Dictionary[[String],[String]]"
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
        
        # Escape special characters for JSON (handles passwords with quotes, backslashes, etc.)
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
            $authResponse = Invoke-RestMethod "$epmDispatcherUrl/EPM/API/Auth/EPM/Logon" -Method 'POST' -Headers $headers -Body $body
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
            # Clear password from memory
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
        
        # Create Basic auth header for OAuth request (Base64 encoded credentials)
        $credentialPair = "$identityServiceUser`:$identityServicePassword"
        $encodedCredentials = [System.Convert]::ToBase64String([System.Text.Encoding]::ASCII.GetBytes($credentialPair))
        
        $oauthHeaders = @{
            "Authorization" = "Basic $encodedCredentials"
            "Content-Type" = "application/x-www-form-urlencoded"
        }
        
        $oauthBody = "grant_type=client_credentials"
        
        try {
            $tokenResponse = Invoke-RestMethod -Uri $tokenUrl -Method 'POST' -Headers $oauthHeaders -Body $oauthBody
            $accessToken = $tokenResponse.access_token
            
            # Set the EPM server instance URL and Bearer token header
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
            # Clear password from memory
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
        # Legacy API supports up to 2500 per page
        $pageSize = 2500
        $offset = 0
        $pageNumber = 1
        $computersURI = "$serverInstance/EPM/API/Sets/$setId/Computers?limit=$pageSize"
        $computersList = [System.Collections.Generic.List[object]]::new()
        
        do {
            Write-Host "Getting computers: currently on page $pageNumber"
            $apiResult = $null
            try {
                $apiResult = Invoke-RestMethod -Uri $computersURI -Method 'GET' -Headers $headers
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
        
        # OPTIMIZED: Find Duplicate Computers using hashtable for O(1) lookups
        # This is dramatically faster than Group-Object for large datasets
        Write-Host "Analyzing duplicates..." -ForegroundColor Cyan
        $stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
        
        # Build hashtable: key = ComputerName, value = List of computers with that name
        $computersByName = @{}
        $processedCount = 0
        $totalCount = $computersList.Count
        
        foreach ($computer in $computersList) {
            $name = $computer.ComputerName
            if (-not $computersByName.ContainsKey($name)) {
                $computersByName[$name] = [System.Collections.Generic.List[object]]::new()
            }
            $computersByName[$name].Add($computer)
            
            # Progress indicator every 10000 records
            $processedCount++
            if ($processedCount % 10000 -eq 0) {
                Write-Host "  Processed $processedCount of $totalCount computers..." -ForegroundColor Gray
            }
        }
        
        Write-Host "  Grouping complete. Found $($computersByName.Count) unique hostnames." -ForegroundColor Gray
        
        # Find duplicates and determine which to delete (keep newest, delete older)
        $result = [System.Collections.Generic.List[object]]::new()
        $keptEndpoints = [System.Collections.Generic.List[object]]::new()
        $duplicateGroups = 0
        
        foreach ($name in $computersByName.Keys) {
            $group = $computersByName[$name]
            if ($group.Count -gt 1) {
                $duplicateGroups++
                # Sort by InstallTime descending, keep first (newest), delete rest
                $sorted = $group | Sort-Object -Property { [datetime]$_.InstallTime } -Descending
                $keptEndpoints.Add($sorted[0])
                for ($i = 1; $i -lt $sorted.Count; $i++) {
                    $result.Add($sorted[$i])
                }
            }
        }
        
        $stopwatch.Stop()
        Write-Host "  Analysis complete in $([math]::Round($stopwatch.Elapsed.TotalSeconds, 2)) seconds." -ForegroundColor Gray
        Write-Host "  Found $duplicateGroups hostname(s) with duplicates, $($result.Count) total duplicate(s) to remove." -ForegroundColor Gray
        Write-Host ""
        
        # Delete Duplicates using legacy API
        if ($result.Count -gt 0) {
            Write-Host "============================================" -ForegroundColor Yellow
            Write-Host "  DUPLICATE COMPUTERS FOUND" -ForegroundColor Yellow
            Write-Host "============================================" -ForegroundColor Yellow
            Write-Host ""
            Write-Host "Found $($result.Count) duplicate computer(s) that will be DELETED:" -ForegroundColor Cyan
            Write-Host "(Keeping the most recently installed agent for each hostname)" -ForegroundColor Gray
            Write-Host ""
            
            # Display the computers that will be deleted in a formatted table
            $headerLine = "  {0,-30} {1,-40} {2,-25}" -f "COMPUTER NAME", "AGENT ID", "INSTALL TIME"
            $separatorLine = "  {0,-30} {1,-40} {2,-25}" -f ("-" * 30), ("-" * 40), ("-" * 25)
            Write-Host $headerLine -ForegroundColor White
            Write-Host $separatorLine -ForegroundColor White
            
            # Limit display to first 100 if there are many duplicates
            $displayLimit = 100
            $displayCount = 0
            foreach ($computer in $result) {
                if ($displayCount -ge $displayLimit) {
                    Write-Host "  ... and $($result.Count - $displayLimit) more duplicates (display limited to $displayLimit)" -ForegroundColor Gray
                    break
                }
                $dataLine = "  {0,-30} {1,-40} {2,-25}" -f $computer.ComputerName, $computer.AgentId, $computer.InstallTime
                Write-Host $dataLine -ForegroundColor Gray
                $displayCount++
            }
            
            # Show which endpoints will be KEPT (newest for each hostname)
            Write-Host ""
            Write-Host "The following endpoints will be KEPT (newest install per hostname):" -ForegroundColor Green
            Write-Host ""
            
            # Limit display of kept endpoints too
            $displayCount = 0
            foreach ($kept in $keptEndpoints) {
                if ($displayCount -ge $displayLimit) {
                    Write-Host "  ... and $($keptEndpoints.Count - $displayLimit) more (display limited to $displayLimit)" -ForegroundColor Green
                    break
                }
                $keepLine = "  {0,-30} {1,-40} {2,-25}" -f $kept.ComputerName, $kept.AgentId, $kept.InstallTime
                Write-Host $keepLine -ForegroundColor Green
                $displayCount++
            }
            
            # Prompt for CSV export
            Write-Host ""
            Write-Host "Would you like to export the duplicate endpoints list to a CSV file?" -ForegroundColor Yellow
            $exportChoice = Read-Host "Export to CSV? (yes/no)"
            
            if ($exportChoice -eq "yes") {
                $defaultPath = Get-DefaultExportPath -FileName "DuplicateEndpoints_$(Get-Date -Format 'yyyyMMdd_HHmmss').csv"
                Write-Host "Default export path: $defaultPath" -ForegroundColor Gray
                $csvPath = Read-Host "Enter CSV file path (press Enter for default)"
                
                if ([string]::IsNullOrWhiteSpace($csvPath)) {
                    $csvPath = $defaultPath
                }
                
                try {
                    $exportData = $result | Select-Object @{N='ComputerName';E={$_.ComputerName}}, 
                                                          @{N='AgentId';E={$_.AgentId}}, 
                                                          @{N='InstallTime';E={$_.InstallTime}},
                                                          @{N='LastConnection';E={$_.LastConnection}},
                                                          @{N='Platform';E={$_.Platform}},
                                                          @{N='OSName';E={$_.OSName}},
                                                          @{N='OSVersion';E={$_.OSVersion}},
                                                          @{N='AgentVersion';E={$_.AgentVersion}},
                                                          @{N='Status';E={$_.Status}},
                                                          @{N='Action';E={'DELETE'}}
                    Export-ToCsv -Data $exportData -Path $csvPath
                    Write-Host "Successfully exported $($result.Count) duplicate endpoint(s) to: $csvPath" -ForegroundColor Green
                }
                catch {
                    Write-Host "Failed to export CSV: $($_.Exception.Message)" -ForegroundColor Red
                }
            }
            
            Write-Host ""
            Write-Host "============================================" -ForegroundColor Red
            Write-Host "  WARNING" -ForegroundColor Red
            Write-Host "============================================" -ForegroundColor Red
            Write-Host "This action will permanently remove the duplicate computers listed above from EPM." -ForegroundColor Red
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
            
            foreach ($record in $result) {
                $deleteComputerURI = "$computersBaseURI/$($record.AgentId)"
                Write-Host "Deleting: $($record.ComputerName) (AgentId: $($record.AgentId))..." -ForegroundColor Cyan
                
                try {
                    $deleteResponse = Invoke-RestMethod -Uri $deleteComputerURI -Method 'DELETE' -Headers $headers
                    $totalDeleted++
                    Write-Host "  [OK] Deleted successfully" -ForegroundColor Green
                }
                catch {
                    $totalErrors++
                    Write-Host "  [ERROR] Failed to delete: $($_.Exception.Message)" -ForegroundColor Red
                }
                
                # Pause for 6 seconds to stay within API limits (20 calls per 2 mins)
                Start-Sleep -Seconds 6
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
            Write-Host "  NO DUPLICATES FOUND" -ForegroundColor Green
            Write-Host "============================================" -ForegroundColor Green
            Write-Host ""
            Write-Host "No duplicate computers found in Set ID: $setId" -ForegroundColor Gray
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
        # Note: Endpoints API has a max limit of 1000 per request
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
                $apiResult = Invoke-RestMethod -Uri $endpointsURI -Method 'POST' -Headers $headers -Body $searchBody
                if ($apiResult.Endpoints) { $endpointsList.AddRange([object[]]$apiResult.Endpoints) }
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
        
        # OPTIMIZED: Find Duplicate Endpoints using hashtable for O(1) lookups
        # This is dramatically faster than Group-Object for large datasets
        Write-Host "Analyzing duplicates..." -ForegroundColor Cyan
        $stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
        
        # Build hashtable: key = endpoint name, value = List of endpoints with that name
        $endpointsByName = @{}
        $processedCount = 0
        $totalCount = $endpointsList.Count
        
        foreach ($endpoint in $endpointsList) {
            $name = $endpoint.name
            if (-not $endpointsByName.ContainsKey($name)) {
                $endpointsByName[$name] = [System.Collections.Generic.List[object]]::new()
            }
            $endpointsByName[$name].Add($endpoint)
            
            # Progress indicator every 10000 records
            $processedCount++
            if ($processedCount % 10000 -eq 0) {
                Write-Host "  Processed $processedCount of $totalCount endpoints..." -ForegroundColor Gray
            }
        }
        
        Write-Host "  Grouping complete. Found $($endpointsByName.Count) unique hostnames." -ForegroundColor Gray
        
        # Find duplicates and determine which to delete (keep newest, delete older)
        $result = [System.Collections.Generic.List[object]]::new()
        $keptEndpoints = [System.Collections.Generic.List[object]]::new()
        $duplicateGroups = 0
        
        foreach ($name in $endpointsByName.Keys) {
            $group = $endpointsByName[$name]
            if ($group.Count -gt 1) {
                $duplicateGroups++
                # Sort by installTime descending, keep first (newest), delete rest
                $sorted = $group | Sort-Object -Property { [datetime]$_.installTime } -Descending
                $keptEndpoints.Add($sorted[0])
                for ($i = 1; $i -lt $sorted.Count; $i++) {
                    $result.Add($sorted[$i])
                }
            }
        }
        
        $stopwatch.Stop()
        Write-Host "  Analysis complete in $([math]::Round($stopwatch.Elapsed.TotalSeconds, 2)) seconds." -ForegroundColor Gray
        Write-Host "  Found $duplicateGroups hostname(s) with duplicates, $($result.Count) total duplicate(s) to remove." -ForegroundColor Gray
        Write-Host ""
        
        # Delete Duplicate Endpoints using new Endpoints/delete API with batch processing
        if ($result.Count -gt 0) {
            Write-Host "============================================" -ForegroundColor Yellow
            Write-Host "  DUPLICATE ENDPOINTS FOUND" -ForegroundColor Yellow
            Write-Host "============================================" -ForegroundColor Yellow
            Write-Host ""
            Write-Host "Found $($result.Count) duplicate endpoint(s) that will be DELETED:" -ForegroundColor Cyan
            Write-Host "(Keeping the most recently installed agent for each hostname)" -ForegroundColor Gray
            Write-Host ""
            
            # Display the endpoints that will be deleted in a formatted table
            $headerLine = "  {0,-30} {1,-40} {2,-25}" -f "ENDPOINT NAME", "ENDPOINT ID", "INSTALL TIME"
            $separatorLine = "  {0,-30} {1,-40} {2,-25}" -f ("-" * 30), ("-" * 40), ("-" * 25)
            Write-Host $headerLine -ForegroundColor White
            Write-Host $separatorLine -ForegroundColor White
            
            # Limit display to first 100 if there are many duplicates
            $displayLimit = 100
            $displayCount = 0
            foreach ($endpoint in $result) {
                if ($displayCount -ge $displayLimit) {
                    Write-Host "  ... and $($result.Count - $displayLimit) more duplicates (display limited to $displayLimit)" -ForegroundColor Gray
                    break
                }
                $dataLine = "  {0,-30} {1,-40} {2,-25}" -f $endpoint.name, $endpoint.id, $endpoint.installTime
                Write-Host $dataLine -ForegroundColor Gray
                $displayCount++
            }
            
            # Show which endpoints will be KEPT (newest for each hostname)
            Write-Host ""
            Write-Host "The following endpoints will be KEPT (newest install per hostname):" -ForegroundColor Green
            Write-Host ""
            
            # Limit display of kept endpoints too
            $displayCount = 0
            foreach ($kept in $keptEndpoints) {
                if ($displayCount -ge $displayLimit) {
                    Write-Host "  ... and $($keptEndpoints.Count - $displayLimit) more (display limited to $displayLimit)" -ForegroundColor Green
                    break
                }
                $keepLine = "  {0,-30} {1,-40} {2,-25}" -f $kept.name, $kept.id, $kept.installTime
                Write-Host $keepLine -ForegroundColor Green
                $displayCount++
            }
            
            # Prompt for CSV export
            Write-Host ""
            Write-Host "Would you like to export the duplicate endpoints list to a CSV file?" -ForegroundColor Yellow
            $exportChoice = Read-Host "Export to CSV? (yes/no)"
            
            if ($exportChoice -eq "yes") {
                $defaultPath = Get-DefaultExportPath -FileName "DuplicateEndpoints_$(Get-Date -Format 'yyyyMMdd_HHmmss').csv"
                Write-Host "Default export path: $defaultPath" -ForegroundColor Gray
                $csvPath = Read-Host "Enter CSV file path (press Enter for default)"
                
                if ([string]::IsNullOrWhiteSpace($csvPath)) {
                    $csvPath = $defaultPath
                }
                
                try {
                    $exportData = $result | Select-Object @{N='EndpointName';E={$_.name}}, 
                                                          @{N='EndpointId';E={$_.id}}, 
                                                          @{N='InstallTime';E={$_.installTime}},
                                                          @{N='LastConnected';E={$_.lastConnected}},
                                                          @{N='ConnectionStatus';E={$_.connectionStatus}},
                                                          @{N='Platform';E={$_.platform}},
                                                          @{N='OSName';E={$_.osName}},
                                                          @{N='OSVersion';E={$_.osVersion}},
                                                          @{N='AgentVersion';E={$_.agentVersion}},
                                                          @{N='PolicyName';E={$_.policyName}},
                                                          @{N='Action';E={'DELETE'}}
                    Export-ToCsv -Data $exportData -Path $csvPath
                    Write-Host "Successfully exported $($result.Count) duplicate endpoint(s) to: $csvPath" -ForegroundColor Green
                }
                catch {
                    Write-Host "Failed to export CSV: $($_.Exception.Message)" -ForegroundColor Red
                }
            }
            
            Write-Host ""
            Write-Host "============================================" -ForegroundColor Red
            Write-Host "  WARNING" -ForegroundColor Red
            Write-Host "============================================" -ForegroundColor Red
            Write-Host "This action will permanently remove the duplicate endpoints listed above from EPM." -ForegroundColor Red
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
            
            # Process in batches to stay within API limits (max 10 per batch to build reasonable filter strings)
            $batchSize = 10
            $batches = [System.Collections.Generic.List[object]]::new()
            for ($i = 0; $i -lt $result.Count; $i += $batchSize) {
                $batch = $result[$i..[Math]::Min($i + $batchSize - 1, $result.Count - 1)]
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
                    Write-Host "  - $($endpoint.name)" -ForegroundColor Gray
                }
                
                try {
                    $deleteResponse = Invoke-RestMethod -Uri $endpointsDeleteURI -Method 'POST' -Headers $headers -Body $deleteBody
                    
                    # Process response - check appliedIds and statuses
                    if ($deleteResponse.appliedIds) {
                        $totalDeleted += $deleteResponse.appliedIds.Count
                        Write-Host "  [OK] Successfully queued $($deleteResponse.appliedIds.Count) endpoint(s) for deletion" -ForegroundColor Green
                    }
                    
                    # Report any errors from statuses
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
                
                # Pause between batches to respect API rate limits (20 calls per 2 mins)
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
            Write-Host "  NO DUPLICATES FOUND" -ForegroundColor Green
            Write-Host "============================================" -ForegroundColor Green
            Write-Host ""
            Write-Host "No duplicate endpoints found in Set ID: $setId" -ForegroundColor Gray
            Write-Host "Total endpoints scanned: $($endpointsList.Count)" -ForegroundColor Gray
            Write-Host ""
        }
    }
    
    default {
        Write-Host "Invalid choice. Please run the script again and select 1 or 2." -ForegroundColor Red
        exit 1
    }
}

