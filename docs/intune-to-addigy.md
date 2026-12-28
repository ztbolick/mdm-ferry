# Intune to Addigy

The overview, the flags and keys, and the quick start are in the [README](../README.md).

This moves a Mac from Intune to Addigy. Nothing carries over: you rebuild the profiles, scripts and apps in Addigy yourself. Do the steps in this order, and pilot on a few Macs before you roll out ([step h](#h-pilot-checklist)).

## a. Export the FileVault keys from Intune
Export the FileVault recovery keys from Intune and store them securely before you deploy. Don't count on Intune keeping them after a retire. A user who forgets their password with no key can lose their data.

## b. Rebuild the profiles, scripts and apps in Addigy
Nothing carries over from Intune. In Addigy:
* Turn on Secure Enrollment for the policy the Macs will use.
* Add an ADE token, so the Macs can enroll through Apple Business.
* Create a FileVault setting that turns FileVault on and escrows the personal recovery key. Without it FileVault stays off after the migration.
* Rebuild the profiles, scripts and apps the Macs need, and move any Apps and Books licenses to the Addigy token.

## c. Reassign the Macs in Apple Business
In Apple Business, reassign each Mac from the Intune server to the Addigy server. No deadline is needed.

Until a Mac is reassigned, the script leaves it in Intune and checks again every 3 hours, because Apple limits how often it can look. The check reads the Configuration URL from `profiles show -type enrollment` and looks for `addigy` in it. Only Macs in Apple Business (ADE) are supported. A Mac outside Apple Business stays in Intune.

## d. Register an app in Entra (for the Graph calls)
The server calls Microsoft Graph to retire Macs, so it needs an app registration in Entra.

1. Register a new app in the Microsoft Entra admin center.
2. Under API permissions, add these two Microsoft Graph **Application** permissions. Not delegated permissions.
	* `DeviceManagementManagedDevices.Read.All`
	* `DeviceManagementManagedDevices.PrivilegedOperations.All`
3. Grant admin consent for the tenant.
4. Create a client secret.
5. Give the tenant ID, the client ID and the client secret to `setup_server.sh` when it asks ([server setup](server.md#setting-it-up)).

The client secret stays on the server. It never goes into a package. A package can be pulled apart, and the secret would work against your whole tenant.

## e. Create retire_serials.txt
The server only retires Macs whose serial is listed in `retire_serials.txt`. A missing file refuses every Mac, so make it before you deploy. The format and where it goes are in [retire_serials.txt](server.md#retire_serialstxt).

## f. Set the flags, build, and push from Intune
1. In `mac/migrate.sh`, set `readonly OLD_MDM="Intune"` and `readonly NEW_MDM="Addigy"`.
2. Run `bash build/build_migration_package.sh` ([building the pkg](addigy-to-intune.md#building-the-pkg)). It writes `dist/MigrateToAddigyForced_1.1.pkg`.
3. Run `bash build/build_prompt_packages.sh`. Pick a [prompt package](addigy-to-intune.md#the-prompt-packages), `MigrationScheduled.pkg` is recommended. It carries the migration package inside it.
4. Push that prompt package from Intune as a macOS app. Use an app type that stays on the Mac after it leaves Intune.

## g. What happens on the Mac
1. The user gets the prompt the schedule calls for and clicks Now. The popup and fullscreen prompts can be dismissed, and the forced one gives 15 minutes.
2. The migration package installs. Its LaunchDaemon `com.mdmferry.intunemigration` runs `migrate.sh`, which waits for a user to log in.
3. If the Mac isn't reassigned to Addigy in Apple Business, the script logs it and waits, checking every 3 hours. The Mac stays in Intune until then.
4. swiftDialog installs and the [progress window](addigy-to-intune.md#progress-window) opens.
5. The Mac asks the server to retire it from Intune. After an accepted request it waits an hour before asking again. A failed request is tried again after 30 seconds. This repeats until Intune's MDM profile is gone.
6. Once Intune's profile is gone, the Mac runs `profiles renew -type enrollment` and shows a dialog. **The user approves the enrollment themselves**, in the Remote Management screen or the Device Enrollment notification in System Settings, and may be asked for the Mac password. **Every user must be a local admin** to approve it. If nobody approves within 30 minutes, the dialog comes back and enrollment is requested again.
7. When Addigy's MDM profile appears, the script waits up to 30 minutes for the Addigy agent (`/Library/Addigy/go-agent`), which should install itself. If it doesn't appear in that time, the script logs a warning and carries on.
8. The script checks that Addigy is the only MDM. Only then does it remove the Intune agent (its LaunchDaemon, LaunchAgent and files), and Company Portal, and tells the server the migration is finished. If Intune has come back by then, nothing is removed and the migration starts over, up to 4 times per run.
9. FileVault is turned off. The user types their Mac password into a dialog, and the script repeats until FileVault is off ([how that works](addigy-to-intune.md#filevault-regeneration)).
10. The user gets a restart prompt with 5 minutes on the clock, then the Mac restarts. After the restart Addigy's FileVault setting turns FileVault back on and escrows the key.

**The disk is unencrypted from step 9 until Addigy turns FileVault back on after the restart.** Check in Addigy that every Mac in the migration ends up encrypted with an escrowed key. A Mac without an escrowed key is one you can't recover if its password is forgotten.

## h. Pilot checklist
Start with one Mac per macOS version you run, and check that:
* `sudo profiles show -type enrollment` shows a Configuration URL containing "addigy" once the Mac is reassigned in Apple Business. The script looks for exactly that.
* Addigy's MDM profile (`com.github.addigy.mdm.mdm`) and agent are on the Mac.
* The Intune agent and Company Portal are gone.
* FileVault is back on after the restart, with a key in Addigy.

## i. Remove the Entra device records
Retire leaves the Mac's device records in Entra. Remove them separately in Entra. MdmFerry doesn't touch them.

## Troubleshooting
1. `/retire` answers 403
	* The serial is not in `retire_serials.txt`, or the file is missing
	* Add the serial to `/var/lib/mdmferry/retire_serials.txt` (see [step e](#e-create-retire_serialstxt))
2. `/retire` answers 409
	* Intune has more than one record for that serial. Delete the stale one in Intune and the Mac retries
	* A 409 also means the Intune device is not macOS, or its serial differs. Check it in Intune
3. `/retire` answers 404
	* Intune doesn't have the serial, and the server has no Intune migration record for it
	* Check the serial, and check the Mac is still enrolled in Intune
4. `/retire` answers 503
	* Graph couldn't be reached, refused the call, or the Graph settings are missing
	* The Mac retries. Check `sudo journalctl -u mdmferry -f` for the reason
5. A Mac can go back the other way later. Each direction has its own state files, and a migration deletes the other direction's files when it starts, so a Mac that went Addigy to Intune can later go Intune to Addigy.

A FileVault prompt that won't go away is covered under [Addigy to Intune troubleshooting](addigy-to-intune.md#troubleshooting).
