# Addigy to Intune

The overview, the flags and keys, and the quick start are in the [README](../README.md). This page has the rest. The prompt packages, schedule, progress window and FileVault step work the same [going the other way](intune-to-addigy.md).

## Before you start
* An Addigy API token and organization ID for the server ([tokens](server.md#tokens))
* Intune licenses for your users

> **WARNING: Addigy deletes a Mac's escrowed FileVault recovery key at the START of its migration** (the first `/unenroll`), not at the end. Export the keys from Addigy and store them securely before you deploy. If a migration stalls before FileVault is turned off and no key was exported, a user who forgets their password can lose their data.

## Building the PKG
* `mac/migrate.sh` is the guts of this and it's customizable
* Adjust it to set the parameters you want to have
* Set `API_KEY`, `API_URL`, `OLD_MDM` and `NEW_MDM` at the top of it first ([set the flags and keys](../README.md#1-set-the-flags-and-keys))
* Build it:

```
bash build/build_migration_package.sh
```

* That writes `dist/MigrateToIntuneForced_1.1.pkg` (`dist/MigrateToAddigyForced_1.1.pkg` for Intune to Addigy). It is the migration itself: LaunchDaemon `com.mdmferry.intunemigration` running `/Library/MdmFerry/migrate.sh`
* The identifier has to stay `com.mdmferry.intunemigration`, because `migrate.sh` and `redo_filevault.sh` unload that LaunchDaemon label. The package name has to match the direction, because `build_prompt_packages.sh` looks for `MigrateTo<NEW_MDM>Forced_1.1.pkg`. The script gets both right on its own
* The env vars `identifier`, `packageName`, `version` and `target` override the defaults. With a `target` other than `mac/migrate.sh`, it asks for whatever you didn't set
* Then build the prompt packages. It reads the migration package from `dist/`, writes the four prompt packages there, and refuses to build if the migration package is missing or its `migrate.sh` differs from the repo's:

```
bash build/build_prompt_packages.sh
```

## The prompt packages
`mac/user_prompt.sh` is the prompt your users see. On the Mac it is installed as `/Library/MdmFerry/userPrompt.sh`. It runs as root from the LaunchDaemon `com.mdmferry.forcemigrate`, waits for someone to log in, and installs the bundled migration package when they click "Now". It does nothing if the Mac is already migrated or migrating. If it stops on an error, such as a failed install, launchd starts it again, at most every 5 minutes. The prompt says which MDM the Mac is moving into. There are four flavors, pick one per Mac:

| Package | `MIGRATION_MODE` | What the user sees | Starts |
|---|---|---|---|
| `MigrationScheduled.pkg` (recommended) | `schedule` | A popup, then a fullscreen prompt, then the forced restart, on the days you choose | Right after install |
| `MigrationPopup.pkg` | `popup` | A normal prompt with "Now" and "Later". Later (or closing it) asks again after `REMIND_INTERVAL`. | Right after install |
| `MigrationFullscreen.pkg` | `fullscreen` | The same prompt in a big window with the screen blurred behind it | Right after install |
| `15MinForcedRestart.pkg` | `forced` | "Now" only and a 15 minute countdown. Closing it just shows it again with the time that is left. When the time is up the Mac restarts. | Next boot, so deploying doesn't start a countdown mid-day |

All four use the same identifier and daemon label, so installing one replaces whichever is on the Mac. Installing one also deletes any other `MigrateTo*Forced_*.pkg` left in `/Library/MdmFerry`, so an old or opposite-direction migration package doesn't stay on the Mac.

### The schedule (recommended)
The days are counted from the first install of `MigrationScheduled.pkg`. Set them at the top of `mac/user_prompt.sh` and rebuild:

```
POPUP_START_DAY=0
FULLSCREEN_START_DAY=7
FORCED_START_DAY=10
```

With those numbers a Mac that gets the package on a Monday sees:
* Day 0 (Monday): the popup. "Later" asks again the next day.
* Day 7 (the next Monday): the fullscreen prompt, right away even if a popup reminder isn't due yet.
* Day 10 (Thursday): the forced prompt with the 15 minute countdown. It also kicks in on a Mac that has been running the whole time.

The popup and fullscreen messages tell the user the date the migration becomes required. Rules for the numbers: whole numbers, never decreasing (`POPUP_START_DAY` <= `FULLSCREEN_START_DAY` <= `FORCED_START_DAY`), otherwise the script logs it and stops. If two stages share a day the later one wins. Before `POPUP_START_DAY` nothing is shown.

The start time is saved in `/Library/Application Support/MdmFerry/promptStart.txt` (Addigy to Intune) or `/Library/Application Support/MdmFerry/IntuneToAddigy/promptStart.txt` (Intune to Addigy). Reinstalling or rebuilding with different days does not restart the clock. To restart it on a Mac, delete that file.

* `REMIND_INTERVAL` (seconds, default 86400 = one day) is how long to wait after a dismissed prompt. The script checks the clock about once a minute, so a sleeping Mac doesn't lose track. Before every prompt it checks again that the Mac isn't migrated and that someone is logged in.

## Deployment Options
* You have options here
1. Put that onto USB and run it on people's macs (least favorite)
2. Upload it into a storage location S3, Azure Blob, SMB share write a script to run it (Okay)

```
curl -L "someStoreageURL" -o "/private/tmp/Intune Migration_9.0.pkg"
/usr/sbin/installer -pkg "/private/tmp/Intune Migration_9.0.pkg" -target /
```

3. Create a custom software in Addigy that installs it (Best)

For Intune to Addigy, the prompt package goes out from Intune instead, see [step f](intune-to-addigy.md#f-set-the-flags-build-and-push-from-intune).

## What happens on the Mac
1. The user gets the prompt the schedule calls for and clicks Now.
2. The migration package installs, and its LaunchDaemon runs `migrate.sh`.
3. It installs Company Portal and removes Sophos.
4. The server deletes the device from Addigy.
5. The user signs in to Company Portal to join Intune.
6. The Addigy agent is removed.
7. FileVault is turned off.
8. The Mac restarts, and Intune turns FileVault back on and escrows the key.

## Progress window

While the migration runs, `migrate.sh` shows a swiftDialog window that lists the steps and ticks them off. For Addigy to Intune those are remove Addigy profiles, enroll in Intune, remove Addigy agent, turn off FileVault, restart. For Intune to Addigy they are remove Intune profiles, enroll in Addigy, remove Intune agent, turn off FileVault, restart. The user can hide it with the Hide button. It closes when the restart prompt appears. Its commands are written to `/Library/Application Support/MdmFerry/progress.log`.

## FileVault Regeneration

Now that the computers are in a new MDM we need to make sure we have the FileVault token. This is always a major pain in the ass. Technically you can use `fdesetup` but sometimes things are messed up. Turning it off is really easy though and it works more consistently IMO.

This works the same in both directions. The only difference is which MDM turns FileVault back on afterwards: Intune when going to Intune, Addigy when going to Addigy.

We need to:
* Get the users password
* Turn off FileVault
* Prompt a restart

We use `swiftDialog` in the function `prompt_for_password` to make a popup and get the user's password. Then we pass that into another function `disable_filevault`. This is pretty sweet since it uses expect to run a subshell and utilize stdin and stdout. We expect `fdesetup` to send back a set of prompts to the terminal. When we see them we send back the username and password as if the users were typing. From there we check that FileVault is off.
<br>
<br>
<br>
<br>
(ಥ _ʖಥ)

__"OMG! But when if the user types their password wrong"__

Don't panic, that's why this thing is wrapped inside a function that keeps checking FileVault and asking again. We'll just prompt the user for their password till they die or put in a ticket about the prompt that never goes away.

Going to Addigy, the disk is unencrypted from the moment FileVault is turned off until Addigy turns it back on. See [Intune to Addigy](intune-to-addigy.md).

To make a migrated Mac go through the FileVault step again, run `mac/redo_filevault.sh` on it as root.

## Pilot checklist
Start with one Mac per macOS version you run, and check that:
* The Intune MDM profile is on the Mac.
* The Addigy agent is gone.
* FileVault is back on after the restart, with a key in Intune.
* The dashboard shows the Mac as Finished.

## Troubleshooting
1. Periodically the company portal will have an error on launch.
	* Close and wait for it to reopen
	* It will keep opening until it sees you with the InTune MDM profile
2. Sometimes you'll get an error on sign-in to the Company Portal.
	* Make sure your user has an InTune license.
3. Sometimes the MDM profiles take forever to drop
	* Honestly not super sure why other than we're forwarding a lot of requests.
	* Just chill out and wait
	* If it's super long like 20 min try restarting the migration will reload at start up
4. FileVault Prompt
	* Sometimes people's FileVault is actually broken and `fdesetup` won't turn it off
	* Not much we can do here you'll need to troubleshoot
	* Try making another user on the computer then log in to that one
	* Then restart and log into it and turn off FileVault

A Mac can go back the other way later, see [Intune to Addigy](intune-to-addigy.md#troubleshooting).
