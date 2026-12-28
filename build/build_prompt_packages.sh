#!/bin/bash
# Builds MigrationScheduled.pkg, MigrationPopup.pkg, MigrationFullscreen.pkg and 15MinForcedRestart.pkg into dist/ from mac/user_prompt.sh,
# bundling the MigrateTo<NEW_MDM>Forced_1.1.pkg for the direction set in mac/migrate.sh. Run build_migration_package.sh first (see README).
set -e

REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
DIST_DIR="$REPO_DIR/dist"
MIGRATE_SH="$REPO_DIR/mac/migrate.sh"
BUILD_DIR=$(mktemp -d)
trap 'rm -rf "$BUILD_DIR"' EXIT

if grep -q '^readonly API_KEY=""' "$MIGRATE_SH"; then
	echo "API_KEY is not set in mac/migrate.sh; set it and rebuild the migration package first (see README)" >&2
	exit 1
fi
if ! grep -q '^readonly API_URL="https://' "$MIGRATE_SH"; then
	echo "API_URL is not set to an https:// address in mac/migrate.sh; set it and rebuild the migration package first (see README)" >&2
	exit 1
fi
OLD_MDM=$(sed -n 's/^readonly OLD_MDM="\(.*\)"$/\1/p' "$MIGRATE_SH")
NEW_MDM=$(sed -n 's/^readonly NEW_MDM="\(.*\)"$/\1/p' "$MIGRATE_SH")
if [[ "$OLD_MDM $NEW_MDM" != "Addigy Intune" && "$OLD_MDM $NEW_MDM" != "Intune Addigy" ]]; then
	echo "OLD_MDM and NEW_MDM in mac/migrate.sh must be Addigy and Intune (either order); set them and rebuild the migration package first (see README)" >&2
	exit 1
fi

# The state folder for the direction: Intune to Addigy uses its own subfolder
STATE_DIR="/Library/Application Support/MdmFerry"
if [[ "$NEW_MDM" == "Addigy" ]]; then
	STATE_DIR="$STATE_DIR/IntuneToAddigy"
fi

MIGRATION_PKG_NAME="MigrateTo${NEW_MDM}Forced_1.1.pkg"
MIGRATION_PKG="$DIST_DIR/$MIGRATION_PKG_NAME"
if [[ ! -f "$MIGRATION_PKG" ]]; then
	echo "Missing $MIGRATION_PKG; build it first (see README)" >&2
	exit 1
fi
pkgutil --expand-full "$MIGRATION_PKG" "$BUILD_DIR/migration_expanded"
if ! cmp -s "$BUILD_DIR/migration_expanded/Payload/Library/MdmFerry/migrate.sh" "$MIGRATE_SH"; then
	echo "$MIGRATION_PKG is stale: its migrate.sh differs from the repo's mac/migrate.sh; rebuild it first" >&2
	exit 1
fi

