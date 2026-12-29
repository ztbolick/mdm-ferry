#!/bin/bash

identifier="${identifier:-}"   # com.company.package
packageName="${packageName:-}"  # Package
version="${version:-}"      # 1.0
target="${target:-}"       # main_script_name.sh

REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"

# The target of the LaunchDaemon: mac/migrate.sh unless target= says otherwise
[[ -z "$target" ]] && target="$REPO_DIR/mac/migrate.sh"
targetPath=${target%/}
targetName=${targetPath##*/}
echo "Target Name is: $targetName"
if [[ -f "$targetPath" ]] && grep -q '^readonly API_KEY=""' "$targetPath"; then
    echo "Error: API_KEY is not set in $targetName; set it before building (see README)" >&2
    exit 1
fi
if [[ -f "$targetPath" ]] && grep -q '^readonly API_URL=' "$targetPath" && ! grep -q '^readonly API_URL="https://' "$targetPath"; then
    echo "Error: API_URL is not set to an https:// address in $targetName; set it before building (see README)" >&2
    exit 1
fi
# Prints why the direction set in a migrate.sh can't be built, nothing if it can
direction_error() {
    local old new side mdm host old_host="" new_host=""
    old=$(sed -n 's/^readonly OLD_MDM="\(.*\)"$/\1/p' "$1")
    new=$(sed -n 's/^readonly NEW_MDM="\(.*\)"$/\1/p' "$1")
    for mdm in "$old" "$new"; do
        case "$mdm" in
            Addigy | Intune | SimpleMDM | Jamf | Fleet) ;;
            *) old="$new" ;;
        esac
    done
    if [[ "$old" == "$new" ]]; then
        echo "OLD_MDM and NEW_MDM must be two different names from Addigy, Intune, SimpleMDM, Jamf and Fleet"
        return
    fi
    for side in OLD NEW; do
        mdm="$old"
        [[ "$side" == NEW ]] && mdm="$new"
        [[ "$mdm" == SimpleMDM || "$mdm" == Jamf || "$mdm" == Fleet ]] || continue
        host=$(sed -n "s/^readonly ${side}_MDM_HOST=\"\(.*\)\"$/\1/p" "$1")
        if ! [[ "$host" =~ ^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+$ ]]; then
            echo "${side}_MDM_HOST must be the $mdm server's hostname"
            return
        fi
        host=".$(echo "$host" | tr '[:upper:]' '[:lower:]')"
        [[ "$side" == OLD ]] && old_host="$host"
        [[ "$side" == NEW ]] && new_host="$host"
    done
    if [[ -n "$old_host" && -n "$new_host" ]] && [[ "$old_host" == *"$new_host" || "$new_host" == *"$old_host" ]]; then
        echo "OLD_MDM_HOST and NEW_MDM_HOST must not be the same host or one inside the other"
    fi
}
if [[ -f "$targetPath" ]] && grep -Eq '^readonly (OLD|NEW)_MDM=' "$targetPath"; then
    problem=$(direction_error "$targetPath")
    if [[ -n "$problem" ]]; then
        echo "Error: $problem in $targetName; set it before building (see README)" >&2
        exit 1
    fi
    newMdm=$(sed -n 's/^readonly NEW_MDM="\(.*\)"$/\1/p' "$targetPath")
fi

# The migration itself needs no prompts: the label and file name are what the other scripts look for
if [[ "$targetPath" -ef "$REPO_DIR/mac/migrate.sh" ]]; then
    identifier="${identifier:-com.mdmferry.intunemigration}"
    packageName="${packageName:-MigrateTo${newMdm}Forced}"
    version="${version:-1.1}"
fi

# Prompt for the identifier, strip off .plist if it is included
[[ -z "$identifier" ]] && identifier=$(osascript -e 'set identifier to the text returned of (display dialog "Enter the identifier of the package." default answer "com.company.package")' 2> /dev/null)
[[ -z "$identifier" ]] && echo "User cancelled; exiting" && exit 0
identifier=${identifier%.plist*}
echo "Identifier set to: $identifier"

# Prompt for the name of the package, strip off .pkg if it is included
[[ -z "$packageName" ]] && packageName=$(osascript -e 'set packageName to the text returned of (display dialog "Enter the name of the package." default answer "Package Name")' 2> /dev/null)
[[ -z "$packageName" ]] && echo "User cancelled; exiting" && exit 0
packageName=${packageName%.pkg*}
echo "Package Name set to: $packageName"

# Prompt for the version
[[ -z "$version" ]] && version=$(osascript -e 'set theVersion to the text returned of (display dialog "Enter the version of the package." default answer "1.0")' 2> /dev/null)
[[ -z "$version" ]] && echo "User cancelled; exiting" && exit 0
echo "Version set to: $version"

