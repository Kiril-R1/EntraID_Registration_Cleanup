#!/bin/zsh

# =============================================================================
# Script:      EntraID_registration_cleanup.sh
# Description: Performs a full cleanup of Workplace Join (WPJ), JamfAAD, and
#              Company Portal artifacts on macOS to resolve Conditional Access
#              issues caused by a stale or broken Entra ID device registration.
#
# What it does (in order):
#   1. Identifies the currently logged-in user
#   2. Collects existing WPJ certificate SHA-1 hashes from the keychain
#   3. Prompts user to confirm cleanup (exits if aborted)
#   4. Resets Shared Web Credentials daemon/state to clear cached auth artifacts
#   5. Kills Company Portal, Intune, and JamfAAD processes
#   6. Cleans up JamfAAD keychain items and local state
#   7. Fully uninstalls Company Portal and all related LaunchAgents/daemons,
#      containers, caches, preferences, and MSAL token caches
#   8. Removes all WPJ/Microsoft Identity keychain items
#   9. Deletes WPJ certificates (MS-ORGANIZATION-ACCESS) from the keychain
#  10. Verifies no WPJ certificates remain
#  11. Resets Platform SSO (Entra ID registration via app-sso)
#  12. Sends a webhook to trigger an Azure Automation runbook that deletes the
#      stale Entra ID device object and re-pushes the PSSO configuration profile via JAMF Pro API
#  13. Reinstalls Company Portal via the Jamf policy custom trigger passed as
#      script parameter $5
#
# Requirements:
#   - Must run as root (e.g. via Jamf Pro script)
#   - Jamf binary at /usr/local/bin/jamf
#   - Azure Automation webhook URL must be valid and unexpired (passed as script parameter $4)
#   - Two Jamf Pro policies with custom triggers must exist (see the comment above the variables)
#
# Usage:        Deploy via Jamf Pro as a root-level script
# Parameters:   $4 - Azure Automation webhook URL (required for Entra device-object deletion)
#               $5 - Custom trigger of the policy that (re)installs Company Portal (required)
#               $6 - Custom trigger of the policy that installs swiftDialog (required)
# Logs:         /var/log/system.log (tag: WPJ-Cleanup) and console stdout
# =============================================================================

# Created by Kiril Rakov | Version 2.0
# Update: 18 June 2026 - Resets Shared Web Credentials daemon/state to clear cached auth artifacts that could interfere with the cleanup.


LOG_TAG="WPJ-Cleanup"
WEBHOOK_URL="$4"

# Jamf policies you must create (Trigger: "Custom", Execution Frequency: "Ongoing", scoped to
# the target Macs). Pass each policy's custom trigger name as the matching script parameter:
#   $5 - Company Portal install policy: installs Microsoft Company Portal (e.g. a PKG payload).
#   $6 - swiftDialog install policy: installs swiftDialog (/usr/local/bin/dialog), which is
#        used for the user prompts and progress bar. Only runs if swiftDialog is missing.
COMPANY_PORTAL_INSTALL_TRIGGER="$5"
SWIFT_DIALOG_INSTALL_TRIGGER="$6"

JAMF_BIN="/usr/local/bin/jamf"
DIALOG_BIN="/usr/local/bin/dialog"
DIALOG_CMD_FILE="/var/tmp/entra_cleanup_dialog.log"
DIALOG_PID=""

# Total number of progress steps shown in the swiftDialog progress bar
PROGRESS_TOTAL=10

# Test mode: when set to true, destructive steps are simulated (logged) but never executed,
# and the final reboot is skipped. Keep false for production.
TEST_MODE=false

# Set to true if the Entra device-object deletion webhook does not succeed. Checked at the
# end so the script still completes all local cleanup but exits non-zero (no reboot).
WEBHOOK_FAILED=false

#####################################

log_msg() {
    echo "[$LOG_TAG] $1"
    /usr/bin/logger -t "$LOG_TAG" "$1"
}

try() { "$@" 2>/dev/null || true; }

# In test mode, log the simulated action and signal the caller to skip execution.
# Usage: test_skip "description of action" && return 0
test_skip() {
    if [[ "$TEST_MODE" == "true" ]]; then
        log_msg "TEST MODE: simulating (not executing) — $1"
        return 0
    fi
    return 1
}

