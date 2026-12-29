# The server

`migration_api.py` is the web server that calls the MDMs (Addigy, Microsoft Graph, SimpleMDM, Jamf Pro and Fleet), and `setup_server.sh` installs it. Both are in `server/`. MDM credentials stay here. Back to the [README](../README.md).

## Message flows
* This thing needs to make web requests automate everything so we need a web server
* Here's what those requests look like

INITIAL MESSAGE FLOW
```
Client Mac ──► /unenroll ──► Webserver ──► search by serial, then DELETE the device ──► Addigy
```
Addigy's one delete call uninstalls the agent, unenrolls MDM, and deletes the device with its escrowed FileVault keys.

SECONDARY MESSAGE FLOW
```
Client Mac ──► /delete ──► Webserver ──► search by serial (DELETE only if still there) ──► Addigy
```
This is mostly the Mac confirming that it finished, which is what the dashboard shows as Finished.

INTUNE TO ADDIGY MESSAGE FLOW
```
Client Mac ──► /retire ──► Webserver ──► search Intune by serial, then retire the device ──► Intune
Client Mac ──► /finish ──► Webserver ──► mark the Intune record finished
```
`/retire` is the counterpart of `/unenroll` for every MDM but Addigy, and `/finish` the counterpart of `/delete`. `/retire` only works for serials listed in `retire_serials.txt`.

## Endpoints
All four take `serial`, `uuid`, `user` and `date`, plus the `X-API-Key` header. `migrate.sh` also sends `mdm` (the old MDM) and `new_mdm` on every call.

| Endpoint | Used when leaving | MDM parameters |
|---|---|---|
| `/unenroll`, `/delete` | Addigy (also need `agent_ids`) | `new_mdm` is optional and stored as `newMdm` |
| `/retire`, `/finish` | Intune, SimpleMDM, Jamf, Fleet | `mdm` is optional (`Intune` if absent), `new_mdm` as above |

An unknown `mdm` or `new_mdm`, or `Addigy` as `mdm` on `/retire` or `/finish`, answers 400.

What `/retire` calls:

| `mdm` | Search | Unenroll |
|---|---|---|
| `Intune` | Graph managed devices by serial | `retire` |
| `SimpleMDM` | `GET /api/v1/devices?search=` | `POST /api/v1/devices/{id}/unenroll` |
| `Jamf` | `GET /api/v4/computers-inventory` filtered by serial | `POST /api/v4/computers-inventory/{id}/remove-mdm-profile` |
| `Fleet` | `GET /api/v1/fleet/hosts?query=` | `DELETE /api/v1/fleet/hosts/{id}/mdm` |

In every case exactly one device must have that exact serial and be a Mac. Otherwise it answers 409, or 404 if the MDM doesn't have it and there is no earlier record. An API failure, an unreadable response or missing settings answer 503.

## Setting it up
To set up the web server you'll need a computer with a public IP with 1 core and 512 MB of ram. Pretty small.

I'd go with something like either an AWS EC2 nano or an Azure Standard B1ls. You could also use a container on something like Proxmox or Truenas as long as you set up the forwarding right. We're not going to cover the setup of the cloud service or forwarding or whatnot.

The setup script is written for Ubuntu Server 22.04 or 24.04. It installs everything and runs the API as a service, so it starts again after a reboot.

