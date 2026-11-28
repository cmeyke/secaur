---
name: aur-security-audit
description: "Security audit of all pending Arch Linux package updates — AUR and repository — including the new AUR packages those updates pull in as build or runtime dependencies, and always including identification of unnecessary orphaned packages with safe removal recommendations. Use when: the user asks to audit, review, vet, or safety-check pending AUR or repo updates; before running a pacman -Syu or paru upgrade; when asked to analyze aur.diff or repo.diff or the PKGBUILD diffs of pending updates; or when the user mentions pending updates together with security, safety, malware, or supply-chain concerns. Regenerates both corpora (aur-diff.sh -> aur.diff for AUR packages, repo-diff.sh -> repo.diff for repository packages; manual fallbacks included), audits every pending update — and every new AUR package the update would install — against a red-flag catalog, verifies findings against the AUR, the packaging repositories and upstream, and delivers a per-package SAFE/REVIEW/BLOCK verdict report plus an orphan-removal section. The audit is read-only: never builds, executes, removes, or installs anything."
---

# Pending-Update Security Audit (AUR + repository)

PKGBUILDs are arbitrary shell code executed at build time, and `-bin`
packages ship prebuilt binaries. A pending update — AUR or repository — is
code the user is about to run; the diff between the installed version and
the pending version is the exact attack surface. An update can also pull in
**new AUR packages** (build or runtime dependencies that are not installed);
their PKGBUILDs are new code that will execute during the build, so they
are part of the same attack surface. This skill audits every pending update
and every new AUR package the update would install, and reports one verdict
per section. Never build, execute, or install anything during the audit;
the report recommends, the human decides. The final `sudo`/`paru` step stays
with the user — this audit is the preparation for it.

## Scope

Determine the scope from the user's request and state it in the report:

