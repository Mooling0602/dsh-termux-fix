#!/usr/bin/env bash
# dsh-termux-fix — run @deepseek-ai/dsh on Termux/Android.
#
# Usage:
#   ./install.sh              apply every step (idempotent)
#   ./install.sh --check      report status only, change nothing
#   ./install.sh --step 3     run a single step
#   ./install.sh --help
#
# This script patches an *existing* dsh. To install dsh and patch it in one go
# use ./scripts/install-dsh.sh: a bare `npm install -g @deepseek-ai/dsh` is
# fatal on Android, because koffi's install script cannot compile and npm rolls
# the whole global install back. That wrapper installs with --ignore-scripts and
# then runs this script.
#
# Re-run after every dsh upgrade: these patches modify the installed package
# contents and are wiped by a reinstall.
set -euo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=scripts/lib.sh
source "$HERE/scripts/lib.sh"

# --- Error report capture -------------------------------------------------
# Everything a bug report needs is produced by a run that is failing, which is
# exactly when the terminal is likeliest to be closed before anything is
# copied. So an install run always tees its output to a log; on success the
# log is removed again, on failure it is kept and its path announced.
#
# A FIFO rather than >(tee ...) process substitution: bash does not wait for a
# process substitution at exit, so an `exit 1` from die can truncate the tail —
# precisely the lines that explain the failure. Writing through a FIFO lets the
# EXIT trap close the write end and `wait` for tee to drain before returning.
#
# Both streams are merged into the log: a pasted report with stderr interleaved
# in the wrong order is worse than useless for an anchor-mismatch diagnosis.
LOG_FILE=''
LOG_FIFO=''
LOG_TEE_PID=''
LOG_ACTIVE=''
LOG_TTY_FD=''

default_log_path() {
    local stamp
    stamp=$(date +%Y%m%d-%H%M%S 2>/dev/null || echo "$$")
    # $$ in the name: two runs in the same second would otherwise resolve to
    # the same path, and start_log truncates it — deleting a successful run's
    # log could then take an earlier failure's report with it.
    printf '%s/dsh-termux-fix-%s-%s.log\n' \
        "${TMPDIR:-/data/data/com.termux/files/usr/tmp}" "$stamp" "$$"
}

# Begin capturing. Keeps the terminal as the visible sink: tee writes to the
# original stdout, which dup'd to fd 3 before any redirection happened.
start_log() {
    local path=$1
    local dir
    dir=$(dirname "$path")
    if ! mkdir -p "$dir" 2>/dev/null || ! : >"$path" 2>/dev/null; then
        warn "cannot write report to $path — continuing without one"
        return 1
    fi

    LOG_FIFO=$(mktemp -u "${TMPDIR:-/data/data/com.termux/files/usr/tmp}/dsh-termux-fix-fifo.XXXXXX") || {
        warn "cannot create capture FIFO — continuing without a report"
        return 1
    }
    if ! mkfifo "$LOG_FIFO" 2>/dev/null; then
        warn "cannot create capture FIFO — continuing without a report"
        LOG_FIFO=''
        return 1
    fi

    exec 3>&1
    LOG_TTY_FD=3
    tee -a "$path" < "$LOG_FIFO" >&3 &
    LOG_TEE_PID=$!
    exec > "$LOG_FIFO" 2>&1

    LOG_FILE=$path
    LOG_ACTIVE=1
    printf 'dsh-termux-fix report\n  started   %s\n  log       %s\n\n' \
        "$(date -Iseconds 2>/dev/null || date)" "$path"
}

