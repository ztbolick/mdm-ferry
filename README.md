# MdmFerry

MdmFerry moves computers from one MDM to another as seamlessly as possible: no wipe, and as little work for the user as the MDMs allow.

## Goal

Switching MDMs shouldn't mean wiping computers, collecting them from users or fixing them one at a time. The goal of this project is to move a computer from any MDM to any other seamlessly: it leaves the old MDM, joins the new one and cleans up after itself, while the user keeps their files and account.

Today it supports Macs moving between Addigy and Intune, in either direction. Other MDMs aren't supported yet.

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

| Step | Addigy to Intune | Intune to Addigy |
|---|---|---|
| Before leaving | Installs Company Portal, removes Sophos | Waits until Apple Business has the Mac assigned to Addigy |
| Leave the old MDM | Server deletes the device through Addigy's API | Server retires the device through Microsoft Graph |
| Join the new MDM | User signs in to Company Portal | User approves the Apple Business (ADE) enrollment |
| Clean up | Removes the Addigy agent | Removes the Intune agent and Company Portal |
| FileVault | Off, then Intune turns it on and escrows the key | Off, then Addigy turns it on and escrows the key |
| Finish | Restart | Restart |

## What's in the repo

| Path | What it does |
|---|---|
| `mac/migrate.sh` | The migration itself, both directions |
| `mac/user_prompt.sh` | The prompt users see before it starts (installed on Macs as `userPrompt.sh`) |
| `mac/redo_filevault.sh` | Makes a migrated Mac go through the FileVault step again |
| `mac/test_migrate.sh` | Tests for `migrate.sh` |
| `build/build_migration_package.sh` | Wraps `migrate.sh` into a pkg with a LaunchDaemon |
| `build/build_prompt_packages.sh` | Builds the prompt packages, with the migration pkg inside |
| `server/migration_api.py` | The web server that calls Addigy and Microsoft Graph |
| `server/setup_server.sh` | Installs the web server on Ubuntu |
| `server/test_migration_api.py` | Tests for the web server |
| `dashboard/` | [The dashboard](dashboard/README.md) |
| `docs/` | The long version of everything below |
| `dist/` | Where the builds put your packages. Ignored by git |

## Requirements

* A server for the web part: Ubuntu 22.04 or 24.04 with a static public IP, a domain and HTTPS
* A Mac to build the packages on
* Macs on macOS 12 or newer. Users need to be local admins to go to Addigy
* For Addigy to Intune: an Addigy API token, and Intune licenses for your users
* For Intune to Addigy: Macs in Apple Business, and an Entra app registration
* Node.js if you want to run the dashboard

## Quick start

```
git clone <repository URL>
cd mdm-ferry
```

### 1. Set the flags and keys
**`API_KEY`, `API_URL`, `OLD_MDM` and `NEW_MDM` are empty in this repo and must be set before you build or run anything.**

`API_KEY` is the password between the Macs and your web server.

1. Make a key: `uuidgen`
2. Put it in `API_KEY` at the top of `mac/migrate.sh`
3. Put the same key in `API_KEY` at the top of `server/migration_api.py`

`API_URL` is the address the Macs call.

4. Put your web server's address in `API_URL` at the top of `mac/migrate.sh`, for example `readonly API_URL="https://migration.example.com"`. It must start with `https://`, have a valid certificate and no trailing slash (see [the server setup](docs/server.md#setting-it-up)).

`OLD_MDM` and `NEW_MDM` pick the direction. Set both at the top of `mac/migrate.sh` to one of these pairs:

5. `readonly OLD_MDM="Addigy"` and `readonly NEW_MDM="Intune"` for Addigy to Intune
	* `readonly OLD_MDM="Intune"` and `readonly NEW_MDM="Addigy"` for [Intune to Addigy](docs/intune-to-addigy.md)

If `API_KEY` is empty, the package builds, `setup_server.sh`, `migration_api.py` and `migrate.sh` all stop with an error. If `API_URL` is empty or not `https://`, the package builds and `migrate.sh` stop with an error. If `OLD_MDM` and `NEW_MDM` are empty or not one of those pairs, `build_migration_package.sh`, `build_prompt_packages.sh` and `user_prompt.sh` stop with an error, and `migrate.sh` logs the error and exits before it changes anything. Don't commit `API_KEY` or `API_URL`. The built packages contain them too, so `.pkg` files are ignored by git and you build your own.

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
Pilot on a few Macs first. Then push a prompt package from the MDM you're leaving: [Addigy](docs/addigy-to-intune.md#deployment-options) or [Intune](docs/intune-to-addigy.md#f-set-the-flags-build-and-push-from-intune).

### 5. Watch it
Run the dashboard with `npm install` and `npm run dev` in `dashboard/`, then use **Load from server** ([the status page](docs/server.md#the-status-page)).

## Before you migrate any Mac
> **WARNING: Export the FileVault recovery keys first.** Addigy deletes a Mac's escrowed key at the START of its migration (the first `/unenroll`), not at the end. If a migration stalls before FileVault is turned off and no key was exported, a user who forgets their password can lose their data. Going from Intune, [export the keys from Intune](docs/intune-to-addigy.md#a-export-the-filevault-keys-from-intune) before you deploy.

**The disk is unencrypted from the moment the script turns FileVault off until the new MDM turns it back on after the restart.** Check that every Mac ends up encrypted with an escrowed key. [How the FileVault step works](docs/addigy-to-intune.md#filevault-regeneration).

`API_KEY` is inside every package and a local admin can read it. Read [what that means](docs/server.md#the-api-key-on-the-macs).

## Running the tests
The API tests use stdlib `unittest` with the Addigy and Graph calls mocked. They run against a temporary copy of `migration_api.py`, so they don't need a real key, Addigy token or Graph secret, and don't touch your `db.json`.
```
python3 -m venv .venv
.venv/bin/pip install -r server/requirements.txt
(cd server && ../.venv/bin/python -m unittest test_migration_api)
```

The migration script has a simulation that runs `migrate.sh` for both directions with fake commands. It doesn't touch the Mac.
```
bash mac/test_migrate.sh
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
* [The server](docs/server.md): setup, tokens, the partial serial hazard, the status page

## Authors

<h3 align="center">Hi, I'm Zac 👋</h3>

<p align="center">
  <a href="https://github.com/ztbolick"><img alt="GitHub" title="GitHub" height="48" width="48" src="docs/images/github.svg"></a>
  <a href="https://www.linkedin.com/in/zacbolick/"><img alt="LinkedIn" title="LinkedIn" height="48" width="48" src="docs/images/linkedin.svg"></a>
</p>

## Version History

* 1.1
    * Both directions: Addigy to Intune and Intune to Addigy (see [CHANGELOG.md](CHANGELOG.md))
* 1.0
    * First MdmFerry release (see CHANGELOG.md)

## License

This project is licensed under the MIT License - see the [LICENSE.md](LICENSE.md) file for details
