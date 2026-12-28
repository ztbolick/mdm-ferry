#!/bin/bash

###################################################################
## Script Name    : migrate.sh
## Description    : This script will migrate devices between Addigy and Intune
## Author         : Zac Bolick
## GitHub         : https://github.com/ztbolick
## Version        : V1.1
###################################################################

# NOTE: deliberately no "set -e/-u/-o pipefail". The original script tolerates
# failures (uninstallers, curl, launchctl) and relies on retry loops instead.

####################################
####        CONSTANTS            ####
####################################

# Configuration
readonly MAX_RETRY_ATTEMPTS=3
# Required: set before building, must match API_KEY in migration_api.py
readonly API_KEY=""
# Required: set before building, your web server's https:// address (no trailing slash)
readonly API_URL=""
# Required: set before building. Addigy to Intune, or Intune to Addigy
readonly OLD_MDM=""
readonly NEW_MDM=""
readonly COMPANY_PORTAL_TIMEOUT=310
readonly COMPANY_PORTAL_POLL_INTERVAL=10
readonly PROFILE_DROP_INTERVAL=30
readonly RESTART_TIMEOUT=300
# Apple allows about 10 enrollment lookups per 23 hours
readonly ASSIGNMENT_CHECK_INTERVAL=10800
# Intune caps retire requests per tenant per day
readonly RETIRE_RETRY_INTERVAL=3600
readonly ENROLL_RETRY_INTERVAL=1800
readonly ENROLL_POLL_INTERVAL=10
readonly ADDIGY_AGENT_TIMEOUT=1800

# File paths
readonly LOG_DIRECTORY="/Library/Logs/MdmFerry/com.mdmferry.migrate.log"
readonly MDMFERRY_DIR="/Library/Application Support/MdmFerry"
readonly PROGRESS_FILE="$MDMFERRY_DIR/progress.log"
# Intune to Addigy state lives in a subfolder so the two directions never share files
if [[ "$OLD_MDM" == Intune ]]; then
	readonly STATE_DIR="$MDMFERRY_DIR/IntuneToAddigy"
else
	readonly STATE_DIR="$MDMFERRY_DIR"
fi
readonly MIGRATION_DONE_FILE="$STATE_DIR/migrationDone.txt"
readonly FILEVAULT_DONE_FILE="$STATE_DIR/rotatedFileVault.txt"
readonly AGENT_ID_FILE="$STATE_DIR/agentID.txt"
readonly AGENT_REPORTED_FILE="$STATE_DIR/agentReported.txt"
readonly RETIRE_REQUESTED_FILE="$STATE_DIR/retireRequested.txt"

# Application paths
readonly COMPANY_PORTAL="/Applications/Company Portal.app"
readonly DIALOG_APP="/Library/Application Support/Dialog/Dialog.app"
readonly DIALOG="/usr/local/bin/dialog"
readonly SOPHOS="/Library/Application Support/Sophos/saas/Installer.app/Contents/MacOS/tools/InstallationDeployer"
# Company Portal is deleted when going Intune to Addigy, so that direction uses a built-in icon
if [[ "$OLD_MDM" == Intune ]]; then
	readonly DIALOG_ICON="SF=arrow.triangle.2.circlepath"
else
	readonly DIALOG_ICON="$COMPANY_PORTAL"
fi

# URLs
readonly DIALOG_URL="https://github.com/swiftDialog/swiftDialog/releases/download/v3.1.1/dialog-3.1.1-5000.pkg"
# swiftDialog 3.x requires macOS 15
readonly DIALOG_URL_LEGACY="https://github.com/swiftDialog/swiftDialog/releases/download/v2.5.6/dialog-2.5.6-4805.pkg"
readonly COMPANY_PORTAL_URL="https://officecdn.microsoft.com/pr/C1297A47-86C4-4C1F-97FA-950631F94777/MacAutoupdate/CompanyPortal-Installer.pkg"

# Progress window steps
readonly STEP_PROFILES="Remove $OLD_MDM profiles"
readonly STEP_ENROLL="Enroll in $NEW_MDM"
readonly STEP_AGENT="Remove $OLD_MDM agent"
readonly STEP_FILEVAULT="Turn off FileVault"
readonly STEP_RESTART="Restart"

# Exit codes
readonly EXIT_SUCCESS=0
readonly EXIT_INSTALLATION_FAILED=1
readonly EXIT_MIGRATION_FAILED=7
readonly EXIT_FILEVAULT_FAILED=8

####################################
####        GLOBAL VARIABLES     ####
####################################

# MDM status flags
has_addigy_mdm=true
has_intune_mdm=true

# System information
logged_in_user=""
user_uid=""
filevault_status=""
user_password=""
agent_id=""
mac_uuid=""
mac_serial=""