platform_sso_device_registered() {
    command -v app-sso >/dev/null 2>&1 || return 1
    app-sso platform -s 2>/dev/null | grep -Eq '"registrationCompleted"[[:space:]]*:[[:space:]]*true'
}

platform_sso_user_registered() {
    command -v app-sso >/dev/null 2>&1 || return 1
    app-sso platform -s 2>/dev/null | grep -Eq '"state"[[:space:]]*:[[:space:]]*"POUserStateNormal \(0\)"'
}

delete_all_keychain_items() {
    local flag="$1" value="$2"
    while su "$currentuser" -c "security delete-generic-password $flag '$value'" 2>/dev/null; do :; done
}

# Parse `security find-certificate -a -Z` output and print the SHA-1 hash of
# every WPJ (MS-ORGANIZATION-ACCESS) certificate, one per line.
extract_wpj_hashes() {
    awk '
        /^SHA-1 hash:/ { hash = $3 }
        /MS-ORGANIZATION-ACCESS/ { if (hash) { print hash; hash = "" } }
    '
}

################################
check_swift_dialog() {
    if [[ ! -x "${DIALOG_BIN}" ]]; then
        echo "Error: swiftDialog is not installed at ${DIALOG_BIN}"
        echo "Installing swiftDialog..."
        if "$JAMF_BIN" policy -event "$SWIFT_DIALOG_INSTALL_TRIGGER"; then
            echo "swiftDialog installed successfully"
        else
            echo "Failed to install swiftDialog"
            exit 1
        fi
        # Verify installation succeeded
        if [[ ! -x "${DIALOG_BIN}" ]]; then
            echo "Error: swiftDialog installation failed"
            exit 1
        fi
    fi
}


get_current_user() {
    currentuser=$(/usr/bin/stat -f "%Su" /dev/console)
    if [[ "$currentuser" == "root" || "$currentuser" == "loginwindow" || -z "$currentuser" ]]; then
        log_msg "No user logged in. Exiting."
        exit 1
    fi
    currentuser_uid=$(id -u "$currentuser")
    log_msg "Running WPJ/jamfAAD cleanup for user: $currentuser (UID: $currentuser_uid)"
}

# Run swiftDialog in the logged-in user's GUI session (script runs as root via Jamf)
run_dialog() {
    launchctl asuser "$currentuser_uid" sudo -u "$currentuser" "$DIALOG_BIN" "$@"
}

# Show the disclaimer with Run / Abort. Exit cleanly if the user aborts.
show_disclaimer() {
    run_dialog \
        --title "Entra ID Registration Cleanup" \
        --icon caution \
        --overlayicon warning \
        --message "This tool will completely remove this device's Workplace Join, JamfAAD, Company Portal, and Platform SSO (Entra ID) registration, then re-trigger registration.

**What to expect:**
- Company Portal and related data will be wiped and reinstalled.
- The stale Entra ID device object will be deleted in Azure.
- **This Mac will restart automatically when the process completes.**" \
        --button1text "Run" \
        --button2text "Abort" \
        --moveable \
        --ontop
    local rc=$?

    # swiftDialog exit code 2 = second button (Abort). Any other non-zero code means the
    # dialog didn't get a confirmation (e.g. it failed to display), so don't proceed.
    if [[ $rc -eq 2 ]]; then
        log_msg "User aborted the cleanup"
        exit 0
    elif [[ $rc -ne 0 ]]; then
        log_msg "ERROR: confirmation dialog did not return a confirmation (swiftDialog exit code: $rc). Nothing was changed."
        exit 1
    fi
    log_msg "User confirmed — starting cleanup"
}

