# SimpleMDM, Jamf Pro and Fleet

Macs can move from and to these three, as well as Addigy and Intune, in any combination of two. Back to the [README](../README.md).

> **Not yet piloted.** Support for SimpleMDM, Jamf Pro and Fleet is built from their public API docs and covered by automated tests with fake commands and responses. It has not been run against a live tenant. Pilot on a test Mac in each direction you plan to use before anything else.

## Before you start
> **WARNING: Export the FileVault recovery keys from the old MDM first.** Once a Mac leaves it you may not be able to get them back. A user who forgets their password on a Mac without an exported key can lose their data.

1. **Reassign the Mac in Apple Business to the new MDM before you start**, even when the new MDM is Intune. Otherwise macOS may ask the user to rejoin the old one. When the new MDM is not Intune, the script waits and removes nothing until Apple reports the new assignment.
2. **Users need to be local admins** to approve an Apple Business (ADE) enrollment, which is how Macs join every MDM except Intune.
3. **List every pilot serial in `retire_serials.txt`.** The server refuses to unenroll a Mac from Intune, SimpleMDM, Jamf Pro or Fleet unless it is listed ([how](server.md#retire_serialstxt)).
4. **Update the server before you deploy packages.** An older server ignores which MDM the Mac is leaving.
5. Recreate your profiles, scripts and apps in the new MDM, including FileVault with key escrow.

## Settings in `mac/migrate.sh`
`OLD_MDM` and `NEW_MDM` take `Addigy`, `Intune`, `SimpleMDM`, `Jamf` or `Fleet`. For SimpleMDM, Jamf and Fleet also set `OLD_MDM_HOST` or `NEW_MDM_HOST`: the server's hostname or a parent domain of it, such as `yourcompany.jamfcloud.com` or `simplemdm.com`.

To find it, run this on a Mac that is enrolled in that MDM and read the `MDM server` line:
```
profiles status -type enrollment
```
For `MDM server: https://mdm.example.com/path` the host is `mdm.example.com` (or `example.com`). The host matches itself and its subdomains. Old and new hosts can't be the same or one inside the other.

The new MDM's Apple Business assignment must point at the same host. The script reads it from the `ConfigurationURL` in `sudo profiles show -type enrollment`. Check it on a pilot Mac after reassigning. Apple limits this lookup to about 10 per 23 hours.

If the script can't read the enrollment status, or the Mac is enrolled somewhere that is neither MDM, it assumes the Mac has not moved: nothing is removed.

## Credentials
They go on the server only. `setup_server.sh` asks for them.

| MDM | Server settings | What to create | Permissions |
|---|---|---|---|
| SimpleMDM | `SIMPLEMDM_API_KEY` | An API key | Read devices and unenroll them |
| Jamf Pro 11.30 or newer | `JAMF_URL`, `JAMF_CLIENT_ID`, `JAMF_CLIENT_SECRET` | An API role and API client | Read Computers, Send Computer Unmanage Command |
| Fleet | `FLEET_URL`, `FLEET_API_TOKEN` | An API-only user and its token | Maintainer role |

Only the MDM a Mac is leaving needs credentials, plus Addigy's when it leaves Addigy.

## Leaving
| MDM | What the server does | What the Mac removes afterwards |
|---|---|---|
| SimpleMDM | Unenrolls the device | Nothing: unenrolling uninstalls the agent |
| Jamf Pro | Sends Remove MDM Profile | Runs `jamf removeFramework` |
| Fleet | Turns MDM off for the host | fleetd (Orbit) |

The agent is removed only once the new MDM is the Mac's MDM.

## Joining
The script runs `profiles renew -type enrollment`, and the user approves the Remote Management screen or the Device Enrollment notification. Whatever the new MDM needs installed (its agent or apps) is up to that MDM's enrollment settings.

## Known pilot risks
1. A Jamf admin reported on the Jamf community forum that Remove MDM Profile failed on macOS Ventura and newer. If the profile stays, the script keeps asking and removes nothing.
2. Jamf may reinstall its profile while the framework is still on the Mac. The script notices, sends the unenroll request again, and gives up after a few tries without removing anything.
3. A wrong `ConfigurationURL` host keeps the script waiting. With a wrong `OLD_MDM_HOST` it logs a warning and treats the Mac as still in the old MDM. Confirm both on a pilot Mac.
4. Fleet removal follows Fleet's official uninstall script, without its `profiles remove` step.
