#!/usr/bin/env bash
# Step 8 — the two "missing platform package" gaps.
#
# Both are the same shape: a dependency resolves a per-platform binary through
# require.resolve(), and the npm registry publishes no Android entry, so the
# resolution throws lazily at the first use. Neither is caused (or fixed) by
# --ignore-scripts, and neither has an upstream knob to point elsewhere.
#
#   ripgrep  dsh-tool-fs-search -> @vscode/ripgrep -> @vscode/ripgrep-android-arm64/bin/rg
#            Twelve platform packages exist; none is Android. The shim points
#            at Termux's own rg so `pkg upgrade ripgrep` keeps it current.
#
#   fs-local file publication goes through link(2) for the exclusive-create
#            half, which SELinux denies outright — so the `write` tool cannot
#            create a file at all. Since dsh 0.2.3-alpha.4 that call lives in
#            @deepseek-ai/dsh-util-file-operations and dsh-fs-local only
#            supplies the hooks, so the fallback is installed as a `linkFile`
#            hook. Falls back to renameat2(RENAME_NOREPLACE): atomic, EEXIST on
#            collision, the same contract link-when-absent had.
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(dirname "$HERE")
DMOD=$(resolve_dsh_modules)

info "platform-package gaps"

# The anchors prove the patch landed in the expected text; this proves the
# patched publication actually creates a file. It is the check that would have
# caught 0.2.3-alpha.4 moving the link() call before a user hit it on the first
# `write`, and it keeps a future move from silently leaving a half-working tool.
probe_fs_local() {
    node --input-type=module - "$DMOD" <<'PROBE'
import { mkdtemp, readFile, rm } from "node:fs/promises";
import { join } from "node:path";
import { pathToFileURL } from "node:url";
const dmod = process.argv[2];
const { default: LocalFileSystem } = await import(
    pathToFileURL(join(dmod, "@deepseek-ai/dsh-fs-local/lib/index.js")).href
);
// LocalFileSystem is a cordis Service. The probe only needs the registry call
// the constructor makes; the file operations never touch ctx again.
const ctx = { reflect: { provide() {} }, get() { return undefined; } };
const local = new LocalFileSystem(ctx, { cwd: process.cwd(), diffBasisMaxBytes: 1024 * 1024 });
const dir = await mkdtemp(join(process.env.TMPDIR ?? "/data/data/com.termux/files/usr/tmp", "dshfix-write-"));
try {
    const file = join(dir, "created.txt");
    const target = await local.resolve(file);
    const created = await local.writeText(target, "created", { kind: "createIfAbsent" });
    if (created.operation !== "create" || await readFile(file, "utf8") !== "created") {
        throw new Error("createIfAbsent did not create the file");
    }
    let refused = false;
    try {
        await local.writeText(target, "again", { kind: "createIfAbsent" });
    } catch (error) {
        refused = error.code === "FS_NOT_OBSERVED";
    }
    if (!refused) throw new Error("createIfAbsent overwrote an existing file");
    const replaced = await local.writeText(target, "replaced");
    if (replaced.operation !== "update" || await readFile(file, "utf8") !== "replaced") {
        throw new Error("replace did not update the file");
    }
    console.log("  ok fs-local write path (create, collision, replace)");
} finally {
    await rm(dir, { recursive: true, force: true });
}
PROBE
}

# The ripgrep shim is a symlink to the system binary; there is nothing to
# point at without it, so fail early with the remedy rather than a link error.
if [ ! -x "${PREFIX:-/data/data/com.termux/files/usr}/bin/rg" ]; then
    warn "no system ripgrep — run 'pkg install ripgrep' first"
fi

node "$ROOT/patch/patch-platform-gaps.mjs" all "$DMOD" \
    || die "patching failed"

probe_fs_local || die "fs-local write path broken after patching"

ok "platform-package gaps closed"
