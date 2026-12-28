# Entra ID Registration Cleanup for Jamf-managed Macs

Fixes Macs that are stuck with a stale or broken Microsoft Entra ID registration (Workplace Join, Company Portal, JamfAAD, Platform SSO), typically showing up as Conditional Access failures. The fix is a two-part solution:

| Component | Runs on | Purpose |
|---|---|---|
| [`EntraID_registration_cleanup.sh`](./EntraID_registration_cleanup.sh) | The Mac (root, via a Jamf Pro policy) | Wipes all local Entra registration artifacts, then calls the runbook through a webhook, reinstalls Company Portal and reboots the Mac. |
| [`Integrations_Jamf-Entra-ID-Device-Deregistration.ps1`](./Integrations_Jamf-Entra-ID-Device-Deregistration.ps1) | Azure Automation (PowerShell runbook) | Deletes the user's Platform SSO credentials and the stale Entra device object, and re-pushes the PSSO configuration profile through Jamf. |

---

## Quick Start (usage)

> Do the one-time setup below first (sections 1–6). After that, usage is a single step.

**To clean up a Mac:** run the Jamf policy that executes `EntraID_registration_cleanup.sh` on it (for example from Self Service). The user:

1. Sees a disclaimer dialog and clicks **Run** (or **Abort**, which exits without changing anything).
2. Watches a progress bar while the Mac is cleaned up (don't log out or shut down).
3. The Mac **restarts automatically** at the end and re-registers with Entra ID on the next login.

If the webhook to Azure fails (or no webhook URL was configured), the local cleanup still completes, but the script **skips the reboot and exits with an error**, so Jamf flags the policy as failed and you can re-run it.

---

## How It Works

```
Jamf policy ──► EntraID_registration_cleanup.sh (on the Mac)
                 1. Local cleanup: swcd reset, JamfAAD, Company Portal, keychain items,
                    WPJ certificates, Platform SSO
                 2. POST {computerName, computerSerial, computerUDID} ──► Azure Automation webhook
                                                                             │
                                  Runbook (.ps1) ◄───────────────────────────┘
                                   a. Parse and validate the webhook payload
                                   b. Read settings (Automation Variables) and secrets (Key Vault)
                                   c. Get a Jamf API token, look up the computer, and check that
                                      name, UDID and serial all match the payload
                                   d. Add then remove the computer in a Jamf static group
                                      (re-pushes the PSSO config profile)
                                   e. Find the Entra ID device object(s) with that name and their
                                      registered owner/users
                                   f. Delete those users' Platform SSO credentials for the device
                                   g. Delete the Entra ID device object(s)
                 3. Reinstall Company Portal (Jamf policy trigger), then reboot
```

### Device and user matching (important)

The runbook does **not** derive the user from the computer name, so any naming convention works. It uses Entra ID instead:

1. It finds the Entra device object(s) by exact display name, so the Mac's **ComputerName** (`scutil --get ComputerName`) must equal the computer name in Jamf and Entra.
2. It reads the device's **registered owners and registered users** to find the user(s).
3. It deletes the Platform SSO credentials of those users that belong to that device:
   - credentials linked to the device are matched by device object id (credentials linked to another device are never touched);
   - credentials with no device link are matched by exact device name, or when their name is empty.

If the device has no registered owner or user (for example, it was registered by an admin or is shared), the runbook logs a warning, skips the Platform SSO credential cleanup, and still deletes the Entra device.

---

## Setup (one time)

### 1. Microsoft Entra app registration (used by the runbook for Microsoft Graph)

1. **Entra admin center → App registrations → New registration** (single tenant). Copy the **Application (client) ID**.
2. **API permissions → Add → Microsoft Graph → Application permissions**, add and then **Grant admin consent**:

   | Permission | Used for |
   |---|---|
   | `UserAuthenticationMethod.ReadWrite.All` | List and delete a user's Platform SSO credentials |
   | `Device.ReadWrite.All` | Find the Entra device, read its registered owner/users, and delete it |

3. **Certificates & secrets → New client secret.** Copy the secret value now; it is shown only once.
4. Only if device owners can be administrators: assign the app's service principal the **Privileged Authentication Administrator** role. Without it, Entra refuses to change the authentication methods of admin accounts.

### 2. Jamf Pro

1. **Settings → System → API roles and clients → API role**, with these privileges:
   - Read Computers
   - Read Static Computer Groups
   - Update Static Computer Groups
2. **API clients → New**, assigned that role. Enable it and copy the **Client ID** and **Client Secret**.
3. Create an empty **static computer group** (default name: `Remove PSSO [API Automation]`, or any name you set in `Jamf-Static-Group-Name`).
4. Set the scope of your **Platform SSO / Extensible SSO configuration profile** so that this static group is **excluded**. The runbook adds the Mac to the group and then removes it again, so Jamf removes and re-installs the profile.
5. Create these two **policies** in Jamf Pro. The Mac script calls them by custom trigger, so each one needs its own **Custom** trigger. Choose the trigger names yourself and pass them to the script (see section 6):

   | Policy | Purpose | Script parameter |
   |---|---|---|
   | **Company Portal install** | Installs Microsoft Company Portal (for example a PKG payload). The script runs it near the end, after the local cleanup. | `$5` |
   | **swiftDialog install** | Installs [swiftDialog](https://github.com/swiftDialog/swiftDialog) (`/usr/local/bin/dialog`), used for the prompts and progress bar. It only runs if swiftDialog is missing on the Mac. | `$6` |

   For both policies: **Trigger = Custom** (enter your trigger name), **Execution Frequency = Ongoing**, and scope them to the same Macs as the cleanup policy. The script runs `jamf policy -event <your trigger>`, so the policy only needs the custom trigger. It must not depend on Self Service.

### 3. Azure Key Vault

Create (or choose) a Key Vault and add two secrets:

| Secret | Value | Default name |
|---|---|---|
| Entra app client secret | Secret from step 1.3 | `Jamf-Entra-Cleanup-Entra-App-Secret` |
| Jamf API client secret | Secret from step 2.2 | `Jamf-Entra-Cleanup-Jamf-API-Secret` |

You can use other secret names. If you do, set the `KeyVault-Entra-Secret-Name` and `KeyVault-Jamf-Secret-Name` Automation Variables (see below).

### 4. Azure Automation account

1. Create an Automation account and enable its **System-assigned managed identity**.
2. Give that identity:
   - **Key Vault Secrets User** on the Key Vault (or **Get** on secrets, if the vault uses access policies).
   - **Reader** on the subscription (needed by `Connect-AzAccount -Identity -Subscription`).
3. **Modules**: import these into the Automation account (PowerShell 7.x runtime):
   `Az.Accounts`, `Az.KeyVault`, `Az.Resources`, `Az.Automation`, `Microsoft.Graph.Authentication`, `Microsoft.Graph.Identity.DirectoryManagement`.
4. **Shared Resources → Variables**: create the variables below.

#### Automation Variables

| Variable | Required | Default | Description |
|---|---|---|---|
| `Jamf-URI` | Yes | – | Jamf Pro base URL, e.g. `https://yourcompany.jamfcloud.com` |
| `Jamf-API-Client-Id` | Yes | – | Jamf API client ID (step 2.2) |
| `Entra-App-Client-Id` | Yes | – | Entra app (client) ID (step 1.1) |
| `KeyVault-Name` | Yes | – | Name of the Key Vault holding the two secrets |
| `Azure-Subscription` | No | managed identity default | Subscription to select after sign-in |
| `Jamf-Static-Group-Name` | No | `Remove PSSO [API Automation]` | Static group used to re-push the PSSO profile |
| `Static-Group-Wait-Seconds` | No | `10` | Seconds the Mac stays in the group before it is removed |
| `Log-Path` | No | none | Folder for a local log file (hybrid worker only); otherwise logs go to the job streams |
| `KeyVault-Entra-Secret-Name` | No | `Jamf-Entra-Cleanup-Entra-App-Secret` | Key Vault secret name for the Entra app secret |
| `KeyVault-Jamf-Secret-Name` | No | `Jamf-Entra-Cleanup-Jamf-API-Secret` | Key Vault secret name for the Jamf API secret |

The variable *names* themselves can be changed in the `$settingNames` map in the *Main* region of the `.ps1`.

### 5. Import the runbook and create the webhook

1. **Runbooks → Create a runbook** → type **PowerShell**, runtime **7.x**. Paste the contents of `Integrations_Jamf-Entra-ID-Device-Deregistration.ps1`, then **Save** and **Publish**.
2. **Webhooks → Add webhook**. Copy the **URL immediately**; it is shown only once and works as a password. Set an expiry date and put it in your calendar to rotate it.
3. Test the runbook in the **Test pane** (use a test Mac). The `WebhookData` parameter takes:

   ```json
   {
     "WebhookName": "test",
     "RequestHeader": {},
     "RequestBody": "{\"computerName\":\"jdoe-macOS\",\"computerUDID\":\"AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE\",\"computerSerial\":\"C02XXXXXXXXX\"}"
   }
   ```

### 6. Jamf Pro policy for the Mac script

1. **Settings → Computer management → Scripts → New**. Upload `EntraID_registration_cleanup.sh`, set **Priority: After**, and label the parameters:
   - **Parameter 4:** Azure Automation webhook URL (required).
   - **Parameter 5:** Custom trigger of the Company Portal install policy (**required**, from step 2.5).
   - **Parameter 6:** Custom trigger of the swiftDialog install policy (**required**, from step 2.5).

   If parameter 5 or 6 is empty, the script exits before changing anything.
2. **Computers → Policies → New**: add the script, enter the parameter values, and set the trigger (for example **Self Service**). Scope it to the Macs you want to be able to fix.
3. Test the script first on a test Mac by setting `TEST_MODE=true` near the top of the script. Destructive steps are then only logged, and the Mac is not rebooted. Set it back to `false` for production.

---

## Webhook payload

The Mac script sends this automatically. The values come from the Mac itself.

```json
{
  "computerName": "jdoe-macOS",
  "computerUDID": "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee",
  "computerSerial": "C02XXXXXXX"
}
```

All three fields are required. The runbook refuses to proceed if they do not match the Jamf record for that computer name.

---

## Logs and troubleshooting

| Where | What |
|---|---|
| Mac: `/var/log/system.log` (tag `WPJ-Cleanup`) and the Jamf policy log | Local cleanup steps and the webhook result |
| Azure Automation → Runbook → Jobs → Output/Warnings/Errors | Runbook steps, prefixed `[WebhookParser]`, `[JamfValidation]`, `[PlatformCredentials]`, `[EntraID]`, and so on |
| `Log-Path` (optional) | Same runbook log as a file |

| Symptom | Likely cause |
|---|---|
| Mac script ends with "webhook did not succeed" | Webhook URL missing, expired or wrong in parameter `$4`, or no network |
| Webhook returns HTTP 2xx but nothing is deleted | The webhook only *queues* the job. Check the runbook job for errors. |
| `Required Automation Variable '…' is missing or empty` | A required variable (table above) is not set |
| `Computer '…' not found in Jamf` / `Validation FAILED` | The Mac's ComputerName differs from the Jamf record, or the UDID/serial don't match |
| `Static group '…' not found` | The group name in `Jamf-Static-Group-Name` doesn't exist in Jamf |
| 401/403 from Graph | Admin consent not granted, or the secret is wrong or expired |
| Cannot read Key Vault secrets | The managed identity is missing **Key Vault Secrets User** |
| Platform SSO credentials not removed | The Entra device has no registered owner/user (see *Device and user matching*), the Entra device name differs from the Jamf computer name, or the credential is linked to a different device or has a different name |

## Security notes

- Nothing sensitive is stored in the scripts: secrets live in Key Vault and settings in Automation Variables.
- Treat the webhook URL as a secret. It lets anyone who has it trigger deletions. Use an expiry date, rotate it regularly, and don't commit it to source control.
- The runbook checks the name, UDID and serial against Jamf before it deletes anything, but the webhook itself is not authenticated beyond the URL.
- Give the Entra app and the Jamf API client only the permissions listed above.
- Rotate the client secrets before they expire. An expired secret shows up as a 401 error.

## Requirements summary

- Jamf Pro with API roles and clients (OAuth client credentials)
- Azure subscription with Automation, Key Vault and a managed identity
- Microsoft Entra ID tenant with permission to grant admin consent
- macOS devices managed by Jamf Pro (script runs as root); [swiftDialog](https://github.com/swiftDialog/swiftDialog) is installed automatically through your swiftDialog install policy (parameter `$6`) if it is missing

## License

Copyright (c) 2026 Kiril Rakov. This project is licensed under the [MIT License](./LICENSE). Include the copyright and permission notices when distributing copies or substantial portions of the software.

## Disclaimer

These scripts are provided “as is,” without express or implied warranties, including warranties of merchantability, fitness for a particular purpose, and non-infringement.

To the fullest extent permitted by applicable law, the author disclaims liability for damages arising from the use, modification, deployment, or inability to use these scripts, including data loss, system failures, unintended restarts, deletion of Microsoft Entra ID device objects or authentication methods, loss of access to corporate resources, service interruptions, and business disruption.

**Use at your own risk.** These scripts delete data on the Mac and in your Microsoft Entra ID tenant, and the Mac script restarts the device. You are responsible for reviewing and testing them in a non-production environment (for example with test mode enabled and a test device) before deployment, and for complying with applicable laws and your organization's policies.

Compatibility with current or future versions of macOS, Jamf Pro, swiftDialog, Microsoft Entra ID, Microsoft Graph, and Azure Automation is not guaranteed. The author has no obligation to provide maintenance, updates, or technical support.

---

*Script author: Kiril Rakov*