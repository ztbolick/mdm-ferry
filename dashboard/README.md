# Migration dashboard

Shows which Macs have finished migrating between MDMs (Addigy, Intune, SimpleMDM, Jamf and Fleet) and which have not. Each Mac's row shows its direction, such as `Jamf → Intune`, taken from the record's `oldMdm` and `newMdm`. A record without `oldMdm` left Addigy. A record without `newMdm` is read as Addigy to Intune or Intune to Addigy.

```
npm install
npm run dev
```

Use **Load from server** to fetch the Macs straight from the server: enter its address and the status password you set in `setup_server.sh`. The password is only sent to that address and isn't saved.

The page starts with `src/db.json` if that file exists when it's built. To see current data, copy `/var/lib/mdmferry/db.json` from the server and choose it with **Open db.json**. The file stays in your browser.

`npm run build` writes the site to `dist/`. If `src/db.json` exists, its usernames and serials are included in the build, so don't publish it anywhere public.