# Launch the progress dialog in the background, driven by the command file.
start_progress() {
    : > "$DIALOG_CMD_FILE"
    chmod 644 "$DIALOG_CMD_FILE"
    run_dialog \
        --title "Entra ID Registration Cleanup" \
        --icon caution \
        --message "Cleaning up Entra ID / Workplace Join registration.

Please do not log out or shut down until this finishes." \
        --mini \
        --progress "$PROGRESS_TOTAL" \
        --progresstext "Starting…" \
        --button1text "Please wait…" \
        --button1disabled \
        --moveable \
        --ontop \
        --commandfile "$DIALOG_CMD_FILE" &
    # $! is the backgrounded wrapper (launchctl/sudo); sudo waits on swiftDialog,
    # so wait "$DIALOG_PID" in end_progress still blocks until the dialog closes.
    DIALOG_PID=$!
}

# Advance the progress bar one step and update the status text.
update_progress() {
    local text="$1"
    log_msg "$text"
    [[ -n "$DIALOG_PID" ]] || return 0
    echo "progress: increment" >> "$DIALOG_CMD_FILE"
    echo "progresstext: $text" >> "$DIALOG_CMD_FILE"
}

# Complete the progress bar, show the final message, then close the dialog so the script can exit.
end_progress() {
    [[ -n "$DIALOG_PID" ]] || return 0
    echo "progress: complete" >> "$DIALOG_CMD_FILE"
    if [[ "$WEBHOOK_FAILED" == "true" ]]; then
        echo "progresstext: Cleanup finished with errors" >> "$DIALOG_CMD_FILE"
        echo "message: The local cleanup finished, but the Entra ID device record could not be removed.

**This Mac will NOT restart.** Please contact IT support." >> "$DIALOG_CMD_FILE"
    elif [[ "$TEST_MODE" == "true" ]]; then
        echo "progresstext: Test mode finished" >> "$DIALOG_CMD_FILE"
        echo "message: Test mode: no changes were made and this Mac will not restart." >> "$DIALOG_CMD_FILE"
    else
        echo "progresstext: Cleanup complete. Restarting…" >> "$DIALOG_CMD_FILE"
        echo "message: Cleanup is complete.

**This Mac will restart automatically in a few seconds** to reload the login keychain and re-run Entra ID registration." >> "$DIALOG_CMD_FILE"
    fi
    echo "button1text: Done" >> "$DIALOG_CMD_FILE"
    echo "button1: enable" >> "$DIALOG_CMD_FILE"
    # Keep the completion message visible briefly, then force the dialog to quit so the
    # window closes and the script exits even if the user never clicks Done.
    sleep 8
    echo "quit:" >> "$DIALOG_CMD_FILE"
    wait "$DIALOG_PID" 2>/dev/null
    DIALOG_PID=""
    rm -f "$DIALOG_CMD_FILE"
}

get_wpj_cert_hashes() {
    WPJ_USER_HASHES=()
    WPJ_SYSTEM_HASHES=()
    # Login (user) keychain
    while IFS= read -r line; do
        [[ -n "$line" ]] && WPJ_USER_HASHES+=("$line")
    done < <(su "$currentuser" -c "security find-certificate -a -Z" 2>/dev/null | extract_wpj_hashes)
    # System keychain (device-level WPJ certs)
    while IFS= read -r line; do
        [[ -n "$line" ]] && WPJ_SYSTEM_HASHES+=("$line")
    done < <(security find-certificate -a -Z /Library/Keychains/System.keychain 2>/dev/null | extract_wpj_hashes)
}

kill_processes() {
    test_skip "stop Company Portal / Intune / JamfAAD processes" && return 0
    log_msg "Stopping Company Portal and Intune processes"
    try killall "Company Portal"
    try killall "CompanyPortal"
    try killall "IntuneMdmAgent"
    try killall "IntuneMdmDaemon"
    try killall "JamfAAD"
}

cleanup_jamfaad() {
    test_skip "remove JamfAAD keychain items and local state" && return 0
    log_msg "Removing keychain password items for jamfAAD"
    try /usr/local/jamf/bin/jamfAAD clean
    delete_all_keychain_items -l 'com.jamf.management.jamfAAD'
    rm -rf /Users/"$currentuser"/Library/Saved\ Application\ State/com.jamfsoftware.selfservice.mac.savedState
    rm -rf /Users/"$currentuser"/Library/Cookies/com.jamf.management.jamfAAD.binarycookies
    rm -rf /Users/"$currentuser"/Library/Saved\ Application\ State/com.jamf.management.jamfAAD.savedState
    try su "$currentuser" -c "/Library/Application\ Support/JAMF/Jamf.app/Contents/MacOS/JamfAAD.app/Contents/MacOS/JamfAAD clean"
}

