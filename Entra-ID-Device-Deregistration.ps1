using module Az.Automation
using module Az.Accounts
using module Az.KeyVault
using module Az.Resources
using module Microsoft.Graph.Authentication
using module Microsoft.Graph.Identity.DirectoryManagement

<#
.SYNOPSIS
    Azure Automation runbook: when a Mac is removed/retired in Jamf Pro, clean up its Entra ID
    footprint (Platform SSO credentials + the Entra device object).

.DESCRIPTION
    Triggered by a Jamf Pro webhook (JSON body with computerName, computerUDID, computerSerial).
    Flow: parse webhook -> validate computer in Jamf -> toggle Jamf static group membership
    (used to remove the PSSO configuration) -> look up the Entra ID device object(s) by name ->
    delete the Platform SSO credentials of the device's registered owner/users (matched by device
    object id, so no computer naming convention is needed) -> delete the Entra ID device object(s).

    ALL environment-specific values are read from Azure Automation Variables (names below),
    and secrets are read from Azure Key Vault. Nothing is hardcoded.

    Required Automation Variables (names can be changed in the $settingNames map in Main):
      Jamf-URI                    Jamf Pro base URL, e.g. https://yourcompany.jamfcloud.com
      Jamf-API-Client-Id          Jamf Pro API client (OAuth client credentials) ID
      Entra-App-Client-Id         Entra app registration (client) ID used for Microsoft Graph
      KeyVault-Name               Name of the Azure Key Vault that stores the two secrets
    Optional Automation Variables:
      Azure-Subscription          Subscription to select after Connect-AzAccount (default: MI default)
      Jamf-Static-Group-Name      Jamf static computer group used to trigger PSSO removal
                                  (default: 'Remove PSSO [API Automation]')
      Static-Group-Wait-Seconds   Seconds to keep the computer in the group (default: 10)
      Log-Path                    Folder for a local log file (default: none; logs go to job streams)
      KeyVault-Entra-Secret-Name  Key Vault secret holding the Entra app client secret
                                  (default: 'Jamf-Entra-Cleanup-Entra-App-Secret')
      KeyVault-Jamf-Secret-Name   Key Vault secret holding the Jamf API client secret
                                  (default: 'Jamf-Entra-Cleanup-Jamf-API-Secret')

    Permissions:
      Managed Identity   : 'Key Vault Secrets User' on the vault (and read access to the subscription)
      Entra app (Graph)  : Device.ReadWrite.All, UserAuthenticationMethod.ReadWrite.All (application)
      Jamf API client    : read computers, read/update static computer groups
#>

param (
    [object]$WebhookData
)

#region Functions

function Write-RunbookLog {
    param (
        [Parameter(Mandatory)][string]$Text,
        [ValidateSet('Info', 'Warning', 'Error')][string]$Level = 'Info'
    )

    $line = "{0:yyyy-MM-dd HH:mm:ss} [{1}] {2}" -f (Get-Date), $Level.ToUpper(), $Text
    if ($script:logFile) {
        try { Add-Content -Path $script:logFile -Value $line -ErrorAction Stop }
        catch { Write-Warning "Failed to write to log file '$script:logFile': $($_)" }
    }

    switch ($Level) {
        'Info'    { Write-Output $line }
        'Warning' { Write-Warning $Text }
        'Error'   { throw $Text }
    }
}

function Get-RunbookSetting {
    param (
        [Parameter(Mandatory)][string]$Name,
        [string]$Default,
        [switch]$Required
    )

    $value = $null
    try { $value = Get-AutomationVariable -Name $Name -ErrorAction Stop } catch { }

    if ([string]::IsNullOrWhiteSpace([string]$value)) {
        if ($Required) {
            Write-RunbookLog -Text "[Config] Required Automation Variable '$Name' is missing or empty" -Level Error
        }
        return $Default
    }
    return $value
}

