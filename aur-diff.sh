#!/usr/bin/env bash
#
# aur-diff.sh — check for pending AUR updates; save their diffs to a file
#
# Checks whether any installed foreign (AUR) packages have updates pending,
# and writes a unified diff of the build files (PKGBUILD / .SRCINFO) that each
# pending update would introduce into ./aur.diff. The output file is always
# overwritten, so it always reflects the most recent check.
#
# Usage:
#   ./aur-diff.sh [OPTIONS]
#
#   -o, --output FILE      write the diffs to FILE (default: ./aur.diff)
#       --include-ignored  also audit updates held back via IgnorePkg
#       --no-new           do not audit new AUR packages pulled in as deps
#   -h, --help             show this help and exit
#
# Exit status:
#   0   done — no actionable AUR updates are pending (none at all, or all
#       held back via IgnorePkg; the output file contains a note)
#   3   done — auditable AUR updates and/or new AUR packages are pending;
#       the corpus was written
#   1   error — output may be incomplete (including incomplete new-package
#       discovery); see stderr and notes in the file
#
# How it works:
#   1. `pacman -Qm` lists the installed foreign packages with their versions.
#   2. The current AUR versions are fetched with the official AUR RPC v5 API
#      (batched HTTPS queries).
#   3. A package counts as pending when `vercmp <installed> <remote>` < 0 —
#      the same notion of "pending" as `auracle outdated` / `yay -Qua`.
#   4. The pending packages are grouped by AUR base (split packages share one
#      build). For every base its AUR git repository is cloned into a
#      temporary directory, the commit matching the installed version is
#      located in the git history, and everything from that commit up to HEAD
#      is saved: the upstream commit log, a --stat overview of all changed
#      files, and a full unified diff of PKGBUILD and .SRCINFO.
#   5. New AUR packages that the audited updates would pull in are included
#      by default: depends/makedepends/checkdepends of the updated bases and
#      of every new AUR package are resolved transitively (installed and
#      repository packages are skipped).
#      Every not-installed AUR package found this way gets a full-recipe
#      section (file list, embedded .install files, complete PKGBUILD and
#      .SRCINFO) because there is no installed version to diff against.
#      --no-new disables this. Repository (non-AUR) build deps are not
#      audited here; see repo-diff.sh for the repository side.
#   6. If the installed version is not found in the history (typical for
#      -git packages whose pkgver comes from a pkgver() function, or when the
#      installed version is older than the last SCAN_LIMIT build commits), the
#      complete current PKGBUILD is written instead, with an explanatory note.
#   7. Updates held back via IgnorePkg (pacman.conf — preferably read with
#      pacman-conf —, paru.conf, or yay's config.json; glob patterns are
#      supported) would be "pending" forever. They are summarized in the
#      output header but not audited; if they are the only pending updates,
#      exit 0 is returned. Use --include-ignored to audit them anyway (their
#      sections are marked as held back).
#   8. Orphan analysis is always written: pacman -Qtdq packages are listed,
#      and audited updates/new packages that are only kept installed by
#      orphan(s) are flagged with the root orphan(s) and a review-only
#      `sudo pacman -Rns <root-orphan>` suggestion. Never removes anything.
#
# Requirements: bash, pacman (provides vercmp), curl, diff, plus jq or
#   python3 for JSON parsing (an awk fallback exists). git is required for
#   real diffs; without it only full PKGBUILDs can be saved. pacman-conf is
#   used when available to resolve IgnorePkg including Include= files.
#   The AUR is only read — nothing is installed, built or modified.
#
# The JSON parser can be forced with AUR_DIFF_PARSER=auto|jq|python3|awk;
# AUR_DIFF_IGNORE_CONF overrides the ignore-list config files (a
# colon-separated list).

set -euo pipefail

readonly PROGNAME=$(basename "$0")
readonly AUR_RPC_URL='https://aur.archlinux.org/rpc/v5/info'
readonly AUR_GIT_URL='https://aur.archlinux.org'
readonly RPC_CHUNK_SIZE=50   # package names per RPC query
readonly SCAN_LIMIT=200      # commits inspected when locating the installed version

readonly CURL_OPTS=(--silent --show-error --fail --location
                    --connect-timeout 15 --retry 2)

OUT='aur.diff'
tmp=''
JSON_PARSER="${AUR_DIFF_PARSER:-auto}"
INCLUDE_IGNORED=0
INCLUDE_NEW=1
ARCH=''
DISCOVERY_FAILED=0
declare -A IGNORE_SEEN=()   # IgnorePkg entries: exact names or glob patterns

# New-package discovery (populated by discover_new_packages).
declare -a NEW_NAMES=() NEW_BASE_ORDER=()
declare -A NEW_SEEN=() NEW_BASE_SEEN=() NEW_BASE=() NEW_VER=() NEW_REASON=()
declare -A DEP_SPEC=() DEP_REASON=() UNRESOLVED=()
declare -A KNOWN_NAMES=() KNOWN_PROVIDES=()

# Orphan analysis (populated by load_orphans). ORPHAN_ONLY_CACHE stores
# "1" for a package whose reverse-dependency roots are all orphans and "0"
# otherwise, so repeated checks stay cheap.
declare -a ORPHAN_LIST=()
declare -A ORPHANS=() ORPHAN_ONLY_CACHE=() ORPHAN_VISITING=()
declare -A ORPHAN_ROOT_VISITING=()

# ----------------------------------------------------------------- helpers ---

usage() {
    cat <<EOF
aur-diff.sh — check for pending AUR updates; save their diffs to a file

Usage: $PROGNAME [OPTIONS]

  -o, --output FILE      write the diffs to FILE (default: ./aur.diff)
      --include-ignored  also audit updates held back via IgnorePkg
      --no-new           do not audit new AUR packages pulled in as deps
  -h, --help             show this help and exit

New AUR packages required by the pending updates (build or runtime
dependencies that are not installed) are included in the audit by default.
They have no installed version to diff against, so their complete current
PKGBUILD and .SRCINFO are written instead. Use --no-new to skip them.

Exit status:  0 no actionable pending AUR updates (none, or all ignored)
              3 auditable pending updates and/or new packages (written)
              1 error — output may be incomplete (see notes in the file)
EOF
}

have() { command -v "$1" >/dev/null 2>&1; }

usage_error() {
    printf '%s: %s\n' "$PROGNAME" "$*" >&2
    printf "Try '%s --help'\n" "$PROGNAME" >&2
    exit 2
}

die() {
    printf '%s: error: %s\n' "$PROGNAME" "$*" >&2
    # Never leave a stale diff behind: replace the output with an error note.
    { printf '# %s: ERROR: %s\n' "$(date -u '+%Y-%m-%d %H:%M UTC')" "$*"
      printf '# No diff data — this file was written because the check FAILED.\n'
    } >"$OUT" 2>/dev/null || true
    exit 1
}

