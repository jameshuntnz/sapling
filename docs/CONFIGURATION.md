# Configuration

`~/.sapling/config.toml`, written by `sapling install`, mode 0600.

Every field is listed below with its default. You only need the sections you
actually want to change.

```toml
[node]
name = "mac-mini-01"
memory_reserve_gb = 2         # kept for the host; the rest is the job budget
environment_overhead_gb = 2   # charged per macOS VM on top of its size
container_overhead_gb = 1     # charged per Linux container on top of its size
min_free_disk_gb = 15         # start no job with less free disk than this; 0 never holds

[server]
bind = "tailscale"   # or "loopback", or an explicit address
port = 8734

[github]
auth = "app"         # "app" (recommended) or "pat"
app_id = "123456"
installation_id = "7654321"
private_key_path = "~/.sapling/github-app.pem"
repos = []           # empty: every private repo the App installation grants
poll_interval_seconds = 10   # unchanged answers are 304s, which cost no rate limit
# After 3 failed attempts the node gives up on a job. Waiting for GitHub to
# assign a job is not an attempt; a runner idle for 30 minutes gives up its
# place if a different job is waiting for room. GitHub has no per-job
# cancel, so telling it means cancelling the whole run — siblings included.
cancel_run_when_exhausted = false
# Let discovery watch public repos too. Fork PRs are refused either way.
allow_public_repos = false

[macos]
enabled = true
base_image = "sapling-macos-base"
max_concurrent = 2   # clamped to 2 — Apple's limit
ssh_username = "admin"
softnet = false      # isolate VMs from each other with Tart's Softnet — see NETWORKING.md

[linux]
enabled = true
default_image = "ghcr.io/actions/actions-runner:latest"  # used when a job names none
max_concurrent = 2
rosetta = false                   # translate x86-64 binaries — Android's aapt2 needs it
                                  # requires Rosetta on the host: see below
build_images = true               # build images the repos define (see below)
images_path = ".sapling/images"   # where in each repo those definitions live
builder_max_size_gb = 20          # reset the image builder above this; 0 never does
# arch = "arm64"                  # only to run a foreign-architecture image outright

[network]
block_private_ranges = true    # leave this on; see NETWORKING.md
allowed_cidrs = []             # escape hatch for a specific host
gateway_tcp_ports = []         # host services jobs may reach, e.g. [8477] for Orchard

[cache]
enabled = true
port = 8735
proxies = ["go", "cargo"]

[build_cache]
enabled = false          # macOS jobs get $SAPLING_BUILD_CACHE; see below
max_size_gb = 20

[update]
repository = "jameshuntnz/sapling"
channel = "stable"       # stable | rc | dev
check_interval_hours = 6
auto_apply = false       # even when true, only applies while idle
```

## Changing it without stopping the node

`sapling config reload` re-reads the file into the running daemon; `SIGHUP`
does the same from the node itself. Neither restarts anything, which matters
because a restart fails whatever job is mid-build — up to two hours of it.

Only the fields the daemon reads at the point of use change live: the poll
list and interval, the concurrency, memory and disk limits, the labels, the Linux
default image and builder size limit, and the whole `[update]` section. Everything else was consumed
once — the listener is bound, the providers hold their platform settings, the
pf anchor is written — so a reload **reports** those and leaves them alone
rather than letting the file describe something the machine isn't doing.

```
$ sapling config reload
applied 2 fields; 1 field needs a daemon restart

Applied
  github.poll_interval_seconds  30 → 60
  github.repos                  [acme/widgets] → [acme/widgets, acme/gizmos]

Needs a daemon restart
  server.port                   8734 → 9001
```

`sapling restart` applies the rest, and `--wait` lets the running jobs finish
first rather than failing them. No sudo: the daemon is already root, so it
restarts itself.

