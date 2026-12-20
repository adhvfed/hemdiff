# Hemdiff for agents and remote machines

Hemdiff exposes developer build-artifact inventory and cleanup through a command
line executable and an MCP server. Each executable operates on its own machine's
files. The macOS app remains the interface for general files and Trash; neither
is exposed for agent deletion.

## Configure a machine

On a Mac with the Hemdiff app, **Settings → AI Tools** does this setup: it adds
the MCP server to the AI tools you switch on, and it holds the folders and the
minimum age. The app has the executable inside, at
`Hemdiff.app/Contents/Helpers/hemdiff`. The rest of this page is for the command
line and for machines without the app.

Install the `hemdiff` executable built by `tools/build-agent.sh`. Use absolute
paths when configuring roots or MCP clients. No global agent configuration is
changed by the installer or by starting the server.

```sh
hemdiff --help
hemdiff roots add /absolute/path/to/Projects
hemdiff roots list
hemdiff inventory
```

Adding a root grants **read scope only**. Inventory includes the host ID, root IDs,
candidate IDs, evidence, allocation estimates and whether each candidate is
currently authorized for cleanup. The inventory covers recognized artifacts, not
all files on the disk. Xcode DerivedData and the tool caches in the home folder
are not exposed by the headless service.

To authorize cleanup, use the root ID returned above and list the permitted kinds:

```sh
hemdiff permissions grant ROOT_ID nextBuild swiftBuild rustTarget
hemdiff plan CANDIDATE_ID
hemdiff execute PLAN_ID --host HOST_ID
hemdiff receipt PLAN_ID
hemdiff permissions revoke ROOT_ID
```

`--help` lists all supported kinds. Revocation without kinds revokes all cleanup
permissions for that root. `roots remove ROOT_ID` removes its read scope and
grants. Pending plans are subject to current permissions when executed; knowing
a plan ID or setting an agent argument cannot grant authority.

### Minimum age

To keep agents away from build output that is in use, set a minimum age. When
an agent cleans up, Hemdiff then refuses any folder that something wrote to more
recently than that. This holds for every cleanup path: `prepare_cleanup`,
`execute_cleanup` and `reclaim_space`.

```sh
hemdiff policy minimum-age 30m     # also 90s, 2h, 7d; at most 30d
hemdiff policy minimum-age none
```

`status` shows the setting as `minimumAge` in seconds, or `null` when it is not
set. Like roots and grants, only the command line and the app can change it.
There is no MCP tool for it. A configuration file from an earlier version loads
without the setting.

Root grants are standing authorization to remove matching build output in that
workspace. Grant only the kinds the operator intends agents to clean. A client's
per-tool approval dialog is an additional choice, not Hemdiff's permission store.
MCP annotations describe effects; clients may ignore them. Hemdiff enforces its
own grants regardless of client behavior.

## Local MCP

Use the client's stdio MCP configuration format with the equivalent of:

```json
{
  "mcpServers": {
    "hemdiff": {
      "command": "/absolute/path/to/hemdiff",
      "args": ["mcp"]
    }
  }
}
```

MCP tools:

| Tool | Purpose | Changes |
| --- | --- | --- |
| `status` | Host identity, scopes and grants | None |
| `inventory` | Artifact candidates with stable snapshot pagination | Session cache only |
| `prepare_cleanup` | Validate and persist an exact expiring plan | Local plan record |
| `execute_cleanup` | Revalidate and execute the plan on the expected host | Permanent removal of authorized artifacts; receipt |
| `cleanup_receipt` | Retrieve an outcome after success, interruption or reconnect | May finalize an interrupted journal; no deletion |
| `disk_space` | Size, free space and pressure of a disk (`path` optional, default: home folder) | None |
| `reclaimable_space` | Permitted build output by age of the last write (`older_than_minutes` optional) | None |
| `reclaim_space` | Delete permitted build output that nothing wrote to for `older_than_minutes`, oldest first | Permanent removal of authorized artifacts; one receipt per folder |

The server also sends short instructions on connect. They describe the workflow
below for clients that show server instructions to the model.