- **Generic requests** ("audit my pending updates", "is it safe to
  upgrade?", "audit before I run paru") cover **both** corpora — run both
  `aur-diff.sh` and `repo-diff.sh` in Step 1 and audit both.
- **Explicitly scoped requests** cover exactly what was asked: "audit my
  pending **AUR** updates" audits only `aur.diff`; "audit the **repo**
  updates" audits only `repo.diff`. Do not silently widen the scope — but
  always record the limitation in the report header (e.g. `Scope: AUR only
  — repository updates were NOT audited`) and offer to extend the audit
  to the other side.

Never present a one-sided audit as full coverage. The AUR corpus includes
the new AUR packages that the audited updates would install; they are part
of the AUR audit, not an optional extra. **Every AUR audit also includes an
orphan analysis** — even when no updates are pending — because removing an
unnecessary orphan chain can eliminate an update (and its attack surface)
entirely. This is mandatory, not an optional extra.

## Inputs and assumptions

- An Arch(-based) machine with `pacman` (provides `vercmp`), `pacman-conf`,
  `curl`, `git`, `diff`, `bsdtar` available. `pacman-contrib`'s `pactree`
  is optional but useful for inspecting orphan dependency chains.
- `aur-diff.sh` produces the AUR corpus `./aur.diff`; `repo-diff.sh`
  produces the repository corpus `./repo.diff` (both in this repository).
  The AUR corpus includes, by default, new AUR packages that the audited
  updates would install (build or runtime dependencies). If a script is not
  available, use the fallback in Step 1 — the audit itself is unchanged.
- Deliver the report as markdown (in chat, or to a file such as
  `aur-audit-report.md` if the user asks for a file).

## Step 1 — Produce fresh corpora

Always generate the corpora yourself; never audit an `aur.diff` or
`repo.diff` whose header (`# generated <timestamp> UTC`) you cannot
attribute to a fresh run.

```sh
./aur-diff.sh          # -> aur.diff  (AUR updates)
./repo-diff.sh         # -> repo.diff (repository updates)
```

For both scripts:

- Exit `0` — nothing to audit from that side: no pending updates at all, or
  every pending update is held back via `IgnorePkg` (the header lists
  them). Report the held-back list as intentionally not updated.
- Exit `3` — auditable updates are pending (for `aur-diff.sh`, this includes
  the new AUR packages' sections): the corpus was just (over)written; audit
  it.
- Exit `1` — the tool failed, or new-package discovery was incomplete; the
  corpus then contains an `# ERROR`/`# WARNING` note. Do not audit stale or
  partial data — rerun or investigate first.
- `repo.diff`'s header records the sync mode: `fakeroot`
  (signature-verified pacman -Sy under fakeroot — the checkupdates
  technique), `download` (sync dbs fetched straight from the mirrors,
  audit-only), or `existing` (reused system dbs, staleness noted).

Held-back updates: packages in an `IgnorePkg` list (pacman.conf / paru.conf
/ yay config) are intentionally not updated — their "pending" status never
resolves, so neither script audits them by default. Run with
`--include-ignored` only when the user explicitly asks to audit held-back
updates too; such sections are marked `[held back: IgnorePkg]`.

New AUR packages: `aur-diff.sh` resolves the audited updates' build and
runtime dependency closure (`depends`, `makedepends`, `checkdepends`) and
adds every **not-installed AUR package** to the corpus by default. They are
not version diffs — the section contains the complete current recipe.
Repository (non-AUR) build dependencies are outside `aur.diff`; mention
them only as context (`repo.diff` covers repository updates, not new repo
installs). Use `--no-new` only if the user explicitly wants update diffs
alone. Treat a `# WARNING: new-package discovery was incomplete` header as
an incomplete corpus, and review the `# Unresolved dependency names` block:
a virtual dependency may hide a package the resolver could not classify.

Fallback without `aur-diff.sh` (reproduce its core):
1. Pending list: `pacman -Qm`; query the AUR in chunks of ~50 with
   `curl -G 'https://aur.archlinux.org/rpc/v5/info' --data-urlencode 'arg[]=<name>'`;
   a package is pending when `vercmp <installed> <remote>` is negative.
2. Per pending base: `git clone https://aur.archlinux.org/<PackageBase>.git`,
   find the newest commit whose `epoch:pkgver-pkgrel` (from its `.SRCINFO`)
   equals the installed version, then `git diff <commit>..HEAD --stat` and
   `git diff <commit>..HEAD -- PKGBUILD .SRCINFO`.
3. New AUR packages: read `depends`, `makedepends` and `checkdepends` from
   each audited `.SRCINFO` (including base-level fields and the
   architecture-specific `*_<arch>` variants). For each dependency that is
   not satisfied by an installed package and is not an exact package in a
   configured repository, query the AUR by exact name and recurse into the
   new package's `.SRCINFO`. Add each not-installed AUR package once,
   record which dependency pulled it in, and stop on cycles. Emit its full
   current `PKGBUILD`/`.SRCINFO` plus a file listing. Record unresolved
   names (virtual provides, `.so` deps) rather than guessing a provider.

Fallback without `repo-diff.sh`: build a temporary dbpath with the local
db symlinked in (`ln -s /var/lib/pacman/local <tmp>/local`), fetch sync
dbs (`fakeroot pacman -Sy --disable-sandbox-filesystem --dbpath <tmp>` or
download `<repo>.db` from the mirrors listed by `pacman-conf --repo <r> Server`),
then `pacman -Qu --dbpath <tmp>`; compare `pacman -Qi` vs `pacman -Si`
metadata; upstream PKGBUILDs live at
`gitlab.archlinux.org/archlinux/packaging/packages/<pkgbase>` (tags
`<pkgver>-<pkgrel>`, sometimes epoch-prefixed; verify via `.SRCINFO`).

## Step 2 — Read the corpora

`aur.diff` layout:

- Header: counts (`N checked, M found in the AUR, K local-only`), the
  pending/actionable/held-back split, the number of new AUR packages pulled
  in by the audited updates, the `pacman -Qtdq` orphan count, any audited
  updates only needed by orphans, `# Overview` — one `name  old -> new` line
  per audited update — plus a `# New AUR packages (not installed; required
  by the updates above)` list when any were found, and, when updates are
  held back via `IgnorePkg`, a `# held back via IgnorePkg — … NOT audited`
  list (carry it into the report verbatim; those updates are intentionally
  not applied, no verdict needed).
- One section per pending AUR base:
  - `# <base> — AUR base with N pending package(s):` — split packages are
    grouped; audit once, one verdict covers all listed packages.
  - `# Changes from the installed version (<ver> at <sha1>) to the pending
    version (<ver> at <sha2>)` — the short hashes anchor the git history.
  - `# upstream commits:` — the commit log since the installed version.
  - `# all files changed`: a `--stat` of every changed file.
  - `# build-file diff`: full unified diffs of PKGBUILD and .SRCINFO.
  - or `# NOTE: none of the installed version(s) …` followed by the
    complete current PKGBUILD — the installed version is not in the AUR
    history (typical for `-git` packages); audit the whole file, not a diff.
- Then a `# NEW AUR PACKAGES — required by the audited updates (not
  installed)` block with one section per new AUR base:
  - `# <base> — NEW AUR base with N package(s), not installed:` (or the
    single-package form) plus the dependency reason (which update/package
    pulled it in).
  - `# all files in the package repo (all are new):` — every file in the
    AUR repo, not just the build files.
  - `# recent commits (new package; no installed baseline):` — the last ten
    commits, for maintainer/author context.
  - `# <file>.install (full):` — any install script is embedded because it
    runs as root at install time.
  - `# Full PKGBUILD …` and `# Full .SRCINFO …` — complete files as
    `/dev/null` diffs; there is no installed baseline.
  - `# NOTE: files other than PKGBUILD/.SRCINFO/.install are not
    embedded` — every listed file must be fetched and audited (Step 3).
- Then a `# UNNECESSARY ORPHANS` block: the `pacman -Qtdq` list with
  versions, plus an `# Audit-relevant orphan chain(s)` subsection naming
  the root orphan(s), the audited package(s) they keep installed, and a
  suggested `pacman -Rns` command. This block is always present, even when
  the list is empty.

Local-only packages (header, e.g. locally built or removed from the AUR)
are not update audits — but list them in the report: a vanished AUR
package may have been renamed, abandoned, or removed for cause.

`repo.diff` layout:

- Header: sync mode + freshness note, repositories, pending/actionable/
  held-back split, total download size, `# Overview`, and the same
  held-back semantics as `aur.diff`.
- One section per pending package:
  - `# <name> : <old> -> <new> [<repo>]` (+ `[held back: IgnorePkg]`).
  - `# metadata changes (installed vs pending sync db):` — only changed
    fields (Depends On, Optional Deps, Provides, Conflicts With, Replaces,
    Groups, Packager, Architecture, Installed Size); "all unchanged" is
    stated with the compared-fields list.
  - `# pending package: download <size>, sha256 <sum>` — from the sync db.
  - `# upstream PKGBUILD (archlinux/packaging/packages/<base>):` — the
    upstream `install=` values (old → new), optional
    `# (repo rebuilds normalized to the upstream tags: …)`, and a unified
    diff of the upstream PKGBUILD between the two versions; split packages
    share one PKGBUILD diff per pkgbase (later sections reference it).
  - or `# NOTE: no upstream PKGBUILD for …` — repo-specific package (e.g.
    CachyOS-only) or no matching tag; audit the metadata and say so.

## Step 3 — Audit every section (no sampling)

Every update package and every **new AUR package** in the corpus must
appear in the report. For each section, apply `references/red-flags.md`
(open it now) part by part:

1. **Version sanity** — is the new version a real upstream release? An
   epoch addition masking a downgrade? A pkgrel-only bump on a `-bin`
   package with changed binary checksums?
2. **Sources** — every `-`/`+` `source =` line: same domain? URL version
   matches the new pkgver? Plain http, bare IPs, shorteners, lookalike
   domains, tag→branch switches, newly added files?
3. **Checksums** — changes confined to the changed sources? Any `SKIP` on
   non-VCS sources, empties, algorithm removals?
4. **Depends/options** — new `sudo`/fetchers/network tools, dropped crypto
   libraries, newly disabled checks. For repo sections also apply §8 of
   the reference (metadata red flags: new `install=` scripts, packager
   changes, repository moves).
5. **PKGBUILD logic** — read the full hunks of prepare()/build()/check()/
   package(): code execution, exfiltration, obfuscation, setuid, writes
   outside `$pkgdir`. Repo PKGBUILD diffs follow the same rules — they are
   the upstream recipes of the packages being updated.
6. **Stat-only files** (aur update sections) — anything changed/added
   besides PKGBUILD/.SRCINFO (`.install`, `.sh`, `.patch`, units) is not
   diffed in the corpus. Fetch the current copy from
   `https://aur.archlinux.org/cgit/aur.git/plain/<file>?h=<base>` and, for
   changes, clone the base repo and `git diff <sha1>..HEAD -- <file>`
   (`sha1` from the section header).
7. **New AUR packages** — there is no baseline, so audit the whole recipe
   as new code: full PKGBUILD logic (all functions), every source and
   checksum, every dependency, and **every file listed in the repo**
   (patches, `.install`, service/unit files, hooks, configs). The corpus
   embeds PKGBUILD, .SRCINFO and `.install`; fetch the rest from
   `https://aur.archlinux.org/cgit/aur.git/plain/<file>?h=<base>`. A new
   package that is only a build dependency still executes at build time —
   apply the same scrutiny as a runtime package.

Fast triage before deep reading (does not replace reading the hunks):

```sh
grep -nE 'curl|wget|http://|/dev/(tcp|udp)|base64|eval|chmod|sudo|\.install|SKIP' aur.diff repo.diff
```

Record every finding with evidence: `<file>:<line>` plus the offending
`-`/`+` lines quoted.

## Step 3b — Orphan analysis (always)

Every AUR audit must include this step, even when no AUR updates are
pending. An unnecessary orphan chain is both cleanup and attack-surface
reduction: removing it can eliminate a pending update, a new-package chain,
or a known-vulnerable dependency.

1. **List pacman orphans.** Run `pacman -Qtdq` — packages installed as
   dependencies that no installed package requires. These are the only
   packages that qualify as "unnecessary orphans" automatically; an
   explicitly installed package with no dependents is *not* a pacman orphan
   and must not be recommended for removal without the user's intent.
2. **Find root orphans and exclusive chains.** For each orphan, inspect
   `pacman -Qi <pkg>` (`Required By`, `Optional For`), `pactree -r <pkg>`
   (who needs it above) and `pactree -d <pkg>` (what it drags in). A root
   orphan is an orphan with no installed package requiring it; its
   dependency chain may contain packages that are only kept alive by that
   orphan (e.g. `lib32-libcaca` was the sole dependent of
   `lib32-imlib2`).
3. **Cross-reference with the audit.** For every audited update and every
   new AUR package, check whether it is only needed by orphan(s), directly
   or transitively (`pactree -r`, or walk `Required By`). If so, recommend
   removing the root orphan(s) instead of updating — and state exactly what
   that eliminates (e.g. "removes the `lib32-imlib2` update and its
   21-package AUR chain, including the `lib32-tesseract` REVIEW").
4. **Report every orphan.** Include a table of the audit-relevant orphans
   with their version, why they are orphaned, the exclusive chain, and a
   removal command. Also report the total `pacman -Qtdq` count; list all
   orphans when the set is small, or group the non-audit ones when it is
   large. If there are none, say "No unnecessary orphans found."
5. **Give safe removal commands.** The normal form is
   `sudo pacman -Rns <root-orphan> [...]`. Pacman shows the full transaction
   and removes only packages no longer required by anything else. Never
   execute the command during the audit. Warn that some orphans may be used
   by locally built software, optional features, or manual installations;
   review the transaction before confirming. Do not recommend
   `pacman -Rns $(pacman -Qtdq)` blindly.

## Step 4 — Verify externally (anything not obviously SAFE)

- AUR metadata (orphaned? maintainer? votes? how recent?):
  `curl -G 'https://aur.archlinux.org/rpc/v5/info' --data-urlencode 'arg[]=<name>'`
  — `Maintainer: null` means orphaned; recent adoption plus source changes
  raises scrutiny.
- AUR comments (fastest early warning): fetch
  `https://aur.archlinux.org/packages/<name>`.
- Confirm the pending version exists upstream (follow `url` / the source
  domain) — a version upstream never released is fabricated.
- Commit authors: in a clone,
  `git log --format='%h %an %ae %s' <sha1>..HEAD` — bump commits by an
  author different from the package's history deserve scrutiny.
- For **new AUR packages**, the same checks apply without a baseline:
  maintainer/orphan status, votes, AUR comments, the full commit history
  (`git log --format='%h %an %ae %s'`), upstream release existence, and
  whether the package was recently adopted or re-created. A brand-new
  account plus a dependency-only package with heavy shell logic is a
  context red flag (§7), not automatically malicious.
- For repo packages, the packaging repo's PKGBUILD history and the Arch
  news feed (`https://archlinux.org/news/`) are the equivalents; a repo
  update's trust baseline is the signed sync db — cite concrete evidence
  before challenging it.
- Web-search the package name and maintainer with "malware" or
  "compromised" when anything is off.

## Step 5 — Verdicts and report

Exactly one verdict per section (derivation rules at the end of the
reference):

- **SAFE** — only expected changes: pkgver/pkgrel bump, source URLs whose
  versions match, checksum updates for those same sources, trivia. For repo
  sections, rebuild-only updates (empty upstream PKGBUILD diff, pkgrel
  renumbered by the distro) are normally SAFE.
- **REVIEW** — plausible but needs human judgment: new `.install` hooks,
  plain-http sources, epoch masking, tag→branch source moves, orphan
  adoption plus source changes, unverifiable versions, repo metadata
  anomalies from §8 (new install script, packager change).
- **BLOCK** — credible malicious indicators: unknown or typosquat source
  domains, exec/exfiltration/obfuscation in build logic, setuid additions,
  `SKIP` checksums on binaries, same-pkgver repackaged `-bin` binaries.
  BLOCK means "do not update until a human verifies" — present evidence,
  not accusations.

For a **new AUR package**, `SAFE` requires the complete recipe and every
repo file to be clean and explainable; a new package that will execute at
build time but whose logic/files could not be fully verified is at least
`REVIEW`. New packages do not get a free pass because they are "only"
dependencies.

Report shape:

```markdown
# Pending Updates Security Audit
<date> · <host> · scope: both corpora | AUR only | repository only ·
corpora: aur.diff + repo.diff generated <ts> ·
N pending AUR packages in M bases · K new AUR packages in J bases ·
L pending repo packages · P pacman orphans

## Summary
| Package | Source | Installed → Pending | Verdict | Key finding |

## New AUR packages (required by the audited updates)
| Package | AUR base | Version | Required by | Verdict | Key finding |

## Unnecessary orphans
| Package | Version | Why orphaned / what it keeps installed | Recommended command |
|---|---|---|---|
| <name> | <ver> | orphan root; only dependent of <audited pkg> — removing it eliminates that update and its N-package chain | `sudo pacman -Rns <root-orphan>` |

- State the total `pacman -Qtdq` count and list/group the remaining
  non-audit orphans. If none: "No unnecessary orphans found."
- Review-only: never execute the removal.

## Findings
### <name> (<base> or <repo>) — update | NEW package
- [SEVERITY] finding — evidence: <file>:NNN, `…`
- Checks: version ✓  sources ✓  checksums ✓  depends ✓  logic ✓  upstream ✓  metadata ✓
- Verdict: SAFE | REVIEW | BLOCK — recommended action

## Held-back (ignored) updates
## Local-only packages (AUR)
## Recommendation
```

## Validation before delivering

- Every update in both `# Overview`s and every package in the
  `# New AUR packages` overview appears in the report; counts match the
  headers, and held-back (IgnorePkg) updates are listed as held-back, not
  silently dropped.
- Every verdict cites findings; every finding cites evidence.
- Changed stat-only files were fetched and audited; for new packages every
  repo file was fetched and audited.
- If the corpus was generated with `--no-new`, the report states that new
  AUR packages were **not** audited and recommends rerunning without it.
- If the header reports unresolved dependency names or incomplete
  discovery, the report states that the new-package set may be incomplete.
- **Orphan analysis is present and current**: `pacman -Qtdq` was run, the
  report states the total orphan count, audit-relevant orphan chains are
  identified, and every removal recommendation names the root orphan(s)
  and includes a review-only `pacman -Rns` command. If the set is empty,
  the report says so explicitly.
- Nothing was built, executed, removed, or installed; the upgrade and
  removal decisions are the user's.

## Safety notes

- Read-only. Never run makepkg or any snippet from a PKGBUILD, and never
  remove packages (`pacman -Rns` is only a recommendation for the user).
- Do not audit stale corpora — regenerate `aur.diff` / `repo.diff` if in
  doubt.
- A suspicious pattern is evidence for a verdict, not proof of malice;
  maintainers do odd-but-legitimate things. Quote the diff and let the
  human decide.
- Repo packages have a higher trust baseline (built and signed by repo
  packagers) — do not dilute BLOCK verdicts by applying AUR-level paranoia
  to routine repo rebuilds.