# Counters
drop_agent_tries=1
drop_profile_tries=1
total_migration_attempts=0
total_company_portal_attempts=0

# Progress window
progress_pid=""

####################################
####        UTILITY FUNCTIONS    ####
####################################

function write_log() {
	local message="$1"
	local timestamp=$(date +"%Y-%m-%dT%H:%M:%S%z")

	# Ensure log directory exists
	if [[ ! -d $(dirname "$LOG_DIRECTORY") ]]; then
		mkdir -p "$(dirname "$LOG_DIRECTORY")"
	fi

	# Create log file if it doesn't exist
	if [[ ! -e "$LOG_DIRECTORY" ]]; then
		touch "$LOG_DIRECTORY"
	fi

	echo "[$timestamp] $message" >>"$LOG_DIRECTORY"
}

function log_section() {
	local section_name="$1"
	write_log "=========================================="
	write_log "=== $section_name ==="
	write_log "=========================================="
}

function log_step() {
	local step_name="$1"
	write_log "--- $step_name ---"
}

function initialize_system_info() {
	log_step "Initializing system information"

	logged_in_user=$(echo "show State:/Users/ConsoleUser" | scutil | awk '/Name :/ && ! /loginwindow/ { print $3 }')

	# Wait for a user to log in
	while [[ -z "$logged_in_user" || "$logged_in_user" == "root" || "$logged_in_user" == "_mbsetupuser" ]]; do
		sleep 1
		logged_in_user=$(ls -la /dev/console | cut -d' ' -f4)
	done

	user_uid=$(id -u "$logged_in_user")

	# Get system and addigy identifiers
	if [[ "$OLD_MDM" == Addigy ]]; then
		agent_id=$(/Library/Addigy/go-agent agent agentid)
		# Saved because a reboot during agent removal can take go-agent with it
		if [[ -n "$agent_id" ]]; then
			echo "$agent_id" >"$AGENT_ID_FILE"
		elif [[ -f "$AGENT_ID_FILE" ]]; then
			agent_id=$(<"$AGENT_ID_FILE")
			write_log "Using the saved Addigy agent ID"
		fi
	fi
	mac_uuid=$(ioreg -d2 -c IOPlatformExpertDevice | awk -F\" '/IOPlatformUUID/{print $(NF-1)}')
	mac_serial=$(system_profiler SPHardwareDataType | awk '/Serial/ {print $4}')

	write_log "System initialized - User: $logged_in_user (UID: $user_uid), Serial: $mac_serial"
}

function ensure_mdmferry_directory() {
	if [[ ! -d "$MDMFERRY_DIR" ]]; then
		mkdir -p "$MDMFERRY_DIR"
		write_log "Created MdmFerry directory: $MDMFERRY_DIR"
	fi
	if [[ ! -d "$STATE_DIR" ]]; then
		mkdir -p "$STATE_DIR"
		write_log "Created state directory: $STATE_DIR"
	fi
}

function clear_other_direction_state() {
	if [[ "$OLD_MDM" == Intune ]]; then
		# Addigy to Intune state lives directly in MdmFerry
		rm -f "$MDMFERRY_DIR/migrationDone.txt" "$MDMFERRY_DIR/rotatedFileVault.txt" "$MDMFERRY_DIR/agentID.txt" "$MDMFERRY_DIR/agentReported.txt" "$MDMFERRY_DIR/promptStart.txt"
	else
		rm -rf "$MDMFERRY_DIR/IntuneToAddigy"
	fi
}

####################################
####        INSTALLATION FUNCTIONS ####
####################################

function download_and_install_package() {
	local package_name="$1"
	local download_url="$2"
	local package_file="$3"
	local install_path="$4"

	local tries=1 download_dir local_path
	write_log "Installing $package_name"
	download_dir=$(mktemp -d /private/tmp/mdmferry.XXXXXX) || exit $EXIT_INSTALLATION_FAILED
	local_path="$download_dir/$package_file"

	while [[ ! -e "$install_path" ]]; do
		if [[ $tries -gt $MAX_RETRY_ATTEMPTS ]]; then
			write_log "ERROR: Failed to install $package_name after $MAX_RETRY_ATTEMPTS attempts"
			rm -rf "$download_dir"
			exit $EXIT_INSTALLATION_FAILED
		fi

		log_step "Attempt $tries: Downloading $package_name"
		if curl -Ls "$download_url" -o "$local_path" 2>&1; then
			write_log "Download successful for $package_name"
		else
			write_log "Download failed for $package_name"
			((tries++))
			continue
		fi

		log_step "Attempt $tries: Installing $package_name"
		if installer -pkg "$local_path" -target / 2>&1; then
			write_log "Installation successful for $package_name"
		else
			write_log "Installation failed for $package_name"
		fi
		((tries++))
	done

	rm -rf "$download_dir"
	write_log "Successfully installed $package_name"
}

function install_swiftdialog() {
	local os_major dialog_url
	os_major=$(sw_vers -productVersion | cut -d. -f1)
	dialog_url="$DIALOG_URL"
	if [[ "$os_major" -lt 15 ]]; then
		dialog_url="$DIALOG_URL_LEGACY"
	fi

	download_and_install_package \
		"swiftDialog" \
		"$dialog_url" \
		"swiftDialog.pkg" \
		"$DIALOG_APP"
}

function install_company_portal() {
	download_and_install_package \
		"Company Portal" \
		"$COMPANY_PORTAL_URL" \
		"companyPortal.pkg" \
		"$COMPANY_PORTAL"
}

####################################
####        UNINSTALLATION FUNCTIONS ####
####################################

function uninstall_sophos() {
	local tries=1
	write_log "Uninstalling Sophos"

	while [[ -e "$SOPHOS" ]]; do
		if [[ $tries -gt $MAX_RETRY_ATTEMPTS ]]; then
			write_log "WARNING: Could not completely remove Sophos after $MAX_RETRY_ATTEMPTS attempts"
			break
		fi

		log_step "Attempt $tries: Uninstalling Sophos"

		# Run Sophos uninstaller
		if "$SOPHOS" --remove 2>&1; then
			write_log "Sophos uninstaller completed successfully"
		else
			write_log "Sophos uninstaller failed"
		fi

		# Remove Sophos directories
		local sophos_dirs=(
			"/Library/Application Support/Sophos/"
			"/Library/Sophos Anti-Virus"
			"/Library/Sophos Encryption"
			"/Library/SophosCBR"
		)

		for dir in "${sophos_dirs[@]}"; do
			if [[ -d "$dir" ]]; then
				write_log "Removing directory: $dir"
				rm -rf "$dir"
			fi
		done

		# Unload and remove launch agents
		local launch_agents=(
			"com.sophos.agent.plist"
			"com.sophos.enc.encryptionagent.plist"
			"com.sophos.endpoint.uiserver.plist"
			"com.sophos.common.servicemanager.plist"
			"com.sophos.sophoscbr.plist"
		)

		for agent in "${launch_agents[@]}"; do
			/bin/launchctl unload -w "/Library/LaunchAgents/$agent" >/dev/null 2>&1 || true
			rm -f "/Library/LaunchAgents/$agent" >/dev/null 2>&1 || true
		done

		((tries++))
	done

	write_log "Sophos uninstallation completed"
}

####################################
####        MDM MANAGEMENT       ####
####################################

function has_old_mdm() {
	if [[ "$OLD_MDM" == Addigy ]]; then
		[[ $has_addigy_mdm == true ]]
	else
		[[ $has_intune_mdm == true ]]
	fi
}

function has_new_mdm() {
	if [[ "$NEW_MDM" == Addigy ]]; then
		[[ $has_addigy_mdm == true ]]
	else
		[[ $has_intune_mdm == true ]]
	fi
}

function check_mdm_status() {
	has_addigy_mdm=true
	has_intune_mdm=true

	# Check for Addigy MDM profile
	if ! profiles list | grep -q com.github.addigy.mdm.mdm; then
		has_addigy_mdm=false
	fi

	# Check for Intune MDM profile
	if ! profiles list | grep -q Microsoft.Profiles.MDM; then
		has_intune_mdm=false
	fi

	if [[ "${1:-}" != quiet ]]; then
		write_log "MDM Status - Addigy: $has_addigy_mdm, Intune: $has_intune_mdm"
	fi
}

function drop_addigy_profiles() {
	log_section "Dropping Addigy MDM Profiles"
	write_log "Attempt: $drop_profile_tries"
	set_progress_step "$STEP_PROFILES" wait

	while [[ $has_addigy_mdm == true ]]; do
		write_log "Sending unenroll request to Addigy"
		call_api unenroll || true

		((drop_profile_tries++))
		sleep $PROFILE_DROP_INTERVAL
		check_mdm_status
	done

	write_log "Successfully dropped Addigy MDM profiles"
	set_progress_step "$STEP_PROFILES" success
}

function call_api() {
	local endpoint="$1"
	local timestamp output
	local success_pattern='"success"[[:space:]]*:[[:space:]]*true'
	timestamp=$(date +"%Y-%m-%dT%H:%M:%S%z")

	if output=$(curl -fsS -G --max-time 60 \
		--header @- \
		--data-urlencode "serial=$mac_serial" \
		--data-urlencode "uuid=$mac_uuid" \
		--data-urlencode "agent_ids=$agent_id" \
		--data-urlencode "user=$logged_in_user" \
		--data-urlencode "date=$timestamp" \
		"$API_URL/$endpoint" 2>&1 <<<"X-API-Key: $API_KEY") && [[ $output =~ $success_pattern ]]; then
		return 0
	fi

	# A redirect exits 0, so only the body proves the server did the work
	write_log "API call to $endpoint failed: ${output:-no response body}"
	return 1
}

function remove_addigy_agent() {
	log_section "Removing Addigy Agent"
	write_log "Attempt: $drop_agent_tries"
	set_progress_step "$STEP_AGENT" wait

	# Addigy can uninstall its agent right after /unenroll, so report even if it is already gone
	if [[ -f "$AGENT_REPORTED_FILE" ]]; then
		write_log "Agent removal already reported to the server"
	elif [[ -z "$agent_id" ]]; then
		write_log "WARNING: No Addigy agent ID found. Delete this device (serial $mac_serial) in Addigy by hand"
	else
		# Retry until it succeeds
		write_log "Notifying server of agent removal"
		until call_api delete; do
			sleep $PROFILE_DROP_INTERVAL
		done
		touch "$AGENT_REPORTED_FILE"
	fi

	if [[ -d /Library/Addigy ]]; then
		write_log "Removing Addigy agent"
		if [[ -x /Library/Addigy/go-agent ]]; then
			/Library/Addigy/go-agent remove
			sleep 60
		fi

		# Kill any remaining processes
		killall go-agent 2>/dev/null || true

		# Remove agent files
		rm -rf /Library/Addigy

		write_log "Successfully removed Addigy agent"
	else
		write_log "Addigy agent already removed"
	fi
	set_progress_step "$STEP_AGENT" success
}

####################################
####        INTUNE TO ADDIGY     ####
####################################

function check_ade_assignment() {
	local output configuration_url
	while true; do
		output=$(/usr/bin/profiles show -type enrollment 2>&1)
		if echo "$output" | grep ConfigurationURL | grep -qi addigy; then
			write_log "This Mac is assigned to Addigy in Apple Business"
			return 0
		fi

		write_log "This Mac is not assigned to Addigy in Apple Business yet; it stays in Intune"
		configuration_url=$(echo "$output" | grep ConfigurationURL | head -n 1)
		if [[ -n "$configuration_url" ]]; then
			write_log "$configuration_url"
		fi
		# Wait here: exiting would make launchd restart the script at once and use up Apple's rate limit
		sleep $ASSIGNMENT_CHECK_INTERVAL
	done
}

function drop_intune_profile() {
	log_section "Dropping Intune MDM Profiles"
	write_log "Attempt: $drop_profile_tries"
	set_progress_step "$STEP_PROFILES" wait

	local requested_at
	while [[ $has_intune_mdm == true ]]; do
		requested_at=0
		if [[ -f "$RETIRE_REQUESTED_FILE" ]]; then
			requested_at=$(stat -f %m "$RETIRE_REQUESTED_FILE")
		fi

		if [[ $(($(date +%s) - requested_at)) -ge $RETIRE_RETRY_INTERVAL ]]; then
			write_log "Sending retire request to Intune"
			if call_api retire; then
				touch "$RETIRE_REQUESTED_FILE"
			fi
		fi

		((drop_profile_tries++))
		sleep $PROFILE_DROP_INTERVAL
		check_mdm_status quiet
	done

	write_log "Successfully dropped Intune MDM profiles"
	rm -f "$RETIRE_REQUESTED_FILE"
	set_progress_step "$STEP_PROFILES" success
}

function enroll_in_addigy() {
	log_section "Enrolling in Addigy"
	set_progress_step "$STEP_ENROLL" wait

	local enroll_log="$MDMFERRY_DIR/enroll.log" waited
	while [[ $has_addigy_mdm != true ]]; do
		write_log "Renewing enrollment profile"
		/usr/bin/profiles renew -type enrollment >>"$LOG_DIRECTORY" 2>&1

		# Non-blocking prompt, closed with quit: once polling ends
		: >"$enroll_log"
		"$DIALOG" \
			--title "Enroll in Addigy" \
			--message "Your Mac needs to be enrolled in Addigy. Follow the Remote Management screen, or click the Device Enrollment notification and allow it in System Settings. You may be asked for your Mac password." \
			--icon "$DIALOG_ICON" \
			--button1text "OK" \
			--moveable \
			--commandfile "$enroll_log" >/dev/null 2>&1 &
		# Disowned so a retry's "wait" doesn't wait for the user to close it
		disown $!

		waited=0
		while [[ $has_addigy_mdm != true && $has_intune_mdm != true ]] && [[ $waited -lt $ENROLL_RETRY_INTERVAL ]]; do
			sleep $ENROLL_POLL_INTERVAL
			((waited += ENROLL_POLL_INTERVAL))
			check_mdm_status quiet
		done
		echo "quit:" >>"$enroll_log"
		# Let the dialog read the command before the file is emptied again
		sleep 2

		if [[ $has_intune_mdm == true ]]; then
			write_log "WARNING: Mac enrolled back into Intune while waiting for Addigy, stopping"
			return 1
		fi
	done

	write_log "Successfully enrolled in Addigy"
	set_progress_step "$STEP_ENROLL" success
}

function wait_for_addigy_agent() {
	local waited=0
	while [[ ! -e /Library/Addigy/go-agent ]]; do
		if [[ $waited -ge $ADDIGY_AGENT_TIMEOUT ]]; then
			write_log "WARNING: Addigy agent did not appear within $ADDIGY_AGENT_TIMEOUT seconds, continuing"
			return 0
		fi
		sleep 10
		((waited += 10))
	done
	write_log "Addigy agent is installed"
}

function remove_intune_agent() {
	check_mdm_status
	if [[ $has_addigy_mdm != true || $has_intune_mdm != false ]]; then
		write_log "ERROR: Refusing to remove the Intune agent unless Addigy is the only MDM"
		return 1
	fi

	log_section "Removing Intune Agent"
	write_log "Attempt: $drop_agent_tries"
	set_progress_step "$STEP_AGENT" wait

	write_log "Removing Intune agent"
	launchctl asuser "$user_uid" launchctl unload -w /Library/LaunchAgents/com.microsoft.intuneMDMAgent.plist >/dev/null 2>&1 || true
	/bin/launchctl unload -w /Library/LaunchDaemons/com.microsoft.intuneMDMAgent.daemon.plist >/dev/null 2>&1 || true
	killall IntuneMdmAgent 2>/dev/null || true
	killall IntuneMdmDaemon 2>/dev/null || true
	rm -f /Library/LaunchAgents/com.microsoft.intuneMDMAgent.plist
	rm -f /Library/LaunchDaemons/com.microsoft.intuneMDMAgent.daemon.plist
	rm -rf /Library/Intune "/Library/Application Support/Microsoft/Intune/SideCar"

	# Company Portal goes with Intune
	killall "Company Portal" 2>/dev/null || true
	rm -rf "$COMPANY_PORTAL"

	local tries=1
	while ! call_api finish; do
		if [[ $tries -ge $MAX_RETRY_ATTEMPTS ]]; then
			write_log "WARNING: Could not mark the migration finished on the server after $MAX_RETRY_ATTEMPTS attempts"
			break
		fi
		((tries++))
		sleep $PROFILE_DROP_INTERVAL
	done

	set_progress_step "$STEP_AGENT" success
}

####################################
####        USER INTERFACE       ####
####################################

function step_status() {
	if [[ "$1" == true ]]; then
		echo "success"
	else
		echo "pending"
	fi
}

function start_progress_window() {
	if [[ ! -x "$DIALOG" ]] || [[ -n "$progress_pid" ]]; then
		return 0
	fi

	check_mdm_status

	local profiles_done=false enroll_done=false agent_done=false filevault_done=false
	if ! has_old_mdm; then profiles_done=true; fi
	if has_new_mdm; then enroll_done=true; fi
	if [[ "$OLD_MDM" == Addigy ]]; then
		if [[ ! -d /Library/Addigy ]]; then agent_done=true; fi
	elif [[ ! -d /Library/Intune && ! -d "$COMPANY_PORTAL" ]]; then
		agent_done=true
	fi
	if [[ -f "$FILEVAULT_DONE_FILE" ]]; then filevault_done=true; fi

	: >"$PROGRESS_FILE"
	"$DIALOG" \
		--title "Migrating to $NEW_MDM" \
		--message "Your Mac is being moved to $NEW_MDM. This can take a while." \
		--icon "$DIALOG_ICON" \
		--button1text "Hide" \
		--commandfile "$PROGRESS_FILE" \
		--listitem "$STEP_PROFILES,status=$(step_status "$profiles_done")" \
		--listitem "$STEP_ENROLL,status=$(step_status "$enroll_done")" \
		--listitem "$STEP_AGENT,status=$(step_status "$agent_done")" \
		--listitem "$STEP_FILEVAULT,status=$(step_status "$filevault_done")" \
		--listitem "$STEP_RESTART,status=pending" \
		>/dev/null 2>&1 &
	progress_pid=$!
	disown "$progress_pid"
}

function set_progress_step() {
	local title="$1" status="$2" text="${3:-}"
	if [[ -z "$progress_pid" ]]; then
		return 0
	fi

	local command="listitem: title: $title, status: $status"
	if [[ -n "$text" ]]; then
		command+=", statustext: $text"
	fi
	echo "$command" >>"$PROGRESS_FILE"
}

function close_progress_window() {
	if [[ -n "$progress_pid" ]]; then
		echo "quit:" >>"$PROGRESS_FILE"
	fi
}

function prompt_for_password() {
	write_log "Prompting user for password"

	local password_prompt
	while true; do
		password_prompt=$("$DIALOG" \
			--title "Update FileVault" \
			--message "Please enter the password you use to log into your computer and click 'OK':" \
			--icon "$DIALOG_ICON" \
			--textfield "Password,secure,required" \
			--button1text "OK" \
			--ontop)

		# Keep everything after the first "Password : " exactly as typed
		user_password=$(printf '%s\n' "$password_prompt" | sed -n 's/^Password : //p' | head -n 1)

		if [[ -n "$user_password" ]]; then
			break
		fi

		write_log "User did not enter password, re-prompting"
		sleep 5
	done
}

function show_company_portal() {
	write_log "Opening Company Portal for user: $logged_in_user (UID: $user_uid)"
	set_progress_step "$STEP_ENROLL" wait

	local pid running_seconds waited
	while [[ $has_intune_mdm != true ]]; do
		# Launch Company Portal
		launchctl asuser "$user_uid" sudo -u "$logged_in_user" open "$COMPANY_PORTAL"

		# Poll quietly so an enrolled user doesn't wait out the whole timeout
		waited=0
		while [[ $has_intune_mdm != true ]] && [[ $waited -lt $COMPANY_PORTAL_TIMEOUT ]]; do
			sleep $COMPANY_PORTAL_POLL_INTERVAL
			((waited += COMPANY_PORTAL_POLL_INTERVAL))
			check_mdm_status quiet
		done
		check_mdm_status
		if [[ $has_intune_mdm == true ]]; then
			break
		fi

		# Monitor process
		pid=$(pgrep -x "Company Portal" | head -n 1)
		if [[ -n "$pid" ]]; then
			# etime is [[dd-]hh:]mm:ss
			running_seconds=$(ps -o etime= -p "$pid" | awk -F'[-:]' '{split("1 60 3600 86400", m, " "); for (i = NF; i >= 1; i--) s += $i * m[NF - i + 1]; print s + 0}')

			if [[ $running_seconds -ge 300 ]]; then
				write_log "Company Portal has been open for 5+ minutes but MDM not configured"
				kill "$pid"
				((total_company_portal_attempts++))
				write_log "Total Company Portal attempts: $total_company_portal_attempts"
			fi
		else
			write_log "Company Portal was closed by user"
			((total_company_portal_attempts++))
			write_log "Total Company Portal attempts: $total_company_portal_attempts"
		fi
	done

	write_log "Company Portal configuration completed"
	set_progress_step "$STEP_ENROLL" success
}

function prompt_for_restart() {
	write_log "Prompting user for restart"
	set_progress_step "$STEP_RESTART" wait
	close_progress_window

	local deadline=$(($(date +%s) + RESTART_TIMEOUT))
	local remaining restart_code
	local reason=""

	while true; do
		remaining=$((deadline - $(date +%s)))
		if [[ $remaining -le 0 ]]; then
			reason="timeout"
			break
		fi

		"$DIALOG" \
			--title "Restart Required" \
			--message "We need to restart to finish the migration. When you are ready, please click 'OK' to restart." \
			--icon "$DIALOG_ICON" \
			--timer $remaining \
			--button1text "OK" \
			--ontop
		restart_code=$?

		case $restart_code in
			0)
				reason="user confirmed"
				break
				;;
			4)
				reason="timeout"
				break
				;;
			1 | 20[1-9] | 2[1-4][0-9] | 25[0-5])
				write_log "Restart dialog could not be shown (code $restart_code), restarting in $remaining seconds"
				sleep "$remaining"
				reason="timeout"
				break
				;;
			*)
				write_log "Restart dialog closed with code $restart_code, showing it again"
				sleep 2
				;;
		esac
	done

	write_log "Restarting system - $reason"
	if [[ "$OLD_MDM" == Addigy ]]; then
		cleanup_addigy_services
	fi
	shutdown -r now
	sleep $RESTART_TIMEOUT
}

