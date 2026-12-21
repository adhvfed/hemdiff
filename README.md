# Hemdiff

**Help, my disk is f\*cking full.**

Hemdiff is a macOS app that finds the build output, tool caches and finished
Git worktrees eating your disk and deletes them safely. It knows the folders
that developer tools regenerate on the next build, checks that each one really
belongs to a project, and asks before it removes anything. A `hemdiff` command line tool and an MCP server share the same
rules, so a coding agent can clean a remote Linux box with the same safety net.

## When the disk is full

Press **Free … Now**. Hemdiff starts to delete at once and asks nothing first.
The button is at the top of the window and in the menu bar panel, and
**View → Free Space Now** (⇧⌘⌫) does the same.

- Build output and caches that nothing wrote to for half an hour are deleted,
  largest first. Agents and builds keep what they are working with.
- To change the age, click a column of the age scale at the top of the window,
  from **10 min** to **30 d**, or **Any**. Each column shows how much there is
  at that age. With **Any**, everything in the list goes.
- Right before a folder is deleted, Hemdiff reads the dates at the top of it.
  When a build wrote there after the scan, the folder stays and the result bar
  says how many folders were kept for that reason.
- Temp files that an exited program left behind are deleted too, at any age.
  See [Leftovers in the temp folder](#leftovers-in-the-temp-folder).
- Git worktrees are never part of it, and neither is the cache of an app that
  is open.

A delete does not stop for a build that is running. When a file cannot be
removed, because a build wrote it during the delete or because it is locked,
that file stays and everything else in the folder goes. The result bar counts
the files that stayed. It also shows how long the first delete took after the
click.

The list does not have to be fresh. A folder that was deleted and built again
since the scan is still build output, so it is deleted. A folder that is
already gone counts as done.

To be fast when it matters, Hemdiff has to run already. In **Settings →
General**, **Open Hemdiff at login** starts it in the menu bar, and **Tell me
when the disk is almost full** sends a notification with a **Free … Now**
button when less than 5 GB or 3 % is free. While it runs, Hemdiff scans again
every 6 hours, so the list is ready before you need it. It also asks Git ahead
of time whether a build folder holds tracked files, so the click starts no Git
process. On a disk with no space left at all, deleting still works.

## What it cleans

Hemdiff only offers a folder for cleanup when it sits at the tool's default
output path and the project marker next to it is a real file, not a symlink.

| Output | Required project marker |
| --- | --- |
| `target` (Rust) | `Cargo.toml` |
| `node_modules`, `.next` | `package.json` |
| `.turbo/cache` | `turbo.json` or `turbo.jsonc` |
| `.terraform/providers` | `.terraform.lock.hcl` plus a `.tf` or `.tofu` file |
| `.pytest_cache` | `pyproject.toml`, `pytest.ini`, or `setup.cfg` |
| `.ruff_cache` | `pyproject.toml`, `ruff.toml`, or `.ruff.toml` |
| `.mypy_cache` | `pyproject.toml`, `mypy.ini`, `.mypy.ini`, or `setup.cfg` |
| `target` (Maven) | `pom.xml` |
| `build` (Gradle) | `build.gradle` or `build.gradle.kts` |
| `.build` (SwiftPM) | `Package.swift` |
| Xcode `DerivedData` child | The user's DerivedData container |

The app also offers tool caches in your home folder. Each child folder is
offered on its own, never the cache folder itself, and only when it is at least
16 MiB.

| Cache | Folder in the home folder |
| --- | --- |
| Xcode device support | `Library/Developer/Xcode/iOS DeviceSupport` (and watchOS, tvOS, visionOS) |
| Simulator caches | `Library/Developer/CoreSimulator/Caches` |
| App and tool caches | `Library/Caches` (not the `com.apple.*` folders), `.cache` |
| Cargo | `.cargo/registry/cache`, `.cargo/registry/src`, `.cargo/git/db` |
| Go | `go/pkg/mod` |
| npm, Bun, Yarn | `.npm/_cacache`, `.npm/_npx`, `.npm/_logs`, `.bun/install/cache`, `.yarn/berry/cache` |
| pnpm | each store in `Library/pnpm/store` |
| Gradle | `.gradle/caches`, `.gradle/wrapper/dists` |

Terraform state, backend metadata and lockfiles are kept. Folders with custom
names such as `cache` or `dist` are never offered automatically. The Go module
cache is offered as one folder. Build folders inside it are downloaded
dependencies and are never offered on their own. `.cargo/git/checkouts` is not
offered, because every folder in it is a Git checkout and Hemdiff keeps those.

Some folders in `Library/Caches` are protected by macOS. When a cache folder
does not open within two seconds, the scan skips it and goes on.

### Leftovers in the temp folder

A program that is killed can leave files in the temp folder. macOS removes temp
files that nothing read for three days, so a program that leaves some on every
run can fill the disk first.

A file or folder counts as a leftover only when its name holds the process ID of
its program and no process with that ID runs. Hemdiff knows the models that
ONNX Runtime compiles for Core ML (`onnxruntime-….model.mlmodelc`).

In the app, **Clean Up** shows the leftovers in a card of their own, with one
row for each kind. **Free … Now** deletes them at any age, because nothing uses
the files of a program that has exited. The app reads the temp folder when it
starts, with each scan, and when you open the window.

A delete removes the files that the list counted. Right before each file goes,
Hemdiff checks again that no process with its ID runs. A leftover does not go
to the Trash.

On a Mac, the `hemdiff` command line tool finds and deletes leftovers too:

```sh
hemdiff leftovers
hemdiff leftovers reclaim --dry-run
hemdiff leftovers reclaim
```

### Git worktrees

Hemdiff lists the linked worktrees of the repositories it finds, with their
size. A worktree is offered for removal only when all of this is true:

- It has no uncommitted changes, and no file is marked to hide its changes from
  `git status`.
- Every commit is in the default branch or on a remote.
- Every file that Git ignores can be created again. Build output such as
  `node_modules` or `dist` counts as that. So does a file with the same content
  in the main checkout, such as a copied `.env`. Any other ignored file keeps
  the worktree.
- It is not locked, no running program has its working folder in it, and Git
  did not touch it in the last two days.

Every other worktree is shown with the reason it stays. Removal runs
`git worktree remove` without `--force`, after a fresh check, so Git has the
last word.

### Deleting

Check folders in the **Clean Up** list and press **Free Space…**. The bar at the bottom
shows the exact folders first, and **Delete Permanently** works at once. The
age filter does not apply here: what you ticked is deleted. Before a folder is
deleted, Hemdiff checks that it is still a build folder: its path, its project
marker and that Git tracks nothing in it. Links are
never followed, and Git repositories, mount points, sockets and pipes found
inside a folder are kept. While a cleanup runs you see the freed bytes and the current folder, and
**Stop** ends it at the next file, or before the next worktree. When it is done, the bar shows how
much was freed and lists every folder that failed with the reason. A build that
runs during the delete does not stop it. Deletion is permanent.

## Finding projects

On first launch Hemdiff looks for likely workspaces in your home folder and lets
you tick the ones to scan. Nothing is scanned until you say so, and nothing is
ever deleted automatically. **Find Projects** in **Settings → Scan Locations** repeats the
search later. Details on how the search picks folders are in
[docs/workspace-discovery.md](docs/workspace-discovery.md).

Scans are cached between launches. When you open
Hemdiff and the list is older than 15 minutes, it scans again by itself. The
old list stays usable while it scans, and you can start a cleanup without
waiting. **Scan Again** (Command-R) starts a scan by hand. Free space refreshes
without a scan. Trash is measured only when you open its view.

## Large Files and Trash

The **Large Files** view sorts everything in your scan locations into categories:
video, audio, images, documents, archives, disk images, virtual machines, AI
models, databases, code, applications, logs and other. Filter by name, sort by
size or date, tick files across pages, and press Command-Y to preview one.
**Move to Trash** shows the exact list first. A file that fails to move is left
alone. It is never deleted permanently as a fallback.

The list of every file is written only for this view. When you open it, it shows
the 100 largest files of each kind, and a scan writes the full list. A scan that
runs while nobody uses the view writes no list, because the list can be hundreds
of megabytes.

**Trash** shows what emptying it would free. It can delete ticked items or empty
the reviewed contents after a separate confirmation. macOS may ask for Full Disk
Access before the app can read Trash.

## Menu bar

The menu bar panel shows the free space, the **Free … Now** button, and the five
largest projects. When **Free … Now** has nothing to delete, the button is
**Free …** and shows everything Hemdiff found for a review. Each one is confirmed and deleted
inside the panel, without opening another window. In **Settings → General** you
can show the free space next to the icon, always or only when the disk is
getting full. **View → Show Menu Bar Icon** brings the item back if you hid it.

## AI tools

A coding agent that runs out of disk space can ask Hemdiff to free some. In
**Settings → AI Tools**, switch on the tools that get Hemdiff: Claude Code, the
Claude desktop app, Codex and Cursor. The same tab holds the two limits for
every AI tool:

- **The folders.** An AI tool sees build output only in the folders listed
  there, and deletes it only where the switch of the folder is on. When you add
  the first tool, Hemdiff lists your scan locations and the worktree folders of
  the AI tools.
- **The age.** An AI tool deletes only build output that nothing wrote to for
  this long. It starts at 30 minutes, so one agent cannot delete what another
  one is building.

An AI tool cannot change either limit. With Hemdiff added, it has three new
tools: `disk_space` shows how full the disk is, `reclaimable_space` shows how
much build output there is at each age and which part of the disk that is, and
`reclaim_space` deletes what is older than an age. The app does not have to run
for this. The AI tool starts `Hemdiff.app/Contents/Helpers/hemdiff mcp` itself.

## Command line and MCP

The `hemdiff` executable runs on macOS and as a static Linux x86-64 binary with
no Swift runtime on the target. It lists build output under configured roots,
prepares an exact cleanup plan, executes it, and writes a receipt. Roots are
read-only until you grant cleanup for specific artifact kinds. The MCP server
exposes the same operations over stdio and cannot change roots or grants.

When a coding agent runs out of disk space, it can fix that in one or two calls.
It asks how full the disk is, and then deletes permitted build output that
nothing wrote to for a while, such as 30 minutes. A folder that another agent is
building in has recent writes, so it stays. You can set a minimum age that no
agent can go below.

```sh
tools/build-agent.sh
build/agent/hemdiff roots add /absolute/path/to/Projects
build/agent/hemdiff inventory
build/agent/hemdiff space
build/agent/hemdiff reclaimable
build/agent/hemdiff reclaim --older-than 30m --dry-run
build/agent/hemdiff policy minimum-age 30m
```

Setup, SSH use, the tool list and the safety limits are in
[docs/agent-access.md](docs/agent-access.md).

## Build from source

Hemdiff needs macOS 14 or later, Xcode 16 or later, and
[xcodegen](https://github.com/yonaskolb/XcodeGen).

```sh
xcodegen generate
xcodebuild -project DiskSift.xcodeproj -scheme DiskSift -configuration Release build
```

The Xcode project, scheme and Swift module keep the app's original name,
DiskSift. The built product is `Hemdiff.app`. There is no signed download yet.
To install a local build over a previous one:

```sh
python3 tools/install-app.py PATH/TO/Hemdiff.app
```

To build a universal app and a drag-to-Applications disk image:

```sh
python3 -B tools/package-app.py --output build/releases/1.0-local
```

This produces an ad-hoc-signed local build, checksums, and a build record.
See [Packaging Hemdiff](docs/releases.md) for verification and the Developer ID
signing and notarization path for public downloads.

## Tests

```sh
swift test --package-path Packages/HemdiffCore
swift test --package-path Packages/HemdiffAgent -Xswiftc -swift-version -Xswiftc 5
xcodebuild -project DiskSift.xcodeproj -scheme DiskSift \
  -destination 'platform=macOS,arch=arm64' test CODE_SIGNING_ALLOWED=NO
```

The two flags build the command-line tool in Swift 5 language mode. Its MCP
library is pinned to a version that Swift 6.4 refuses in language mode 6.

To see the app with an almost full disk, start it with
`HEMDIFF_PRETEND_FREE_BYTES=1500000000` in its environment. The free space on
screen is then that number, marked "free (pretend)". The setting changes
nothing on the real disk, but
**Free … Now** still deletes real folders.

CI runs the same suites on macOS and Linux, plus a protocol test that drives the
built `hemdiff` executable over MCP.

## Repository layout

- `DiskSift/` is the macOS app.
- `Packages/HemdiffCore/` holds the artifact rules and the cleanup engine shared
  by the app and the command line tool.
- `Packages/HemdiffAgent/` is the `hemdiff` command line tool and MCP server.
- `design/` holds the editable icon sources and their exports.
- `tools/` holds build and install scripts.

## License

MIT. See [LICENSE](LICENSE). The Linux `statx` header under
`Packages/HemdiffCore/Sources/HemdiffPOSIX/` is a kernel UAPI header carried
under the GPL-2.0 Linux syscall note, which permits its use here.