There are no MCP tools for root administration, grants, arbitrary paths, shell
execution or Trash emptying. Tool argument objects reject unknown keys and wrong
types. Plans accept at most 256 candidate IDs per request.

Inventory defaults to 100 candidates per page (maximum 200). Pass its `nextCursor`
to get the next page from the same snapshot. A snapshot lives for five minutes;
starting a new inventory replaces it. Expired or foreign cursors fail explicitly.
A session retains at most one snapshot, capped at 32 MiB of encoded data. For larger
inventories, configure smaller scopes rather than accepting silent truncation.
Planning and execution revalidate against current filesystem state; a snapshot
is never deletion authority.

Clients can supply `_meta.progressToken` to receive start/completion progress.
Cancellation notifications stop the worker through the core's cancellation checks.
EOF, SIGINT and SIGTERM cancel and drain active work before the process exits.
During deletion a cancellation may have already removed entries: retrieve the
receipt and inspect its `outcome`, `failures` and `accountingComplete`. SIGKILL or
a crash is recovered through the durable started journal. Do not interpret a lost
connection as “nothing happened.” Retrying a completed plan returns its receipt;
interrupted or partial work is never silently resumed.

Only one filesystem operation runs in a server session at once. Concurrent calls
enter a bounded, cancellable FIFO queue. `status` and `disk_space` only read, so
they skip the queue and answer while a long scan or delete runs. Across
processes, the core state lock lets one change run at a time. Reading the
configuration needs no lock, so `status`, `disk_space`, `inventory` and
`reclaimable_space` work while another process holds it. Input frames are
limited to 1 MiB with a 16-frame queue and at most 16 outstanding requests.
A frame that is valid JSON but not an object gets the JSON-RPC error `-32600`
(Invalid Request), and the session goes on. When the server ends the session
because of a fault, such as a frame over 1 MiB, an overflow or a stalled stdout,
it writes one sentence with the reason to stderr and exits with status 1. When
the client closes stdin, or on SIGINT or SIGTERM, it exits with 0 and writes
nothing. The official MCP Swift SDK handles negotiation, method routing and
cancellation. Stdout carries protocol data only.

A result is at most 4 MiB of JSON. The reports of `reclaim_space` and
`execute_cleanup` arrive after the delete, so a report that is too large is
shortened instead of refused. Every total stays exact, the lists are cut to what
fits, and `omittedEntries` gives the number of entries left out of each list.
Every other result over the limit is an error.

## When the disk is full

This is for a coding agent whose build failed with "No space left on device",
or that is about to start a large build.

1. Call `disk_space`. Its `pressure` is `fine`, `low` or `critical`. These are
   the app's levels: critical below 5 GB or 3 percent free, low below 20 GB or a
   tenth of the disk.
2. When space is low, call `reclaimable_space`. Each row in `ages` gives the
   bytes and folders that nothing wrote to for that many seconds, from 10
   minutes to 30 days, and the part of the disk they use.
3. Call `reclaim_space` with `older_than_minutes` of 30 or more. Add
   `until_free_bytes` to stop once the disk has enough free space. Add
   `dry_run: true` first if you want to see the list.

Do not delete build folders with `rm -rf`. Another agent may be building in
them, and its build then fails in ways that are hard to trace.

`reclaim_space` works on a disk with no free bytes. When there is no space to
store the plan of a folder, it checks and deletes the folder without a stored
plan, and the report holds the result. After that folder is gone, the next ones
store their plans again. `prepare_cleanup` cannot work without a stored plan, so
on a full disk it refuses and points to `reclaim_space`.

The same steps on the command line:

```sh
hemdiff space [ABSOLUTE_PATH]
hemdiff reclaimable [--older-than DURATION]
hemdiff reclaim --older-than DURATION [--until-free SIZE] [--kind KIND]... \
  [--under ABSOLUTE_PATH] [--dry-run]
```

DURATION is a whole number with `s`, `m`, `h` or `d`. SIZE is bytes, or a whole
number with `KB`, `MB`, `GB` or `TB` (decimal, so `20GB` is 20,000,000,000).

### How `reclaim` decides