####################################
####        FILEVAULT MANAGEMENT ####
####################################

function check_filevault_status() {
	local status
	status=$(/usr/bin/fdesetup status)

	if [[ "$status" == "FileVault is Off"* ]]; then
		filevault_status=false
		write_log "FileVault is currently OFF"
	elif [[ "$status" == "FileVault is On"* ]]; then
		filevault_status=true
		write_log "FileVault is currently ON"
	else
		write_log "ERROR: Unknown FileVault status: $status"
		set_progress_step "$STEP_FILEVAULT" fail "Status unknown, retrying"
		write_log "Exiting so the LaunchDaemon tries again"
		sleep 60
		exit $EXIT_FILEVAULT_FAILED
	fi
}

function disable_filevault() {
	write_log "Disabling FileVault"

	logged_in_user="$logged_in_user" user_password="$user_password" /usr/bin/expect -c '
        set timeout 60
        spawn /usr/bin/fdesetup disable
        expect ":"
        sleep 2
        send -- "$env(logged_in_user)\r"
        expect ":"
        sleep 2
        send -- "$env(user_password)\r"
        sleep 2
        expect "FileVault has been disabled."
        sleep 2
        send -- ""
    ' >>"$LOG_DIRECTORY" 2>&1

	write_log "FileVault disable command completed"
}