# Configure the target and warn if .app is chosen
if [[ "$targetName" == *.app ]]; then
    echo "Warning user of LaunchDaemon use to open applications."
    [[ -z "$confirmation" ]] && confirmation=$(osascript -e 'display dialog "Opening an app that requires a GUI is better suited for a LaunchAgent. Are you sure you want to continue?" buttons {"Cancel","I Understand"} default button 2 with icon 2' 2> /dev/null)
    [[ -z "$confirmation" ]] && echo "User cancelled; exiting." && exit 0
    echo "Setting LaunchDaemon program arguments to open an app..."
    programArguments="/usr/bin/open"
    targetMode=755
else
    echo "Setting LaunchDaemon program arguments to run a script..."
    targetMode=700
    # Try to determine the program arguments from the script's shebang
    case "$(head -n 1 "$targetPath")" in
        *bash)
            programArguments="/bin/bash"
            ;;
        *zsh)
            programArguments="/bin/zsh"
            ;;
        *sh)
            programArguments="/bin/sh"
            ;;
        *python*)
            programArguments="/usr/bin/python3"
            ;;
    esac
fi
echo "Program Arguments set to: $programArguments"

# Create our build directories, removed again on exit
BUILD_DIR=$(mktemp -d) || exit 1
trap 'rm -rf "$BUILD_DIR"' EXIT
mkdir -p "$BUILD_DIR/files/Library/LaunchDaemons"
mkdir -p "$BUILD_DIR/files/Library/MdmFerry/"
mkdir -p "$BUILD_DIR/scripts"
mkdir -p "$BUILD_DIR/build"

# Move target into place
echo "Moving $targetName to temporary build directory..."
cp -R "$targetPath" "$BUILD_DIR/files/Library/MdmFerry/"
chmod -R $targetMode "$BUILD_DIR/files/Library/MdmFerry/$targetName"

# Create the LaunchDaemon plist
echo "Creating the LaunchDaemon plist..."
cat << EOF > "$BUILD_DIR/files/Library/LaunchDaemons/$identifier.plist"
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Label</key>
	<string>$identifier</string>
	<key>ProgramArguments</key>
	<array>
		<string>$programArguments</string>
		<string>/Library/MdmFerry/$targetName</string>
	</array>
	<key>RunAtLoad</key>
	<true/>
	<key>KeepAlive</key>
	<true/>
	<key>StandardErrorPath</key>
	<string>/Library/Logs/$identifier.log</string>
	<key>StandardOutPath</key>
	<string>/Library/Logs/$identifier.log</string>
</dict>
</plist>
EOF

# Create the preinstall script
echo "Creating the preinstall/postinstall scripts..."
cat << EOF > "$BUILD_DIR/scripts/preinstall"
#!/bin/bash

# Stop our LaunchDaemon
/bin/launchctl unload -w /Library/LaunchDaemons/$identifier.plist

exit 0
EOF

# Create the postinstall script
cat << EOF > "$BUILD_DIR/scripts/postinstall"
#!/bin/bash

# Set permissions on LaunchDaemon and Script
chown root:wheel /Library/LaunchDaemons/$identifier.plist
chmod 644 /Library/LaunchDaemons/$identifier.plist
chown -R root:wheel "/Library/MdmFerry/$targetName"
chmod -R $targetMode "/Library/MdmFerry/$targetName"

# Start our LaunchDaemon
/bin/launchctl load -w /Library/LaunchDaemons/$identifier.plist

exit 0
EOF

# Set permission on the preinstall/postinstall scripts
chmod +x "$BUILD_DIR/scripts/postinstall"
chmod +x "$BUILD_DIR/scripts/preinstall"

# Remove any unwanted .DS_Store files from the temp build directory
find "$BUILD_DIR/" -name '*.DS_Store' -type f -delete

# Remove any extended attributes (ACEs) from the temp build directory
/usr/bin/xattr -rc "$BUILD_DIR"

# Build the .pkg
echo "Building the .pkg in: $BUILD_DIR/build/"
COPYFILE_DISABLE=1 /usr/bin/pkgbuild --quiet --root "$BUILD_DIR/files/" \
    --install-location "/" \
    --scripts "$BUILD_DIR/scripts/" \
    --identifier "$identifier" \
    --version "$version" \
    --ownership recommended \
    "$BUILD_DIR/build/${packageName}_${version}.pkg"

# shellcheck disable=SC2181
if [[ "$?" != "0" ]]; then
    echo "Build failed."
    exit 1
fi

pkg="${packageName}_${version}.pkg"
mkdir -p "$REPO_DIR/dist" && cp "$BUILD_DIR/build/$pkg" "$REPO_DIR/dist/$pkg" || {
    echo "Error: could not copy $pkg to $REPO_DIR/dist" >&2
    exit 1
}
echo "Built $REPO_DIR/dist/$pkg"