The file is parsed and validated in full before any of it is applied, so a
typo leaves the node exactly as it was. `sapling config show` says the same
thing ahead of time — what is running, and what is waiting in the file for a
reload or a restart — and `sapling config edit` does the whole loop through a
copy, so an edit that fails to parse is never written back.

There is no `config set`. The file is hand-written TOML whose comments explain
why a node is tuned the way it is, and writing it back from a decoded struct
would throw all of that away.

## Memory per job

A job gets its platform's `memory_gb` (`[linux]` or `[macos]`) unless it asks
for a size with a `mem:` label:

```yaml
runs-on: [self-hosted, linux, arm64, image:gh, mem:512m]
```

| Label | Size |
|---|---|
| `mem:6`, `mem:6g`, `mem:6gb` | 6GB |
| `mem:512m`, `mem:512mb` | 512MB |

- A size above `max_memory_gb` is lowered to it.
- A size below the minimum, 256MB for Linux and 1GB for macOS, is refused: the
  job is recorded as failed with the reason.
- A label Sapling can't read, such as `mem:lots`, is ignored. The job runs at
  the platform default and its log says so.

`mem:512m` is a good size for a job that only makes API calls. `mem:256m` works
for the same job, but Linux has to drop and re-read some of the runner's files
to fit, so there is little to spare. A guest that is short of memory in this
way slows down rather than being killed, so nothing reports it.

Each container is also charged `container_overhead_gb` against the node's
budget, so a 512MB job reserves 1.5GB by default.

## Build cache

Every job starts in a fresh VM, so every build starts cold. With
`[build_cache] enabled = true`, each macOS job gets a directory on the host
mounted into its VM, and finds it in `$SAPLING_BUILD_CACHE`. What goes in it
is up to the workflow:

```yaml
- name: Restore build cache
  if: env.SAPLING_BUILD_CACHE != ''
  run: '[ -d "$SAPLING_BUILD_CACHE/.build" ] && cp -R "$SAPLING_BUILD_CACHE/.build" . || true'

# ... build and test ...

- name: Save build cache
  if: success() && env.SAPLING_BUILD_CACHE != ''
  run: rsync -a --delete .build/ "$SAPLING_BUILD_CACHE/.build/"
```

Measured with this repository's own CI on the node: a cold `swift build
--build-tests` took 156s, and 75s over a restored `.build`. It does not get
further than that by copying, because SwiftPM's build database records each
output's inode and a copy has new ones; it rebuilds what it can no longer vouch
for. Xcode's compilation cache (`COMPILATION_CACHE_ENABLE_CACHING`) is keyed by
content instead, and is the better thing to put here for an Xcode build.

How it is kept:

- **One directory per repository and job name.** Two jobs in a repository
  usually build different things, so they don't share.
- **Each job gets its own copy-on-write clone**, so jobs running at the same
  time never see each other's writes, and a job that dies half way leaves the
  cache as it was.
- **Only the default branch writes it.** A job's clone replaces the cache only
  if GitHub says it succeeded on the default branch, on the runner Sapling
  started for it, from a `push`, `schedule` or `workflow_dispatch` run whose
  commit the branch contains. Any other job — a pull request's, a tag's, or a
  comment-triggered one included — starts from the default branch's cache and
  throws its own changes away. See
  [SECURITY.md](../SECURITY.md) for why.
- **Least recently used goes first** once the whole cache passes
  `max_size_gb`.

The directory is `~/.sapling/build-cache`. Deleting it is always safe; the next
job is simply cold.

## Which repositories a node watches

Leave `github.repos` empty and the node watches **every private repository its
GitHub App installation can reach**, so granting access is done once on GitHub
rather than twice. List repositories explicitly to narrow it.

The list is re-checked every 15 minutes, so granting or revoking a repository
takes effect without a restart. If GitHub is unreachable the last known list is
kept — a node that quietly stopped watching everything is indistinguishable
from one with no queued work.

**Public repositories are not discovered this way unless you ask.** They are
logged and skipped until `allow_public_repos = true`; naming one in
`github.repos` takes just that one. Inheriting a repository through an
installation nobody re-read is not a decision, and this keeps it from being
treated as one. It is not the safety boundary, though — fork refusal is, and
that is unconditional. See [SECURITY.md](../SECURITY.md).

Empty is only meaningful under App auth. A PAT has no installation to
enumerate — it reaches every repository its owner can see — so `repos` must be
spelled out, and the daemon refuses to start otherwise.

`sapling status` reports the resolved list, not the configured one.

## Repository-defined images

`ubuntu-latest` is not Ubuntu — it is a GitHub-maintained image preloaded with
five JDKs, the Android SDK, `yq` and much else, and workflows depend on all of
it without ever saying so. Sapling's Linux default is the bare runner agent, so
each repository declares the images its own jobs need:

```
.sapling/images/
  android/Dockerfile
  release-tools/Dockerfile