function disable_filevault_if_enabled() {
	log_section "FileVault Management"
	set_progress_step "$STEP_FILEVAULT" wait

	check_filevault_status

	if [[ "$filevault_status" == true ]]; then
		write_log "FileVault is enabled, prompting for password"
		prompt_for_password
		disable_filevault
		user_password=""
		write_log "FileVault should now be disabled"

		# Recursively check until FileVault is actually disabled
		disable_filevault_if_enabled
	else
		write_log "FileVault is already disabled"
		set_progress_step "$STEP_FILEVAULT" success
	fi
}

####################################
####        CLEANUP FUNCTIONS    ####
####################################

function cleanup_addigy_services() {
	write_log "Cleaning up Addigy services"

	# LaunchDaemons to unload and remove
	local launch_daemons=(
		"com.addigy.agent.plist"
		"com.addigy.auditor.plist"
		"com.addigy.block-macOS-13.plist"
		"com.addigy.collector.plist"
		"com.addigy.lan-cache.plist"
		"com.addigy.maintenance.plist"
		"com.addigy.policier.plist"
		"com.addigy.updater.plist"
		"com.addigy.watchdog.plist"
	)

	for daemon in "${launch_daemons[@]}"; do
		/bin/launchctl unload -w "/Library/LaunchDaemons/$daemon" >/dev/null 2>&1 || true
		rm -f "/Library/LaunchDaemons/$daemon" >/dev/null 2>&1 || true
	done

	# LaunchAgents to remove
	local launch_agents=(
		"com.addigy.agent-postlogin.plist"
		"com.addigy.agent-prelogin.plist"
		"com.addigy.self-service.plist"
	)

	for agent in "${launch_agents[@]}"; do
		rm -f "/Library/LaunchAgents/$agent" >/dev/null 2>&1 || true
	done

	write_log "Addigy services cleanup completed"
}