function Import-RunbookSettings {
    param ([hashtable]$Names)

    $script:jamfURI              = (Get-RunbookSetting -Name $Names.JamfUri -Required).TrimEnd('/')
    $script:jamfAPIClientId      = Get-RunbookSetting -Name $Names.JamfApiClientId -Required
    $script:appClientID          = Get-RunbookSetting -Name $Names.EntraAppClientId -Required
    $script:keyVaultName         = Get-RunbookSetting -Name $Names.KeyVaultName -Required
    $script:subscription         = Get-RunbookSetting -Name $Names.Subscription
    $script:jamfStaticGroupName  = Get-RunbookSetting -Name $Names.JamfStaticGroupName -Default 'Remove PSSO [API Automation]'
    $script:staticGroupWaitSec   = [int](Get-RunbookSetting -Name $Names.StaticGroupWaitSeconds -Default '10')
    $script:entraSecretName      = Get-RunbookSetting -Name $Names.KeyVaultEntraSecretName -Default 'Jamf-Entra-Cleanup-Entra-App-Secret'
    $script:jamfSecretName       = Get-RunbookSetting -Name $Names.KeyVaultJamfSecretName -Default 'Jamf-Entra-Cleanup-Jamf-API-Secret'

    $logDir = Get-RunbookSetting -Name $Names.LogPath
    if ($logDir) {
        $null = New-Item -ItemType Directory -Path $logDir -Force -ErrorAction Stop
        $script:logFile = Join-Path $logDir ("Jamf-Delete-Entra-Device_{0:yyyyMMdd_HHmmss}.log" -f (Get-Date))
    }
}

function Invoke-WebhookParser {

    if (-not $WebhookData) {
        Write-RunbookLog -Text "[WebhookParser] No WebhookData received — cannot proceed without webhook input" -Level Error
    }

    if (-not $WebhookData.RequestBody) {
        Write-RunbookLog -Text "[WebhookParser] WebhookData.RequestBody is empty" -Level Error
    }

    Write-RunbookLog -Text "[WebhookParser] Parsing webhook payload"
    try {
        $payload = $WebhookData.RequestBody | ConvertFrom-Json -ErrorAction Stop
    }
    catch {
        Write-RunbookLog -Text "[WebhookParser] Failed to parse webhook body as JSON: $($_)" -Level Error
    }

    $requiredFields = @('computerName', 'computerUDID', 'computerSerial')
    $missingFields = $requiredFields | Where-Object { -not $payload.$_ }
    if ($missingFields) {
        Write-RunbookLog -Text "[WebhookParser] Missing required fields in webhook payload: $($missingFields -join ', ')" -Level Error
    }

    $script:computerName   = $payload.computerName
    $script:computerUDID   = $payload.computerUDID
    $script:computerSerial = $payload.computerSerial

    Write-RunbookLog -Text "[WebhookParser] Parsed — Name: $script:computerName | UDID: $script:computerUDID | Serial: $script:computerSerial"
}

function Connect-AzureAndGetSecret {
    Write-RunbookLog -Text "[ConnectAzAccount] Connecting to Azure using Managed Identity"
    if ($script:subscription) {
        $null = Connect-AzAccount -Identity -Subscription $script:subscription -ErrorAction Stop
    }
    else {
        $null = Connect-AzAccount -Identity -ErrorAction Stop
    }
    Write-RunbookLog -Text "[ConnectAzAccount] Successfully connected to Azure"
    $script:appSecret = (Get-AzKeyVaultSecret -VaultName $script:keyVaultName -Name $script:entraSecretName -ErrorAction Stop).SecretValue
    $script:jamfAPISecret = (Get-AzKeyVaultSecret -VaultName $script:keyVaultName -Name $script:jamfSecretName -ErrorAction Stop).SecretValue
    $script:tenantId = (Get-AzContext -ErrorAction Stop).Tenant.Id
    Write-RunbookLog -Text "[ConnectAzAccount] Successfully fetched secrets from KeyVault. TenantId: $script:tenantId"
}