The age it uses is the largest of the age asked for, the owner's minimum age and
the 30-second quiet interval. The report gives it as `olderThan`. The last write
of a folder is the newest change time or modification time of any entry inside
it, at any depth. The inventory shows the same date as `modifiedAt`.

When the app or another agent is deleting, `reclaim` refuses at once, before it
scans. It checks again before each folder, and skips the folder with that reason.
A dry run deletes nothing, so it runs anyway.

`reclaim` scans once and sorts the folders oldest first. The scan measures only
folders of a permitted kind that match `kinds`, inside `under`, and walks no
folder that cannot hold one. `under` matches whole path parts, so
`/work/app` does not include `/work/app-old`. Each folder then goes through its
own plan and every check of `prepare_cleanup` and `execute_cleanup`: root and
grant, layout, Git-tracked files, open files, the write check across the whole
tree, nested repositories, the cleanup lock, the journal and the receipt. When a
folder fails a check, the report lists it in `skipped` with the reason, and the
next folder is tried. The open-files check runs once per folder, and the plan
and the deletion reuse its answer for up to 10 seconds. A plan with one folder,
as `reclaim` makes them, is checked once right before the delete.

With `until_free_bytes`, it stops before the next folder when the disk has that
much free space. It also stops when the free space at the start plus the
estimated removed bytes reaches the target, because macOS can report freed space
late. Free space is measured on the disk of `under`, or else of the home folder.

A dry run checks each folder the same way, but deletes nothing and stores no
plan. Its `removed` list holds the folders a real run would remove.

The report gives `freeBytesBefore`, `freeBytesAfter`, `removed` (path, kind,
bytes, last write), `skipped` (path, reason), `estimatedRemovedBytes` and
`stopReason`: `finished`, `targetReached` or `cancelled`. The command exits with
0 when it ran, even when it skipped folders, and with 130 when it was cancelled.

### Leftovers in the temp folder

A program that is killed can leave files in the temp folder. macOS removes temp
files that nothing read for three days, so a program that leaves some on every
run can fill the disk first. When the disk filled up within hours and
`reclaimable` shows little, look here.

```sh
hemdiff leftovers
hemdiff leftovers reclaim [--dry-run]
```

Both work on a Mac and need no configured roots, because the temp folder belongs
to no project. A file or folder is a leftover when all of this is true:

- It sits directly in the temp folder of the user, `/var/folders/…/T`.
- Its name has a known form with the process ID of its program in it.
- No process with that ID runs.

| Leftover | Name |
| --- | --- |
| ONNX Runtime models for Core ML | `onnxruntime-<UUID>-<process ID>-<time stamp>.model.mlmodel`, and the same with `.mlmodelc` or `.mlpackage` |

The report lists each kind with its `items` and `allocatedBytes`. The totals are
`deletableItems` and `deletableBytes`, and `inUseItems` counts the files whose
program still runs. `folderBytes` is the size of the whole temp folder. When it
is large and `deletableBytes` is small, a program leaves files of a kind Hemdiff
does not know. After `reclaim`, `removal` holds `removedItems`,
`removedBytes`, `inUseItems` and `failures`. With `--dry-run` nothing is deleted
and `removal` holds what a delete would remove. The command exits with 2 when a
leftover could not be removed.

Right before each delete, the leftover must still be the file or folder that
was listed, and its process must still be gone. A folder is deleted without
following links, like build output.

## Remote machines over SSH

Install and configure Hemdiff on the target machine first. Its roots, permissions,
host identity, state and receipts remain there. Do not copy state between machines.
An existing authenticated SSH route needs no new public service or listening port.

```sh
ssh -T -o RemoteCommand=none -o RequestTTY=no example-host \
  /home/you/.local/bin/hemdiff mcp
```

Since the stdio protocol needs a clean channel, `-T` disables terminal allocation
and `RemoteCommand=none` skips a login command such as a `tmux` attach. The remote
shell and login scripts must not write banners to stdout. Any existing transport,
including an SSH `ProxyCommand`, keeps working.

A client configuration can launch SSH directly:

```json
{
  "mcpServers": {
    "hemdiff-linux": {
      "command": "/usr/bin/ssh",
      "args": ["-T", "-o", "RemoteCommand=none", "-o", "RequestTTY=no", "example-host", "/home/you/.local/bin/hemdiff", "mcp"]
    }
  }
}
```

