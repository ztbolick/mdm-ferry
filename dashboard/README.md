# Migration dashboard

Shows which Macs have finished migrating between Addigy and Intune, in either direction, and which have not. Each Mac's row shows its direction, such as `Intune → Addigy`. Records without an `oldMdm` field are read as `Addigy → Intune`.

```
npm install
npm run dev
```

Use **Load from server** to fetch the Macs straight from the server: enter its address and the status password you set in `setup_server.sh`. The password is only sent to that address and isn't saved.

The page starts with `src/db.json` if that file exists when it's built. To see current data, copy `/var/lib/mdmferry/db.json` from the server and choose it with **Open db.json**. The file stays in your browser.

`npm run build` writes the site to `dist/`. If `src/db.json` exists, its usernames and serials are included in the build, so don't publish it anywhere public.