# Close the capture and decide whether the log survives. `keep` is forced for
# an explicit --report (the user asked for the file, so a green run keeps it)
# or when the run failed.
#
# ANSI escapes are stripped from the finished file in one pass rather than
# suppressed while running: colours were already chosen by lib.sh at source
# time from a real TTY plus an unset NO_COLOR, so the human's terminal keeps
# them and only the stored copy is flattened.
finish_log() {
    local rc=$?
    [ -n "$LOG_ACTIVE" ] || return 0

    exec 1>&- 2>&-
    [ -n "$LOG_TEE_PID" ] && wait "$LOG_TEE_PID" 2>/dev/null
    [ -n "$LOG_FIFO" ] && rm -f "$LOG_FIFO"
    LOG_ACTIVE=''

    if [ "${LOG_KEEP:-discard}" = keep ] || [ "$rc" -ne 0 ]; then
        # Flatten the stored copy: ANSI escapes are noise in a pasted issue.
        local plain
        plain=$(sed $'s/\033\\[[0-9;]*[A-Za-z]//g' "$LOG_FILE" 2>/dev/null) && printf '%s\n' "$plain" >"$LOG_FILE"
        printf '\n' >&"$LOG_TTY_FD"
        printf '%serr%s report written to %s\n' "$C_RED" "$C_RESET" "$LOG_FILE" >&"$LOG_TTY_FD"
        printf '%s  attach it when filing an issue%s\n' "$C_DIM" "$C_RESET" >&"$LOG_TTY_FD"
    else
        rm -f "$LOG_FILE"
    fi
    exec 3>&-
}

usage() {
    cat <<'TXT'
dsh-termux-fix — make @deepseek-ai/dsh work under Termux/Android

USAGE
  ./install.sh [options]

OPTIONS
  --check          Report the status of every patch without changing anything.
  --step N         Run only step N (0-9).
  --list           List the steps.
  -h, --help       Show this help.

INSTALLING DSH FIRST
  A bare `npm install -g @deepseek-ai/dsh` aborts on Termux/Android: koffi's
  install script compiles C++ that does not build against bionic, and a failing
  lifecycle script rolls back the entire global install. Install with scripts
  skipped and let the steps below supply every binding:

    ./scripts/install-dsh.sh              # dsh
    ./scripts/install-dsh.sh --with-tui   # dsh + dsh-tui

REPORTING A FAILURE
  --report [PATH]  Write the full run to a log file and print its path.
                   Without PATH the file lands in $TMPDIR (Termux has no
                   writable /tmp) as dsh-termux-fix-<date>-<time>-<pid>.log.
  A failing run writes the log automatically, so the report survives the
  terminal being closed. NO_COLOR is forced on into the file, so it stays
  plain text you can paste into an issue.

ENVIRONMENT
  DSH_MODULES      Path to @deepseek-ai/dsh/node_modules. Default: npm root -g
  DSH_FIX_WORKDIR  Scratch dir for cloned/built sources. Default: ~/src
  NODE_INC         Directory holding node_api.h. Default: $PREFIX/include/node
  NO_COLOR         Disable coloured output.
  DSH_FIX_LOG      Log file path used when --report is given without one.

STEPS
  0  deps                       install clang, cmake, git via pkg
  1  koffi                      statx() is unavailable in the Android NDK
  2  node-addon-require-builtin no android prebuilt; compile from source
  3  node-addon-system          no android prebuilt; substitute our binding
  4  session-persistence        SELinux link() ban + unreadable ancestors
  5  verify                     load every binding and exercise it
  6  speech                     local SenseVoice; no android prebuilt
  7  terminal                   android gate + no android-arm64 pty prebuild
  8  platform-gaps              ripgrep shim + fs-local link() fallback
  9  vision                     sharp via WebAssembly; no android-arm64 build

NOTE
  These patches change files inside the installed dsh package. Every upgrade
  or reinstall wipes them — re-run this script afterwards, or better, re-run
  ./scripts/install-dsh.sh, which does the install and the patching in order.
TXT
}

list_steps() {
    cat <<'TXT'
0  deps                       install the toolchain (clang, cmake, git, ...)
1  koffi                      statx() unavailable; prebuilt binding, compile as fallback
2  node-addon-require-builtin no android prebuilt; compiled from upstream source
3  node-addon-system          no android prebuilt (source private); substitute binding
4  session-persistence        SELinux link(); durable fsync walk stops at /data/data
5  verify                     load all bindings, check the EEXIST contract
6  speech                     local speech-to-text via sherpa-onnx
7  terminal                   persistent terminal: android gate + pty binding
8  platform-gaps              ripgrep android shim + fs-local link() fallback
9  vision                     image attachments: sharp via WebAssembly
TXT
}