function New-JamfToken {
    Write-RunbookLog -Text "[New-JamfToken] Creating JAMF API Bearer Token"
    $BSTR = [System.Runtime.InteropServices.Marshal]::SecureStringToBSTR($script:jamfAPISecret)
    $plainJamfAPISecret = [System.Runtime.InteropServices.Marshal]::PtrToStringAuto($BSTR)
    [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($BSTR)
    $body = @{
        client_id     = $script:jamfAPIClientId
        client_secret = $plainJamfAPISecret
        grant_type    = "client_credentials"
    }
    $response = Invoke-RestMethod -Uri "$jamfURI/api/oauth/token" -Method Post -Body $body -ContentType "application/x-www-form-urlencoded" -ErrorAction Stop
    $script:authHeader = @{Authorization = "Bearer $($response.access_token)" }
    Write-RunbookLog -Text "[New-JamfToken] Successfully created Jamf Bearer Token"
}

function Get-JamfComputer {
    param ([string]$computerName)

    Write-RunbookLog -Text "[JamfValidation] Looking up computer '$computerName' in Jamf"
    $headers = @{accept = "application/json" }
    $headers += $script:authHeader
    try {
        $encodedName = [System.Uri]::EscapeDataString($computerName)
        $response = Invoke-RestMethod -Uri "$jamfURI/JSSResource/computers/name/$encodedName" -Method GET -Headers $headers -ErrorAction Stop
        $script:jamfComputer = $response.computer.general
    }
    catch {
        Write-RunbookLog -Text "[JamfValidation] Computer '$computerName' not found in Jamf: $($_)" -Level Error
    }
}

function Update-JamfStaticGroupMembership {
    param (
        [string]$GroupName,
        [string]$SerialNumber,
        [string]$ComputerName
    )

    Write-RunbookLog -Text "[JamfStaticGroup] Looking up static group '$GroupName'"
    $headers = @{accept = "application/json" }
    $headers += $script:authHeader

    try {
        $encodedGroupName = [System.Uri]::EscapeDataString($GroupName)
        $groupResponse = Invoke-RestMethod -Uri "$jamfURI/JSSResource/computergroups/name/$encodedGroupName" -Method GET -Headers $headers -ErrorAction Stop
        $groupId = $groupResponse.computer_group.id
    }
    catch {
        Write-RunbookLog -Text "[JamfStaticGroup] Static group '$GroupName' not found in Jamf: $($_)" -Level Error
    }

    $addXmlBody = "<?xml version=`"1.0`" encoding=`"UTF-8`"?><computer_group><computer_additions><computer><serial_number>$SerialNumber</serial_number></computer></computer_additions></computer_group>"
    Write-RunbookLog -Text "[JamfStaticGroup] Adding computer '$ComputerName' (serial: $SerialNumber) to static group '$GroupName' (group ID $groupId)"
    Invoke-RestMethod -Uri "$jamfURI/JSSResource/computergroups/id/$groupId" -Method PUT -Body $addXmlBody -ContentType "text/xml" -Headers $script:authHeader -ErrorAction Stop

    Write-RunbookLog -Text "[JamfStaticGroup] Waiting $script:staticGroupWaitSec seconds before removing computer '$ComputerName' from static group '$GroupName'"
    Start-Sleep -Seconds $script:staticGroupWaitSec

    $removeXmlBody = "<?xml version=`"1.0`" encoding=`"UTF-8`"?><computer_group><computer_deletions><computer><serial_number>$SerialNumber</serial_number></computer></computer_deletions></computer_group>"
    Write-RunbookLog -Text "[JamfStaticGroup] Removing computer '$ComputerName' (serial: $SerialNumber) from static group '$GroupName'"
    Invoke-RestMethod -Uri "$jamfURI/JSSResource/computergroups/id/$groupId" -Method PUT -Body $removeXmlBody -ContentType "text/xml" -Headers $script:authHeader -ErrorAction Stop
    Write-RunbookLog -Text "[JamfStaticGroup] Successfully added and removed computer '$ComputerName' from static group '$GroupName'"
}

function Confirm-JamfComputer {
    param (
        [psobject]$JamfRecord,
        [string]$ExpectedName,
        [string]$ExpectedUDID,
        [string]$ExpectedSerial
    )

    Write-RunbookLog -Text "[JamfValidation] Jamf record - Name: $($JamfRecord.name) | UDID: $($JamfRecord.udid) | Serial: $($JamfRecord.serial_number)"
    Write-RunbookLog -Text "[JamfValidation] Expected   - Name: $ExpectedName | UDID: $ExpectedUDID | Serial: $ExpectedSerial"

    $validationErrors = @()
    if ($JamfRecord.name -ne $ExpectedName) { $validationErrors += "Name mismatch: Jamf='$($JamfRecord.name)' vs Expected='$ExpectedName'" }
    if ($JamfRecord.udid -ne $ExpectedUDID) { $validationErrors += "UDID mismatch: Jamf='$($JamfRecord.udid)' vs Expected='$ExpectedUDID'" }
    if ($JamfRecord.serial_number -ne $ExpectedSerial) { $validationErrors += "Serial mismatch: Jamf='$($JamfRecord.serial_number)' vs Expected='$ExpectedSerial'" }

    if ($validationErrors.Count -gt 0) {
        $errorMsg = $validationErrors -join "; "
        Write-RunbookLog -Text "[JamfValidation] Validation FAILED: $errorMsg" -Level Error
    }

    Write-RunbookLog -Text "[JamfValidation] All 3 parameters validated successfully"
}

function Connect-GraphWithAppSecret {
    Write-RunbookLog -Text "[Graph] Connecting to Microsoft Graph (ClientId: $appClientID)"
    $mgCredential = New-Object System.Management.Automation.PSCredential($appClientID, $appSecret)
    Connect-MgGraph -TenantId $tenantId -ClientSecretCredential $mgCredential -NoWelcome -ErrorAction Stop
}

function Find-EntraDeviceByName {
    param ([string]$DeviceName)

    Write-RunbookLog -Text "[EntraID] Searching for device '$DeviceName' in Entra ID"
    # Single quotes must be doubled in an OData string literal (e.g. "John's MacBook")
    $odataName = $DeviceName.Replace("'", "''")
    $script:entraDevices = @(Get-MgDevice -Filter "displayName eq '$odataName'" -All -ErrorAction Stop)
    Write-RunbookLog -Text "[EntraID] Graph query returned $($script:entraDevices.Count) device(s) matching name '$DeviceName'"
}

function Remove-EntraDevice {
    param (
        [string]$DeviceName,
        [object[]]$Devices
    )

    $entraDevice = @($Devices)

    if (-not $entraDevice) {
        Write-RunbookLog -Text "[EntraID] Device '$DeviceName' not found in Entra ID — already removed or never registered. Skipping deletion."
        return
    }

    if ($entraDevice.Count -gt 1) {
        Write-RunbookLog -Text "[EntraID] Found $($entraDevice.Count) devices with name '$DeviceName'. Deleting all matches."
    }

    $failedDeletions = @()
    foreach ($device in $entraDevice) {
        Write-RunbookLog -Text "[EntraID] Deleting device '$($device.DisplayName)' with ObjectId: $($device.Id)"
        try {
            Remove-MgDevice -DeviceId $device.Id -ErrorAction Stop
            Write-RunbookLog -Text "[EntraID] Successfully deleted device '$($device.DisplayName)' (ObjectId: $($device.Id)) from Entra ID"
        }
        catch {
            Write-RunbookLog -Text "[EntraID] Failed to delete device '$($device.DisplayName)' (ObjectId: $($device.Id)): $($_)" -Level Warning
            $failedDeletions += $device.Id
        }
    }

    if ($failedDeletions.Count -gt 0) {
        Write-RunbookLog -Text "[EntraID] $($failedDeletions.Count) of $($entraDevice.Count) device(s) could not be deleted. Failed ObjectIds: $($failedDeletions -join ', ')" -Level Error
    }

    Write-RunbookLog -Text "[EntraID] All $($entraDevice.Count) device(s) named '$DeviceName' deleted from Entra ID"
}

function Remove-UserPlatformCredentials {
    param (
        [string]$DeviceName,
        [object[]]$Devices
    )

    $deviceIds = @($Devices | ForEach-Object { $_.Id })
    $deviceGuids = @($Devices | ForEach-Object { $_.DeviceId } | Where-Object { $_ })
    if (-not $deviceIds) {
        Write-RunbookLog -Text "[PlatformCredentials] No Entra device for '$DeviceName' — cannot determine the user. Skipping platform credential cleanup" -Level Warning
        return
    }

    # The users tied to the device (registered owners/users) come from Entra, so the computer name needs no naming convention.
    $users = @{}
    foreach ($deviceId in $deviceIds) {
        foreach ($relation in 'registeredOwners', 'registeredUsers') {
            try {
                $response = Invoke-MgGraphRequest -Method GET -Uri "https://graph.microsoft.com/v1.0/devices/$deviceId/$relation" -ErrorAction Stop
            }
            catch {
                Write-RunbookLog -Text "[PlatformCredentials] Failed to read $relation of device $deviceId : $($_)" -Level Warning
                continue
            }
            foreach ($entry in @($response.value)) {
                if ($entry.'@odata.type' -eq '#microsoft.graph.user') { $users[$entry.id] = $entry.userPrincipalName }
            }
        }
    }

    if ($users.Count -eq 0) {
        Write-RunbookLog -Text "[PlatformCredentials] Device '$DeviceName' has no registered owner or user in Entra ID. Skipping platform credential cleanup" -Level Warning
        return
    }

    Write-RunbookLog -Text "[PlatformCredentials] Users tied to device '$DeviceName': $($users.Values -join ', ')"

    $failedDeletions = @()
    foreach ($userId in $users.Keys) {
        $userLabel = "$($users[$userId]) ($userId)"
        Write-RunbookLog -Text "[PlatformCredentials] Fetching platform credentials for user '$userLabel'"
        try {
            $response = Invoke-MgGraphRequest -Method GET -Uri "https://graph.microsoft.com/v1.0/users/$userId/authentication/platformCredentialMethods?`$expand=device" -ErrorAction Stop
        }
        catch {
            Write-RunbookLog -Text "[PlatformCredentials] Failed to retrieve platform credentials for '$userLabel': $($_)" -Level Warning
            continue
        }

        # Match on the Entra device (object id, or device-id GUID as a fallback) so other devices of the same user are never touched.
        # Credentials with no device link fall back to the old rule: exact displayName match, or an empty displayName (some PSSO entries register without one).
        $matchingCredentials = @($response.value | Where-Object {
            if ($_.device.id) { $_.device.id -in $deviceIds -or ($_.device.deviceId -and $_.device.deviceId -in $deviceGuids) }
            else { $_.displayName -eq $DeviceName -or [string]::IsNullOrEmpty($_.displayName) }
        })

        if ($matchingCredentials.Count -eq 0) {
            Write-RunbookLog -Text "[PlatformCredentials] No platform credentials for device '$DeviceName' found for user '$userLabel'"
            continue
        }

        Write-RunbookLog -Text "[PlatformCredentials] Found $($matchingCredentials.Count) credential(s) for device '$DeviceName' and user '$userLabel'"

        foreach ($cred in $matchingCredentials) {
            Write-RunbookLog -Text "[PlatformCredentials] Deleting credential '$($cred.displayName)' (ID: $($cred.id))"
            try {
                $null = Invoke-MgGraphRequest -Method DELETE -Uri "https://graph.microsoft.com/v1.0/users/$userId/authentication/platformCredentialMethods/$($cred.id)" -ErrorAction Stop
                Write-RunbookLog -Text "[PlatformCredentials] Successfully deleted credential '$($cred.displayName)' (ID: $($cred.id))"
            }
            catch {
                Write-RunbookLog -Text "[PlatformCredentials] Failed to delete credential '$($cred.displayName)' (ID: $($cred.id)): $($_)" -Level Warning
                $failedDeletions += $cred.id
            }
        }
    }

    if ($failedDeletions.Count -gt 0) {
        Write-RunbookLog -Text "[PlatformCredentials] $($failedDeletions.Count) credential(s) could not be deleted. Failed IDs: $($failedDeletions -join ', ')"
    }

    Write-RunbookLog -Text "[PlatformCredentials] Platform credential cleanup completed for device '$DeviceName'"
}

#endregion Functions

#region Main

### Configuration ###
# Names of the Azure Automation Variables this runbook reads. Rename them here to match your environment.
[hashtable]$settingNames = @{
    JamfUri                = 'Jamf-URI'
    JamfApiClientId        = 'Jamf-API-Client-Id'
    EntraAppClientId       = 'Entra-App-Client-Id'
    KeyVaultName           = 'KeyVault-Name'
    Subscription           = 'Azure-Subscription'
    JamfStaticGroupName    = 'Jamf-Static-Group-Name'
    StaticGroupWaitSeconds = 'Static-Group-Wait-Seconds'
    LogPath                = 'Log-Path'
    KeyVaultEntraSecretName = 'KeyVault-Entra-Secret-Name'
    KeyVaultJamfSecretName  = 'KeyVault-Jamf-Secret-Name'
}

### References ###
[hashtable]$authHeader = $null

# Execute
Import-RunbookSettings -Names $settingNames
Write-RunbookLog -Text "Runbook starts"
Invoke-WebhookParser
Connect-AzureAndGetSecret
New-JamfToken
Get-JamfComputer -computerName $computerName
Confirm-JamfComputer -JamfRecord $jamfComputer -ExpectedName $computerName -ExpectedUDID $computerUDID -ExpectedSerial $computerSerial
Update-JamfStaticGroupMembership -GroupName $jamfStaticGroupName -SerialNumber $computerSerial -ComputerName $computerName
Connect-GraphWithAppSecret
Find-EntraDeviceByName -DeviceName $computerName
Remove-UserPlatformCredentials -DeviceName $computerName -Devices $entraDevices
Remove-EntraDevice -DeviceName $computerName -Devices $entraDevices

Write-RunbookLog -Text "Runbook completed"

#endregion Main
