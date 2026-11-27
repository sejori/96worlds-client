# 96worlds-client

Open-source Godot client and starter cartridge for **96worlds.gg**. It ships the universal launcher/runtime plus the first starter cartridge, the Action-RPG *Boiling Iron Rig*.

**License:** MIT · **Engine:** Godot 4.7.2 (Forward+, Jolt Physics)

## Layout

| Path | Contents |
|---|---|
| `autoloads/` | `BootLoader` (headless/server mode, `.pck` realm mounting into `user://realms/<id>/`), `AuthManager`, `NetworkManager` (ENet), `PuppetServer` (local QA HTTP server on `127.0.0.1:9090`), `TelemetryLogger`, `ProceduralJobRunner`, `VoiceArchitectClient`, `InputSchemeManager` |
| `scenes/zones/` | Playable zones and the six genre cartridges (`cartridge_01_…` to `cartridge_06_…`); default main scene is `fire_prison_rig.tscn` |
| `scenes/qa/bot_runner.tscn` | Bot-swarm QA runner |
| `scripts/`, `shaders/`, `resources/`, `library/` | Gameplay code, shaders, assets and the modular asset library |
| `tools/` | Scaffolding, compositor, `security_scanner.py`, `contract_validator.py`, showcase recorder |
| `tests/` | Python tests (e.g. the pck security scanner) |

## Run

```bash
godot --path .                                            # run the default scene
godot --headless --path . --quit-after 30 res://scenes/zones/fire_prison_rig.tscn
godot --headless --path . --time-scale 10.0 --quit-after 30 res://scenes/qa/bot_runner.tscn
```

Always pass `--quit` or `--quit-after` for headless runs, otherwise Godot never exits. Movie capture (`--write-movie`) must run *without* `--headless` on Windows.

### PuppetServer

Binds a local TCP port only when started with `--puppet-server` / `--puppet-port=<port>` or `PLAYABLE_PUPPET_SERVER=1` (`PLAYABLE_PUPPET_PORT` for the port). Endpoints: `/health`, `/state`, `/teleport`, `/input`, `/screenshot?mode=quad_debug`.

### Backend connection

`AuthManager` talks to the 96worlds.gg server (default: the Cloud Run deployment; override with `--server-url=<url>`). Credentials come from `--auth-token=<jwt>` or `--api-key=<key>` and are cached in `user://auth_session.json`.

## CI

`.github/workflows/headless-qa.yml` installs Godot 4.7.2, runs the headless zone check and bot-swarm simulation, then records and transcodes a showcase video.

## Related repositories

- [`96worlds-server`](https://github.com/sejori/96worlds-server) consumes this repo as the `client-template` submodule and exports `.pck` realms from it.
- [`96worlds-web`](https://github.com/sejori/96worlds-web) links to this repo's releases for launcher downloads (`96WorldsLauncher-win64.exe`, `-macOS.dmg`, `-x86_64.AppImage`).