```

A job asks for one by label. GitHub's REST API does not expose a job's
`container:` key, so labels are the only channel available:

```yaml
runs-on: [self-hosted, linux, arm64, image:android]
```

The node strips `image:*` before deciding eligibility, reads that directory at
the job's own commit, and builds it. **The cache key is the directory's git
tree SHA**, which is what makes this work without a registry: git already
hashes the directory's exact contents, so an image rebuilds when — and only
when — its definition changes, and an ordinary commit to application code is a
cache hit. A job naming no image gets `default_image`.

Images are per-purpose, not per-repo. A repository with a Node client and an
Android app should define two small images rather than one carrying both
toolchains. Images sharing a `FROM` share those layers on disk, so the base is
paid for once.

Unused built images are pruned after 30 days, by reference rather than age — an
image a job still points at is kept however old it is.

The image builder's own layer cache only grows, so the node deletes the builder
once it passes `builder_max_size_gb`, or whenever free disk is below
`node.min_free_disk_gb`, waiting until no Linux job is running. The
next image build then starts from scratch.

Two things worth knowing before enabling this:

- **A repository's Dockerfile executes on the node**, at build time, outside
  the job container. The definition is read at the job's own commit, and only
  commits from the watched repository are ever run, so the trust is the same as
  running a job — granted more widely. `build_images = false` declines it, and
  on a public repository that is worth a second thought: whoever can push can
  run a build step as the daemon.
- **A changed Dockerfile blocks the next job** that asks for it, for as long as
  the build takes. Subsequent jobs hit the cache.

### When two commits define different images

GitHub gives a runner any queued job its labels match, so a runner started for
one commit can be handed a job from another. If that job's commit defines a
different image, Sapling fails it before its first step, with an error saying
so. Re-run it once no other job with the same labels is queued.

To stop GitHub mixing them up at all, give every job that uses the image a
label naming its commit:

```yaml
runs-on:
  - self-hosted
  - linux
  - arm64
  - image:android
  - commit:${{ github.event.pull_request.head.sha || github.sha }}
```

A job without the label can still be given any of these runners.

### Rosetta, for toolchains with no arm64 build

Some build tools have no arm64 Linux binary at all. Android's `aapt2` is the
one that bites: Google publishes it for `linux-x86_64` only, and the Gradle
plugin downloads its own copy from Maven regardless of what the SDK holds, so
on an arm64 node it fails with `Exec format error`. A container does not
emulate a CPU, so no image fixes this.

Setting `rosetta = true` exposes Rosetta inside the container, and that one
binary is translated while the JVM, compilers and everything else keep running
natively. The image also has to carry the x86-64 loader and libc
(`libc6:amd64`, `libgcc-s1:amd64` on Debian/Ubuntu).

**Rosetta must be installed on the host**, which a headless Mac that has never
run an Intel binary will not have:

```bash
sudo softwareupdate --install-rosetta --agree-to-license
```

The daemon refuses to start when `rosetta = true` and it is missing, rather
than letting the job fail with an elf loader error that mentions neither.