uninstall_company_portal() {
    test_skip "uninstall Company Portal and remove all related components" && return 0
    log_msg "Uninstalling Company Portal app and all related components"
    # Unload launch agents/daemons
    try launchctl bootout system /Library/LaunchDaemons/com.microsoft.intune.agent.daemon.plist
    try su "$currentuser" -c "launchctl bootout gui/$currentuser_uid /Library/LaunchAgents/com.microsoft.intune.agent.plist"
    try su "$currentuser" -c "launchctl bootout gui/$currentuser_uid /Library/LaunchAgents/com.microsoft.CompanyPortalMac.plist"
    try su "$currentuser" -c "launchctl bootout gui/$currentuser_uid /Users/$currentuser/Library/LaunchAgents/com.microsoft.CompanyPortalMac.plist"
    # Remove launch agents/daemons
    rm -f /Library/LaunchDaemons/com.microsoft.intune.agent.daemon.plist
    rm -f /Library/LaunchAgents/com.microsoft.intune.agent.plist
    rm -f /Library/LaunchAgents/com.microsoft.CompanyPortalMac.plist
    rm -f /Users/"$currentuser"/Library/LaunchAgents/com.microsoft.CompanyPortalMac.plist
    # Remove app bundle
    rm -rf "/Applications/Company Portal.app"
    # Remove Intune agent and sidecar
    rm -rf "/Library/Intune"
    rm -rf "/Library/Application Support/Microsoft/Intune"
    # Remove Company Portal containers, caches, logs, preferences, cookies (new bundle ID)
    rm -rf /Users/"$currentuser"/Library/Containers/com.microsoft.CompanyPortalMac
    rm -rf /Users/"$currentuser"/Library/Containers/com.microsoft.CompanyPortalMac.ssoextension
    rm -rf /Users/"$currentuser"/Library/Group\ Containers/UBF8T346G9.com.microsoft.CompanyPortalMac
    rm -rf /Users/"$currentuser"/Library/Caches/com.microsoft.CompanyPortalMac
    rm -rf /Users/"$currentuser"/Library/HTTPStorages/com.microsoft.CompanyPortalMac
    rm -rf /Users/"$currentuser"/Library/WebKit/com.microsoft.CompanyPortalMac
    rm -rf /Users/"$currentuser"/Library/Logs/Company\ Portal
    rm -rf /Users/"$currentuser"/Library/Cookies/com.microsoft.CompanyPortalMac.binarycookies
    rm -rf /Users/"$currentuser"/Library/Saved\ Application\ State/com.microsoft.CompanyPortalMac.savedState
    rm -rf /Users/"$currentuser"/Library/Preferences/com.microsoft.CompanyPortalMac.plist
    rm -rf /Library/Preferences/com.microsoft.CompanyPortalMac.plist
    rm -rf /Users/"$currentuser"/Library/Application\ Support/com.microsoft.CompanyPortalMac
    rm -rf /Users/"$currentuser"/Library/Application\ Support/com.microsoft.CompanyPortalMac.usercontext.info
    # Remove old bundle ID leftovers (pre-v2.6: com.microsoft.CompanyPortal)
    rm -rf /Users/"$currentuser"/Library/Caches/com.microsoft.CompanyPortal
    rm -rf /Users/"$currentuser"/Library/Cookies/com.microsoft.CompanyPortal.binarycookies
    rm -rf /Users/"$currentuser"/Library/Preferences/com.microsoft.CompanyPortal.plist
    rm -rf /Users/"$currentuser"/Library/Saved\ Application\ State/com.microsoft.CompanyPortal.savedState
    rm -rf /Users/"$currentuser"/Library/Application\ Support/com.microsoft.CompanyPortal
    rm -rf /Users/"$currentuser"/Library/Application\ Support/com.microsoft.CompanyPortal.usercontext.info
    # Remove MSAL / Microsoft Identity shared token cache
    rm -rf /Users/"$currentuser"/Library/Group\ Containers/UBF8T346G9.com.microsoft.identity.universalstorage
    # Remove pkgutil receipts
    try pkgutil --forget com.microsoft.CompanyPortal
    try pkgutil --forget com.microsoft.CompanyPortalMac
    # Flush preference caches
    try su "$currentuser" -c "killall cfprefsd"
}

