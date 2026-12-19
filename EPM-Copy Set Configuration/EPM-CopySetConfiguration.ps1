#Requires -Version 5.1
# DISCLAIMER:
# This is a sample script provided for educational purposes only.
# Use this script at your own risk. The author assumes no liability for any damages or issues caused by its use.

# This script exports application policies and the general agent configuration from a source EPM set
# and copies them into a destination EPM set. It authenticates with OAuth2 via CyberArk Identity (ISPSS).
#
# Compatible with Windows PowerShell 5.1 and PowerShell 7.x (Windows, macOS, Linux).
#
# Reference docs:
#   Copy agent configuration to other sets: https://docs.cyberark.com/epm/latest/en/content/webservices/copyconfigtootherset.htm
#   Policy APIs:                            https://docs.cyberark.com/epm/latest/en/content/webservices/policyapis.htm
#
# API calls used:
#   GET  /Sets                                               - list sets (for the picker)
#   POST /Sets/{setId}/Policies/Server/Search                - Get policies
#   GET  /Sets/{setId}/Policies/Server/{policyId}            - Get policy details
#   POST /Sets/{setId}/Policies/Server                       - Create policy
#   POST /Sets/{setId}/Policies/AgentConfiguration/Search    - Get agent configurations
#   GET  /Sets/{setId}/Policies/AgentConfiguration/{id}      - Get agent configuration details
#   PUT  /Sets/{setId}/Policies/AgentConfiguration/{id}      - Update agent configuration
#   POST /Sets/{setId}/Policies/ApplicationGroups/Search     - Get application groups
#   GET  /Sets/{setId}/Policies/ApplicationGroups/{id}       - Get application group details
#   POST /Sets/{setId}/Policies/ApplicationGroups            - Create application group
#
# How set-specific references are handled when copying policies:
#   - Inline application definitions: their Ids are cleared (the API requires an empty Id on create).
#   - Application groups referenced by a policy (as an application or as a parent-process pattern):
#     matched by name in the destination set; missing custom groups are created there first.
#     All source group IDs in the policy are then rewritten to the destination IDs.
#   - End-user dialogs (UIOnStart, UIOnBlock, ...): if the destination set rejects a dialog, that
#     field is reset to the default dialog of the same type and the create is retried.
#   - Policies that target specific computers / computer groups: skipped unless you opt in; then
#     created INACTIVE, applied to all computers, so you can re-target them before activating.
#
# What it does NOT copy:
#   - Computer-specific (custom) agent configurations. Their PolicyId is the source agent's ID.
#   - Built-in/default policy types that the Create policy API does not support (types 1, 2, 3, 7, 8).
#   - Custom end-user dialogs themselves (no API for them); default dialogs are used instead.


# Script starts here...

#==============================================================================
# GLOBAL SETTINGS
#==============================================================================

$ErrorActionPreference = 'Stop'

# Windows PowerShell 5.1 defaults to older TLS versions on some systems
if ($PSVersionTable.PSVersion.Major -lt 6) {
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
}

$script:EmptyGuid          = '00000000-0000-0000-0000-000000000000'
$script:UnsupportedTypes   = @(1, 2, 3, 7, 8)   # Default policies not supported by Create policy API
$script:ReadDelaySeconds   = 1                  # Pause between read calls
$script:WriteDelaySeconds  = 6                  # Pause between write calls (20 calls / 2 min)
$script:MaxRetries         = 4
$script:LastCallTime       = [datetime]::MinValue
$script:AccessToken        = $null
$script:TokenExpiry        = [datetime]::MinValue
$script:ApiBase            = $null

# -NoTypeInformation is needed on 5.1 and obsolete (warns) on 7.x
$CsvArgs = @{ Encoding = 'UTF8' }
if ($PSVersionTable.PSVersion.Major -lt 6) { $CsvArgs.NoTypeInformation = $true }

#==============================================================================
# HELPER FUNCTIONS
#==============================================================================

function Write-Banner {
    param([string]$Text, [string]$Color = 'Cyan')
    Write-Host "============================================" -ForegroundColor $Color
    Write-Host "  $Text" -ForegroundColor $Color
    Write-Host "============================================" -ForegroundColor $Color
}

function Read-YesNo {
    param([string]$Prompt, [bool]$Default = $false)
    $suffix = if ($Default) { '(Y/n)' } else { '(y/N)' }
    $answer = Read-Host "$Prompt $suffix"
    if ([string]::IsNullOrWhiteSpace($answer)) { return $Default }
    return ($answer.Trim().ToLower() -in @('y', 'yes'))
}

function Set-JsonProperty {
    # Adds or overwrites a property on a PSCustomObject parsed from JSON
    param($Object, [string]$Name, $Value)
    if ($Object.PSObject.Properties.Name -contains $Name) {
        $Object.$Name = $Value
    }
    else {
        $Object | Add-Member -NotePropertyName $Name -NotePropertyValue $Value -Force
    }
}

function Get-ItemCount {
    # Safe count that works on $null, scalars and arrays in both PS 5.1 and 7
    param($Value)
    if ($null -eq $Value) { return 0 }
    return @($Value).Count
}

function Get-HttpStatusCode {
    param($ErrorRecord)
    $response = $ErrorRecord.Exception.Response
    if ($null -ne $response) {
        try { return [int]$response.StatusCode } catch { }
    }
    return 0
}

function Get-ApiErrorDetail {
    param($ErrorRecord)
    if ($ErrorRecord.ErrorDetails -and $ErrorRecord.ErrorDetails.Message) {
        return $ErrorRecord.ErrorDetails.Message
    }
    # Windows PowerShell 5.1 fallback: read the response stream
    $response = $ErrorRecord.Exception.Response
    if ($null -ne $response -and ($response | Get-Member -Name GetResponseStream -ErrorAction SilentlyContinue)) {
        try {
            $reader = New-Object System.IO.StreamReader($response.GetResponseStream())
            $text = $reader.ReadToEnd()
            if ($text) { return $text }
        }
        catch { }
    }
    return $ErrorRecord.Exception.Message
}

function ConvertTo-PlainText {
    param([System.Security.SecureString]$Secure)
    # NetworkCredential works on Windows, macOS and Linux (PtrToStringAuto does not on non-Windows PS 7)
    return (New-Object System.Net.NetworkCredential('', $Secure)).Password
}

#==============================================================================
# AUTHENTICATION (OAuth2 via CyberArk Identity / ISPSS)
#==============================================================================