When an agent runs on the remote machine itself, configure Hemdiff there as a
local stdio server instead. Client configuration formats and approval dialogs
differ; Hemdiff changes no client configuration and injects no credentials.

## Boundaries and practical limits

The CLI and macOS app share the artifact rules and domain types. Portable inventory
and cleanup run on macOS and Linux; the GUI, Trash, Spotlight and full file index
remain macOS-specific. A static Linux build does not require Swift on the target.
Root configuration and grants are machine-local, restricted to the current user.

Cleanup refuses changed plans, tracked output, nested version-control metadata
(`.git`, `.hg` and `.svn` in any letter case),
unsafe ancestors, mounts and unsupported special entries. Reviewed descendant
symlinks are unlinked as entries; their targets are never traversed. Root identities,
marker evidence, recursive metadata, current grants and activity are rechecked.
Repository scripts are not executed. Detected active use or an unknown activity
assessment refuses cleanup. The 30-second quiet interval is deliberately retained.
The owner's minimum age and the age given to `reclaim` can only make it longer.

Those checks cannot prove a build will not start afterwards, make the filesystem
transactional, or prevent a hostile process with the same user privileges from
changing files. Keep active builds out of cleanup scope. Estimates describe removed
allocation, not guaranteed new free space: shared blocks, hardlinks and open files
can change the result. Partial receipts explicitly identify incomplete accounting.
Hemdiff deletes a receipt 30 days after it was written, unless its plan file is
still there.

On macOS, the Git check matches the whole path of the build output without
regard to letter case, from the top of the repository. On a case-insensitive
volume, a file tracked as `apps/web/build/x` is inside the folder `Apps/web/build`.

macOS Full Disk Access is per executable identity; granting it to the GUI does not
automatically grant it to the CLI or an SSH process. Configure accessible project
roots first. Stable Developer ID signing/notarization remains necessary for a
polished distributed macOS release; do not disable OS protections to work around it.

## Reproducible validation

```sh
swift test --package-path Packages/HemdiffAgent -Xswiftc -swift-version -Xswiftc 5
swift build --package-path Packages/HemdiffAgent -Xswiftc -swift-version -Xswiftc 5
python3 -B Packages/HemdiffAgent/Tests/Protocol/contract.py \
  Packages/HemdiffAgent/.build/debug/hemdiff
```

The executable contract suite uses disposable Git fixtures, including an actual
cleanup after the production quiet interval. It checks default read-only behavior,
revocation, stable pagination, receipts across reconnects, strict arguments and
bounded input. Use `--state-directory /absolute/disposable/path` for isolated local
experiments; this option is intentionally unavailable as an MCP argument. Help and
version do not initialize state. JSON command errors go to stderr with a nonzero
exit status; operations emit JSON on stdout. An `execute` partial/interrupted
receipt is still emitted on stdout, with exit status 2; cancelled inventory uses
exit status 130. A receipt lookup succeeds even when the recorded outcome was partial.

Inventory cursors page candidates first, then skipped-path diagnostics. Continue
until `nextCursor` is absent, even if a page has no candidates. `totalCandidates`
and `totalErrors` describe the complete snapshot. Diagnostic lists are bounded
per response just like candidates.

GUI and CLI execution share a private per-user mutation lease, independent of the
agent state directory. Concurrent cleanup is refused; inventory and plan preparation
can still run independently. After a crash, `cleanup_receipt` resolves a started
journal as interrupted without retrying deletion.

On Linux, process inspection ignores zombies (which hold no open file descriptors)
and protected authentication supervisors named `(sd-pam)`, `sshd`, or `sshd-session`
when their descriptor lists are inaccessible. Inaccessible build processes or other
unknown processes still refuse cleanup. This is best-effort activity observation,
combined with a quiet interval and recursive revalidation, not a claim that a new
build cannot start.

Within one MCP session, operations run sequentially through a FIFO queue with at
most eight waiting requests and a 30-second queue wait limit. `status` and
`disk_space` run at once, beside the queue. Queued requests are cancellable; shutdown
cancels and drains active work before exiting.