cleanup_keychain_items() {
    test_skip "remove Company Portal / WPJ / Microsoft Identity keychain items" && return 0
    log_msg "Removing keychain items for Company Portal, WPJ, and Microsoft Identity"
    # Company Portal keychain items
    delete_all_keychain_items -l 'com.microsoft.CompanyPortal'
    delete_all_keychain_items -l 'com.microsoft.CompanyPortalMac'
    delete_all_keychain_items -l 'com.microsoft.CompanyPortal.HockeySDK'
    # ADAL and MSAL token caches
    delete_all_keychain_items -l 'com.microsoft.adalcache'
    delete_all_keychain_items -l 'com.microsoft.identity.universalstorage'
    delete_all_keychain_items -l 'com.microsoft.identity.broker'
    # WPJ / device registration keychain items
    delete_all_keychain_items -l 'enterpriseregistration.windows.net'
    delete_all_keychain_items -l 'https://device.login.microsoftonline.com'
    delete_all_keychain_items -l 'https://device.login.microsoftonline.com/'
    delete_all_keychain_items -l 'https://enterpriseregistration.windows.net'
    delete_all_keychain_items -l 'https://enterpriseregistration.windows.net/'
    delete_all_keychain_items -a 'com.microsoft.workplacejoin.thumbprint'
    delete_all_keychain_items -a 'com.microsoft.workplacejoin.registeredUserPrincipalName'
}