####################################
####        MIGRATION LOGIC      ####
####################################

function check_migration_status() {
	if [[ $total_migration_attempts -gt $MAX_RETRY_ATTEMPTS ]]; then
		log_section "MIGRATION FAILED"
		write_log "ERROR: Migration failed after $MAX_RETRY_ATTEMPTS attempts"
		write_log "Something is wrong with the migration process"
		exit $EXIT_MIGRATION_FAILED
	fi
	((total_migration_attempts++))

	# Check migration state
	if ! has_new_mdm && has_old_mdm; then
		write_log "Migration failed - $NEW_MDM MDM not configured, $OLD_MDM still present"
		write_log "Retrying migration..."
		perform_migration
	elif ! has_new_mdm && ! has_old_mdm; then
		write_log "Migration failed - No MDM configured"
		write_log "Retrying migration..."
		perform_migration
	elif has_new_mdm && ! has_old_mdm; then
		write_log "Migration successful - $NEW_MDM MDM configured, $OLD_MDM removed"
		touch "$MIGRATION_DONE_FILE"
	else
		write_log "Migration failed - $NEW_MDM MDM configured, $OLD_MDM still present"
		write_log "Retrying migration..."
		perform_migration
	fi

	# Verify antivirus removal (Addigy to Intune only)
	if [[ "$OLD_MDM" == Addigy && -e "$SOPHOS" ]]; then
		write_log "Sophos still present, removing in background"
		uninstall_sophos &
	fi
}

