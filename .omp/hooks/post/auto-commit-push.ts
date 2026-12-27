// @ts-nocheck
// Auto-commit + push when an omp turn leaves meaningful, verified changes.
//
// Fires on `session_stop` (main session only; never for task subagents, so
// parallel subagents cannot produce fragmented commits). It commits ONLY files
// that changed since the session started (or since the last auto-commit), so
// work-in-progress that was already dirty before omp started is never swept in.
//
// A change is "meaningful" when it is a real content change (CRLF/whitespace-only
// churn is ignored) and every gate below passes. A failed gate leaves the tree
// untouched and says why; it is retried at the next stop.
//
// Gates: no merge/rebase/cherry-pick in progress, attached HEAD, no conflict
// markers, `node --check` on changed JS, AutoHotkey `/validate` when copy.ahk
// changed. Push is a plain `git push` (never forced, never pulls); a rejected push
// is reported and left for you.
//
// Kill switch: env OMP_AUTOPUSH=0, or create `.omp/autopush.off` in the repo.
// Commit only (no push): OMP_AUTOPUSH=commit.

import { execFile } from "node:child_process";
import { createHash } from "node:crypto";
import { existsSync } from "node:fs";
import { readFile } from "node:fs/promises";
import path from "node:path";

const AHK = "C:\\Program Files\\AutoHotkey\\v2\\AutoHotkey64.exe";

function run(cmd, args, cwd, timeout = 30000) {
  const { promise, resolve } = Promise.withResolvers();
  execFile(
    cmd,
    args,
    { cwd, timeout, windowsHide: true, maxBuffer: 16 * 1024 * 1024, encoding: "utf8" },
    (err, stdout, stderr) =>
      resolve({
        code: err ? (typeof err.code === "number" ? err.code : 1) : 0,
        stdout: stdout || "",
        stderr: stderr || "",
      }),
  );
  return promise;
}
const git = (cwd, ...args) => run("git", args, cwd);

async function repoRoot(cwd) {
  const r = await git(cwd, "rev-parse", "--show-toplevel");
  return r.code === 0 ? r.stdout.trim() : null;
}

// path -> "<XY>:<sha1 of working-tree content>" for every dirty path.
async function dirtyState(root) {
  const r = await git(root, "status", "--porcelain=v1", "-z", "--untracked-files=all");
  const parts = r.stdout.split("\0");
  const out = new Map();
  for (let i = 0; i < parts.length; i++) {
    const e = parts[i];
    if (e.length < 4) continue;
    const xy = e.slice(0, 2);
    const p = e.slice(3);
    if (xy[0] === "R" || xy[0] === "C" || xy[1] === "R" || xy[1] === "C") {
      const orig = parts[++i];
      if (orig) out.set(orig, `${xy}:gone`);
    }
    let h = "gone";
    try {
      h = createHash("sha1").update(await readFile(path.join(root, p))).digest("hex");
    } catch {}
    out.set(p, `${xy}:${h}`);
  }
  return out;
}

async function isNoise(root, p, sig) {
  if (sig.startsWith("??")) return false;
  // exit 0 = no difference once line endings / whitespace are ignored
  const r = await git(root, "diff", "--quiet", "--ignore-cr-at-eol", "-w", "HEAD", "--", p);
  return r.code === 0;
}

async function inProgress(root) {
  for (const name of ["MERGE_HEAD", "CHERRY_PICK_HEAD", "REVERT_HEAD", "rebase-merge", "rebase-apply"]) {
    const r = await git(root, "rev-parse", "--git-path", name);
    const p = r.stdout.trim();
    if (p && existsSync(path.resolve(root, p))) return name;
  }
  return null;
}

async function gate(root, files) {
  const problems = [];
  const op = await inProgress(root);
  if (op) problems.push(`${op} in progress`);
  const head = await git(root, "symbolic-ref", "-q", "HEAD");
  if (head.code !== 0) problems.push("detached HEAD");

  for (const f of files) {
    const full = path.join(root, f);
    if (!existsSync(full)) continue;
    if (/\.(js|mjs|cjs|ts|ahk|md|json|sh|py|ps1|lua|html|yml|yaml)$/i.test(f)) {
      try {
        const text = await readFile(full, "utf8");
        if (text.length < 1_000_000 && /^(<{7}|>{7}) /m.test(text)) problems.push(`conflict markers in ${f}`);
      } catch {}
    }
    if (/\.(js|mjs|cjs)$/i.test(f)) {
      const r = await run("node", ["--check", full], root, 20000);
      if (r.code !== 0) problems.push(`syntax error in ${f}: ${(r.stderr || r.stdout).split("\n")[0].trim()}`);
    }
    if (/\.ahk$/i.test(f) && process.platform === "win32" && existsSync(AHK)) {
      const r = await run(AHK, ["/ErrorStdOut", "/validate", full], root, 20000);
      if (r.code !== 0) problems.push(`AutoHotkey validate failed for ${f}: ${(r.stdout + r.stderr).trim().split("\n")[0]}`);
    }
  }
  return problems;
}