remove_wpj_certificates() {
    test_skip "delete WPJ (MS-ORGANIZATION-ACCESS) certificates from the keychain" && return 0
    if [[ $(( ${#WPJ_USER_HASHES[@]} + ${#WPJ_SYSTEM_HASHES[@]} )) -eq 0 ]]; then
        log_msg "No WPJ certificate found for $currentuser, skipping identity removal."
        return 0
    fi
    # Login keychain identities (run as the user)
    for cert_hash in "${WPJ_USER_HASHES[@]}"; do
        log_msg "Removing WPJ identity (login keychain) with SHA-1 $cert_hash for $currentuser"
        try su "$currentuser" -c "security delete-identity -Z '$cert_hash'"
    done
    # System keychain identities (run as root)
    for cert_hash in "${WPJ_SYSTEM_HASHES[@]}"; do
        log_msg "Removing WPJ identity (System keychain) with SHA-1 $cert_hash"
        try security delete-identity -Z "$cert_hash" /Library/Keychains/System.keychain
    done
}

verify_wpj_cleanup() {
    test_skip "verify no WPJ (MS-ORGANIZATION-ACCESS) certificates remain" && return 0
    local user_remaining system_remaining
    user_remaining=$(su "$currentuser" -c "security find-certificate -a" 2>/dev/null | grep -c "MS-ORGANIZATION-ACCESS" || true)
    system_remaining=$(security find-certificate -a /Library/Keychains/System.keychain 2>/dev/null | grep -c "MS-ORGANIZATION-ACCESS" || true)
    if [[ $(( user_remaining + system_remaining )) -gt 0 ]]; then
        log_msg "WARNING: WPJ certificate(s) still present after cleanup (login: $user_remaining, system: $system_remaining)"
    else
        log_msg "WPJ certificate cleanup verified — no certificates remain"
    fi
}

cleanup_platform_sso() {
    test_skip "reset Platform SSO (Entra ID registration) and remove related state" && return 0
    log_msg "Cleaning up Platform SSO (Entra ID registration)"
    # Reset and remove PSSO state unconditionally — the detectors can report
    # "not registered" even when stale/partial state exists, so never gate the
    # cleanup on them. They are only used for the post-cleanup verification.
    # The Extensible SSO configuration profile itself is removed and re-installed
    # by the Azure Automation webhook process, so it is not handled here.
    # Reset both the user registration (as the user) and the device registration (as root).
    try su "$currentuser" -c "app-sso platform --reset"
    try app-sso platform --reset
    sleep 2
    # Remove Platform SSO keychain items
    delete_all_keychain_items -l 'com.apple.platformsso'
    delete_all_keychain_items -l 'Platform SSO'
    delete_all_keychain_items -l 'com.apple.sso.platform'
    # Remove Microsoft SSO Extension broker tokens and state
    rm -rf /Users/"$currentuser"/Library/Application\ Support/com.apple.platformsso
    rm -rf /Users/"$currentuser"/Library/Caches/com.apple.platformsso
    rm -rf /Users/"$currentuser"/Library/Group\ Containers/UBF8T346G9.com.microsoft.identity.broker
    rm -rf /Users/"$currentuser"/Library/Group\ Containers/UBF8T346G9.com.microsoft.entra.broker
    rm -rf /Users/"$currentuser"/Library/Containers/com.microsoft.CompanyPortalMac.ssoextension
    rm -rf /Users/"$currentuser"/Library/HTTPStorages/com.microsoft.CompanyPortalMac.ssoextension
    # Remove Entra ID / Microsoft Entra broker registration state
    rm -rf /Users/"$currentuser"/Library/Application\ Support/com.microsoft.identity.broker
    rm -rf /Users/"$currentuser"/Library/Preferences/com.apple.platformsso.plist
    # Remove AppSSOAgent state (drives Platform SSO; survives --reset) and restart it
    rm -rf /Users/"$currentuser"/Library/Containers/com.apple.AppSSOAgent
    rm -rf /Users/"$currentuser"/Library/Caches/com.apple.AppSSOAgent
    rm -rf /Users/"$currentuser"/Library/Preferences/com.apple.AppSSOAgent.plist
    try launchctl asuser "$currentuser_uid" sudo -u "$currentuser" killall AppSSOAgent
    try su "$currentuser" -c "killall cfprefsd"
    # Verify PSSO cleanup
    if platform_sso_device_registered || platform_sso_user_registered; then
        log_msg "WARNING: Platform SSO registration is STILL present after reset. The Extensible SSO profile may need to be removed from MDM."
    else
        log_msg "Platform SSO registration successfully cleared"
    fi
}

reset_swcd() {
    test_skip "reset Shared Web Credentials (swcd) state" && return 0
    log_msg "Resetting Shared Web Credentials (swcd) state…"
    # swcutil talks to swcd over XPC; force a fresh daemon first so the reset
    # isn't talking to a stale/broken instance. swcd is a per-user GUI agent.
    try launchctl asuser "$currentuser_uid" sudo -u "$currentuser" launchctl kickstart -k "gui/$currentuser_uid/com.apple.swcd"
    sleep 2
    if su "$currentuser" -c "swcutil reset" 2>/dev/null; then
        log_msg "swcutil reset succeeded"
    else
        log_msg "WARNING: swcutil reset failed; continuing with cleanup"
    fi
}

reinstall_company_portal() {
    test_skip "reinstall Company Portal via Jamf policy event $COMPANY_PORTAL_INSTALL_TRIGGER" && return 0
    log_msg "Reinstalling Company Portal via Jamf policy"
    sleep 2
    if "$JAMF_BIN" policy -event "$COMPANY_PORTAL_INSTALL_TRIGGER"; then
        log_msg "Company Portal reinstall policy triggered successfully"
    else
        log_msg "WARNING: Company Portal reinstall policy failed (exit code: $?)"
    fi
}

send_webhook_to_delete_device_Entra_obj_and_reinstall_psso_config_profile() {
    local computer_name serial_number hardware_uuid json_payload response
    computer_name=$(scutil --get ComputerName)
    serial_number=$(system_profiler SPHardwareDataType | awk '/Serial Number/ { print $NF }')
    hardware_uuid=$(system_profiler SPHardwareDataType | awk '/Hardware UUID/ { print $NF }')

    log_msg "Sending webhook — Name: $computer_name | Serial: $serial_number | UUID: $hardware_uuid"

    if test_skip "POST webhook to delete the Entra ID device object and re-push the PSSO profile"; then
        return 0
    fi

    # Escape backslashes and double quotes so unusual computer names can't break the JSON
    computer_name=${computer_name//\\/\\\\}
    computer_name=${computer_name//\"/\\\"}

    json_payload=$(cat <<EOF
{
  "computerName": "$computer_name",
  "computerSerial": "$serial_number",
  "computerUDID": "$hardware_uuid"
}
EOF
)

    # The webhook URL works as a credential, so feed it to curl on stdin (-K -) instead of
    # the command line, where it would be visible to other processes via `ps`.
    response=$(print -r -- "url = \"$WEBHOOK_URL\"" | curl -s -K - -o /dev/null -w "%{http_code}" \
        --connect-timeout 15 --max-time 60 --retry 2 --retry-delay 5 \
        -X POST \
        -H "Content-Type: application/json" \
        -d "$json_payload")

    if [[ "$response" == "2"* ]]; then
        log_msg "Webhook sent successfully (HTTP $response)"
    else
        log_msg "WARNING: Webhook failed (HTTP $response)"
        WEBHOOK_FAILED=true
    fi
}

if [[ $EUID -ne 0 ]]; then
    echo "[$LOG_TAG] This script must be run as root (deploy it as a Jamf Pro policy script)."
    exit 1
fi

for required_trigger in COMPANY_PORTAL_INSTALL_TRIGGER SWIFT_DIALOG_INSTALL_TRIGGER; do
    if [[ -z "${(P)required_trigger}" ]]; then
        echo "[$LOG_TAG] ERROR: $required_trigger is not set. Pass the policy custom trigger names as Jamf script parameters \$5 (Company Portal) and \$6 (swiftDialog). Nothing was changed."
        exit 1
    fi
done

check_swift_dialog
get_current_user
get_wpj_cert_hashes

# Check the webhook URL (Jamf script parameter $4) up front. If it's missing the stale Entra
# device object can't be deleted, so flag it now; the run still completes all local cleanup
# but exits non-zero (no reboot) at the end.
if [[ -z "$WEBHOOK_URL" ]]; then
    log_msg "WARNING: no webhook URL provided (Jamf script parameter \$4) — Entra device-object deletion will be skipped"
    WEBHOOK_FAILED=true
fi

[[ "$TEST_MODE" == "true" ]] && log_msg "=== TEST MODE ENABLED — destructive actions will be simulated, not executed ==="

show_disclaimer

start_progress

# Reset Shared Web Credentials daemon/state so cached auth artifacts do not survive the cleanup.
update_progress "Resetting Shared Web Credentials…"
reset_swcd

update_progress "Stopping Company Portal / Intune processes…"
kill_processes

update_progress "Cleaning up JamfAAD…"
cleanup_jamfaad

update_progress "Uninstalling Company Portal…"
uninstall_company_portal

update_progress "Removing keychain items…"
cleanup_keychain_items

update_progress "Removing WPJ certificates…"
remove_wpj_certificates

update_progress "Verifying WPJ cleanup…"
verify_wpj_cleanup

update_progress "Resetting Platform SSO…"
cleanup_platform_sso

# Trigger the Entra device-object deletion and PSSO profile re-push only after all
# local cleanup has completed, so re-registration starts from a fully clean state.
update_progress "Triggering Entra device cleanup webhook…"
send_webhook_to_delete_device_Entra_obj_and_reinstall_psso_config_profile
sleep 10

update_progress "Reinstalling Company Portal…"
reinstall_company_portal

end_progress

log_msg "Cleanup finished."

# All local cleanup has run. If the Entra device-object deletion webhook did not succeed,
# the stale device record may still exist — skip the reboot and exit non-zero so Jamf flags
# the policy as failed and the device can be re-processed.
if [[ "$WEBHOOK_FAILED" == "true" ]]; then
    log_msg "ERROR: Entra device-object deletion webhook did not succeed. Local cleanup completed; skipping reboot and exiting with error."
    exit 1
fi

if [[ "$TEST_MODE" == "true" ]]; then
    log_msg "TEST MODE: reboot skipped"
else
    log_msg "Rebooting macOS now to reload the login keychain and re-run Entra ID Registration"
    /sbin/shutdown -r now
fi

exit 0