check_status() {
    local dmod ver

    # The commit identifies exactly which revision produced this output. It is
    # printed so it travels with any pasted report: without it a bug cannot be
    # reproduced, because the behaviour may differ between commits.
    local commit
    commit=$(git -C "$HERE" rev-parse --short HEAD 2>/dev/null || echo 'unknown')

    # --check must never refuse to report. Someone whose install failed is
    # exactly who needs to file a usable bug report, and dying here would hand
    # them a single line of stderr with no header to paste. Degrade instead:
    # print the header with what is known, and mark every step unassessable.
    if ! dmod=$(resolve_dsh_modules 2>/dev/null); then
        printf '%sdsh-termux-fix — status%s\n\n' "$C_BOLD" "$C_RESET"
        printf '  commit        %s\n' "$commit"
        printf '  dsh version   not installed\n'
        printf '  modules       %s\n' "${DSH_MODULES:-<not found>}"
        printf '  node          %s\n' "$(node -v 2>/dev/null || echo 'missing')"
        printf '  platform      %s %s\n\n' "$(uname -s)" "$(uname -m)"
        printf '  %-34s %s\n' "dsh" "NOT INSTALLED — no patch can be assessed"
        printf '\n'
        info "install dsh first: ./scripts/install-dsh.sh"
        return 0
    fi

    ver=$(dsh_version "$dmod")

    printf '%sdsh-termux-fix — status%s\n\n' "$C_BOLD" "$C_RESET"
    printf '  commit        %s\n' "$commit"
    printf '  dsh version   %s\n' "$ver"
    printf '  modules       %s\n' "$dmod"
    printf '  node          %s\n' "$(node -v)"
    printf '  platform      %s %s\n\n' "$(uname -s)" "$(uname -m)"

    status() { printf '  %-34s %s\n' "$1" "$2"; }

    # 0 toolchain — report only what is actually wrong, so the line stays
    # quiet on a healthy install. Installed-but-unrunnable is called out
    # separately: dpkg says "installed", but cnoke only cares whether
    # `cmake --version` exits 0, and reports the mismatch as
    # "CMake does not seem to be available".
    local missing='' broken=''
    for pkg in clang cmake make git nodejs tar curl ripgrep; do
        dpkg-query -W -f='${Status}' "$pkg" 2>/dev/null \
            | grep -q "install ok installed" || missing="$missing $pkg"
    done
    for tool in cmake clang git; do
        command -v "$tool" >/dev/null 2>&1 || continue
        "$tool" --version >/dev/null 2>&1 || broken="$broken $tool"
    done
    if [ -n "$broken" ]; then
        status "0 toolchain" "BROKEN:$broken (installed, will not run)"
    elif [ -z "$missing" ]; then
        status "0 toolchain" "complete"
    else
        status "0 toolchain" "MISSING:$missing"
    fi

    # 1 koffi — what matters is whether the binding loads, not how it got
    # there. A prebuilt avoids needing cmake at all; a source build proves the
    # statx patch was applied, but both produce an equivalent binding.
    local kbase=$dmod/koffi
    local kbind
    kbind=$(ls "$kbase"/build/koffi/android_*/koffi.node 2>/dev/null | head -1)
    if [ -f "$kbase/lib/native/base/base.cc" ]; then
        if [ -n "$kbind" ] && ( cd "$kbase" && node -e 'require(process.argv[1])' "$kbase" >/dev/null 2>&1 ); then
            local kver
            kver=$(node -e 'console.log(require(process.argv[1]).version)' "$kbase/package.json" 2>/dev/null || echo '?')
            status "1 koffi binding" "loads (koffi $kver)"
        elif [ -n "$kbind" ]; then
            status "1 koffi binding" "present but will not load"
        else
            status "1 koffi binding" "MISSING"
        fi
    else
        status "1 koffi binding" "package missing"
    fi

    # 2 require-builtin
    local rb=$dmod/node-addon-require-builtin/build/napi/napi-v9-android-arm64/require_builtin.node
    [ -f "$rb" ] && status "2 require-builtin binding" "present ($(wc -c < "$rb") bytes)" \
                 || status "2 require-builtin binding" "MISSING"

    # 3 system
    local sys=$dmod/@deepseek-ai/node-addon-system-android-arm64/bin/system.node
    [ -f "$sys" ] && status "3 system binding" "present ($(wc -c < "$sys") bytes)" \
                  || status "3 system binding" "MISSING"
    if [ -f "$dmod/@deepseek-ai/node-addon-system/lib/flock.js" ]; then
        if grep -qF "platform !== 'android'" "$dmod/@deepseek-ai/node-addon-system/lib/flock.js"; then
            local dup
            dup=$(grep -o "platform !== 'android'" "$dmod/@deepseek-ai/node-addon-system/lib/flock.js" | wc -l)
            if [ "$dup" -gt 1 ]; then
                status "3 flock.js guard" "allows android (x$dup duplicated)"
            else
                status "3 flock.js guard" "allows android"
            fi
        else
            status "3 flock.js guard" "NOT patched"
        fi
    fi

    # 4 session persistence
    local sp=$dmod/@deepseek-ai/dsh-session-persistence-jsonl/lib/index.js
    if [ -f "$sp" ]; then
        local n
        n=$(grep -c "_dshTermuxLoadSystem" "$sp" 2>/dev/null || true)
        [ "$n" -ge 3 ] && status "4 session-persistence" "patched ($n refs)" \
                       || status "4 session-persistence" "NOT patched ($n refs)"
    else
        status "4 session-persistence" "missing"
    fi
    local att=$dmod/@deepseek-ai/dsh-attachment-local/lib/index.js
    if [ -f "$att" ]; then
        local n
        n=$(grep -c "dsh-termux-fix" "$att" 2>/dev/null || true)
        if grep -qF 'dsh-termux-fix: attachment publish' "$att"; then
            status "4 attachment-local" "link() fallback patched ($n refs)"
        else
            status "4 attachment-local" "NOT patched ($n refs)"
        fi
        if grep -qF 'dsh-termux-fix: durable sync' "$att"; then
            status "4 attachment durability" "patched (walk stops at an unreadable ancestor)"
        else
            status "4 attachment durability" "NOT patched (saves fail opening /data/data)"
        fi
    else
        status "4 attachment-local" "missing"
    fi

    # 6 speech
    local sv=$dmod/@deepseek-ai/dsh-experimental-speech-to-text-sensevoice
    if [ -d "$sv" ]; then
        local sn=
        for c in "$sv/node_modules/sherpa-onnx-node" "$dmod/sherpa-onnx-node"; do
            [ -d "$c" ] && { sn=$c; break; }
        done
        if [ -n "$sn" ] && [ -f "$sn/sherpa-onnx.node" ]; then
            status "6 sherpa addon" "present ($(wc -c < "$sn/sherpa-onnx.node") bytes)"
        else
            status "6 sherpa addon" "MISSING"
        fi
        if grep -qF '"android-arm64"' "$sv/lib/index.js" 2>/dev/null; then
            status "6 sensevoice platform gate" "allows android"
        else
            status "6 sensevoice platform gate" "NOT patched"
        fi
        if [ -n "$sn" ] && grep -qF 'dsh-termux-fix: preload sherpa' "$sn/addon.js" 2>/dev/null; then
            status "6 addon library preload" "patched"
        else
            status "6 addon library preload" "NOT patched"
        fi
        local models=$HOME/.dsh/speech-to-text/sensevoice/models
        if [ -f "$models/silero/silero_vad.onnx" ] && [ -f "$models/sensevoice-onnx/model.int8.onnx" ]; then
            status "6 model files" "downloaded"
        else
            status "6 model files" "not downloaded (settings page)"
        fi
    else
        status "6 speech package" "not installed (enable voice-input bundle)"
    fi

    # 7 terminal — the two gates are reported separately so a partial fix is
    # obvious: the JS allowlist alone still fails without a binding.
    #
    # The inspector file name carries a dsh build hash, so resolve it instead of
    # hardcoding one — a stale hash would report "package missing" on a healthy
    # install.
    local sp_dir=$dmod/@deepseek-ai/dsh-subprocess-local/lib
    local sp_pkg
    sp_pkg=$(ls "$sp_dir"/runner-launch-*.js 2>/dev/null | head -1)
    if [ -f "$sp_pkg" ]; then
        if grep -qF 'platform === "linux" || platform === "android"' "$sp_pkg"; then
            status "7 terminal inspector gate" "allows android"
        else
            status "7 terminal inspector gate" "NOT patched"
        fi
    else
        status "7 terminal inspector gate" "package missing"
    fi
    local ptybind=$dmod/node-pty/prebuilds/android-$(node -p "process.arch" 2>/dev/null)/pty.node
    if [ -f "$ptybind" ]; then
        # Report where it came from: the prebuilt ships with the repo, a
        # compiled one is local to this machine and will not survive a
        # dsh upgrade the same way.
        if [ -f "$HERE/src/node-pty/pty.json" ] \
           && [ "$(sha256sum "$ptybind" 2>/dev/null | cut -d' ' -f1)" = \
                "$(node -e 'console.log(require(process.argv[1]).sha256)' "$HERE/src/node-pty/pty.json" 2>/dev/null)" ]; then
            status "7 pty binding" "present, prebuilt ($(wc -c < "$ptybind") bytes)"
        else
            status "7 pty binding" "present, compiled here ($(wc -c < "$ptybind") bytes)"
        fi
    else
        status "7 pty binding" "MISSING"
    fi

    # 8 platform gaps — both are lazily reached, so a green run here says the
    # first `write`, `glob` or `grep` will work rather than fail at use.
    local rgs=$dmod/@vscode/ripgrep-android-arm64/bin/rg
    if [ -e "$rgs" ]; then
        status "8 ripgrep shim" "present -> $(readlink -f "$rgs" 2>/dev/null || echo '?')"
    else
        status "8 ripgrep shim" "MISSING (glob/grep fail)"
    fi
    local fsl=$dmod/@deepseek-ai/dsh-fs-local/lib/index.js
    if [ -f "$fsl" ]; then
        if grep -qF 'dsh-termux-fix: fs-local link helper' "$fsl" \
           && grep -qE 'linkFile: _dshTermuxLinkFile|_dshTermuxRenameNoReplace\(tempPath, absolutePath\)' "$fsl"; then
            status "8 fs-local link fallback" "patched"
        else
            status "8 fs-local link fallback" "NOT patched (write cannot create files)"
        fi
    else
        status "8 fs-local link fallback" "package missing"
    fi

    # 9 vision — sharp has no android-arm64 binding, and npm filters out every
    # per-platform optional dependency it would otherwise load, so the question
    # is only whether the installed tree can load sharp at all. That require()
    # is exactly what dsh-attachment-local does at the first image.
    local sh=$dmod/sharp
    if [ -d "$sh" ]; then
        local shver
        shver=$(node -e 'console.log(require(process.argv[1]).version)' "$sh/package.json" 2>/dev/null || echo '?')
        if node -e 'require(process.argv[1])' "$sh" >/dev/null 2>&1; then
            if [ -d "$dmod/@img/sharp-wasm32" ]; then
                status "9 image attachments" "ok (sharp $shver via wasm32)"
            else
                status "9 image attachments" "ok (sharp native binding)"
            fi
        else
            status "9 image attachments" "sharp will not load — read_image fails"
        fi
    else
        status "9 image attachments" "package missing"
    fi
    printf '\n'
    info "run ./install.sh to apply, or ./install.sh --step N for one step"
}