function Get-IspssToken {
    $tokenUrl = "https://$($script:IdentityHost)/oauth2/token/$($script:IdentityAppAlias)"

    $plainPassword = ConvertTo-PlainText -Secure $script:IdentityCredential.Password
    $credentialPair = "$($script:IdentityCredential.UserName):$plainPassword"
    $encodedCredentials = [System.Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($credentialPair))
    $plainPassword = $null
    $credentialPair = $null

    $oauthHeaders = @{ "Authorization" = "Basic $encodedCredentials" }

    try {
        $tokenResponse = Invoke-RestMethod -Uri $tokenUrl -Method 'POST' -Headers $oauthHeaders `
            -ContentType 'application/x-www-form-urlencoded' -Body 'grant_type=client_credentials'
    }
    finally {
        $encodedCredentials = $null
        $oauthHeaders = $null
    }

    if ([string]::IsNullOrWhiteSpace($tokenResponse.access_token)) {
        throw "Identity returned no access_token."
    }

    $script:AccessToken = $tokenResponse.access_token
    $expiresIn = 3600
    if ($tokenResponse.expires_in) { $expiresIn = [int]$tokenResponse.expires_in }
    $script:TokenExpiry = (Get-Date).AddSeconds($expiresIn)
    return $expiresIn
}

function Update-TokenIfNeeded {
    param([switch]$Force)
    if ($Force -or (Get-Date) -ge $script:TokenExpiry.AddSeconds(-120)) {
        Write-Host "  Refreshing OAuth2 token..." -ForegroundColor DarkGray
        [void](Get-IspssToken)
    }
}

#==============================================================================
# EPM API WRAPPER (throttling, token refresh, retry on 429 / 5xx)
#==============================================================================

function Wait-Throttle {
    param([double]$Seconds)
    $elapsed = ((Get-Date) - $script:LastCallTime).TotalSeconds
    if ($elapsed -lt $Seconds) {
        Start-Sleep -Milliseconds ([int](($Seconds - $elapsed) * 1000))
    }
}

function Invoke-EpmApi {
    param(
        [Parameter(Mandatory)][ValidateSet('GET', 'POST', 'PUT', 'DELETE')][string]$Method,
        [Parameter(Mandatory)][string]$Path,
        $Body = $null
    )

    $uri = "$($script:ApiBase)$Path"
    $isWrite = $Method -ne 'GET' -and -not ($Path -match '/Search(\?|$)')
    $delay = if ($isWrite) { $script:WriteDelaySeconds } else { $script:ReadDelaySeconds }

    $jsonBytes = $null
    if ($null -ne $Body) {
        $json = if ($Body -is [string]) { $Body } else { ConvertTo-Json -InputObject $Body -Depth 100 -Compress }
        # Send UTF-8 bytes so non-ASCII policy names survive on Windows PowerShell 5.1
        $jsonBytes = [System.Text.Encoding]::UTF8.GetBytes($json)
    }

    $attempt = 0
    $refreshedAfter401 = $false
    while ($true) {
        $attempt++
        Wait-Throttle -Seconds $delay
        Update-TokenIfNeeded

        $params = @{
            Uri         = $uri
            Method      = $Method
            Headers     = @{ "Authorization" = "Bearer $($script:AccessToken)" }
            ContentType = 'application/json; charset=utf-8'
        }
        if ($null -ne $jsonBytes) { $params.Body = $jsonBytes }

        try {
            $result = Invoke-RestMethod @params
            $script:LastCallTime = Get-Date
            return $result
        }
        catch {
            $script:LastCallTime = Get-Date
            $status = Get-HttpStatusCode -ErrorRecord $_
            $detail = Get-ApiErrorDetail -ErrorRecord $_

            if ($status -eq 401 -and -not $refreshedAfter401) {
                $refreshedAfter401 = $true
                Update-TokenIfNeeded -Force
                continue
            }
            if (($status -eq 429 -or $status -ge 500) -and $attempt -le $script:MaxRetries) {
                $wait = [Math]::Min(120, 15 * $attempt)
                Write-Host "  HTTP $status - waiting $wait seconds before retry $attempt of $($script:MaxRetries)..." -ForegroundColor Yellow
                Start-Sleep -Seconds $wait
                continue
            }
            throw ("HTTP {0}: {1}" -f $status, $detail)
        }
    }
}

function Get-AllPolicySummaries {
    param([string]$SetId)
    $pageSize = 500
    $offset = 0
    $all = New-Object System.Collections.ArrayList
    do {
        $page = Invoke-EpmApi -Method POST -Path "/Sets/$SetId/Policies/Server/Search?limit=$pageSize&offset=$offset" -Body @{}
        $items = @()
        if ($null -ne $page.Policies) { $items = @($page.Policies) }
        if ($items.Count -gt 0) { [void]$all.AddRange($items) }
        $offset += $items.Count
        $total = if ($page.FilteredCount) { [int]$page.FilteredCount } elseif ($page.TotalCount) { [int]$page.TotalCount } else { 0 }
    } while ($items.Count -eq $pageSize -and ($total -eq 0 -or $offset -lt $total))
    return , $all
}

function Get-AllAgentConfigSummaries {
    param([string]$SetId)
    $page = Invoke-EpmApi -Method POST -Path "/Sets/$SetId/Policies/AgentConfiguration/Search?limit=1000&offset=0" -Body @{}
    if ($null -eq $page.Policies) { return , @() }
    return , @($page.Policies)
}

function Get-PolicyObjectFromDetails {
    # Details responses wrap the policy in a "Policy" element; handle both wrapped and unwrapped forms
    param($Details)
    if ($null -ne $Details -and $Details.PSObject.Properties.Name -contains 'Policy' -and $null -ne $Details.Policy) {
        return $Details.Policy
    }
    return $Details
}

function Get-AllAppGroupSummaries {
    param([string]$SetId)
    $pageSize = 500
    $offset = 0
    $all = New-Object System.Collections.ArrayList
    do {
        $page = Invoke-EpmApi -Method POST -Path "/Sets/$SetId/Policies/ApplicationGroups/Search?limit=$pageSize&offset=$offset" -Body @{}
        $items = @()
        if ($null -ne $page.Policies) { $items = @($page.Policies) }
        if ($items.Count -gt 0) { [void]$all.AddRange($items) }
        $offset += $items.Count
    } while ($items.Count -eq $pageSize)
    return , $all
}

function Add-GuidStrings {
    # Collects every string value in a JSON object tree into a HashSet
    param($Node, $Collector)
    if ($null -eq $Node) { return }
    if ($Node -is [string]) { [void]$Collector.Add($Node); return }
    if ($Node -is [System.Management.Automation.PSCustomObject]) {
        foreach ($prop in @($Node.PSObject.Properties)) { Add-GuidStrings -Node $prop.Value -Collector $Collector }
        return
    }
    if ($Node -is [System.Collections.IList]) {
        foreach ($item in $Node) { Add-GuidStrings -Node $item -Collector $Collector }
    }
}

function Update-GuidReferences {
    # Replaces, in place, every string value that is a key of $Map with the mapped value
    param($Node, [hashtable]$Map)
    if ($null -eq $Node) { return }
    if ($Node -is [System.Management.Automation.PSCustomObject]) {
        foreach ($prop in @($Node.PSObject.Properties)) {
            $value = $prop.Value
            if ($value -is [string]) {
                if ($Map.ContainsKey($value)) { $prop.Value = $Map[$value] }
            }
            elseif ($null -ne $value) { Update-GuidReferences -Node $value -Map $Map }
        }
        return
    }
    if ($Node -is [System.Collections.IList]) {
        for ($i = 0; $i -lt $Node.Count; $i++) {
            $value = $Node[$i]
            if ($value -is [string]) {
                if ($Map.ContainsKey($value)) { $Node[$i] = $Map[$value] }
            }
            elseif ($null -ne $value) { Update-GuidReferences -Node $value -Map $Map }
        }
    }
}

function Clear-ApplicationIds {
    # Inline application definitions must be created with an empty Id.
    # Entries whose Id is a known destination application group are references and are kept.
    param($Body, $KeepIds)
    if ($null -eq $Body -or -not ($Body.PSObject.Properties.Name -contains 'Applications')) { return }
    foreach ($app in @($Body.Applications)) {
        if ($null -eq $app -or -not ($app -is [System.Management.Automation.PSCustomObject])) { continue }
        if ($app.PSObject.Properties.Name -contains 'Id') {
            $id = [string]$app.Id
            if ($id -and $id -ne $script:EmptyGuid -and -not $KeepIds.Contains($id)) {
                $app.Id = $script:EmptyGuid
            }
        }
    }
}

function Clear-RuleIds {
    # Nested rules (e.g. the restriction rules under AccessControl) must be created with empty Ids,
    # otherwise EPM returns "You cannot create a new restriction rule while providing an Id".
    # Dialog references (UI* properties) are left alone.
    param($Node)
    if ($null -eq $Node) { return }
    if ($Node -is [System.Management.Automation.PSCustomObject]) {
        foreach ($prop in @($Node.PSObject.Properties)) {
            if ($prop.Name -like 'UI*') { continue }
            if ($prop.Name -eq 'Id' -and $prop.Value -is [string]) { $prop.Value = $script:EmptyGuid }
            elseif ($null -ne $prop.Value -and -not ($prop.Value -is [string])) { Clear-RuleIds -Node $prop.Value }
        }
        return
    }
    if ($Node -is [System.Collections.IList]) {
        foreach ($item in $Node) { Clear-RuleIds -Node $item }
    }
}

function Reset-DialogField {
    # Finds every property named $Name anywhere in the object tree and points it at the
    # default dialog (empty GUID). Handles object form {Id, AllowedDialogType} and plain GUID strings.
    param($Node, [string]$Name)
    $found = $false
    if ($null -eq $Node) { return $false }
    if ($Node -is [System.Management.Automation.PSCustomObject]) {
        foreach ($prop in @($Node.PSObject.Properties)) {
            if ($prop.Name -eq $Name) {
                $value = $prop.Value
                if ($value -is [System.Management.Automation.PSCustomObject]) {
                    $idProp = @($value.PSObject.Properties | Where-Object { $_.Name -match '^(Id|DialogId|AlertId)$' })
                    if ($idProp.Count -gt 0) {
                        foreach ($ip in $idProp) { $ip.Value = $script:EmptyGuid }
                    }
                    else {
                        $value | Add-Member -NotePropertyName 'Id' -NotePropertyValue $script:EmptyGuid -Force
                    }
                    $found = $true
                }
                elseif ($value -is [string]) {
                    $prop.Value = $script:EmptyGuid
                    $found = $true
                }
            }
            elseif ($null -ne $prop.Value -and -not ($prop.Value -is [string])) {
                if (Reset-DialogField -Node $prop.Value -Name $Name) { $found = $true }
            }
        }
    }
    elseif ($Node -is [System.Collections.IList]) {
        foreach ($item in $Node) {
            if ($null -ne $item -and -not ($item -is [string])) {
                if (Reset-DialogField -Node $item -Name $Name) { $found = $true }
            }
        }
    }
    return $found
}

function Invoke-CreateWithDialogFallback {
    # Creates an object; if the destination rejects an end-user dialog (UIOnStart, UIOnBlock, ...),
    # resets that field to the default dialog of the same type and retries.
    param([string]$Path, $Body, [ref]$Notes)
    $resetFields = New-Object System.Collections.ArrayList
    for ($try = 1; $try -le 8; $try++) {
        try {
            return Invoke-EpmApi -Method POST -Path $Path -Body $Body
        }
        catch {
            $message = $_.Exception.Message
            $fields = @([regex]::Matches($message, 'Input parameter for (UI\w+) value is invalid') | ForEach-Object { $_.Groups[1].Value } | Select-Object -Unique)
            $fixed = $false
            foreach ($f in $fields) {
                # Skip fields already reset once - a second rejection means the default is not accepted either
                if ($resetFields -contains $f) { continue }
                if (Reset-DialogField -Node $Body -Name $f) {
                    [void]$resetFields.Add($f)
                    $fixed = $true
                }
                else {
                    Write-Host "  Dialog field $f not found in the policy body - see the exported JSON." -ForegroundColor Yellow
                }
            }
            if (-not $fixed) { throw }
            Write-Host "  Custom dialog not found in destination - using default for: $($fields -join ', '). Retrying..." -ForegroundColor Yellow
            $Notes.Value = "Default end-user dialog used for: $(($resetFields | Select-Object -Unique) -join ', ')"
        }
    }
    throw "Gave up after repeated end-user dialog errors."
}

function Select-EpmSet {
    param([string]$Label, $Sets, [string]$ExcludeId)
    Write-Host ""
    Write-Host "Select the $Label set:" -ForegroundColor Yellow
    if ((Get-ItemCount $Sets) -gt 0) {
        $i = 1
        foreach ($s in $Sets) {
            $marker = if ($s.Id -eq $ExcludeId) { '  (source)' } else { '' }
            Write-Host ("  [{0,2}] {1,-40} {2}{3}" -f $i, $s.Name, $s.Id, $marker)
            $i++
        }
        Write-Host "  Or paste a Set ID directly."
    }
    while ($true) {
        $answer = (Read-Host "$Label set (number or Set ID)").Trim()
        if ([string]::IsNullOrWhiteSpace($answer)) { continue }
        $num = 0
        if ((Get-ItemCount $Sets) -gt 0 -and [int]::TryParse($answer, [ref]$num) -and $num -ge 1 -and $num -le @($Sets).Count) {
            $chosen = @($Sets)[$num - 1]
            return [PSCustomObject]@{ Id = $chosen.Id; Name = $chosen.Name }
        }
        $match = @($Sets) | Where-Object { $_.Id -eq $answer } | Select-Object -First 1
        $name = if ($match) { $match.Name } else { '(name unknown)' }
        return [PSCustomObject]@{ Id = $answer; Name = $name }
    }
}

#==============================================================================
# INTERACTIVE CONFIGURATION
#==============================================================================

Write-Banner "EPM Set Configuration Copy Script"
Write-Host "PowerShell $($PSVersionTable.PSVersion)" -ForegroundColor DarkGray
Write-Host ""

#------------------------------------------------------------------------------
# OAuth2 via CyberArk Identity (ISPSS)
#------------------------------------------------------------------------------
Write-Host "--- OAuth2 via CyberArk Identity (ISPSS) ---" -ForegroundColor Yellow
Write-Host ""
Write-Host "Prerequisites:" -ForegroundColor Cyan
Write-Host "  - A service user created in Identity Administration"
Write-Host "  - A custom EPM API web app configured in Identity"
Write-Host "  - The service user bound to the web app"
Write-Host "  - The service user assigned to an EPM role with policy create/update and"
Write-Host "    agent configuration permissions on BOTH the source and destination sets"
Write-Host ""

$identitySubdomain = Read-Host "Enter Identity tenant subdomain (e.g., 'abc1234' from abc1234.id.cyberark.cloud)"
if ([string]::IsNullOrWhiteSpace($identitySubdomain)) { Write-Host "Identity subdomain is required. Exiting." -ForegroundColor Red; exit 1 }
$identitySubdomain = $identitySubdomain.Trim() -replace '^https?://', '' -replace '/.*$', ''
# Accept either the bare subdomain or a full host name
$script:IdentityHost = if ($identitySubdomain -like '*.*') { $identitySubdomain } else { "$identitySubdomain.id.cyberark.cloud" }

$script:IdentityAppAlias = (Read-Host "Enter OAuth app alias (configured in Identity Administration)").Trim()
$identityServiceUser = (Read-Host "Enter service user (e.g., svc-epm-api@mycompany.cyberark.cloud)").Trim()
$identitySecurePassword = Read-Host "Enter service user password" -AsSecureString
$script:IdentityCredential = New-Object System.Management.Automation.PSCredential($identityServiceUser, $identitySecurePassword)

#------------------------------------------------------------------------------
# EPM API base URL
#------------------------------------------------------------------------------
Write-Host ""
Write-Host "Select how to reach the EPM API:" -ForegroundColor Yellow
Write-Host "  [1] Tenant URL  - https://<name>.epm.cyberark.com/EPM/API   (same as the stale endpoint script)"
Write-Host "  [2] Regional API - https://api-<region>.epm.cyberark.cloud/API"
Write-Host "  [3] Custom API base URL"
$urlChoice = Read-Host "Enter choice (1, 2, or 3)"

switch ($urlChoice) {
    "2" {
        $region = (Read-Host "Enter region (e.g., 'na', 'eu', 'uk', 'au', 'in', 'jp', 'sg', 'ca')").Trim()
        $script:ApiBase = "https://api-$region.epm.cyberark.cloud/API"
    }
    "3" {
        $script:ApiBase = (Read-Host "Enter full API base URL (e.g., https://mycompany.epm.cyberark.com/EPM/API)").Trim().TrimEnd('/')
    }
    default {
        if ($urlChoice -ne "1") { Write-Host "Invalid choice. Using tenant URL." -ForegroundColor Yellow }
        $epmServerName = (Read-Host "Enter EPM server name (subdomain from EPM console URL, e.g., 'mycompany' from mycompany.epm.cyberark.com)").Trim()
        $script:ApiBase = "https://$epmServerName.epm.cyberark.com/EPM/API"
    }
}

Write-Host ""
Write-Host "Authenticating via OAuth2 (client credentials flow)..." -ForegroundColor Cyan
try {
    $expiresIn = Get-IspssToken
    Write-Host "OAuth2 authentication successful!" -ForegroundColor Green
    Write-Host "Token expires in $expiresIn seconds (it will be refreshed automatically)" -ForegroundColor Gray
}
catch {
    Write-Host "OAuth2 authentication failed: $(Get-ApiErrorDetail -ErrorRecord $_)" -ForegroundColor Red
    Write-Host ""
    Write-Host "Troubleshooting tips:" -ForegroundColor Yellow
    Write-Host "  - Verify the Identity subdomain is correct"
    Write-Host "  - Verify the app alias matches the web app configuration"
    Write-Host "  - Verify the service user credentials"
    Write-Host "  - Ensure the service user is bound to the web app in the Tokens tab"
    Write-Host "  - Ensure the service user is assigned to an EPM role"
    exit 1
}

Write-Host ""
Write-Host "EPM API base: $($script:ApiBase)" -ForegroundColor Gray

#------------------------------------------------------------------------------
# Source and destination sets
#------------------------------------------------------------------------------
$setList = @()
try {
    $setsResponse = Invoke-EpmApi -Method GET -Path "/Sets"
    if ($null -ne $setsResponse.Sets) { $setList = @($setsResponse.Sets | Sort-Object Name) }
}
catch {
    Write-Host "Could not list sets ($($_.Exception.Message)). You can still paste Set IDs." -ForegroundColor Yellow
}

$sourceSet = Select-EpmSet -Label "SOURCE" -Sets $setList -ExcludeId ''
$destSet   = Select-EpmSet -Label "DESTINATION" -Sets $setList -ExcludeId $sourceSet.Id

if ($sourceSet.Id -eq $destSet.Id) {
    Write-Host "Source and destination sets are the same. Exiting." -ForegroundColor Red
    exit 1
}

Write-Host ""
Write-Host "Source:      $($sourceSet.Name)  [$($sourceSet.Id)]" -ForegroundColor Cyan
Write-Host "Destination: $($destSet.Name)  [$($destSet.Id)]" -ForegroundColor Cyan

#------------------------------------------------------------------------------
# What to copy and how
#------------------------------------------------------------------------------
Write-Host ""
Write-Host "What do you want to copy?" -ForegroundColor Yellow
Write-Host "  [1] Application policies"
Write-Host "  [2] General agent configuration"
Write-Host "  [3] Both"
$scopeChoice = Read-Host "Enter choice (1, 2, or 3)"
$copyPolicies    = $scopeChoice -in @('1', '3')
$copyAgentConfig = $scopeChoice -in @('2', '3')
if (-not $copyPolicies -and -not $copyAgentConfig) {
    Write-Host "Invalid choice. Please run the script again and select 1, 2 or 3." -ForegroundColor Red
    exit 1
}

Write-Host ""
Write-Host "Select run mode:" -ForegroundColor Yellow
Write-Host "  [1] Export only - save source JSON to disk, make no changes"
Write-Host "  [2] Export and copy into the destination set"
$modeChoice = Read-Host "Enter choice (1 or 2)"
$exportOnly = $modeChoice -ne '2'
if ($modeChoice -notin @('1', '2')) { Write-Host "Invalid choice. Using export only." -ForegroundColor Yellow }

$includeTargeted = $false
$copyAppGroups = $true
$duplicateMode = 'skip'
if ($copyPolicies -and -not $exportOnly) {
    Write-Host ""
    Write-Host "Policies that target specific computers or computer groups reference objects that" -ForegroundColor Gray
    Write-Host "only exist in the source set." -ForegroundColor Gray
    Write-Host "If copied, they are created INACTIVE and applied to ALL computers - re-target them" -ForegroundColor Gray
    Write-Host "in the console BEFORE activating." -ForegroundColor Gray
    $includeTargeted = Read-YesNo -Prompt "Copy them anyway (inactive, targets removed)?" -Default $false

    Write-Host ""
    Write-Host "Policies often reference application groups. Groups are matched by name in the" -ForegroundColor Gray
    Write-Host "destination; missing custom groups can be created there first." -ForegroundColor Gray
    $copyAppGroups = Read-YesNo -Prompt "Create missing application groups in the destination?" -Default $true

    Write-Host ""
    Write-Host "If a policy with the same name already exists in the destination:" -ForegroundColor Yellow
    Write-Host "  [1] Skip it (recommended - safe to re-run)"
    Write-Host "  [2] Create a copy with ' (copy)' appended to the name"
    $dupChoice = Read-Host "Enter choice (1 or 2)"
    if ($dupChoice -eq '2') { $duplicateMode = 'rename' }

    Write-Host ""
    $delayInput = Read-Host "Seconds to wait between write calls (Enter for default $($script:WriteDelaySeconds), keeps within 20 calls / 2 min)"
    $delayValue = 0
    if (-not [string]::IsNullOrWhiteSpace($delayInput) -and [int]::TryParse($delayInput, [ref]$delayValue) -and $delayValue -ge 0) {
        $script:WriteDelaySeconds = $delayValue
    }
}

#------------------------------------------------------------------------------
# Output folder
#------------------------------------------------------------------------------
$desktop = [Environment]::GetFolderPath("Desktop")
if ([string]::IsNullOrWhiteSpace($desktop) -or -not (Test-Path $desktop)) { $desktop = (Get-Location).Path }
$defaultOut = Join-Path -Path $desktop -ChildPath "EPM-SetCopy_$(Get-Date -Format 'yyyyMMdd_HHmmss')"
Write-Host ""
Write-Host "Default output folder: $defaultOut" -ForegroundColor Gray
$outDir = Read-Host "Enter output folder (press Enter for default)"
if ([string]::IsNullOrWhiteSpace($outDir)) { $outDir = $defaultOut }
New-Item -ItemType Directory -Path $outDir -Force | Out-Null

$report = New-Object System.Collections.ArrayList
function Add-ReportRow {
    param([string]$Category, [string]$Name, [string]$SourceId, [string]$Result, [string]$NewId = '', [string]$Detail = '')
    [void]$report.Add([PSCustomObject]@{
        Category = $Category; Name = $Name; SourceId = $SourceId
        Result = $Result; NewId = $NewId; Detail = $Detail
    })
}

#==============================================================================
# EXPORT FROM SOURCE
#==============================================================================

$policiesToCreate = New-Object System.Collections.ArrayList
$sourceAgentConfig = $null
$policyMap = @{}                # source policy ID -> destination policy ID (for policy-to-policy references)
$sourcePolicyIds = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
$sourcePolicyNameById = @{}
$destPolicyByName = @{}
$secretKeyPattern = '^[a-zA-Z0-9!@#$%]{30}$'

if ($copyPolicies) {
    Write-Host ""
    Write-Banner "EXPORTING POLICIES" 'Yellow'
    Write-Host "Retrieving policy list from source set..." -ForegroundColor Cyan
    try {
        $sourceSummaries = Get-AllPolicySummaries -SetId $sourceSet.Id
    }
    catch {
        Write-Host "Error retrieving source policies: $($_.Exception.Message)" -ForegroundColor Red
        exit 1
    }
    Write-Host "  Found $($sourceSummaries.Count) policies in source set." -ForegroundColor Gray

    $destNames = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    if (-not $exportOnly) {
        Write-Host "Retrieving policy list from destination set (to detect duplicates)..." -ForegroundColor Cyan
        try {
            foreach ($d in (Get-AllPolicySummaries -SetId $destSet.Id)) {
                [void]$destNames.Add([string]$d.PolicyName)
                $destPolicyByName[[string]$d.PolicyName] = [string]$d.PolicyId
            }
            Write-Host "  Found $($destNames.Count) policies in destination set." -ForegroundColor Gray
        }
        catch {
            Write-Host "Error retrieving destination policies: $($_.Exception.Message)" -ForegroundColor Red
            exit 1
        }
    }

    $exported = New-Object System.Collections.ArrayList
    $ordered = @($sourceSummaries | Sort-Object { [int]$_.Order })
    $index = 0
    foreach ($summary in $ordered) {
        $index++
        $name = [string]$summary.PolicyName
        $type = [int]$summary.PolicyType
        Write-Host ("[{0}/{1}] {2}" -f $index, $ordered.Count, $name) -ForegroundColor Gray
        [void]$sourcePolicyIds.Add([string]$summary.PolicyId)
        $sourcePolicyNameById[[string]$summary.PolicyId] = $name
        # If a policy of this name already exists, other policies that reference it will point at that one
        if ($destPolicyByName.ContainsKey($name)) { $policyMap[[string]$summary.PolicyId] = $destPolicyByName[$name] }

        if ($script:UnsupportedTypes -contains $type) {
            Add-ReportRow -Category 'Policy' -Name $name -SourceId $summary.PolicyId -Result 'Skipped' -Detail "Default policy type $type is not supported by the Create policy API"
            continue
        }

        try {
            $details = Invoke-EpmApi -Method GET -Path "/Sets/$($sourceSet.Id)/Policies/Server/$($summary.PolicyId)"
        }
        catch {
            Add-ReportRow -Category 'Policy' -Name $name -SourceId $summary.PolicyId -Result 'Error' -Detail "Get policy details failed: $($_.Exception.Message)"
            Write-Host "  [ERROR] $($_.Exception.Message)" -ForegroundColor Red
            continue
        }
        $policy = Get-PolicyObjectFromDetails -Details $details
        [void]$exported.Add([PSCustomObject]@{ Summary = $summary; Policy = $policy })

        if ($exportOnly) { continue }

        # Classify the policy
        $targetsSpecific = ($summary.IsAppliedToAllComputers -ne $true) -and ((Get-ItemCount $policy.Executors) -gt 0)

        if ($targetsSpecific -and -not $includeTargeted) {
            Add-ReportRow -Category 'Policy' -Name $name -SourceId $summary.PolicyId -Result 'Skipped' -Detail 'Targets specific computers/groups in the source set'
            continue
        }

        $newName = $name
        if ($destNames.Contains($name)) {
            if ($duplicateMode -eq 'skip') {
                Add-ReportRow -Category 'Policy' -Name $name -SourceId $summary.PolicyId -Result 'Skipped' -Detail 'A policy with this name already exists in the destination'
                continue
            }
            $newName = "$name (copy)"
            $n = 2
            while ($destNames.Contains($newName)) { $newName = "$name (copy $n)"; $n++ }
        }

        # Build the create body: a deep copy of the source policy with a cleared Id
        $body = (ConvertTo-Json -InputObject $policy -Depth 100) | ConvertFrom-Json
        Set-JsonProperty -Object $body -Name 'Id' -Value $script:EmptyGuid
        Set-JsonProperty -Object $body -Name 'Name' -Value $newName
        $note = ''
        if ($targetsSpecific) {
            # The API requires a target, so the inactive copy is applied to all computers.
            Set-JsonProperty -Object $body -Name 'Executors' -Value @()
            Set-JsonProperty -Object $body -Name 'IsAppliedToAllComputers' -Value $true
            Set-JsonProperty -Object $body -Name 'IsActive' -Value $false
            $note = 'Created INACTIVE and applied to ALL computers - re-target before activating'
        }

        if ($body.PSObject.Properties.Name -contains 'AccessControl') { Clear-RuleIds -Node $body.AccessControl }

        # Some policy types (e.g. the Privilege Cloud integration) hold a secret key that EPM only
        # returns encrypted. The create API needs the original key, so it must be entered again.
        if ($body.PSObject.Properties.Name -contains 'SecretKey' -and -not ([string]$body.SecretKey -cmatch $secretKeyPattern)) {
            Write-Host ""
            Write-Host "Policy '$name' contains a secret key, which EPM only returns in encrypted form." -ForegroundColor Yellow
            Write-Host 'To copy this policy, enter its original 30-character secret key (letters, digits and !@#$%).' -ForegroundColor Yellow
            $plainKey = $null
            for ($try = 1; $try -le 3 -and -not $plainKey; $try++) {
                $candidate = ConvertTo-PlainText -Secure (Read-Host "Secret key for '$name' (press Enter to skip this policy)" -AsSecureString)
                if ([string]::IsNullOrEmpty($candidate)) { break }
                if ($candidate -cmatch $secretKeyPattern) { $plainKey = $candidate }
                else { Write-Host '  The key must be exactly 30 characters: letters, digits and !@#$%.' -ForegroundColor Yellow }
            }
            $candidate = $null
            if (-not $plainKey) {
                Add-ReportRow -Category 'Policy' -Name $name -SourceId $summary.PolicyId -Result 'Skipped' -Detail 'Secret key is only returned encrypted and was not re-entered - recreate this policy in the console'
                continue
            }
            $body.SecretKey = $plainKey
            $plainKey = $null
        }

        [void]$destNames.Add($newName)
        [void]$policiesToCreate.Add([PSCustomObject]@{
            Name = $newName; SourceName = $name; SourceId = [string]$summary.PolicyId
            PolicyType = $type; Action = $summary.Action; IsActive = $summary.IsActive
            Body = $body; Note = $note
        })
    }

    # Policies can reference other policies (e.g. a FILE_ORIGIN pattern's softwareDistributorId points at a
    # Software Distributor policy). Create referenced policies first so their new IDs can be substituted.
    $createIds = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    foreach ($p in $policiesToCreate) { [void]$createIds.Add($p.SourceId) }
    $depsById = @{}
    $referenced = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    foreach ($p in $policiesToCreate) {
        $refs = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
        Add-GuidStrings -Node $p.Body -Collector $refs
        $deps = @($refs | Where-Object { $_ -ne $p.SourceId -and $createIds.Contains($_) })
        $depsById[$p.SourceId] = $deps
        foreach ($d in $deps) { [void]$referenced.Add($d) }
    }
    if ($referenced.Count -gt 0) {
        $placed = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
        $remaining = New-Object System.Collections.ArrayList
        [void]$remaining.AddRange(@($policiesToCreate))
        $sorted = New-Object System.Collections.ArrayList
        while ($remaining.Count -gt 0) {
            $next = $null
            foreach ($p in $remaining) {
                if (@($depsById[$p.SourceId] | Where-Object { -not $placed.Contains($_) }).Count -eq 0) { $next = $p; break }
            }
            if ($null -eq $next) { $next = $remaining[0] }   # circular reference - keep original order
            [void]$sorted.Add($next)
            [void]$placed.Add($next.SourceId)
            $remaining.Remove($next)
        }
        $policiesToCreate = $sorted
        $names = @($referenced | ForEach-Object { $sourcePolicyNameById[$_] })
        Write-Host "  Referenced by other policies, so created first: $($names -join '; ')" -ForegroundColor Gray
    }

    $policyExportPath = Join-Path $outDir "SourcePolicies_$($sourceSet.Id).json"
    ConvertTo-Json -InputObject @($exported) -Depth 100 | Out-File -FilePath $policyExportPath -Encoding utf8
    Write-Host ""
    Write-Host "Exported $($exported.Count) policy definition(s) to: $policyExportPath" -ForegroundColor Green

    #--------------------------------------------------------------------------
    # Application groups referenced by the policies being copied
    #--------------------------------------------------------------------------
    $groupMap = @{}                 # source group ID -> destination group ID
    $groupsToCreate = New-Object System.Collections.ArrayList
    $destGroupIds = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    $unresolvedGroupIds = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)

    if (-not $exportOnly -and $policiesToCreate.Count -gt 0) {
        Write-Host ""
        Write-Banner "RESOLVING APPLICATION GROUPS" 'Yellow'
        try {
            $srcGroupSummaries = Get-AllAppGroupSummaries -SetId $sourceSet.Id
            $destGroupSummaries = Get-AllAppGroupSummaries -SetId $destSet.Id
        }
        catch {
            Write-Host "Error retrieving application groups: $($_.Exception.Message)" -ForegroundColor Red
            exit 1
        }
        Write-Host "  Source groups: $($srcGroupSummaries.Count)   Destination groups: $($destGroupSummaries.Count)" -ForegroundColor Gray

        $srcGroupById = @{}
        foreach ($g in $srcGroupSummaries) { $srcGroupById[[string]$g.PolicyId] = $g }
        $destGroupByName = @{}
        foreach ($g in $destGroupSummaries) {
            $destGroupByName[[string]$g.PolicyName] = [string]$g.PolicyId
            [void]$destGroupIds.Add([string]$g.PolicyId)
        }

        # Find every source group ID referenced by the policies (and, recursively, by those groups)
        $strings = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
        foreach ($p in $policiesToCreate) { Add-GuidStrings -Node $p.Body -Collector $strings }
        $queue = New-Object System.Collections.Queue
        $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
        foreach ($s in $strings) { if ($srcGroupById.ContainsKey($s) -and $seen.Add($s)) { $queue.Enqueue($s) } }
        $groupDetails = @{}

        while ($queue.Count -gt 0) {
            $gid = [string]$queue.Dequeue()
            $gName = [string]$srcGroupById[$gid].PolicyName
            if ($destGroupByName.ContainsKey($gName)) {
                $groupMap[$gid] = $destGroupByName[$gName]
                Write-Host "  Matched by name: $gName" -ForegroundColor Gray
                continue
            }
            if (-not $copyAppGroups) { [void]$unresolvedGroupIds.Add($gid); continue }
            try {
                $gDetails = Invoke-EpmApi -Method GET -Path "/Sets/$($sourceSet.Id)/Policies/ApplicationGroups/$gid"
                $gPolicy = Get-PolicyObjectFromDetails -Details $gDetails
                $groupDetails[$gid] = $gPolicy
                $inner = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
                Add-GuidStrings -Node $gPolicy -Collector $inner
                foreach ($s in $inner) { if ($s -ne $gid -and $srcGroupById.ContainsKey($s) -and $seen.Add($s)) { $queue.Enqueue($s) } }
                [void]$groupsToCreate.Add([PSCustomObject]@{ SourceId = $gid; Name = $gName; Policy = $gPolicy })
                Write-Host "  Will create:     $gName" -ForegroundColor Cyan
            }
            catch {
                [void]$unresolvedGroupIds.Add($gid)
                Add-ReportRow -Category 'AppGroup' -Name $gName -SourceId $gid -Result 'Error' -Detail "Get application group details failed: $($_.Exception.Message)"
            }
        }

        # Policies that still reference an unresolved group cannot be created - skip them now
        if ($unresolvedGroupIds.Count -gt 0) {
            foreach ($p in @($policiesToCreate)) {
                $refs = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
                Add-GuidStrings -Node $p.Body -Collector $refs
                $missing = @($refs | Where-Object { $unresolvedGroupIds.Contains($_) } | ForEach-Object { $srcGroupById[$_].PolicyName })
                if ($missing.Count -gt 0) {
                    $policiesToCreate.Remove($p)
                    Add-ReportRow -Category 'Policy' -Name $p.Name -SourceId $p.SourceId -Result 'Skipped' -Detail "Application group(s) not in destination: $($missing -join '; ')"
                }
            }
        }

        $groupExportPath = Join-Path $outDir "SourceApplicationGroups_$($sourceSet.Id).json"
        ConvertTo-Json -InputObject @($groupsToCreate) -Depth 100 | Out-File -FilePath $groupExportPath -Encoding utf8
    }
}

if ($copyAgentConfig) {
    Write-Host ""
    Write-Banner "EXPORTING AGENT CONFIGURATION" 'Yellow'
    try {
        $agentConfigs = Get-AllAgentConfigSummaries -SetId $sourceSet.Id
        $general = @($agentConfigs) | Where-Object { $_.PolicyId -eq $sourceSet.Id } | Select-Object -First 1
        if (-not $general) { $general = @($agentConfigs) | Where-Object { $_.IsAppliedToAllComputers -eq $true } | Select-Object -First 1 }
        $generalId = if ($general) { $general.PolicyId } else { $sourceSet.Id }

        $customCount = @($agentConfigs | Where-Object { $_.PolicyId -ne $generalId }).Count
        if ($customCount -gt 0) {
            Write-Host "  Note: $customCount computer-specific agent configuration(s) exist in the source set." -ForegroundColor Gray
            Write-Host "        They are tied to source agent IDs and are not copied." -ForegroundColor Gray
        }

        $srcDetails = Invoke-EpmApi -Method GET -Path "/Sets/$($sourceSet.Id)/Policies/AgentConfiguration/$generalId"
        $sourceAgentConfig = Get-PolicyObjectFromDetails -Details $srcDetails

        $acExportPath = Join-Path $outDir "SourceAgentConfiguration_$($sourceSet.Id).json"
        ConvertTo-Json -InputObject $srcDetails -Depth 100 | Out-File -FilePath $acExportPath -Encoding utf8
        Write-Host "Exported general agent configuration to: $acExportPath" -ForegroundColor Green
    }
    catch {
        Write-Host "Error exporting agent configuration: $($_.Exception.Message)" -ForegroundColor Red
        Add-ReportRow -Category 'AgentConfiguration' -Name 'General configuration' -SourceId $sourceSet.Id -Result 'Error' -Detail $_.Exception.Message
        $copyAgentConfig = $false
    }
}

if ($exportOnly) {
    $reportPath = Join-Path $outDir 'Report.csv'
    if ($report.Count -gt 0) { $report | Export-Csv -Path $reportPath @CsvArgs }
    Write-Host ""
    Write-Banner "EXPORT COMPLETE" 'Green'
    Write-Host "Files saved to: $outDir" -ForegroundColor Gray
    exit 0
}

#==============================================================================
# PREVIEW AND CONFIRM
#==============================================================================

Write-Host ""
Write-Banner "PLANNED CHANGES" 'Yellow'
Write-Host "Destination: $($destSet.Name)  [$($destSet.Id)]" -ForegroundColor Cyan
Write-Host ""

if ($copyPolicies -and $groupsToCreate.Count -gt 0) {
    Write-Host "Application groups to create: $($groupsToCreate.Count)" -ForegroundColor Cyan
    foreach ($g in $groupsToCreate) { Write-Host "  - $($g.Name)" -ForegroundColor Gray }
    Write-Host ""
}

if ($copyPolicies) {
    $skipped = @($report | Where-Object { $_.Category -eq 'Policy' -and $_.Result -eq 'Skipped' })
    Write-Host "Policies to create: $($policiesToCreate.Count)   (skipped: $($skipped.Count))" -ForegroundColor Cyan
    if ($policiesToCreate.Count -gt 0) {
        Write-Host ("  {0,-45} {1,-6} {2,-7} {3,-7}" -f "POLICY NAME", "TYPE", "ACTION", "ACTIVE") -ForegroundColor White
        Write-Host ("  {0,-45} {1,-6} {2,-7} {3,-7}" -f ("-" * 45), ("-" * 6), ("-" * 7), ("-" * 7)) -ForegroundColor White
        $shown = 0
        foreach ($p in $policiesToCreate) {
            if ($shown -ge 100) { Write-Host "  ... and $($policiesToCreate.Count - 100) more" -ForegroundColor Gray; break }
            $displayName = if ($p.Name.Length -gt 44) { $p.Name.Substring(0, 41) + '...' } else { $p.Name }
            $active = if ($p.Note) { 'No*' } else { [string]$p.IsActive }
            Write-Host ("  {0,-45} {1,-6} {2,-7} {3,-7}" -f $displayName, $p.PolicyType, $p.Action, $active) -ForegroundColor Gray
            $shown++
        }
        if (@($policiesToCreate | Where-Object { $_.Note }).Count -gt 0) {
            Write-Host "  * created INACTIVE and applied to all computers - re-target before activating" -ForegroundColor DarkGray
        }
    }
    if ($skipped.Count -gt 0) {
        Write-Host ""
        Write-Host "Skipped policies:" -ForegroundColor Gray
        foreach ($s in ($skipped | Select-Object -First 50)) { Write-Host "  - $($s.Name): $($s.Detail)" -ForegroundColor DarkGray }
        if ($skipped.Count -gt 50) { Write-Host "  ... see Report.csv for the full list" -ForegroundColor DarkGray }
    }
    $estimate = [Math]::Ceiling((($policiesToCreate.Count + $groupsToCreate.Count) * $script:WriteDelaySeconds) / 60)
    Write-Host ""
    Write-Host "Estimated time for policy creation: ~$estimate minute(s)" -ForegroundColor Gray
}

if ($copyAgentConfig) {
    Write-Host ""
    Write-Host "General agent configuration: the destination set's general configuration will be" -ForegroundColor Cyan
    Write-Host "REPLACED with the source set's. The current destination configuration is backed up first." -ForegroundColor Cyan
}

Write-Host ""
Write-Banner "WARNING" 'Red'
Write-Host "This will write to EPM set '$($destSet.Name)'. Policies take effect on endpoints" -ForegroundColor Red
Write-Host "in that set once they are pushed to agents." -ForegroundColor Red
Write-Host ""
$confirmation = Read-Host "Do you want to proceed? Type 'yes' to confirm"
if ($confirmation -ne 'yes') {
    Write-Host ""
    Write-Host "Operation cancelled by user. Exported files are in: $outDir" -ForegroundColor Yellow
    exit 0
}

#==============================================================================
# IMPORT INTO DESTINATION
#==============================================================================

if ($copyAgentConfig -and $null -ne $sourceAgentConfig) {
    Write-Host ""
    Write-Banner "COPYING GENERAL AGENT CONFIGURATION"
    try {
        # Back up the destination's current general configuration
        $destDetails = Invoke-EpmApi -Method GET -Path "/Sets/$($destSet.Id)/Policies/AgentConfiguration/$($destSet.Id)"
        $backupPath = Join-Path $outDir "DestinationAgentConfiguration_BACKUP_$($destSet.Id).json"
        ConvertTo-Json -InputObject $destDetails -Depth 100 | Out-File -FilePath $backupPath -Encoding utf8
        Write-Host "  Backed up destination configuration to: $backupPath" -ForegroundColor Gray

        # Per CyberArk docs: set the policy ID in the URL and body to the destination set ID, then Update
        $acBody = (ConvertTo-Json -InputObject $sourceAgentConfig -Depth 100) | ConvertFrom-Json
        Set-JsonProperty -Object $acBody -Name 'Id' -Value $destSet.Id

        [void](Invoke-EpmApi -Method PUT -Path "/Sets/$($destSet.Id)/Policies/AgentConfiguration/$($destSet.Id)" -Body $acBody)
        Write-Host "  [OK] General agent configuration updated" -ForegroundColor Green
        Add-ReportRow -Category 'AgentConfiguration' -Name 'General configuration' -SourceId $sourceSet.Id -Result 'Updated' -NewId $destSet.Id -Detail "Backup: $backupPath"
    }
    catch {
        Write-Host "  [ERROR] $($_.Exception.Message)" -ForegroundColor Red
        Add-ReportRow -Category 'AgentConfiguration' -Name 'General configuration' -SourceId $sourceSet.Id -Result 'Error' -Detail $_.Exception.Message
    }
}

function Get-NewObjectId {
    param($Response)
    foreach ($candidate in @($Response.Id, $Response.PolicyId)) {
        if ($candidate) { return [string]$candidate }
    }
    if ($Response -and $Response.Policy) { return [string]$Response.Policy.Id }
    return ''
}

if ($copyPolicies -and $groupsToCreate.Count -gt 0) {
    Write-Host ""
    Write-Banner "CREATING APPLICATION GROUPS"
    # Multiple passes so groups that reference other groups are created after them
    $pending = New-Object System.Collections.ArrayList
    [void]$pending.AddRange(@($groupsToCreate))
    $progress = $true
    while ($pending.Count -gt 0 -and $progress) {
        $progress = $false
        foreach ($g in @($pending)) {
            $refs = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
            Add-GuidStrings -Node $g.Policy -Collector $refs
            $waitingOn = @($pending | Where-Object { $_.SourceId -ne $g.SourceId -and $refs.Contains($_.SourceId) })
            if ($waitingOn.Count -gt 0) { continue }

            Write-Host "Creating group: $($g.Name)..." -ForegroundColor Cyan
            $body = (ConvertTo-Json -InputObject $g.Policy -Depth 100) | ConvertFrom-Json
            Set-JsonProperty -Object $body -Name 'Id' -Value $script:EmptyGuid
            Update-GuidReferences -Node $body -Map $groupMap
            Clear-ApplicationIds -Body $body -KeepIds $destGroupIds
            try {
                $response = Invoke-EpmApi -Method POST -Path "/Sets/$($destSet.Id)/Policies/ApplicationGroups" -Body $body
                $newId = Get-NewObjectId -Response $response
                if ($newId) {
                    $groupMap[$g.SourceId] = $newId
                    [void]$destGroupIds.Add($newId)
                }
                Write-Host "  [OK] Created $newId" -ForegroundColor Green
                Add-ReportRow -Category 'AppGroup' -Name $g.Name -SourceId $g.SourceId -Result 'Created' -NewId $newId
            }
            catch {
                Write-Host "  [ERROR] $($_.Exception.Message)" -ForegroundColor Red
                Add-ReportRow -Category 'AppGroup' -Name $g.Name -SourceId $g.SourceId -Result 'Error' -Detail $_.Exception.Message
            }
            $pending.Remove($g)
            $progress = $true
        }
    }
    foreach ($g in $pending) {
        Add-ReportRow -Category 'AppGroup' -Name $g.Name -SourceId $g.SourceId -Result 'Error' -Detail 'Circular group reference - not created'
    }
    $groupMapPath = Join-Path $outDir 'ApplicationGroupMap.csv'
    $groupMap.GetEnumerator() | ForEach-Object { [PSCustomObject]@{ SourceGroupId = $_.Key; DestinationGroupId = $_.Value } } |
        Export-Csv -Path $groupMapPath @CsvArgs
}

if ($copyPolicies -and $policiesToCreate.Count -gt 0) {
    Write-Host ""
    Write-Banner "CREATING POLICIES"
    $current = 0
    foreach ($p in $policiesToCreate) {
        $current++
        Write-Host "[$current/$($policiesToCreate.Count)] Creating: $($p.Name)..." -ForegroundColor Cyan

        # A policy that references another source policy which was not copied would fail
        $refs = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
        Add-GuidStrings -Node $p.Body -Collector $refs
        $missingPolicies = @($refs | Where-Object { $_ -ne $p.SourceId -and $sourcePolicyIds.Contains($_) -and -not $policyMap.ContainsKey($_) } | ForEach-Object { $sourcePolicyNameById[$_] })
        if ($missingPolicies.Count -gt 0) {
            Write-Host "  [SKIPPED] Referenced policy not copied: $($missingPolicies -join '; ')" -ForegroundColor Yellow
            Add-ReportRow -Category 'Policy' -Name $p.Name -SourceId $p.SourceId -Result 'Skipped' -Detail "Referenced policy not copied: $($missingPolicies -join '; ')"
            continue
        }

        # Rewrite source application group and policy IDs to destination IDs, then clear inline application IDs
        Update-GuidReferences -Node $p.Body -Map $groupMap
        Update-GuidReferences -Node $p.Body -Map $policyMap
        Clear-ApplicationIds -Body $p.Body -KeepIds $destGroupIds

        $dialogNote = ''
        try {
            $response = Invoke-CreateWithDialogFallback -Path "/Sets/$($destSet.Id)/Policies/Server" -Body $p.Body -Notes ([ref]$dialogNote)
            $newId = Get-NewObjectId -Response $response
            if ($newId) { $policyMap[$p.SourceId] = $newId }
            Write-Host "  [OK] Created $newId" -ForegroundColor Green
            $detail = (@($p.Note, $dialogNote) | Where-Object { $_ }) -join ' | '
            Add-ReportRow -Category 'Policy' -Name $p.Name -SourceId $p.SourceId -Result 'Created' -NewId $newId -Detail $detail
        }
        catch {
            Write-Host "  [ERROR] $($_.Exception.Message)" -ForegroundColor Red
            Add-ReportRow -Category 'Policy' -Name $p.Name -SourceId $p.SourceId -Result 'Error' -Detail $_.Exception.Message
        }
    }
}

#==============================================================================
# SUMMARY
#==============================================================================

$reportPath = Join-Path $outDir 'Report.csv'
$report | Export-Csv -Path $reportPath @CsvArgs

$created       = @($report | Where-Object { $_.Category -eq 'Policy' -and $_.Result -eq 'Created' }).Count
$groupsCreated = @($report | Where-Object { $_.Category -eq 'AppGroup' -and $_.Result -eq 'Created' }).Count
$updated       = @($report | Where-Object { $_.Result -eq 'Updated' }).Count
$skippedCount  = @($report | Where-Object { $_.Result -eq 'Skipped' }).Count
$errors        = @($report | Where-Object { $_.Result -eq 'Error' }).Count

Write-Host ""
Write-Banner "COPY COMPLETE"
Write-Host ""
Write-Host "  Policies created:            $created" -ForegroundColor Green
if ($groupsCreated -gt 0) { Write-Host "  Application groups created:  $groupsCreated" -ForegroundColor Green }
if ($copyAgentConfig) { Write-Host "  Agent configuration updated: $updated" -ForegroundColor Green }
Write-Host "  Skipped:                     $skippedCount" -ForegroundColor Gray
if ($errors -gt 0) {
    Write-Host "  Errors:                      $errors" -ForegroundColor Yellow
    foreach ($e in @($report | Where-Object { $_.Result -eq 'Error' })) {
        Write-Host "    - [$($e.Category)] $($e.Name)" -ForegroundColor Yellow
    }
}
Write-Host ""
Write-Host "  Report and exports: $outDir" -ForegroundColor Gray
Write-Host ""
Write-Host "Next step: review the new policies in the destination set's console and push" -ForegroundColor Yellow
Write-Host "active policies to agents when ready." -ForegroundColor Yellow

# Clear credentials from memory
$script:IdentityCredential = $null
$script:AccessToken = $null
[System.GC]::Collect()