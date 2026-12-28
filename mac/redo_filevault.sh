#!/bin/bash
/bin/launchctl unload -w /Library/LaunchDaemons/com.mdmferry.intunemigration.plist > /dev/null 2>&1
rm -f "/Library/Application Support/MdmFerry/rotatedFileVault.txt"
rm -f "/Library/Application Support/MdmFerry/IntuneToAddigy/rotatedFileVault.txt"
/bin/launchctl load -w /Library/LaunchDaemons/com.mdmferry.intunemigration.plist > /dev/null 2>&1