# Warn when the checkout is behind origin/main. Deliberately advisory: this
# must never fail a run, and must stay silent when git is unavailable, the
# directory is not a repo (e.g. an unpacked tarball), or the network is down.
warn_if_stale() {
    git -C "$HERE" rev-parse --git-dir >/dev/null 2>&1 || return 0

    local branch upstream behind
    branch=$(git -C "$HERE" rev-parse --abbrev-ref HEAD 2>/dev/null) || return 0
    upstream=$(git -C "$HERE" rev-parse --abbrev-ref --symbolic-full-name '@{u}' 2>/dev/null) || return 0

    # No network call: compare against the local remote-tracking ref. It is only
    # as fresh as the last fetch, which is the honest limit of an offline check.
    behind=$(git -C "$HERE" rev-list --count "HEAD..$upstream" 2>/dev/null) || return 0

    if [ "${behind:-0}" -gt 0 ]; then
        warn "your checkout is $behind commit(s) behind $upstream"
        dim "  run 'git pull' first — the fix may already be in main" >&2
    fi
}

run_step() {
    local n=$1
    case "$n" in
        0) bash "$HERE/scripts/step0-deps.sh" ;;
        1) bash "$HERE/scripts/step1-koffi.sh" ;;
        2) bash "$HERE/scripts/step2-require-builtin.sh" ;;
        3) bash "$HERE/scripts/step3-system.sh" ;;
        4) bash "$HERE/scripts/step4-selinux.sh" ;;
        5) bash "$HERE/scripts/step5-verify.sh" ;;
        6) bash "$HERE/scripts/step6-speech.sh" ;;
        7) bash "$HERE/scripts/step7-terminal.sh" ;;
        8) bash "$HERE/scripts/step8-platform-gaps.sh" ;;
        9) bash "$HERE/scripts/step9-vision.sh" ;;
        *) die "no such step: $n (valid: 0-9)" ;;
    esac
}