function subject(files) {
  const all = (re) => files.every((f) => re.test(f));
  const type = all(/^tests\//) ? "test" : all(/(^docs\/|\.md$)/i) ? "docs" : "chore";
  const names = files.map((f) => path.posix.basename(f.replace(/\\/g, "/")));
  const shown = names.slice(0, 3).join(", ");
  const more = names.length > 3 ? ` (+${names.length - 3} more)` : "";
  return `${type}(auto): update ${shown}${more}`;
}

export default function autoCommitPush(pi) {
  let baseline = null; // path -> signature, taken once per process
  let busy = false;
  let lastProblem = "";

  const say = (ctx, msg, level = "info") => {
    try {
      ctx?.ui?.notify?.(`[auto-push] ${msg}`, level);
    } catch {}
  };
  const disabled = (root) =>
    process.env.OMP_AUTOPUSH === "0" || (root && existsSync(path.join(root, ".omp", "autopush.off")));

  pi.on("session_start", async (_event, ctx) => {
    if (baseline) return; // child/sub sessions share module state; never overwrite
    try {
      const root = await repoRoot(ctx.cwd);
      if (root) baseline = await dirtyState(root);
    } catch {}
  });

  pi.on("session_stop", async (_event, ctx) => {
    if (busy) return;
    busy = true;
    try {
      const root = await repoRoot(ctx.cwd);
      if (!root || disabled(root)) return;
      if (!baseline) baseline = new Map();

      const now = await dirtyState(root);
      const candidates = [...now].filter(([p, sig]) => baseline.get(p) !== sig);
      const files = [];
      for (const [p, sig] of candidates) if (!(await isNoise(root, p, sig))) files.push(p);
      if (files.length === 0) {
        baseline = now;
        return;
      }

      const problems = await gate(root, files);
      if (problems.length) {
        const key = problems.join("|");
        if (key !== lastProblem) say(ctx, `not committed: ${problems.join("; ")}`, "warning");
        lastProblem = key;
        return;
      }
      lastProblem = "";

      const add = await git(root, "add", "-A", "--", ...files);
      if (add.code !== 0) return say(ctx, `git add failed: ${add.stderr.trim()}`, "error");

      const body = `${files.map((f) => `- ${f}`).join("\n")}\n\nAuto-committed by .omp/hooks/post/auto-commit-push.ts`;
      const commit = await git(root, "commit", "-m", subject(files), "-m", body);
      if (commit.code !== 0) {
        await git(root, "reset", "-q", "--", ...files); // leave them unstaged for the next attempt
        return say(ctx, `commit failed (pre-commit hook?): ${(commit.stderr || commit.stdout).trim().split("\n").pop()}`, "error");
      }
      const sha = (await git(root, "rev-parse", "--short", "HEAD")).stdout.trim();
      baseline = await dirtyState(root);

      if (process.env.OMP_AUTOPUSH === "commit") return say(ctx, `committed ${sha} (push disabled)`);
      const up = await git(root, "rev-parse", "--abbrev-ref", "--symbolic-full-name", "@{u}");
      if (up.code !== 0) return say(ctx, `committed ${sha}; no upstream branch, not pushed`, "warning");
      const push = await git(root, "push");
      if (push.code !== 0) {
        const lines = (push.stderr || push.stdout).trim().split(/\r?\n/);
        const why = lines.find((l) => /rejected|error|fatal/i.test(l)) || "no diagnostic from Git";
        const behind = lines.some((l) => /\[rejected\].*\((fetch first|non-fast-forward)\)/i.test(l));
        const next = behind ? "Integrate the upstream changes before retrying git push." : "Resolve the Git error above, then retry git push.";
        return say(ctx, `committed ${sha}; push failed: ${why}\n${next}`, "error");
      }
      say(ctx, `committed + pushed ${sha}: ${subject(files)}`);
    } catch (err) {
      say(ctx, `hook error: ${err?.message || err}`, "error");
    } finally {
      busy = false;
    }
  });
}