1. Install Ubuntu Server 22.04 or 24.04
2. Copy these 3 files from `server/` onto your server (add `retire_serials.txt` if Macs leave any MDM but Addigy, see [retire_serials.txt](#retire_serialstxt))
```
cd server
scp -i ~/.ssh/inTuneMigrationServer_key.pem migration_api.py requirements.txt setup_server.sh azureuser@123.123.123.123:
```
3. Log into the server and run the script from the folder you copied the files to
```
sudo bash setup_server.sh
```
4. Paste your Addigy API token when it asks (you won't see it as you paste) and press enter, then enter your Addigy organization ID ([tokens](#tokens)). Then paste the Intune tenant ID, client ID and client secret if you use Intune to Addigy ([register an app in Entra](intune-to-addigy.md#d-register-an-app-in-entra-for-the-graph-calls)). Then enter the SimpleMDM, Jamf Pro and Fleet settings if you use them ([what to create](other-mdms.md#credentials)). Leave a set blank to skip it. Then choose a status page password, or press enter to leave the status page off. Press enter again to use port 80.
	* Use another port if Nginx Proxy Manager is on the same machine, it already uses 80 and 443. Point Nginx Proxy Manager at the port you pick.
5. Put HTTPS in front of it. `mac/migrate.sh` only talks to `https://` addresses with a valid certificate, and the server itself only speaks plain http. Point a domain at the server and use a reverse proxy such as Nginx Proxy Manager or Caddy to forward it to the port you picked. Use that domain as `API_URL` in `mac/migrate.sh`.
6. When it finishes it prints the address. Open it in a browser and you should see `PC load letter...what does that mean`

Check on it any time
```
sudo systemctl status mdmferry
sudo journalctl -u mdmferry -f
```

Run the script again to update the code, replace the API token or change the status password. Press enter at the token, organization ID or password prompt to keep the saved one. The request history in `db.json` is kept.

## Moving from pm2
1. Stop the old process: `sudo pm2 delete migrationApi && sudo pm2 save`
2. Run `sudo bash setup_server.sh` as above
3. Copy your old `db.json` over and give the service ownership of it
```
sudo cp db.json /var/lib/mdmferry/db.json
sudo chown mdmferry:mdmferry /var/lib/mdmferry/db.json
sudo systemctl restart mdmferry
```

## Tokens

`/unenroll`, `/delete`, `/retire` and `/finish` require an `X-API-Key` header. Set `API_KEY` to the same value in both `server/migration_api.py` and `mac/migrate.sh` ([set the flags and keys](../README.md#1-set-the-flags-and-keys)). If you change it, rebuild the packages and run `setup_server.sh` again. Requests with a missing or wrong key get a 401.

`migration_api.py` uses Addigy's public API v2 (`https://api.addigy.com/api/v2`) for `/unenroll` and `/delete`, and Microsoft Graph for `/retire`. `/finish` only updates the server's own records.

1. In Addigy go to **Account -> Integrations** and create an API token with only the **View Devices** and **Delete Devices** permissions.
2. Note your organization ID.
3. `setup_server.sh` asks for both and saves them as `ADDIGY_API_TOKEN` and `ADDIGY_ORG_ID` in `/etc/mdmferry.env`, which only root can read. The Graph settings for Intune to Addigy go in the same file ([register an app in Entra](intune-to-addigy.md#d-register-an-app-in-entra-for-the-graph-calls)). Never commit the token. The port comes from `PORT` in the same file (80 if unset).

The server handles **one Addigy organization**. A Mac in another organization is not found: `/unenroll` answers 404 and nothing is deleted there, but `/delete` treats it as already gone and marks it finished (with a warning in the log).

## Credential sets
The server needs at least one complete set, one for each MDM that Macs are leaving:

| MDM | Settings |
|---|---|
| Addigy | `ADDIGY_API_TOKEN`, `ADDIGY_ORG_ID` |
| Intune | `GRAPH_TENANT_ID`, `GRAPH_CLIENT_ID`, `GRAPH_CLIENT_SECRET` |
| SimpleMDM | `SIMPLEMDM_API_KEY` |
| Jamf Pro | `JAMF_URL`, `JAMF_CLIENT_ID`, `JAMF_CLIENT_SECRET` |
| Fleet | `FLEET_URL`, `FLEET_API_TOKEN` |

Any number of sets can be configured. A set with only some of its values stops the server with an error, and so does a `JAMF_URL` or `FLEET_URL` that doesn't start with `https://`. A request that needs a set you didn't configure gets a 503, and the Mac keeps retrying.

To replace the token, run `sudo bash setup_server.sh` again and paste the new one. A 401 or 403 in the server log means the token is invalid or lacks a permission.

## The partial serial hazard
Addigy's delete call takes a **partial, case-insensitive** serial and removes **every** device whose serial contains it. Before deleting, the server searches the same way and only deletes when exactly one device matches, its serial is the requested one and its agent ID is the requested one. It also rejects serials that are not 8 to 14 letters and digits. A refusal answers 409 (or 400) and the Mac keeps retrying until you fix it in Addigy, for example by removing a duplicate record. Don't weaken these checks, and don't call the delete endpoint by hand with a partial serial.

Intune has the same kind of guard for `/retire`. The serial must be on `retire_serials.txt`, Intune must have exactly one device with that exact serial, and that device must be macOS with no further pages of results. Otherwise it answers 409, or 404 when Intune doesn't have the serial at all, and nothing is retired.

## The API key on the Macs
`API_KEY` is inside every migration package and installed `migrate.sh`. **A local admin on any of those Macs can read it**, and obfuscating or encrypting it would not prevent that, because the script has to be able to recover it. What limits the damage is that a request must name both the serial and the matching Addigy agent ID of a device before anything is deleted. For every other MDM the limit is `retire_serials.txt`, because a leaked key alone can't retire a Mac that isn't listed. When the rollout is over, rotate the key, revoke the MDM tokens and client secrets, and shut the server down.

## The status page
`GET /status` returns the request history in the same format as `db.json`, so the [dashboard](../dashboard/README.md) can load it. It is protected by HTTP Basic auth: any username, and the password you gave `setup_server.sh`, which saves it as `STATUS_PASSWORD` in `/etc/mdmferry.env`. If no password is set, `/status` answers 404 and the rest of the API works as before. A wrong or missing password gets a 401. The endpoint allows cross-origin requests so a dashboard running on your computer can read it; the password is the only protection, so use a long one and keep the server behind HTTPS.

To see it in the dashboard, run it (`npm run dev` in `dashboard/`), enter the server's address and the status password, and press **Load from server**. The dashboard shows each record's direction from `oldMdm` and `newMdm`. A record without `oldMdm` left Addigy.

## retire_serials.txt
The server only retires Macs whose serial is listed in `retire_serials.txt`. Anything else gets a 403.

* One serial per line. Lines starting with `#` are comments, and anything after a `#` is ignored. Serials are case-insensitive.
* The server reads the file on every request, so edits take effect at once. It lives in `/var/lib/mdmferry/retire_serials.txt`.
* You can also keep it beside `setup_server.sh` (in `server/` here, and in the folder you copy to the server). Each time `setup_server.sh` runs, it copies that file into `/var/lib/mdmferry`, so re-run setup after you edit the copy beside it.
* A missing file refuses every Mac.
* It is ignored by git, so it won't be committed.

```
# Pilot Macs
C02EXAMPLE01
```

Why this exists: `API_KEY` is inside every package, and anyone who has the key could ask the server to retire any Mac by serial. The list means only the Macs you name can be retired.

## Logs
The service logs to the system journal, `sudo journalctl -u mdmferry -f` and you'll see the requests to `/unenroll`, `/delete`, `/retire` and `/finish` as they come in.
