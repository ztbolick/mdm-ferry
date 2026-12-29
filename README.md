# MdmFerry

MdmFerry moves computers from one MDM to another as seamlessly as possible: no wipe, and as little work for the user as the MDMs allow.

## Goal

Switching MDMs shouldn't mean wiping computers, collecting them from users or fixing them one at a time. The goal of this project is to move a computer from any MDM to any other seamlessly: it leaves the old MDM, joins the new one and cleans up after itself, while the user keeps their files and account.

Today it supports Macs moving between Addigy, Intune, SimpleMDM, Jamf Pro and Fleet, from any one of them to any other.

| MDM | Name in `migrate.sh` | Also needs |
|---|---|---|
| Addigy | `Addigy` | |
| Intune | `Intune` | |
| SimpleMDM | `SimpleMDM` | The server's hostname |
| Jamf Pro 11.30 or newer | `Jamf` | The server's hostname |
| Fleet | `Fleet` | The server's hostname |

> **SimpleMDM, Jamf Pro and Fleet support is built from public API docs and covered by automated tests, but has NOT been piloted against live tenants. Pilot it first.** See [SimpleMDM, Jamf Pro and Fleet](docs/other-mdms.md).

## Description

Migrating from one MDM to another can be a complicated process. 
* How do you ensure you don't lose people in the process?
* How can you tell if it worked remotely?
* How do you gather logs of what's happening?

MdmFerry answers those with one bash script on the Mac, a small web server that talks to the MDMs, and a dashboard:
* **Users get a say.** They're asked to migrate with a popup, then a fullscreen prompt, then a forced restart, on the days you choose.
* **It keeps going.** The script runs from a LaunchDaemon, so it survives leaving the old MDM, closed windows and reboots.
* **It cleans up.** The old MDM's agent is removed once the Mac is in the new one.
* **FileVault keys end up in the new MDM.** FileVault is turned off so the new MDM can turn it on again and escrow a fresh key.
* **You can watch it.** Every Mac logs locally and reports to the server, and the dashboard shows who has started and who has finished.
* **MDM credentials stay on the server.** They're never put in a package.

### How it works

You pick the direction once, with `OLD_MDM` and `NEW_MDM` in `mac/migrate.sh`.

A migration is "leave the old MDM", then "join the new one".

| Old MDM | Leave it | Clean up once in the new one |
|---|---|---|
| Addigy | Server deletes the device through Addigy's API | Removes the Addigy agent |
| Intune | Server retires the device through Microsoft Graph | Removes the Intune agent and Company Portal |
| SimpleMDM | Server unenrolls the device | Nothing, unenrolling removes the agent |
| Jamf Pro | Server sends Remove MDM Profile | Runs `jamf removeFramework` |
| Fleet | Server turns MDM off for the host | Removes fleetd (Orbit) |

| New MDM | Before leaving the old one | Join it |
|---|---|---|
| Intune | Installs Company Portal | User signs in to Company Portal |
| Any other | Waits until Apple Business has the Mac assigned to it | User approves the Apple Business (ADE) enrollment |

Then FileVault is turned off, the new MDM turns it on again and escrows the key, and the Mac restarts. Addigy to Intune also removes Sophos.

## What's in the repo

| Path | What it does |
|---|---|
| `mac/migrate.sh` | The migration itself, every direction |
| `mac/user_prompt.sh` | The prompt users see before it starts (installed on Macs as `userPrompt.sh`) |
| `mac/redo_filevault.sh` | Makes a migrated Mac go through the FileVault step again |
| `mac/test_migrate.sh` | Tests for `migrate.sh` |
| `build/build_migration_package.sh` | Wraps `migrate.sh` into a pkg with a LaunchDaemon |
| `build/build_prompt_packages.sh` | Builds the prompt packages, with the migration pkg inside |
| `server/migration_api.py` | The web server that calls the MDMs |
| `server/setup_server.sh` | Installs the web server on Ubuntu |
| `server/test_migration_api.py` | Tests for the web server |
| `dashboard/` | [The dashboard](dashboard/README.md) |
| `docs/` | The long version of everything below |
| `dist/` | Where the builds put your packages. Ignored by git |

## Requirements

* A server for the web part: Ubuntu 22.04 or 24.04 with a static public IP, a domain and HTTPS
* A Mac to build the packages on
* Macs on macOS 12 or newer. Users need to be local admins to join any MDM except Intune (ADE enrollment)
* To join Intune: Intune licenses for your users
* To join any other MDM: Macs in Apple Business, assigned to that MDM
* To leave an MDM, its API credentials on the server:
	* Addigy: an API token with View Devices and Delete Devices
	* Intune: an Entra app registration
	* SimpleMDM: an API key
	* Jamf Pro **11.30 or newer**: an API client with Read Computers and Send Computer Unmanage Command
	* Fleet: an API-only user with the Maintainer role
* Node.js if you want to run the dashboard

## Quick start

```
git clone <repository URL>
cd mdm-ferry
```

### 1. Set the flags and keys
**`API_KEY`, `API_URL`, `OLD_MDM`, `NEW_MDM`, `OLD_MDM_HOST` and `NEW_MDM_HOST` are empty in this repo. Set them before you build or run anything (the hosts only for SimpleMDM, Jamf and Fleet).**

`API_KEY` is the password between the Macs and your web server.

1. Make a key: `uuidgen`
2. Put it in `API_KEY` at the top of `mac/migrate.sh`
3. Put the same key in `API_KEY` at the top of `server/migration_api.py`

`API_URL` is the address the Macs call.

4. Put your web server's address in `API_URL` at the top of `mac/migrate.sh`, for example `readonly API_URL="https://migration.example.com"`. It must start with `https://`, have a valid certificate and no trailing slash (see [the server setup](docs/server.md#setting-it-up)).