function perform_migration() {
	log_section "Starting Migration Process"

	# Check initial MDM status
	check_mdm_status

	# Install required components in parallel
	write_log "Installing required components..."
	install_swiftdialog &
	if [[ "$OLD_MDM" == Addigy ]]; then
		install_company_portal &
	fi

	# Uninstall antivirus in parallel (Addigy to Intune only)
	if [[ "$OLD_MDM" == Addigy ]]; then
		write_log "Uninstalling antivirus software..."
		uninstall_sophos &
	fi

	# Wait for all background tasks to complete
	wait
	write_log "All background tasks completed"

	# The background functions only exit their own subshell on failure
	if [[ ! -e "$DIALOG_APP" ]] || [[ "$OLD_MDM" == Addigy && ! -e "$COMPANY_PORTAL" ]]; then
		write_log "ERROR: swiftDialog or Company Portal is missing after install"
		exit $EXIT_INSTALLATION_FAILED
	fi

	# Wait for Apple's assignment before the progress window or any removal
	if [[ "$OLD_MDM" == Intune ]] && has_old_mdm; then
		check_ade_assignment
	fi

	start_progress_window

	if [[ "$OLD_MDM" == Addigy ]]; then
		# Drop Addigy MDM profiles
		drop_addigy_profiles

		# Guide user through Company Portal setup
		show_company_portal

		# Verify MDM status
		check_mdm_status

		# Check migration success
		check_migration_status

		# Remove Addigy agent
		remove_addigy_agent
	else
		# Drop Intune MDM profiles
		drop_intune_profile

		# Enroll in Addigy
		# and wait for the agent, unless the Mac went back to Intune
		enroll_in_addigy && wait_for_addigy_agent

		# Verify MDM status
		check_mdm_status

		# Check migration success
		check_migration_status

		# Remove Intune agent and Company Portal
		remove_intune_agent
	fi
}

