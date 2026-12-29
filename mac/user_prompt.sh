#!/bin/bash

# Filled in from migrate.sh by build_prompt_packages.sh: two different names from Addigy, Intune, SimpleMDM, Jamf and Fleet
OLD_MDM=""
NEW_MDM=""

# schedule (popup, then fullscreen, then forced on the days below), or one fixed mode:
# popup (can be dismissed), fullscreen (blurred background, can be dismissed) or forced (15 minute countdown, then restart)
MIGRATION_MODE="schedule"
# Days after install that each stage of the schedule starts
POPUP_START_DAY=0
FULLSCREEN_START_DAY=7
FORCED_START_DAY=10
# Seconds to wait before asking again after the popup or fullscreen prompt is dismissed
REMIND_INTERVAL=86400
MIGRATION_PKG="/Library/MdmFerry/MigrateTo${NEW_MDM}Forced_1.1.pkg"

FORCED_TIMEOUT=900
# Same folder as migrate.sh: every direction but Addigy to Intune has its own, so a Mac can go back later
STATE_DIR="/Library/Application Support/MdmFerry"
if [[ "$OLD_MDM $NEW_MDM" != "Addigy Intune" ]]; then
	STATE_DIR="$STATE_DIR/${OLD_MDM}To${NEW_MDM}"
fi
START_FILE="$STATE_DIR/promptStart.txt"
DAY=86400
DIALOG_APP="/Library/Application Support/Dialog/Dialog.app"
DIALOG="/usr/local/bin/dialog"
DIALOG_URL="https://github.com/swiftDialog/swiftDialog/releases/download/v3.1.1/dialog-3.1.1-5000.pkg"
# swiftDialog 3.x requires macOS 15
DIALOG_URL_LEGACY="https://github.com/swiftDialog/swiftDialog/releases/download/v2.5.6/dialog-2.5.6-4805.pkg"

function migrationStarted() {
	[ -e "$STATE_DIR/migrationDone.txt" ] && return 0
	# The daemon plist is left behind after a finished migration, so it only counts for this direction
	[ -e "/Library/LaunchDaemons/com.mdmferry.intunemigration.plist" ] || return 1
	if grep -qx "readonly OLD_MDM=\"$OLD_MDM\"" /Library/MdmFerry/migrate.sh &&
		grep -qx "readonly NEW_MDM=\"$NEW_MDM\"" /Library/MdmFerry/migrate.sh; then
		return 0
	fi
	# An older Addigy to Intune migrate.sh may not have the values
	[[ "$OLD_MDM $NEW_MDM" == "Addigy Intune" ]] && ! grep -q '^readonly NEW_MDM=' /Library/MdmFerry/migrate.sh
}

function waitForConsoleUser() {
	local consoleUser
	consoleUser=$(stat -f%Su /dev/console)
	while [[ -z "$consoleUser" || "$consoleUser" == "root" || "$consoleUser" == "loginwindow" || "$consoleUser" == "_mbsetupuser" ]]; do
		sleep 5
		consoleUser=$(stat -f%Su /dev/console)
	done
}

function installSwiftDialog() {
	local tries=1 download_dir
	local url="$DIALOG_URL"
	if [[ "$(sw_vers -productVersion | cut -d. -f1)" -lt 15 ]]; then
		url="$DIALOG_URL_LEGACY"
	fi

	echo "Checking for swiftDialog"
	download_dir=$(mktemp -d /private/tmp/mdmferry.XXXXXX) || exit 1
	while [ ! -e "$DIALOG_APP" ]; do
		if [ "$tries" -gt 3 ]; then
			echo "swiftDialog install FAILED 3 times..."
			rm -rf "$download_dir"
			exit 1
		else
			echo "Downloading..."
			curl -Ls "$url" -o "$download_dir/swiftDialog.pkg" 2>&1
			echo "Installing..."
			installer -pkg "$download_dir/swiftDialog.pkg" -target / 2>&1

			# Check for success of last command
			if [ $? -eq 0 ]; then
				echo "swiftDialog install PASSED"
			else
				echo "swiftDialog install FAILED"
				echo "Retrying...."
			fi

			(( tries++ ))
		fi
	done

	rm -rf "$download_dir"
	echo "Found swiftDialog"
}