main() {
    local mode=install step='' report='' report_path=''
    while [ $# -gt 0 ]; do
        case "$1" in
            --check)   mode=check ;;
            --step)    shift; step=${1:-} ;;
            --step=*)  step=${1#*=} ;;
            --report)  report=1; shift
                       # Optional path: only take the next word if it is not
                       # another flag, so `--report --check` works. The path is
                       # shifted here as well, so the loop resumes on the next
                       # flag rather than treating the path as an unknown arg.
                       case "${1:-}" in
                           ''|-*) : ;;
                           *) report_path=$1; shift ;;
                       esac
                       continue ;;
            --report=*) report=1; report_path=${1#*=} ;;
            --list)    list_steps; exit 0 ;;
            -h|--help) usage; exit 0 ;;
            *) die "unknown argument: $1 (try --help)" ;;
        esac
        shift
    done

    require_android_or_linux
    require_arm64_note
    warn_if_stale

    # Capture from the first real action onward. An explicit --report keeps the
    # log even when everything passes; otherwise it is deleted on success, so a
    # healthy install leaves no litter behind.
    #
    # LOG_KEEP is a global, not a `local`: the EXIT trap runs after main() has
    # already returned and its locals are gone, so a local here is unbound at
    # trap time and `set -u` turns a successful install into exit 1.
    LOG_KEEP=discard
    if [ -n "$report" ]; then
        LOG_KEEP=keep
        [ -n "$report_path" ] || report_path=${DSH_FIX_LOG:-$(default_log_path)}
    else
        report_path=$(default_log_path)
    fi
    start_log "$report_path" || report_path=''

    # finish_log must run on every exit path, including die's `exit 1`. $? is
    # captured first so the failure still reaches the caller.
    trap 'finish_log' EXIT

    if [ "$mode" = check ]; then
        check_status
        exit 0
    fi

    if [ -n "$step" ]; then
        run_step "$step"
        exit 0
    fi

    local dmod ver
    dmod=$(resolve_dsh_modules)
    ver=$(dsh_version "$dmod")
    info "dsh $ver at $dmod"
    printf '\n'

    run_step 0; printf '\n'
    run_step 1; printf '\n'
    run_step 2; printf '\n'
    run_step 3; printf '\n'
    run_step 4; printf '\n'
    run_step 5; printf '\n'
    run_step 6; printf '\n'
    run_step 7; printf '\n'
    run_step 8; printf '\n'
    run_step 9

    printf '\n'
    ok "done — restart dsh"
}

main "$@"