`OLD_MDM` and `NEW_MDM` pick the direction.

5. Set both at the top of `mac/migrate.sh` to two different names from `Addigy`, `Intune`, `SimpleMDM`, `Jamf` and `Fleet`, for example `readonly OLD_MDM="Jamf"` and `readonly NEW_MDM="Intune"`
6. For each side that is SimpleMDM, Jamf or Fleet, set `OLD_MDM_HOST` or `NEW_MDM_HOST` to the MDM server's hostname or parent domain, for example `yourcompany.jamfcloud.com` or `simplemdm.com`. To find it, run `profiles status -type enrollment` on an enrolled Mac and read the `MDM server` line

If `API_KEY` is empty, the package builds, `setup_server.sh`, `migration_api.py` and `migrate.sh` all stop with an error. If `API_URL` is empty or not `https://`, the package builds and `migrate.sh` stop with an error. If `OLD_MDM` and `NEW_MDM` are not two different names from that list, or a needed host is missing or isn't a plain hostname, the package builds stop with an error and `migrate.sh` logs it and exits before it changes anything. `user_prompt.sh` stops on a bad pair of names. Don't commit `API_KEY` or `API_URL`. The built packages contain them too, so `.pkg` files are ignored by git and you build your own.

### 2. Set up the server
Copy `migration_api.py`, `requirements.txt` and `setup_server.sh` from `server/` to an Ubuntu box, run `sudo bash setup_server.sh` there and put HTTPS in front of it. Tokens, permissions and the rest are in [docs/server.md](docs/server.md).

### 3. Build the packages
On a Mac, without sudo:
```
bash build/build_migration_package.sh
bash build/build_prompt_packages.sh
```
Everything lands in `dist/`. Which prompt package to pick, and how the schedule works, is in [the prompt packages](docs/addigy-to-intune.md#the-prompt-packages).

### 4. Deploy
Pilot on a few Macs first. Then push a prompt package from the MDM you're leaving: [Addigy](docs/addigy-to-intune.md#deployment-options), [Intune](docs/intune-to-addigy.md#f-set-the-flags-build-and-push-from-intune), or SimpleMDM, Jamf Pro and Fleet (see [their guide](docs/other-mdms.md)).

### 5. Watch it
Run the dashboard with `npm install` and `npm run dev` in `dashboard/`, then use **Load from server** ([the status page](docs/server.md#the-status-page)).

## Before you migrate any Mac
> **WARNING: Export the FileVault recovery keys first.** Addigy deletes a Mac's escrowed key at the START of its migration (the first `/unenroll`), not at the end. If a migration stalls before FileVault is turned off and no key was exported, a user who forgets their password can lose their data. Going from Intune, [export the keys from Intune](docs/intune-to-addigy.md#a-export-the-filevault-keys-from-intune) before you deploy.

**The disk is unencrypted from the moment the script turns FileVault off until the new MDM turns it back on after the restart.** Check that every Mac ends up encrypted with an escrowed key. [How the FileVault step works](docs/addigy-to-intune.md#filevault-regeneration).

`API_KEY` is inside every package and a local admin can read it. Read [what that means](docs/server.md#the-api-key-on-the-macs).

## Running the tests
The API tests use stdlib `unittest` with the MDM calls mocked. They run against a temporary copy of `migration_api.py`, so they don't need a real key, Addigy token or Graph secret, and don't touch your `db.json`.
```
python3 -m venv .venv
.venv/bin/pip install -r server/requirements.txt
(cd server && ../.venv/bin/python -m unittest test_migration_api)
```

The migration script has a simulation that runs `migrate.sh` in several directions with fake commands. It doesn't touch the Mac.
```
bash mac/test_migrate.sh            # everything, takes a few minutes
bash mac/test_migrate.sh s11 s12    # only these scenarios
```

## Logging
#### Client Side or in Addigy
The migration script logs helpful information to `/Library/Logs/MdmFerry/com.mdmferry.migrate.log`. You can watch the process with the following.
```
while [[ ! -e /Library/Logs/MdmFerry/com.mdmferry.migrate.log ]]; do sleep 1; done; tail -f /Library/Logs/MdmFerry/com.mdmferry.migrate.log
```
#### Server Side
The service logs to the system journal, `sudo journalctl -u mdmferry -f` and you'll see the requests to `/unenroll`, `/delete`, `/retire` and `/finish` as they come in.

## Docs
* [Addigy to Intune](docs/addigy-to-intune.md): building, prompt packages, schedule, FileVault, troubleshooting
* [Intune to Addigy](docs/intune-to-addigy.md): the steps in order, pilot checklist, troubleshooting
* [SimpleMDM, Jamf Pro and Fleet](docs/other-mdms.md): credentials, leaving and joining, pilot risks
* [The server](docs/server.md): setup, tokens, the partial serial hazard, the status page

## Authors

<h3 align="center">Hi, I'm Zac 👋</h3>

<p align="center">
  <a href="https://github.com/ztbolick"><img alt="GitHub" title="GitHub" height="48" width="48" src="docs/images/github.svg"></a>
  <a href="https://www.linkedin.com/in/zacbolick/"><img alt="LinkedIn" title="LinkedIn" height="48" width="48" src="docs/images/linkedin.svg"></a>
</p>

## Version History

* Unreleased
    * SimpleMDM, Jamf Pro and Fleet, from and to any supported MDM (see [CHANGELOG.md](CHANGELOG.md))
* 1.1
    * Both directions: Addigy to Intune and Intune to Addigy (see [CHANGELOG.md](CHANGELOG.md))
* 1.0
    * First MdmFerry release (see CHANGELOG.md)

## License

This project is licensed under the MIT License - see the [LICENSE.md](LICENSE.md) file for details