# Exit codes 1 and 201-255 mean swiftDialog could not show the dialog
function dialogFailed() {
	[[ $1 -eq 1 || ( $1 -ge 201 && $1 -le 255 ) ]]
}

# Epoch the schedule counts from, recreated if the file is missing, not a number or in the future
function getStart() {
	local start now
	now=$(date +%s)
	start=$(cat "$START_FILE" 2>/dev/null)
	if ! [[ "$start" =~ ^[0-9]+$ ]] || [[ $((10#$start)) -gt $now ]]; then
		mkdir -p "$(dirname "$START_FILE")"
		echo "$now" >"$START_FILE"
		chmod 644 "$START_FILE"
		start=$now
	fi
	echo $((10#$start))
}

# popup, fullscreen, forced, or none before the first stage starts
function currentStage() {
	if [[ "$MIGRATION_MODE" != "schedule" ]]; then
		echo "$MIGRATION_MODE"
		return
	fi

	local days=$(( ($(date +%s) - $(getStart)) / DAY ))
	if [[ $days -ge $FORCED_START_DAY ]]; then
		echo forced
	elif [[ $days -ge $FULLSCREEN_START_DAY ]]; then
		echo fullscreen
	elif [[ $days -ge $POPUP_START_DAY ]]; then
		echo popup
	else
		echo none
	fi
}

# Seconds until the stage after $1 starts, so a dialog that is left open closes when it does
function secondsToNextStage() {
	local next_day=$FORCED_START_DAY
	[[ "$1" == "popup" ]] && next_day=$FULLSCREEN_START_DAY
	local seconds=$(( $(getStart) + next_day * DAY - $(date +%s) ))
	[[ $seconds -lt 1 ]] && seconds=1
	echo "$seconds"
}

# showDialog <stage> [timer seconds]
function showDialog() {
	local stage="$1"
	local name="$NEW_MDM" title="$NEW_MDM"
	case "$NEW_MDM" in
		Intune) name="Microsoft Intune" ;;
		Jamf) name="Jamf Pro" title="Jamf Pro" ;;
	esac
	local message="A migration into $name is required. The process usually takes 10 minutes and requires a restart."
	local args=(--title "Migrate to $title" --icon "SF=arrow.triangle.2.circlepath" --button1text "Now" --ontop)

	if [[ "$stage" != "forced" ]]; then
		if [[ "$MIGRATION_MODE" == "schedule" ]]; then
			message="$message The migration will be required from $(date -r $(( $(getStart) + FORCED_START_DAY * DAY )) "+%A, %B %-d"). Click Now to start, or Later to be reminded again."
		else
			message="$message Click Now to start, or Later to be reminded again."
		fi
		args+=(--button2text "Later")
		[[ -n "$2" ]] && args+=(--timer "$2" --hidetimerbar)
	fi

	case "$stage" in
		fullscreen)
			args+=(--blurscreen --width 80% --height 80%)
			;;
		forced)
			message="$message Please save your work, this Mac will restart in 15 minutes."
			args+=(--timer "$2")
			;;
	esac

	"$DIALOG" --message "$message" "${args[@]}"
}

function installMigrationPackage() {
	echo "User Consented MIGRATING"
	if [[ ! -e "$MIGRATION_PKG" ]]; then
		echo "Migration package $MIGRATION_PKG is missing"
		return 1
	fi
	if ! installer -pkg "$MIGRATION_PKG" -target /; then
		echo "Migration package install FAILED"
		return 1
	fi
}

function promptLoop() {
	local stage code timer
	local last_stage=""
	local next_prompt=0
	while true; do
		if migrationStarted; then
			echo "Migration already done or in progress"
			exit 0
		fi
		waitForConsoleUser

		stage=$(currentStage)
		if [[ "$stage" == "forced" ]]; then
			forcedFlow
		fi

		# Prompt when a new stage starts, or when the reminder is due
		if [[ "$stage" != "none" ]] && { [[ "$stage" != "$last_stage" ]] || [[ $(date +%s) -ge $next_prompt ]]; }; then
			timer=""
			[[ "$MIGRATION_MODE" == "schedule" ]] && timer=$(secondsToNextStage "$stage")
			showDialog "$stage" "$timer"
			code=$?
			if [[ $code -eq 0 ]]; then
				installMigrationPackage
				exit $?
			elif dialogFailed "$code"; then
				echo "Dialog could not be shown (code $code)"
				exit 1
			fi

			echo "Dialog dismissed (code $code), asking again in $REMIND_INTERVAL seconds"
			last_stage="$stage"
			next_prompt=$(( $(date +%s) + REMIND_INTERVAL ))
		fi

		# Poll the clock instead of one long sleep, which pauses while the Mac sleeps
		sleep 60
	done
}

function forcedFlow() {
	local deadline=$(( $(date +%s) + FORCED_TIMEOUT ))
	local remaining code
	while true; do
		remaining=$(( deadline - $(date +%s) ))
		if [[ $remaining -le 0 ]]; then
			echo "Timer expired"
			shutdown -r now
			exit 0
		fi

		showDialog forced "$remaining"
		code=$?
		if [[ $code -eq 0 ]]; then
			installMigrationPackage
			exit $?
		elif [[ $code -eq 4 ]]; then
			echo "Timer expired"
			shutdown -r now
			exit 0
		elif dialogFailed "$code"; then
			echo "Dialog could not be shown (code $code)"
			exit 1
		fi

		echo "Dialog closed (code $code), showing it again"
		sleep 2
	done
}

case "$MIGRATION_MODE" in
	schedule | popup | fullscreen | forced) ;;
	*)
		echo "Unknown MIGRATION_MODE: $MIGRATION_MODE"
		exit 1
		;;