check_deps() {
    local c missing=()
    for c in pacman vercmp curl diff; do
        have "$c" || missing+=("$c")
    done
    if ((${#missing[@]} > 0)); then
        die "missing required command(s): ${missing[*]}"
    fi
    if ! have git; then
        printf '%s: warning: git not found — only full PKGBUILDs can be saved, no real diffs\n' \
            "$PROGNAME" >&2
    fi
}

choose_parser() {
    case $JSON_PARSER in
        jq)      have jq      || die 'AUR_DIFF_PARSER=jq, but jq is not installed' ;;
        python3) have python3 || die 'AUR_DIFF_PARSER=python3, but python3 is not installed' ;;
        awk)     : ;;
        auto)
            if have jq; then JSON_PARSER=jq
            elif have python3; then JSON_PARSER=python3
            else JSON_PARSER=awk
            fi ;;
        *) die 'AUR_DIFF_PARSER must be one of: auto, jq, python3, awk' ;;
    esac
}

# ------------------------------------------------------------ ignore lists ---
# Updates for packages in an IgnorePkg list are intentionally not applied
# (paru prints "ignoring package upgrade" for them), so their "pending"
# status never resolves — they would be re-audited on every run. aur-diff.sh
# therefore does not audit them by default and only summarizes them in the
# output header. Sources: pacman-conf(1) (preferred: it resolves Include=
# directives), the ini-style pacman.conf/paru.conf files themselves, and
# yay's config.json. Glob patterns are supported.

add_ignore_patterns() { # words as arguments: exact names or glob patterns
    local p
    for p in "$@"; do
        [[ -n $p ]] || continue
        IGNORE_SEEN[$p]=1
    done
}

read_ini_ignores() { # $1 = ini-style config file, $2 = include depth
    local file=$1 depth=${2:-0} line key rest inc f
    local -a pats=()
    if [[ ! -r $file ]] || ((depth > 4)); then
        return 0
    fi
    while IFS= read -r line || [[ -n $line ]]; do
        line=${line%%#*}
        [[ $line == *=* ]] || continue
        key=${line%%=*}
        key=${key#"${key%%[![:space:]]*}"}   # trim whitespace around the key
        key=${key%"${key##*[![:space:]]}"}
        rest=${line#*=}
        case ${key,,} in
            ignorepkg)
                pats=()
                read -r -a pats <<<"$rest" || true   # no globbing here
                add_ignore_patterns "${pats[@]}"
                ;;
            include)
                for inc in $rest; do                 # globbing intended here
                    for f in $inc; do
                        [[ -f $f ]] || continue
                        read_ini_ignores "$f" $((depth + 1))
                    done
                done
                ;;
        esac
    done <"$file"
}

read_yay_ignores() { # $1 = yay config.json
    local file=$1 out line
    local -a pats=()
    if [[ ! -r $file ]]; then
        return 0
    fi
    if have jq; then
        out=$(jq -r '.ignorepkg[]?' "$file" 2>/dev/null) || out=''
    elif have python3; then
        out=$(python3 -c '
import json, sys
cfg = json.load(open(sys.argv[1]))
for p in cfg.get("ignorepkg") or []:
    print(p)
' "$file" 2>/dev/null) || out=''
    else
        return 0
    fi
    while IFS= read -r line; do
        pats=()
        read -r -a pats <<<"$line" || true
        add_ignore_patterns "${pats[@]}"
    done <<<"$out"
}

load_ignore_lists() {
    local -a confs=()
    local c out line
    local -a pats=()
    if [[ -n ${AUR_DIFF_IGNORE_CONF:-} ]]; then
        IFS=: read -r -a confs <<<"$AUR_DIFF_IGNORE_CONF"
    else
        confs=('/etc/pacman.conf' '/etc/paru.conf'
               "${XDG_CONFIG_HOME:-$HOME/.config}/paru/paru.conf"
               "$HOME/.config/yay/config.json")
    fi
    for c in "${confs[@]}"; do
        [[ -n $c ]] || continue
        if [[ $c == *.json ]]; then
            read_yay_ignores "$c"
        elif [[ $c == '/etc/pacman.conf' ]] && have pacman-conf; then
            # pacman-conf resolves Include= directives and format quirks
            out=$(pacman-conf IgnorePkg 2>/dev/null) || out=''
            while IFS= read -r line; do
                pats=()
                read -r -a pats <<<"$line" || true
                add_ignore_patterns "${pats[@]}"
            done <<<"$out"
        else
            read_ini_ignores "$c" 0
        fi
    done
}

is_ignored() { # $1 = package name; rc 0 when held back via IgnorePkg
    local name=$1 p
    for p in "${!IGNORE_SEEN[@]}"; do
        if [[ $name == $p ]]; then
            return 0
        fi
    done
    return 1
}

# ------------------------------------------------------ orphan analysis -----

# pacman -Qtdq: installed as a dependency and required by no installed package.
load_orphans() {
    local p
    ORPHAN_LIST=()
    ORPHANS=()
    ORPHAN_ONLY_CACHE=()
    ORPHAN_VISITING=()
    mapfile -t ORPHAN_LIST < <(pacman -Qtdq 2>/dev/null || true)
    for p in "${ORPHAN_LIST[@]}"; do
        ORPHANS[$p]=1
    done
}

is_orphan() {
    [[ -n ${ORPHANS[$1]:-} ]]
}

# rc 0 when $1 is only needed by orphaned packages. Walks "Required By"
# upwards; a package with no dependents counts only if pacman -Qtdq lists it
# (i.e. it was installed as a dependency and is genuinely orphaned). A cycle
# is treated conservatively as "needed by something else".
orphan_only() {
    local pkg=$1 depth=${2:-0}
    local line dep
    local -a deps=()

    ((depth <= 25)) || return 1
    if [[ -n ${ORPHAN_ONLY_CACHE[$pkg]:-} ]]; then
        [[ ${ORPHAN_ONLY_CACHE[$pkg]} == 1 ]]
        return
    fi
    if [[ -n ${ORPHAN_VISITING[$pkg]:-} ]]; then
        return 1
    fi
    ORPHAN_VISITING[$pkg]=1

    if is_orphan "$pkg"; then
        ORPHAN_ONLY_CACHE[$pkg]=1
        unset "ORPHAN_VISITING[$pkg]"
        return 0
    fi

    line=$(pacman -Qi "$pkg" 2>/dev/null |
        awk -F': ' '/^Required By/{print $2; exit}') || line=''
    if [[ -z $line || $line == 'None' ]]; then
        ORPHAN_ONLY_CACHE[$pkg]=0
        unset "ORPHAN_VISITING[$pkg]"
        return 1
    fi

    read -r -a deps <<<"$line"
    for dep in "${deps[@]}"; do
        if ! orphan_only "$dep" $((depth + 1)); then
            ORPHAN_ONLY_CACHE[$pkg]=0
            unset "ORPHAN_VISITING[$pkg]"
            return 1
        fi
    done
    ORPHAN_ONLY_CACHE[$pkg]=1
    unset "ORPHAN_VISITING[$pkg]"
    return 0
}

pkg_version() {
    pacman -Q "$1" 2>/dev/null | awk '{print $2; exit}'
}

# Walk the reverse-dependency chain and print the pacman-orphan root(s) that
# make $1 unnecessary. Removing a root with `pacman -Rns` also removes the
# now-unneeded dependency chain (including $1) if nothing else needs it.
_orphan_roots() {
    local pkg=$1 depth=${2:-0}
    local line dep
    local -a deps=()

    ((depth <= 25)) || return 0
    if [[ -n ${ORPHAN_ROOT_VISITING[$pkg]:-} ]]; then
        return 0
    fi
    ORPHAN_ROOT_VISITING[$pkg]=1

    if is_orphan "$pkg"; then
        printf '%s\n' "$pkg"
        unset "ORPHAN_ROOT_VISITING[$pkg]"
        return 0
    fi

    line=$(pacman -Qi "$pkg" 2>/dev/null |
        awk -F': ' '/^Required By/{print $2; exit}') || line=''
    if [[ -n $line && $line != 'None' ]]; then
        read -r -a deps <<<"$line"
        for dep in "${deps[@]}"; do
            _orphan_roots "$dep" $((depth + 1))
        done
    fi
    unset "ORPHAN_ROOT_VISITING[$pkg]"
    return 0
}

list_orphan_roots() {
    ORPHAN_ROOT_VISITING=()
    _orphan_roots "$1" 0 | sort -u
}

# ------------------------------------------------------- AUR RPC (version db) --

# Parse an AUR RPC v5 info response from stdin;
# prints "name<TAB>version<TAB>pkgbase" for every result.
parse_rpc() {
    case $JSON_PARSER in
        jq)
            jq -r '(.results // [])[] | [.Name, .Version, (.PackageBase // .Name)] | @tsv' ;;
        python3)
            python3 -c '
import json, sys
for r in json.load(sys.stdin).get("results", []):
    print("\t".join((r["Name"], r["Version"], r.get("PackageBase") or r["Name"])))
' ;;
        awk)
            # Last-resort fallback: a tiny token scanner. Relies on the RPC
            # serializer emitting Name ... PackageBase ... Version per result
            # (it serializes fields alphabetically).
            awk '{
                s = $0
                while (match(s, /"(Name|PackageBase|Version)"[ \t]*:[ \t]*"[^"]*"/)) {
                    tok = substr(s, RSTART, RLENGTH)
                    s  = substr(s, RSTART + RLENGTH)
                    key = tok; sub(/^"/, "", key); sub(/"[ \t]*:.*/, "", key)
                    val = tok; sub(/^[^:]*:[ \t]*"/, "", val); sub(/"$/, "", val)
                    if (key == "Name")             { name = val; pbase = "" }
                    else if (key == "PackageBase") pbase = val
                    else if (key == "Version") {
                        if (name != "")
                            printf "%s\t%s\t%s\n", name, val, (pbase != "" ? pbase : name)
                        name = ""
                    }
                }
            }' ;;
    esac
}