# build_package <mode> <package name> <load the daemon at install: yes|no>
build_package() {
	local mode="$1" package_name="$2" load_daemon="$3"
	local root="$BUILD_DIR/$mode"

	mkdir -p "$root/files/Library/MdmFerry" "$root/files/Library/LaunchDaemons" "$root/scripts"

	sed -e "s/^MIGRATION_MODE=.*/MIGRATION_MODE=\"$mode\"/" \
		-e "s/^OLD_MDM=.*/OLD_MDM=\"$OLD_MDM\"/" \
		-e "s/^NEW_MDM=.*/NEW_MDM=\"$NEW_MDM\"/" \
		"$REPO_DIR/mac/user_prompt.sh" >"$root/files/Library/MdmFerry/userPrompt.sh"
	if ! grep -qx "MIGRATION_MODE=\"$mode\"" "$root/files/Library/MdmFerry/userPrompt.sh" ||
		! grep -qx "OLD_MDM=\"$OLD_MDM\"" "$root/files/Library/MdmFerry/userPrompt.sh" ||
		! grep -qx "NEW_MDM=\"$NEW_MDM\"" "$root/files/Library/MdmFerry/userPrompt.sh"; then
		echo "Could not set MIGRATION_MODE=\"$mode\", OLD_MDM and NEW_MDM in user_prompt.sh" >&2
		exit 1
	fi
	cp "$MIGRATION_PKG" "$root/files/Library/MdmFerry/$MIGRATION_PKG_NAME"
	chmod 600 "$root/files/Library/MdmFerry/$MIGRATION_PKG_NAME"

	cat >"$root/files/Library/LaunchDaemons/com.mdmferry.forcemigrate.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Label</key>
	<string>com.mdmferry.forcemigrate</string>
	<key>ProgramArguments</key>
	<array>
		<string>/bin/bash</string>
		<string>/Library/MdmFerry/userPrompt.sh</string>
	</array>
	<key>RunAtLoad</key>
	<true/>
	<key>KeepAlive</key>
	<dict>
		<key>SuccessfulExit</key>
		<false/>
	</dict>
	<key>ThrottleInterval</key>
	<integer>300</integer>
	<key>StandardOutPath</key>
	<string>/Library/Logs/com.mdmferry.forcemigrate.log</string>
	<key>StandardErrorPath</key>
	<string>/Library/Logs/com.mdmferry.forcemigrate.log</string>
</dict>
</plist>
PLIST

	# Installing one package replaces another, so stop any daemon that is already running
	cat >"$root/scripts/preinstall" <<'EOF2'
#!/bin/bash

/bin/launchctl bootout system/com.mdmferry.forcemigrate >/dev/null 2>&1 || true

exit 0
EOF2

	# Unquoted: ${MIGRATION_PKG_NAME} is filled in here; the only $ in this block is that one
	cat >"$root/scripts/postinstall" <<EOF2
#!/bin/bash

rm -f /Library/LaunchAgents/com.mdmferry.forcemigrate.plist /Library/Scripts/userPrompt.sh

# Migration packages from earlier or opposite builds contain an API key, so remove them
find /Library/MdmFerry -maxdepth 1 -name 'MigrateTo*Forced_*.pkg' ! -name '${MIGRATION_PKG_NAME}' -delete

chown root:wheel /Library/LaunchDaemons/com.mdmferry.forcemigrate.plist /Library/MdmFerry/userPrompt.sh /Library/MdmFerry/${MIGRATION_PKG_NAME}
chmod 644 /Library/LaunchDaemons/com.mdmferry.forcemigrate.plist
chmod 755 /Library/MdmFerry/userPrompt.sh
chmod 600 /Library/MdmFerry/${MIGRATION_PKG_NAME}
EOF2
	if [[ "$mode" == "schedule" ]]; then
		# Created only if absent so reinstalling doesn't restart the schedule
		# Unquoted: ${STATE_DIR} is filled in here; the only $ in this block is that one
		cat >>"$root/scripts/postinstall" <<EOF2

mkdir -p "${STATE_DIR}"
if [ ! -e "${STATE_DIR}/promptStart.txt" ]; then
	date +%s >"${STATE_DIR}/promptStart.txt"
fi
chown root:wheel "${STATE_DIR}/promptStart.txt"
chmod 644 "${STATE_DIR}/promptStart.txt"
EOF2
	fi
	if [[ "$load_daemon" == "yes" ]]; then
		printf '\n/bin/launchctl load -w /Library/LaunchDaemons/com.mdmferry.forcemigrate.plist\n' >>"$root/scripts/postinstall"
	else
		# Not loaded here: the forced prompt starts at next boot so deploying doesn't start a countdown mid-day
		printf '\n' >>"$root/scripts/postinstall"
	fi
	printf '\nexit 0\n' >>"$root/scripts/postinstall"
	chmod +x "$root/scripts/preinstall" "$root/scripts/postinstall"

	find "$root" -name '.DS_Store' -type f -delete
	/usr/bin/xattr -rc "$root"

	COPYFILE_DISABLE=1 /usr/bin/pkgbuild --quiet --root "$root/files" \
		--install-location "/" \
		--scripts "$root/scripts" \
		--identifier com.mdmferry.forcemigrate \
		--version 1.1 \
		--ownership recommended \
		"$DIST_DIR/$package_name"

	echo "Built $DIST_DIR/$package_name"
}

build_package schedule MigrationScheduled.pkg yes
build_package popup MigrationPopup.pkg yes
build_package fullscreen MigrationFullscreen.pkg yes
build_package forced 15MinForcedRestart.pkg no