esac

bad_mdm=""
for mdm in "$OLD_MDM" "$NEW_MDM"; do
	case "$mdm" in
		Addigy | Intune | SimpleMDM | Jamf | Fleet) ;;
		*) bad_mdm=true ;;
	esac
done
if [[ -n "$bad_mdm" || "$OLD_MDM" == "$NEW_MDM" ]]; then
	echo "OLD_MDM and NEW_MDM must be two different names from Addigy, Intune, SimpleMDM, Jamf and Fleet, got: '$OLD_MDM' '$NEW_MDM'"
	exit 1
fi

if [[ "$MIGRATION_MODE" == "schedule" ]]; then
	for day in "$POPUP_START_DAY" "$FULLSCREEN_START_DAY" "$FORCED_START_DAY"; do
		if ! [[ "$day" =~ ^[0-9]+$ ]]; then
			echo "Start days must be whole numbers, got: $day"
			exit 1
		fi
	done
	POPUP_START_DAY=$((10#$POPUP_START_DAY))
	FULLSCREEN_START_DAY=$((10#$FULLSCREEN_START_DAY))
	FORCED_START_DAY=$((10#$FORCED_START_DAY))
	if [[ $POPUP_START_DAY -gt $FULLSCREEN_START_DAY || $FULLSCREEN_START_DAY -gt $FORCED_START_DAY ]]; then
		echo "Start days must not decrease: POPUP_START_DAY <= FULLSCREEN_START_DAY <= FORCED_START_DAY"
		exit 1
	fi
fi

if migrationStarted; then
	echo "Migration already done or in progress"
	exit 0
fi

waitForConsoleUser
installSwiftDialog
promptLoop