rpc_query_batch() {
    local -a args=()
    local name resp
    for name in "$@"; do
        args+=(--data-urlencode "arg[]=$name")
    done
    resp=$(curl "${CURL_OPTS[@]}" -G "$AUR_RPC_URL" "${args[@]}") ||
        die "AUR RPC query failed for '${1}' (+$(($# - 1)) more) — network problem?"
    [[ $resp == *'"results"'* ]] ||
        die "unexpected AUR RPC response for '${1}' (got ${#resp} bytes, is it JSON?)"
    parse_rpc <<<"$resp"
}

# Query the AUR for the given package names (in chunks);
# prints "name<TAB>version<TAB>pkgbase" lines.
rpc_query() {
    local -a batch=()
    local name
    for name in "$@"; do
        batch+=("$name")
        if ((${#batch[@]} >= RPC_CHUNK_SIZE)); then
            rpc_query_batch "${batch[@]}"
            batch=()
        fi
    done
    if ((${#batch[@]} > 0)); then
        rpc_query_batch "${batch[@]}"
    fi
}

# Non-fatal variant for dependency discovery: a failed dependency lookup must
# not discard an otherwise valid update corpus. Prints the same TSV lines.
rpc_query_batch_soft() {
    local -a args=()
    local name resp
    for name in "$@"; do
        args+=(--data-urlencode "arg[]=$name")
    done
    resp=$(curl "${CURL_OPTS[@]}" -G "$AUR_RPC_URL" "${args[@]}") || return 1
    [[ $resp == *'"results"'* ]] || return 1
    parse_rpc <<<"$resp"
}

rpc_query_soft() {
    local -a batch=()
    local name
    for name in "$@"; do
        batch+=("$name")
        if ((${#batch[@]} >= RPC_CHUNK_SIZE)); then
            rpc_query_batch_soft "${batch[@]}" || return 1
            batch=()
        fi
    done
    if ((${#batch[@]} > 0)); then
        rpc_query_batch_soft "${batch[@]}" || return 1
    fi
}

# ----------------------------------------------- new-package discovery ------

# Clone a base once into $tmp/repos; reused by the diff and new-package
# sections. Returns non-zero (without dying) on clone failure.
ensure_repo() {
    local pbase=$1
    local repo="$tmp/repos/$pbase"
    [[ -d $repo ]] && return 0
    mkdir -p "$tmp/repos" 2>/dev/null || true
    if GIT_TERMINAL_PROMPT=0 git clone -q --single-branch --no-checkout \
            "$AUR_GIT_URL/$pbase.git" "$repo" 2>/dev/null; then
        return 0
    fi
    rm -rf "$repo" 2>/dev/null || true
    return 1
}

# Dependency/provides name without version constraints or description.
dep_name() {
    local d=$1
    d=${d%%:*}
    d=${d%%[<>=]*}
    printf '%s' "$d"
}

# Print values of a .SRCINFO key for the base (pkg="") or one package.
# $1 = .SRCINFO text, $2 = key (depends, makedepends, checkdepends,
# provides, ...), $3 = architecture, $4 = package name (optional).
srcinfo_values() {
    local src=$1 key=$2 arch=$3 pkg=${4:-}
    awk -v want_key="$key" -v arch="$arch" -v want_pkg="$pkg" '
        /^pkgbase[[:space:]]*=/ { sect = ""; next }
        /^pkgname[[:space:]]*=/ {
            sect = $0
            sub(/^pkgname[[:space:]]*=[[:space:]]*/, "", sect)
            sub(/[[:space:]]+$/, "", sect)
            next
        }
        /^[[:space:]]*[A-Za-z0-9_]+[[:space:]]*=/ {
            line = $0
            sub(/^[[:space:]]*/, "", line)
            eq = index(line, "=")
            if (!eq) next
            k = substr(line, 1, eq - 1)
            gsub(/[[:space:]]/, "", k)
            v = substr(line, eq + 1)
            sub(/^[[:space:]]*/, "", v)
            sub(/[[:space:]]+$/, "", v)
            if (want_pkg == "" ? sect != "" : sect != want_pkg) next
            if (k == want_key || k == want_key "_" arch) print v
        }' <<<"$src"
}

# Find AUR packages that the audited updates would newly install (makedepends
# and checkdepends of the updated bases, plus depends/makedepends/checkdepends
# of every new AUR package, resolved transitively). Installed packages and
# repository packages are skipped; unmatched names are reported as unresolved.
discover_new_packages() {
    local -a wave=() probe=() missing=() query_names=()
    local -A probe_spec=() missing_seen=() found=()
    local b n iv rv ig src kind dep name spec pb ver rpc_out pkg
    local -a next_wave=()
    local max_packages=500

    # Seed from every audited base.
    for b in "${bases[@]}"; do
        if ! ensure_repo "$b"; then
            DISCOVERY_FAILED=1
            continue
        fi
        src=$(git -C "$tmp/repos/$b" show 'HEAD:.SRCINFO' 2>/dev/null) || src=''
        if [[ -z $src ]]; then
            DISCOVERY_FAILED=1
            continue
        fi
        for kind in depends makedepends checkdepends; do
            while IFS= read -r dep; do
                [[ -n $dep ]] || continue
                name=$(dep_name "$dep")
                [[ -n $name ]] || continue
                [[ -n ${DEP_SPEC[$name]:-} ]] || DEP_SPEC[$name]=$dep
                [[ -n ${DEP_REASON[$name]:-} ]] || DEP_REASON[$name]="$kind of $b"
                wave+=("$name")
            done < <(srcinfo_values "$src" "$kind" "$ARCH" "")
        done
        while IFS= read -r dep; do
            [[ -n $dep ]] || continue
            name=$(dep_name "$dep")
            [[ -n $name ]] && KNOWN_PROVIDES[$name]=1
        done < <(srcinfo_values "$src" provides "$ARCH" "")
        while IFS=$'\t' read -r n iv rv ig; do
            [[ -n ${n:-} ]] || continue
            KNOWN_NAMES[$n]=1
            for kind in depends makedepends checkdepends; do
                while IFS= read -r dep; do
                    [[ -n $dep ]] || continue
                    name=$(dep_name "$dep")
                    [[ -n $name ]] || continue
                    [[ -n ${DEP_SPEC[$name]:-} ]] || DEP_SPEC[$name]=$dep
                    [[ -n ${DEP_REASON[$name]:-} ]] || DEP_REASON[$name]="$kind of $n"
                    wave+=("$name")
                done < <(srcinfo_values "$src" "$kind" "$ARCH" "$n")
            done
            while IFS= read -r dep; do
                [[ -n $dep ]] || continue
                name=$(dep_name "$dep")
                [[ -n $name ]] && KNOWN_PROVIDES[$name]=1
            done < <(srcinfo_values "$src" provides "$ARCH" "$n")
        done <<<"${base_groups[$b]}"
    done

    while ((${#wave[@]} > 0)); do
        if ((${#NEW_NAMES[@]} > max_packages)); then
            UNRESOLVED['(limit)']="new-package limit ($max_packages) exceeded"
            DISCOVERY_FAILED=1
            break
        fi

        # Deduplicate and drop packages already known to be installed,
        # pending, new, or provided by a new package.
        probe=()
        probe_spec=()
        for spec in "${wave[@]}"; do
            name=$(dep_name "$spec")
            [[ -n $name ]] || continue
            [[ -n ${NEW_SEEN[$name]:-} || -n ${KNOWN_NAMES[$name]:-} ]] && continue
            [[ -n ${KNOWN_PROVIDES[$name]:-} ]] && continue
            [[ -n ${probe_spec[$name]:-} ]] && continue
            probe_spec[$name]=1
            if [[ -n ${DEP_SPEC[$name]:-} ]]; then
                probe+=("${DEP_SPEC[$name]}")
            else
                probe+=("$name")
            fi
        done
        wave=()
        ((${#probe[@]} > 0)) || break

        # pacman -T prints the deps that are not satisfied by installed
        # packages; version constraints are preserved in the specs above.
        missing=()
        mapfile -t missing < <(pacman -T "${probe[@]}" 2>/dev/null || true)
        query_names=()
        missing_seen=()
        for spec in "${missing[@]}"; do
            name=$(dep_name "$spec")
            [[ -n $name ]] || continue
            [[ -n ${missing_seen[$name]:-} ]] && continue
            missing_seen[$name]=1
            # Repository packages are installed from signed repos, not AUR;
            # they are outside this corpus. Exact-name check only.
            if pacman -Si "$name" >/dev/null 2>&1; then
                continue
            fi
            query_names+=("$name")
        done
        ((${#query_names[@]} > 0)) || break

        if ! rpc_out=$(rpc_query_soft "${query_names[@]}"); then
            DISCOVERY_FAILED=1
            break
        fi
        found=()
        next_wave=()
        while IFS=$'\t' read -r n ver pb; do
            [[ -n ${n:-} ]] || continue
            found[$n]=1
            unset "UNRESOLVED[$n]" 2>/dev/null || true
            if [[ -n ${NEW_SEEN[$n]:-} ]]; then
                continue
            fi
            # A version-constrained dep can name an installed-but-older AUR
            # package; that is a pending update, not a new package.
            if pacman -Q "$n" >/dev/null 2>&1; then
                continue
            fi
            NEW_SEEN[$n]=1
            NEW_NAMES+=("$n")
            NEW_BASE[$n]=$pb
            NEW_VER[$n]=$ver
            NEW_REASON[$n]=${DEP_REASON[$n]:-}
            if [[ -z ${NEW_BASE_SEEN[$pb]:-} ]]; then
                NEW_BASE_SEEN[$pb]=1
                NEW_BASE_ORDER+=("$pb")
            fi

            if ! ensure_repo "$pb"; then
                DISCOVERY_FAILED=1
                continue
            fi
            src=$(git -C "$tmp/repos/$pb" show 'HEAD:.SRCINFO' 2>/dev/null) || src=''
            if [[ -z $src ]]; then
                DISCOVERY_FAILED=1
                continue
            fi
            for kind in depends makedepends checkdepends; do
                while IFS= read -r dep; do
                    [[ -n $dep ]] || continue
                    name=$(dep_name "$dep")
                    [[ -n $name ]] || continue
                    [[ -n ${DEP_SPEC[$name]:-} ]] || DEP_SPEC[$name]=$dep
                    [[ -n ${DEP_REASON[$name]:-} ]] || DEP_REASON[$name]="$kind of $n"
                    next_wave+=("$name")
                done < <(srcinfo_values "$src" "$kind" "$ARCH" "$n")
            done
            for kind in depends makedepends checkdepends; do
                while IFS= read -r dep; do
                    [[ -n $dep ]] || continue
                    name=$(dep_name "$dep")
                    [[ -n $name ]] || continue
                    [[ -n ${DEP_SPEC[$name]:-} ]] || DEP_SPEC[$name]=$dep
                    [[ -n ${DEP_REASON[$name]:-} ]] || DEP_REASON[$name]="$kind of $pb"
                    next_wave+=("$name")
                done < <(srcinfo_values "$src" "$kind" "$ARCH" "")
            done
            for pkg in "$n" ""; do
                while IFS= read -r dep; do
                    [[ -n $dep ]] || continue
                    name=$(dep_name "$dep")
                    if [[ -n $name ]]; then
                        KNOWN_PROVIDES[$name]=1
                        unset "UNRESOLVED[$name]" 2>/dev/null || true
                    fi
                done < <(srcinfo_values "$src" provides "$ARCH" "$pkg")
            done
        done <<<"$rpc_out"

        # Names that were queried but not returned by the AUR RPC are not
        # exact AUR packages (often virtual deps or repo providers).
        for name in "${query_names[@]}"; do
            [[ -n ${found[$name]:-} ]] && continue
            UNRESOLVED[$name]=${DEP_REASON[$name]:-}
        done
        wave=("${next_wave[@]}")
    done
}

# ------------------------------------------------- AUR git history digging ---

# First value of a "key = value" (SRCINFO) / "key=value" (PKGBUILD) assignment.
field_at() {
    local src=$1 key=$2 raw=''
    raw=$(awk -v k="$key" '
        $0 ~ "^[[:space:]]*" k "[[:space:]]*=" {
            sub("^[[:space:]]*" k "[[:space:]]*=[[:space:]]*", "")
            print
            exit
        }' <<<"$src")
    raw=${raw%%#*}           # strip a trailing comment
    raw=${raw%%[[:space:]]*} # cut at the first whitespace
    raw=${raw#\'}; raw=${raw%\'}
    raw=${raw#\"}; raw=${raw%\"}
    printf '%s' "$raw"
}

# Full version ("epoch:pkgver-pkgrel") of a package at a given commit, or ''.
version_at() {
    local repo=$1 commit=$2 src v r e
    src=$(git -C "$repo" show "$commit:.SRCINFO" 2>/dev/null) || src=''
    if [[ -z $src ]]; then
        src=$(git -C "$repo" show "$commit:PKGBUILD" 2>/dev/null) || src=''
        [[ -n $src ]] || return 0
    fi
    v=$(field_at "$src" pkgver)
    r=$(field_at "$src" pkgrel)
    e=$(field_at "$src" epoch)
    if [[ -z $v || -z $r ]]; then
        return 0
    fi
    if [[ $e == '0' ]]; then
        e=''
    fi
    if [[ -n $e ]]; then
        printf '%s:%s-%s' "$e" "$v" "$r"
    else
        printf '%s-%s' "$v" "$r"
    fi
    return 0
}

# Newest commit whose version equals the installed one; not found -> rc 1.
scan_baseline() {
    local repo=$1 installed=$2 commit i=0 v
    local -a commits=()
    mapfile -t commits < <(git -C "$repo" rev-list HEAD -- PKGBUILD .SRCINFO 2>/dev/null)
    for commit in "${commits[@]}"; do
        i=$((i + 1))
        if ((i > SCAN_LIMIT)); then
            return 1
        fi
        v=$(version_at "$repo" "$commit")
        if [[ $v == "$installed" ]]; then
            printf '%s\n' "$commit"
            return 0
        fi
    done
    return 1
}

# ------------------------------------------------------ diff section output --

# Full current PKGBUILD from an existing clone, as a /dev/null diff.
emit_full_pkgbuild_from_repo() {
    local repo=$1 rver=$2 f rc=0
    f="$tmp/PKGBUILD.current"
    if ! git -C "$repo" show 'HEAD:PKGBUILD' >"$f" 2>/dev/null; then
        printf '# ERROR: could not read the current PKGBUILD from the AUR repo\n'
        return 1
    fi
    printf '# Full current PKGBUILD (%s):\n\n' "$rver"
    diff -u --label /dev/null --label "PKGBUILD (pending $rver)" /dev/null "$f" || rc=$?
    if ((rc > 1)); then
        printf '# ERROR: diff of the full PKGBUILD failed\n'
        return 1
    fi
    return 0
}

# Full current PKGBUILD via cgit (used when git is unavailable).
emit_full_pkgbuild_via_cgit() {
    local pbase=$1 rver=$2 f rc=0
    f="$tmp/PKGBUILD.current"
    if ! curl "${CURL_OPTS[@]}" -o "$f" "$AUR_GIT_URL/cgit/aur.git/plain/PKGBUILD?h=$pbase"; then
        printf '# ERROR: could not download the current PKGBUILD for %s\n' "$pbase"
        return 1
    fi
    printf '# Full current PKGBUILD (%s):\n\n' "$rver"
    diff -u --label /dev/null --label "PKGBUILD (pending $rver)" /dev/null "$f" || rc=$?
    if ((rc > 1)); then
        printf '# ERROR: diff of the full PKGBUILD failed\n'
        return 1
    fi
    return 0
}

# One AUR base's review section, covering every pending split package of it.
# $1 = pkgbase, $2 = group lines: "name<TAB>installed<TAB>remote<TAB>held"
# where <held> is "held" for packages held back via IgnorePkg, else empty.
# rc != 0 on hard failure.
emit_base_section() {
    local pbase=$1 group=$2
    local repo="$tmp/repos/$pbase"
    local n iv rv ig n0 iv0 rv0 ig0 count baseline anchor='' sha1 sha2
    local held held0=''
    local -A tried=()
    local -a tryvers=()

    IFS=$'\t' read -r n0 iv0 rv0 ig0 <<<"$group"
    if [[ ${ig0:-} == 'held' ]]; then
        held0='   [held back: IgnorePkg]'
    fi
    count=$(grep -c . <<<"$group")

    printf '\n'
    printf '# ------------------------------------------------------------------------\n'
    if ((count == 1)) && [[ $n0 == "$pbase" ]]; then
        printf '# %s : %s  ->  %s%s\n' "$n0" "$iv0" "$rv0" "$held0"
    else
        printf '# %s — AUR base with %d pending package(s):\n' "$pbase" "$count"
        while IFS=$'\t' read -r n iv rv ig; do
            [[ -n ${n:-} ]] || continue
            if [[ ${ig:-} == 'held' ]]; then
                held='   [held back]'
            else
                held=''
            fi
            printf '#   %-38s %s -> %s%s\n' "$n" "$iv" "$rv" "$held"
        done <<<"$group"
    fi
    printf '# ------------------------------------------------------------------------\n'

    if ! have git; then
        printf '# NOTE: git is not available — a real diff cannot be produced.\n'
        printf '#       The complete current PKGBUILD is written for review instead.\n\n'
        emit_full_pkgbuild_via_cgit "$pbase" "$rv0" || return 1
        return 0
    fi

    if ! ensure_repo "$pbase"; then
        printf '# ERROR: could not clone %s from the AUR (removed or renamed?)\n' "$pbase"
        return 1
    fi

    # distinct installed versions of the group (split packages are usually equal)
    while IFS=$'\t' read -r n iv rv ig; do
        [[ -n ${n:-} ]] || continue
        if [[ -z ${tried[$iv]:-} ]]; then
            tried[$iv]=1
            tryvers+=("$iv")
        fi
    done <<<"$group"

    for iv in "${tryvers[@]}"; do
        if baseline=$(scan_baseline "$repo" "$iv"); then
            anchor=$iv
            break
        fi
    done

    if [[ -n $baseline ]]; then
        sha1=$(git -C "$repo" rev-parse --short "$baseline")
        sha2=$(git -C "$repo" rev-parse --short HEAD)
        printf '# Changes from the installed version (%s at %s) to the pending version (%s at %s):\n\n' \
            "$anchor" "$sha1" "$rv0" "$sha2"
        printf '# upstream commits:\n'
        git -C "$repo" log --pretty=format:'#   %h %ad %s' --date=short "$baseline..HEAD"
        printf '\n\n'
        printf '# all files changed (sources, install scripts, patches, ...):\n'
        git -C "$repo" diff --stat "$baseline" HEAD | sed 's/^/#   /'
        printf '\n'
        if git -C "$repo" diff --quiet "$baseline" HEAD -- PKGBUILD .SRCINFO; then
            printf '# PKGBUILD and .SRCINFO are unchanged — nothing to review here.\n'
        else
            printf '# build-file diff (PKGBUILD + .SRCINFO):\n\n'
            git -C "$repo" diff "$baseline" HEAD -- PKGBUILD .SRCINFO
        fi
    else
        printf '# NOTE: none of the installed version(s) [%s] appear in the AUR history\n' \
            "${tryvers[*]}"
        printf '#       (typical for -git/-hg/... packages whose pkgver is computed by\n'
        printf '#        a pkgver() function, for locally-modified packages, or when the\n'
        printf '#        version is older than the %d most recent build-file commits).\n' "$SCAN_LIMIT"
        printf '#        The complete current PKGBUILD is written below for a full review.\n\n'
        emit_full_pkgbuild_from_repo "$repo" "$rv0" || return 1
    fi
    return 0
}

# One NEW AUR base's review section. There is no installed version to diff
# against, so the complete current recipe is emitted instead.
# $1 = pkgbase, $2 = group lines: "name<TAB>version<TAB>reason".
emit_new_base_section() {
    local pbase=$1 group=$2
    local repo="$tmp/repos/$pbase"
    local n ver reason count=0 rc=0 f

    count=$(grep -c . <<<"$group")

    printf '\n'
    printf '# ------------------------------------------------------------------------\n'
    if ((count == 1)); then
        IFS=$'\t' read -r n ver reason <<<"$group"
        printf '# %s : %s  (NEW package, not installed; %s)\n' "$n" "$ver" "$reason"
    else
        printf '# %s — NEW AUR base with %d package(s), not installed:\n' "$pbase" "$count"
        while IFS=$'\t' read -r n ver reason; do
            [[ -n ${n:-} ]] || continue
            printf '#   %-38s %-18s (%s)\n' "$n" "$ver" "$reason"
        done <<<"$group"
    fi
    printf '# ------------------------------------------------------------------------\n'
    printf '# Reason: required by the audited update(s) as a build/runtime dependency.\n'
    printf '# There is no installed version to diff against — audit the whole recipe.\n'
    printf '# AUR: %s/packages/%s\n' "$AUR_GIT_URL" "$pbase"

    if ! have git; then
        printf '# NOTE: git is not available — cannot list or emit the package files.\n'
        return 1
    fi
    if ! ensure_repo "$pbase"; then
        printf '# ERROR: could not clone %s from the AUR (removed or renamed?)\n' "$pbase"
        return 1
    fi

    printf '\n# all files in the package repo (all are new):\n'
    git -C "$repo" ls-tree -r --name-only HEAD | sed 's/^/#   /'

    printf '\n# recent commits (new package; no installed baseline):\n'
    git -C "$repo" log --format='#   %h %ad %an %s' --date=short -10

    # .install scripts run as root at install time; always embed them.
    while IFS= read -r f; do
        [[ $f == *.install ]] || continue
        printf '\n# %s (full):\n\n' "$f"
        rc=0
        if git -C "$repo" show "HEAD:$f" >"$tmp/file.current" 2>/dev/null; then
            diff -u --label /dev/null --label "$f (NEW)" /dev/null "$tmp/file.current" || rc=$?
            if ((rc > 1)); then
                printf '# ERROR: diff of %s failed\n' "$f"
            fi
        else
            printf '# ERROR: could not read %s\n' "$f"
        fi
    done < <(git -C "$repo" ls-tree -r --name-only HEAD)

    printf '\n# Full PKGBUILD (%s):\n\n' "$pbase"
    rc=0
    if git -C "$repo" show 'HEAD:PKGBUILD' >"$tmp/PKGBUILD.current" 2>/dev/null; then
        diff -u --label /dev/null --label "PKGBUILD (NEW $pbase)" \
            /dev/null "$tmp/PKGBUILD.current" || rc=$?
        if ((rc > 1)); then
            printf '# ERROR: diff of the full PKGBUILD failed\n'
            return 1
        fi
    else
        printf '# ERROR: could not read the PKGBUILD from the AUR repo\n'
        return 1
    fi

    printf '\n# Full .SRCINFO (%s):\n\n' "$pbase"
    rc=0
    if git -C "$repo" show 'HEAD:.SRCINFO' >"$tmp/SRCINFO.current" 2>/dev/null; then
        diff -u --label /dev/null --label ".SRCINFO (NEW $pbase)" \
            /dev/null "$tmp/SRCINFO.current" || rc=$?
        if ((rc > 1)); then
            printf '# ERROR: diff of .SRCINFO failed\n'
        fi
    else
        printf '# NOTE: .SRCINFO is missing from the package repo.\n'
    fi

    printf '\n# NOTE: files other than PKGBUILD/.SRCINFO/.install are not embedded;\n'
    printf '#       fetch each one from %s/cgit/aur.git/plain/<file>?h=%s\n' \
        "$AUR_GIT_URL" "$pbase"
    printf '#       before giving a verdict (patches, service files, hooks, ...).\n'
    return 0
}

# ------------------------------------------------------------------- main ----

main() {
    local name ver n rpc_out failed=0
    local -a names=() pending=() local_only=()
    local -A installed=() remote=() base=()
    local body

    while (($# > 0)); do
        case $1 in
            -o|--output)
                [[ $# -ge 2 ]] || usage_error 'option -o/--output needs a file argument'
                OUT=$2
                shift 2 ;;
            --output=*)
                OUT=${1#*=}
                shift ;;
            --include-ignored)
                INCLUDE_IGNORED=1
                shift ;;
            --no-new)
                INCLUDE_NEW=0
                shift ;;
            -h|--help)
                usage
                exit 0 ;;
            --)
                shift
                break ;;
            *)
                usage_error "unknown option: $1" ;;
        esac
    done
    if (($# > 0)); then
        usage_error 'this script takes no positional arguments'
    fi
    [[ -n $OUT ]] || usage_error 'output file name must not be empty'

    check_deps
    choose_parser
    load_ignore_lists
    load_orphans
    ARCH=''
    if have pacman-conf; then
        ARCH=$(pacman-conf Architecture 2>/dev/null | head -n1) || ARCH=''
    fi
    [[ -n $ARCH ]] || ARCH=$(uname -m)
    case $ARCH in
        x86_64_v*) ARCH='x86_64' ;;   # .SRCINFO uses the base architecture
    esac
    tmp=$(mktemp -d "${TMPDIR:-/tmp}/aur-diff.XXXXXX") || die 'mktemp failed'
    body="$tmp/body"
    : >"$body"

    printf 'Checking for pending AUR updates...\n'

    # 1) installed foreign packages ------------------------------------------
    while read -r name ver; do
        [[ -n ${name:-} ]] || continue
        installed[$name]=$ver
        names+=("$name")
    done < <(pacman -Qm 2>/dev/null || true)

    # 2) current AUR versions -------------------------------------------------
    if ((${#names[@]} > 0)); then
        printf '  querying the AUR for %d foreign package(s)...\n' "${#names[@]}"
        rpc_out=$(rpc_query "${names[@]}") || die 'AUR RPC query failed'
        while IFS=$'\t' read -r n ver pb; do
            [[ -n ${n:-} ]] || continue
            remote[$n]=$ver
            base[$n]=$pb
        done <<<"$rpc_out"
    fi

    # 3) which ones are pending? ----------------------------------------------
    for n in "${names[@]}"; do
        if [[ -z ${remote[$n]:-} ]]; then
            local_only+=("$n")
        elif (( $(vercmp "${installed[$n]}" "${remote[$n]}") < 0 )); then
            pending+=("$n")
        fi
    done

    # split pending updates into actionable ones and held-back (IgnorePkg) ones
    local -a actionable=() heldback=() audit=()
    for n in "${pending[@]}"; do
        if is_ignored "$n"; then
            heldback+=("$n")
        else
            actionable+=("$n")
        fi
    done
    if ((INCLUDE_IGNORED)); then
        audit=("${pending[@]}")
    else
        audit=("${actionable[@]}")
    fi

    if ((${#pending[@]} > 0)); then
        printf '  %d pending AUR update(s) — %d actionable, %d held back via IgnorePkg\n' \
            "${#pending[@]}" "${#actionable[@]}" "${#heldback[@]}"
        for n in "${audit[@]}"; do
            printf '    %s %s -> %s\n' "$n" "${installed[$n]}" "${remote[$n]}"
        done
    fi

    # group the audited packages by AUR base (split packages share one build)
    local b groups_count=0 igflag
    local -A seen_base=() base_groups=()
    local -a bases=() orphan_updates=() orphan_deps=()
    for n in "${audit[@]}"; do
        b=${base[$n]}
        if [[ -z ${seen_base[$b]:-} ]]; then
            seen_base[$b]=1
            bases+=("$b")
        fi
        if [[ -n ${base_groups[$b]:-} ]]; then
            base_groups[$b]+=$'\n'
        fi
        if is_ignored "$n"; then
            igflag='held'
        else
            igflag=''
        fi
        base_groups[$b]+="$n"$'\t'"${installed[$n]}"$'\t'"${remote[$n]}"$'\t'"$igflag"
    done

    # 3a) orphan analysis: flag audited updates only needed by orphans ---------
    for n in "${audit[@]}"; do
        if orphan_only "$n"; then
            orphan_updates+=("$n")
        fi
    done

    # 3b) resolve new AUR packages pulled in by the audited updates -----------
    if ((INCLUDE_NEW)) && ((${#audit[@]} > 0)); then
        printf '  resolving new AUR packages required by the audited updates...\n'
        discover_new_packages
        if ((${#NEW_NAMES[@]} > 0)); then
            printf '  found %d new AUR package(s) — full recipes will be included\n' \
                "${#NEW_NAMES[@]}"
        else
            printf '  no new AUR packages required\n'
        fi
    fi
    if ((${#orphan_updates[@]} > 0)); then
        printf '  %s only needed by orphan(s) — removal suggestions included\n' \
            "${orphan_updates[*]}"
    fi
    if ((${#ORPHAN_LIST[@]} > 0)); then
        printf '  %d orphaned package(s) listed — see the UNNECESSARY ORPHANS section\n' \
            "${#ORPHAN_LIST[@]}"
    fi

    # 4) assemble the output ---------------------------------------------------
    {
        printf '# aur.diff — diffs of pending AUR package updates\n'
        printf '# generated %s by %s\n' "$(date -u '+%Y-%m-%d %H:%M UTC')" "$PROGNAME"
        printf '# foreign packages: %d checked, %d found in the AUR, %d local-only (skipped)\n' \
            "${#names[@]}" "${#remote[@]}" "${#local_only[@]}"
        if ((${#local_only[@]} > 0)); then
            printf '# local-only (not in the AUR): %s\n' "${local_only[*]}"
        fi
        printf '# pending AUR updates: %d (%d actionable, %d held back via IgnorePkg)\n' \
            "${#pending[@]}" "${#actionable[@]}" "${#heldback[@]}"
        if ((INCLUDE_NEW)); then
            printf '# new AUR packages pulled in by those updates: %d (not installed; full recipes below)\n' \
                "${#NEW_NAMES[@]}"
        else
            printf '# new AUR packages pulled in by those updates: NOT audited (--no-new)\n'
        fi
        if ((DISCOVERY_FAILED)); then
            printf '# WARNING: new-package discovery was incomplete — see notes below\n'
        fi
        printf '# orphaned packages (pacman -Qtdq): %d\n' "${#ORPHAN_LIST[@]}"
        if ((${#orphan_updates[@]} > 0)); then
            printf '# audited update(s) only needed by orphans: %s\n' "${orphan_updates[*]}"
        fi
        if ((${#heldback[@]} > 0)); then
            if ((INCLUDE_IGNORED)); then
                printf '# held-back (IgnorePkg) updates are INCLUDED in this audit (--include-ignored)\n'
            else
                printf '# held back via IgnorePkg — intentionally not updated, NOT audited\n'
                printf '# (rerun with --include-ignored to audit them anyway):\n'
                for n in "${heldback[@]}"; do
                    printf '#   %-38s %s -> %s\n' "$n" "${installed[$n]}" "${remote[$n]}"
                done
            fi
        fi
        if ((${#audit[@]} == 0)); then
            printf '\n# No actionable AUR updates — nothing to review.\n'
        else
            printf '\n# Overview:\n'
            for n in "${audit[@]}"; do
                if is_ignored "$n"; then
                    printf '#   %-40s %s -> %s   [held back]\n' \
                        "$n" "${installed[$n]}" "${remote[$n]}"
                else
                    printf '#   %-40s %s -> %s\n' "$n" "${installed[$n]}" "${remote[$n]}"
                fi
            done
            if ((${#NEW_NAMES[@]} > 0)); then
                printf '\n# New AUR packages (not installed; required by the updates above):\n'
                for n in "${NEW_NAMES[@]}"; do
                    printf '#   + %-38s %-18s (%s)\n' \
                        "$n" "${NEW_VER[$n]}" "${NEW_REASON[$n]}"
                done
            fi
        fi
        if ((${#UNRESOLVED[@]} > 0)); then
            printf '\n# Unresolved dependency names (not installed, not in a repo, not an exact AUR package):\n'
            while IFS= read -r n; do
                printf '#   %-38s (%s)\n' "$n" "${UNRESOLVED[$n]}"
            done < <(printf '%s\n' "${!UNRESOLVED[@]}" | sort)
            printf '#   (virtual/repo-provided deps can appear here; verify manually)\n'
        fi
    } >>"$body"

    # 5) update sections ------------------------------------------------------
    for b in "${bases[@]}"; do
        groups_count=$(grep -c . <<<"${base_groups[$b]}")
        printf '  diffing %s (%d pending package(s))...\n' "$b" "$groups_count"
        if ! emit_base_section "$b" "${base_groups[$b]}" >>"$body"; then
            printf '%s: warning: could not fully process the AUR base %s\n' "$PROGNAME" "$b" >&2
            failed=$((failed + 1))
        fi
    done

    # 6) new AUR package sections ---------------------------------------------
    if ((${#NEW_NAMES[@]} > 0)); then
        {
            printf '\n# ========================================================================\n'
            printf '# NEW AUR PACKAGES — required by the audited updates (not installed)\n'
            printf '# ========================================================================\n'
        } >>"$body"

        local -A new_groups=()
        local pbase
        for n in "${NEW_NAMES[@]}"; do
            pbase=${NEW_BASE[$n]}
            if [[ -n ${new_groups[$pbase]:-} ]]; then
                new_groups[$pbase]+=$'\n'
            fi
            new_groups[$pbase]+="$n"$'\t'"${NEW_VER[$n]}"$'\t'"${NEW_REASON[$n]}"
        done
        for pbase in "${NEW_BASE_ORDER[@]}"; do
            groups_count=$(grep -c . <<<"${new_groups[$pbase]:-}")
            printf '  including %s (%d new package(s))...\n' "$pbase" "$groups_count"
            if ! emit_new_base_section "$pbase" "${new_groups[$pbase]}" >>"$body"; then
                printf '%s: warning: could not fully process new AUR base %s\n' \
                    "$PROGNAME" "$pbase" >&2
                failed=$((failed + 1))
            fi
        done
    fi

    # 6b) unnecessary-orphan section ------------------------------------------
    {
        printf '\n# ========================================================================\n'
        printf '# UNNECESSARY ORPHANS (pacman -Qtdq: installed as dependency, required by nothing)\n'
        printf '# ========================================================================\n'
        if ((${#ORPHAN_LIST[@]} == 0)); then
            printf '# None found.\n'
        else
            printf '# %d package(s). Review before removal; some may be used by locally\n' "${#ORPHAN_LIST[@]}"
            printf '# built software or optional features. pacman -Rns only removes packages\n'
            printf '# that are not required by anything else — review its transaction.\n#\n'
            for n in "${ORPHAN_LIST[@]}"; do
                printf '#   %-38s %s\n' "$n" "$(pkg_version "$n")"
            done
            printf '#\n# Remove reviewed orphan(s) with: sudo pacman -Rns <package> [...]\n'
        fi
        if ((${#orphan_updates[@]} > 0)); then
            printf '\n# Audit-relevant orphan chain(s):\n'
            for n in "${orphan_updates[@]}"; do
                orphan_deps=()
                mapfile -t orphan_deps < <(list_orphan_roots "$n")
                if ((${#orphan_deps[@]} > 0)); then
                    printf '#   %s is only needed by orphan root(s): %s\n' \
                        "$n" "${orphan_deps[*]}"
                    printf '#     suggested removal (review the transaction):\n'
                    printf '#       sudo pacman -Rns %s\n' "${orphan_deps[*]}"
                    printf '#     (pacman removes %s and its unneeded dependency chain)\n' "$n"
                else
                    printf '#   %s is only needed via an orphan chain\n' "$n"
                    printf '#     inspect it with: pactree -r %s\n' "$n"
                    printf '#     suggested removal (review the transaction):\n'
                    printf '#       sudo pacman -Rns <orphan root(s)>\n'
                fi
            done
            if ((${#NEW_NAMES[@]} > 0)); then
                printf '#   Removing an audited update also removes the new AUR package chain\n'
                printf '#   it requires (see the NEW AUR PACKAGES block above).\n'
            fi
        fi
    } >>"$body"

    # 7) publish — the output file is always overwritten -------------------------
    if ! cat "$body" >"$OUT" 2>/dev/null; then
        die "cannot write to output file: $OUT"
    fi

    if ((failed > 0 || DISCOVERY_FAILED > 0)); then
        if ((DISCOVERY_FAILED)); then
            printf '%s: warning: new-package discovery was incomplete — %s may miss packages\n' \
                "$PROGNAME" "$OUT" >&2
        fi
        if ((failed > 0)); then
            printf '%s: %d section(s) could not be fully produced — %s may be incomplete\n' \
                "$PROGNAME" "$failed" "$OUT" >&2
        fi
        exit 1
    elif ((${#audit[@]} > 0)); then
        if ((${#NEW_NAMES[@]} > 0)); then
            printf '%d pending AUR update(s) and %d new AUR package(s) audited — written to %s\n' \
                "${#audit[@]}" "${#NEW_NAMES[@]}" "$OUT"
        else
            printf '%d pending AUR update(s) audited — diffs written to %s\n' \
                "${#audit[@]}" "$OUT"
        fi
        exit 3
    elif ((${#heldback[@]} > 0)); then
        printf 'No actionable AUR updates — %d update(s) held back via IgnorePkg (noted in %s).\n' \
            "${#heldback[@]}" "$OUT"
        exit 0
    else
        printf 'No pending AUR updates — %s (re)written with a note.\n' "$OUT"
        exit 0
    fi
}

trap 'if [[ -n ${tmp:-} ]]; then rm -rf "$tmp"; fi' EXIT
trap 'exit 130' INT TERM

main "$@"