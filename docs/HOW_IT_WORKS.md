# How the forge works

## For players

```
catalog.json                     the list of every mod: name, section, version, download, checksum
downloads/
  QueensBlacksmithModManager.zip the Mod Manager app
  <mod>-<version>.zip            one package per mod, downloaded and installed by the Mod Manager
manager/                         the app's source, readable (the zip above is built from it)
mods/<mod>/README.md             a page per mod
```

**The Mod Manager** (`manager/QueensBlacksmith.ps1`) downloads `catalog.json` from this repo when it starts and builds its window from it: one shelf per category, one card per mod, with the picture named in the catalogue. Nothing about the mods is built into the app, so it never needs updating when a mod is added.

**Installing a mod** means: download its zip, check the SHA-256 checksum against the catalogue, unpack it, and run the `install.ps1` inside. Every mod zip carries the same install script plus a `mod.json` that lists what the mod contains. Players never run it by hand.

**What installing a mod writes** into the game folder:

| Where | What |
|---|---|
| `QueensDomain\Content\Paks\` | the mod's `.pak` (new files only) |
| `QueensDomain\Binaries\Win64\Mods\<name>\` | the mod's script, if it has one |
| `QueensDomain\Binaries\Win64\QueensBlacksmith\` | a small record of what is installed, and what is needed to remove it later |
| `QueensDomain\Binaries\Win64\` | UE4SS, only if a mod needs it and you don't already have it |

**Rules it follows:**

- An existing UE4SS is never modified. The mod is switched on with its own `enabled.txt`, so your `mods.txt` is not edited.
- If another tool already owns `dwmapi.dll` (the file UE4SS loads through), it stops and changes nothing.
- UE4SS is removed only if a Blacksmith mod installed it and no other mod is using it any more.
- Updating replaces the mod's files and keeps your settings.
- Switching a mod off parks its `.pak` as `.pak.disabled` and switches its script off. Nothing is deleted, and an update keeps it switched off.

## For the Blacksmith: adding a mod

Everything is driven by one list in `tools/forge.py` (kept with the mod sources, not in this repo).

1. Add an entry to `MODS`: an `id`, a `name`, a `category`, a `version`, a tagline and description, the `.pak` file names, and the UE4SS script folders (if any), an `image` (a screenshot in `assets/screenshots/`) for its card, a `gallery` of screenshots, a `guide` (how to get it in game), its `keys`, and `changes` (a short list shown as *What's new*).
2. New kind of mod? Add a line to `CATEGORIES`. A section only appears once it has a mod in it.
3. Run `python tools\forge.py`. It builds `downloads/<id>-<version>.zip`, refreshes `catalog.json` (with the new checksum) and rebuilds the Mod Manager zip.
4. Add `mods/<id>/README.md` and a row in the main `README.md`.
5. Commit and push. Every Mod Manager out there sees the new mod the next time it starts.

**The banner and the Mod Manager's header** are drawn by `tools/make_banner.py`. When the Mod Manager itself changes, raise `MANAGER_VERSION` in the forge so players are told a newer one is out.

**Releasing an update** is the same: raise the mod's `version`, run the forge, commit, push. Players see *Update available*.