####################################
####        MAIN EXECUTION       ####
####################################

function main() {
	# Initialize logging
	log_section "Migration Script Started"
	write_log "Script version: V1.1"

	case "$OLD_MDM:$NEW_MDM" in
		Addigy:Intune | Intune:Addigy) ;;
		*)
			write_log "ERROR: OLD_MDM and NEW_MDM must be Addigy and Intune in either order, set in migrate.sh"
			exit $EXIT_MIGRATION_FAILED
			;;
	esac
	write_log "Direction: $OLD_MDM to $NEW_MDM"

	if [[ -z "$API_KEY" ]]; then
		write_log "ERROR: API_KEY is not set in migrate.sh"
		exit $EXIT_MIGRATION_FAILED
	fi
	if [[ "$API_URL" != https://* ]]; then
		write_log "ERROR: API_URL is not set to an https:// address in migrate.sh"
		exit $EXIT_MIGRATION_FAILED
	fi

	# Initialize system
	ensure_mdmferry_directory
	clear_other_direction_state
	initialize_system_info

	# Check if migration is already complete
	write_log "Checking migration completion status"
	if [[ -f "$MIGRATION_DONE_FILE" ]] && [[ -f "$FILEVAULT_DONE_FILE" ]]; then
		write_log "Migration and FileVault rotation already completed"
		write_log "Unloading migration script"
		/bin/launchctl unload -w /Library/LaunchDaemons/com.mdmferry.intunemigration.plist >/dev/null 2>&1 || true
		exit $EXIT_SUCCESS
	fi

	# Perform migration if not already done
	if [[ ! -f "$MIGRATION_DONE_FILE" ]]; then
		write_log "Migration not completed, starting migration process"
		perform_migration
	else
		write_log "Migration already completed"
		if [[ "$OLD_MDM" == Addigy ]]; then
			remove_addigy_agent
		else
			remove_intune_agent
		fi
	fi

	# Handle FileVault
	log_section "FileVault Management"
	install_swiftdialog
	start_progress_window
	disable_filevault_if_enabled
	touch "$FILEVAULT_DONE_FILE"

	# Display completion message
	write_log "Migration completed successfully!"
	write_log " ███▄ ▄███▓ ██▓ ▄████  ██▀███  ▄▄▄     ▄▄▄█████▓▓█████ ▓█████▄ "
	write_log "▓██▒▀█▀ ██▒▓██▒██▒ ▀█▒▓██ ▒ ██▒████▄   ▓  ██▒ ▓▒▓█   ▀ ▒██▀ ██▌"
	write_log "▓██    ▓██░▒██▒██░▄▄▄░▓██ ░▄█ ▒██  ▀█▄ ▒ ▓██░ ▒░▒███   ░██   █▌"
	write_log "▒██    ▒██ ░██░▓█  ██▓▒██▀▀█▄ ░██▄▄▄▄██░ ▓██▓ ░ ▒▓█  ▄ ░▓█▄   ▌"
	write_log "▒██▒   ░██▒░██░▒▓███▀▒░██▓ ▒██▒▓█   ▓██▒ ▒██▒ ░ ░▒████▒░▒████▓ "
	write_log "░ ▒░   ░  ░░▓  ░▒   ▒ ░ ▒▓ ░▒▓░▒▒   ▓▒█░ ▒ ░░   ░░ ▒░ ░ ▒▒▓  ▒ "
	write_log "░  ░      ░ ▒ ░ ░   ░   ░▒ ░ ▒░ ▒   ▒▒ ░   ░     ░ ░  ░ ░ ▒  ▒ "
	write_log "░      ░    ▒ ░ ░   ░   ░░   ░  ░   ▒    ░         ░    ░ ░  ░ "
	write_log "       ░    ░       ░    ░          ░  ░           ░  ░   ░    "
	write_log "                                                        ░      "

	# Prompt for restart
	prompt_for_restart

	exit $EXIT_SUCCESS
}

# Execute main function
main "$@"
