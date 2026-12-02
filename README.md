# Mudlet mapping package for RetroMUD

A shareable Mudlet package providing a trigger-based auto-mapper for RetroMUD (www.retromud.org).

RetroMUD does not support GMCP, so all room detection is text-trigger based.
The package is being developed in this repository as readable, testable Lua and
built into one self-contained `.mpackage` for distribution.

## Install

1. Get `retromud-mapper.mpackage`: download it from the [releases page](https://github.com/retro-hagrat/retromud-mudlet-mapper/releases) or from the `dist` directory of this repo
2. In Mudlet (4.17 or newer), open **Toolbox → Package Manager** (`Alt+O`), click **Install**, and pick `retromud-mapper.mpackage`. Or run `lua installPackage("/full/path/to/retromud-mapper.mpackage")` in the command line.
3. Connect to RetroMUD (retromud.org) with a **mortal** character; wizard room display differs and will not map correctly.
4. The maps of all 19 guilds go into your map as soon as the package is installed (one area per guild, in the area list; rooms you have already mapped are never touched). Mapping starts by itself: a new character is placed on their guild's start room, and a returning player's mapping resumes when the first room appears. Walk around. Type `rmap stop` to pause mapping (the mapper remembers that next session) and `rmap start` to resume. Type `rmap help` for the command list.

Useful first commands: `rmap where` re-syncs your position, `rmap scan` maps every exit of the current room, `rmap undo` removes the last auto-created room.

Updates: each time you connect, the mapper checks [packages.mudlet.org](https://packages.mudlet.org/) and installs a newer mapper or GUI by itself. Type `rmap autoupdate off` to stop that, and `rmap update` to check by hand.

To update from a version before 0.0.28, or a package named `retromud`, uninstall the installed mapper package (`retromud-mapper`, or `retromud` if you have the old name) in the Package Manager, then install the new file.

## Documentation

| Doc | Contents |
|---|---|
| [docs/design.md](docs/design.md) | Package format, runtime architecture, module layout and contracts, testing strategy |
| [docs/mapper-protocol.md](docs/mapper-protocol.md) | The mapper's core algorithm: expectation queue, room identity/fingerprints, creation rules, `rmap scan`/`rmap where`/`rmap undo`, idempotency guarantees |
| [docs/output-format.md](docs/output-format.md) | Normative spec of RetroMUD's room-block output grammar and the patterns derived from it |
| [docs/roadmap.md](docs/roadmap.md) | Build phases with acceptance criteria |
| [test/captures/README.md](test/captures/README.md) | Raw session logs (calibration corpus) and conventions |

## License

[MIT](LICENSE).
