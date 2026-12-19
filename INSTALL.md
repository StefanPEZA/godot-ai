# Install and use this fork of Godot AI

This is the `StefanPEZA/godot-ai` fork of [hi-godot/godot-ai](https://github.com/hi-godot/godot-ai).
It adds tools that upstream does not have yet (listed at the bottom). The default
branch is `main`, which is upstream `main` plus the fork's changes (it is not upstream's `main`).

Because these tools live in the fork's Python server, **run the server from your
clone of this repo**, not from the Asset Store or the published PyPI package.
Those ship the upstream tool set only.

## What you need

- **Godot 4.7 or later** in the 4.x series
- **Git**
- **[uv](https://docs.astral.sh/uv/getting-started/installation/)**, which runs the Python server
- An MCP client. Claude Code is the one this fork is tested with.

Install uv if you don't have it:

```powershell
# Windows PowerShell
irm https://astral.sh/uv/install.ps1 | iex
```

```sh
# macOS and Linux
curl -LsSf https://astral.sh/uv/install.sh | sh
```

## 1. Clone the fork and build the environment

Pick a permanent folder. Your game projects will point at it.

```powershell
# Windows PowerShell
git clone https://github.com/StefanPEZA/godot-ai.git
cd godot-ai
.\script\setup-dev.ps1
```

```sh
# macOS and Linux
git clone https://github.com/StefanPEZA/godot-ai.git
cd godot-ai
script/setup-dev
```

`setup-dev` creates `.venv`, installs the server dependencies and installs a git
hook. Use the SSH address `git@github.com:StefanPEZA/godot-ai.git` instead if you have an SSH key on GitHub.

Also register the upstream repository once, so you can pull updates later
(see [Updating](#updating)):

```sh
git remote add upstream https://github.com/hi-godot/godot-ai.git
git remote set-url --push upstream DISABLED_no_push_to_upstream
```

## 2. Link the plugin into your game project

Do not copy `plugin/addons/godot_ai` and do not extract a release zip. Link the
folder, so the plugin finds the clone's `.venv` and always matches the server code.

Close the Godot editor first, then run this from your game project's root, next
to `project.godot`. Replace `D:\github\godot-ai` with your clone path.

```powershell
# Windows PowerShell (no admin rights needed)
New-Item -ItemType Directory -Force addons | Out-Null
New-Item -ItemType Junction -Path addons\godot_ai -Target D:\github\godot-ai\plugin\addons\godot_ai
```

```sh
# macOS and Linux
mkdir -p addons
ln -s /path/to/godot-ai/plugin/addons/godot_ai addons/godot_ai
```

Check that `addons/godot_ai/plugin.cfg` exists in your project.

## 3. Enable the plugin and connect your client

1. Open the project in Godot.
2. **Project → Project Settings → Plugins**, then enable **Godot AI**.
3. Open the **Godot AI** dock, go to **Clients & Tools**, and click **Configure**
   next to your client. Restart the client if it doesn't pick up the change.
   If the dock shows **Run this manually**, copy that command into your client's
   MCP settings instead.
4. Open a scene and ask your client: **"Which Godot project is open? Show me the
   scene tree."** The nodes should match the Scene dock.

If the dock offers to download an update, the plugin is not running from the
linked clone. Remove `addons/godot_ai` and make the link again.

## Using it

Ask your client for what you want in plain language. It calls the tools itself.

- "Add a CharacterBody2D player with a Sprite2D and a collision shape."
- "Run the project and tell me if there are errors in the log."
- "Take a screenshot of the editor."
- "Attach a script to Player that moves it with the arrow keys."

Good habits:

- Keep one editor open per project. With two editors, ask the client to run
  `session_manage(op="list")` and pick one with `session_activate`.
- Ask it to save the scene when you are happy. Edits stay in the editor until
  `scene_save`. Most edits go through Godot's undo history, so **Ctrl+Z**
  usually works.
- Before a risky change, ask for a checkpoint: `scene_manage(op="checkpoint")`.
  `checkpoint_restore` rolls back what undo cannot.
- The tool and operation reference is [docs/TOOLS.md](docs/TOOLS.md).
- Client-specific setup and troubleshooting is in
  [docs/client-configuration.md](docs/client-configuration.md) and
  [docs/port-conflicts.md](docs/port-conflicts.md).

## Updating

Everything is done from the clone. There is no **Update** button in the dock for a
linked checkout.

**Get the fork's latest changes** (for example from another machine):

```sh
git pull origin main
```

If `pyproject.toml` or `uv.lock` changed, re-run `script/setup-dev` (or
`.\script\setup-dev.ps1`). Then reload the plugin or restart the editor.

**Take updates from upstream (hi-godot/godot-ai):**

```sh
script/sync-upstream            # macOS, Linux, Git Bash
.\script\sync-upstream.ps1      # Windows PowerShell
```

It fetches `upstream/main`, merges it into `main`, and pushes `main` to your
fork. It refuses to start with uncommitted changes. If the merge conflicts, it
stops and leaves the conflict for you to resolve. Fix the files, `git add` them,
run `git commit`, then `git push origin main`. To undo a half-finished merge,
run `git merge --abort`.

## Troubleshooting

- **The plugin is missing or the folder looks empty.** The link is broken or points
  at the wrong clone. Remove `addons/godot_ai` (deleting the link does not delete the
  clone) and repeat step 2.
- **The server will not start or tools are missing.** Run `script/setup-dev` again,
  then restart the editor. Make sure no old server is still running from a previous
  clone: the Godot AI dock shows which server version is connected.
- **`.venv` cannot be updated and `uv` says "Access is denied".** A running server
  holds its files. Close the editor and the MCP client, then run `setup-dev` again.
- **Port in use.** See [docs/port-conflicts.md](docs/port-conflicts.md).

## What this fork adds

On top of upstream, see the "Unreleased" section of [docs/CHANGELOG.md](docs/CHANGELOG.md):

- `scene_manage`: `skins_validate`, `diff`, `checkpoint`, `checkpoint_list`, `checkpoint_restore`
- `game_manage`: script debugger ops (`debugger_*`, `breakpoint_*`) and `profile_capture`
- `api_manage`: `search`, with Godot 3 to 4 rename hints
- `node_manage` skeleton ops and `project_manage` localization ops
- The `godot_ai/capture_all_editor_logs` setting for keeping every editor warning and error
