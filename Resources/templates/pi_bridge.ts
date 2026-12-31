/**
 * Trellis Card bridge extension for Pi (pi-coding-agent).
 *
 * Pure observer: reports Pi session/agent activity to Trellis Card over the
 * same socket/inbox channel used by the codex/claude/cursor hooks. It never
 * blocks, rewrites, or injects anything into Pi's behavior.
 *
 * Install location: ~/.pi/agent/extensions/trellis-card.ts (global scope).
 * Pi auto-discovers extensions in this directory for every project. Pi loads
 * extensions with jiti, so TypeScript runs without a build step.
 *
 * Events mapped to Trellis Card HookEvents:
 *   session_start          -> SessionStart
 *   before_agent_start     -> UserPromptSubmit  (activity = user prompt)
 *   tool_call              -> PreToolUse        (activity = tool input)
 *   tool_execution_end     -> PostToolUse       (activity settling)
 *   agent_end              -> Stop
 *   session_shutdown       -> SessionEnd
 *
 * The executable path is resolved lazily so the extension never throws when
 * Trellis Card is not installed.
 */

import { existsSync, readFileSync, realpathSync, statSync } from "node:fs";
import { spawn } from "node:child_process";
import { basename, dirname, join, resolve } from "node:path";

/* ── Config ───────────────────────────────────────────────────────────── */

function findCardBin(): string {
  const env = (process.env.TRELLIS_CARD_BIN || "").trim();
  /* Windows 用 USERPROFILE，macOS/Linux 用 HOME。候选路径按平台区分：
     Windows 走 %LOCALAPPDATA% 与 PATH；Unix 走常见安装路径与 PATH。 */
  const home = process.env.HOME || process.env.USERPROFILE || "";
  const isWin = process.platform === "win32";
  const candidates = [
    env,
    ...(isWin
      ? [
          join(process.env.LOCALAPPDATA || home, "Programs", "Trellis-Card", "trellis-card.exe"),
          join(home, ".local", "bin", "trellis-card.exe"),
        ]
      : [
          "/Applications/TrellisHUD.app/Contents/Helpers/trellis-card-hook",
          join(home, "Applications", "TrellisHUD.app", "Contents", "Helpers", "trellis-card-hook"),
          join(home, ".local", "bin", "trellis-card-hook"),
          "/usr/local/bin/trellis-card-hook",
          "/opt/homebrew/bin/trellis-card-hook",
          join(home, ".local", "bin", "trellis-card"),
          "/usr/local/bin/trellis-card",
          "/opt/homebrew/bin/trellis-card",
        ]),
    "trellis-card-hook", // resolve on PATH
    "trellis-card", // legacy fallback on PATH
  ].filter(Boolean) as string[];
  for (const c of candidates) {
    if (c !== "trellis-card" && c !== "trellis-card-hook") {
      try {
        if (existsSync(c)) return c;
      } catch {
        /* fall through */
      }
    }
  }
  return "trellis-card-hook";
}

let cardBin: string | null = null;
function card(): string | null {
  if (cardBin === null) cardBin = findCardBin();
  return cardBin;
}

const fallbackSessionKey = `pi_${hashStr(`${process.pid}:${Date.now()}:${Math.random()}`)}`;

/* ── Session identity ─────────────────────────────────────────────────── */

/**
 * Authoritative Pi session key, following upstream Trellis contextKey():
 * native session id first, then env, then session file path, then a stable
 * per-process fallback (prevents both cross-window contamination and ghost
 * sessions per tool call).
 */
function resolveSessionKey(ctx: any): string {
  const gid =
    ctx?.sessionManager?.getSessionId?.() ||
    process.env.PI_SESSION_ID ||
    process.env.PI_SESSIONID ||
    "";
  if (gid) {
    const raw = String(gid);
    const norm = raw.replace(/[^A-Za-z0-9._-]+/g, "_");
    if (!norm) return `pi_${hashStr(raw)}`;
    return `pi_${norm}${norm === raw ? "" : `_${hashStr(raw)}`}`;
  }
  const file =
    ctx?.sessionManager?.getSessionFile?.() || process.env.PI_SESSION_FILE || "";
  if (file) return `pi_transcript_${hashStr(String(file))}`;
  return fallbackSessionKey;
}

/* ── Project root ─────────────────────────────────────────────────────── */

function resolveProjectRoot(ctx: any): string {
  const cwd =
    ctx?.sessionManager?.getCwd?.() ||
    process.cwd() ||
    "";
  return findTrellisRoot(String(cwd));
}

function resolveMainWorktreeRoot(dir: string): string | null {
  try {
    const dotGit = join(dir, ".git");
    if (!statSync(dotGit).isFile()) return null;
    const raw = readFileSync(dotGit, "utf8");
    let gitdirRaw = "";
    for (const line of raw.split(/\r?\n/)) {
      const trimmed = line.trim();
      if (/^gitdir:/i.test(trimmed)) {
        gitdirRaw = trimmed.slice("gitdir:".length).trim();
        break;
      }
    }
    if (!gitdirRaw) return null;
    const gitdir = resolve(dir, gitdirRaw);

    let mainRoot: string | null = null;
    const commondirFile = join(gitdir, "commondir");
    if (existsSync(commondirFile)) {
      const commonRaw = readFileSync(commondirFile, "utf8").trim();
      if (!commonRaw) return null;
      const commonPath = resolve(gitdir, commonRaw);
      mainRoot = basename(commonPath) === ".git" ? dirname(commonPath) : commonPath;
    } else {
      const normGitdir = gitdir.replace(/\\/g, "/");
      const idx = normGitdir.lastIndexOf("/.git/worktrees/");
      if (idx > 0) {
        mainRoot = normGitdir.slice(0, idx);
      } else if (idx === 0) {
        mainRoot = "/";
      }
    }
    if (!mainRoot) return null;
    try {
      if (realpathSync(mainRoot) === realpathSync(dir)) return null;
    } catch {
      if (resolve(mainRoot) === resolve(dir)) return null;
    }
    return mainRoot;
  } catch {
    return null;
  }
}

/** Walk up from cwd looking for a `.trellis/tasks` directory, resolving linked worktrees to the main repo root. */
function findTrellisRoot(start: string): string {
  let cur = start || process.cwd() || "";
  if (cur) {
    try {
      cur = resolve(cur);
    } catch {
      /* keep original cur */
    }
  }
  for (let i = 0; i < 16 && cur; i++) {
    try {
      const trellisDir = join(cur, ".trellis");
      if (existsSync(join(trellisDir, "tasks"))) {
        try {
          const realTrellis = realpathSync(trellisDir);
          const realCur = realpathSync(cur);
          const realParent = dirname(realTrellis);
          if (realParent !== realCur && existsSync(join(realParent, ".trellis", "tasks"))) {
            return realParent;
          }
        } catch {
          /* ignore symlink resolution errors */
        }
        const mainRoot = resolveMainWorktreeRoot(cur);
        if (mainRoot && existsSync(join(mainRoot, ".trellis", "tasks"))) {
          return mainRoot;
        }
        return cur;
      }
      const mainRoot = resolveMainWorktreeRoot(cur);
      if (mainRoot && existsSync(join(mainRoot, ".trellis", "tasks"))) {
        return mainRoot;
      }
    } catch {
      return "";
    }
    const parent = dirname(cur);
    if (parent === cur) return ""; /* 到根目录，停止 */
    cur = parent;
  }
  return "";
}

/* ── Delivery (bounded FIFO queue preserves event ordering) ──────────── */

const MAX_PENDING_EVENTS = 32;
interface QueuedEvent {
  bin: string;
  eventName: string;
  payloadLine: string;
}

const deliveryQueue: QueuedEvent[] = [];
let deliveryInFlight = false;

function isTerminalEventName(eventName: string): boolean {
  return eventName === "Stop" || eventName === "SessionEnd";
}

function drainDeliveryQueue() {
  if (deliveryInFlight) return;
  const next = deliveryQueue.shift();
  if (!next) return;

  deliveryInFlight = true;
  let settled = false;
  let timer: any = null;
  const finish = () => {
    if (settled) return;
    settled = true;
    if (timer) {
      clearTimeout(timer);
      timer = null;
    }
    deliveryInFlight = false;
    drainDeliveryQueue();
  };

  try {
    const child = spawn(next.bin, ["hook", "--agent", "pi"], {
      stdio: ["pipe", "ignore", "ignore"],
      windowsHide: true,
    });
    child.on("error", finish);
    child.on("close", finish);
    child.stdin.on("error", finish);
    child.stdin.write(next.payloadLine);
    child.stdin.end();
    timer = setTimeout(() => {
      try {
        child.kill();
      } catch {
        /* ignore */
      }
      finish();
    }, 2000);
    if (timer && typeof timer.unref === "function") timer.unref();
  } catch {
    /* non-fatal: extension must never break Pi */
    finish();
  }
}

function send(eventName: string, payload: Record<string, unknown>, ctx: any) {
  const bin = card();
  if (!bin) return;
  const root = resolveProjectRoot(ctx);
  if (!root) return; // not a Trellis project -> observe nothing

  const body: Record<string, unknown> = {
    ...payload,
    agent: "pi",
    hook_event_name: eventName,
    session_id: resolveSessionKey(ctx),
    cwd: root,
    timestamp: Math.floor(Date.now() / 1000),
  };

  if (deliveryQueue.length >= MAX_PENDING_EVENTS) {
    const dropIdx = deliveryQueue.findIndex((item) => !isTerminalEventName(item.eventName));
    if (dropIdx >= 0) {
      deliveryQueue.splice(dropIdx, 1);
    } else if (!isTerminalEventName(eventName)) {
      return;
    } else {
      deliveryQueue.shift();
    }
  }

  deliveryQueue.push({
    bin,
    eventName,
    payloadLine: JSON.stringify(body) + "\n",
  });
  drainDeliveryQueue();
}

function hashStr(s: string): string {
  let h = 0;
  for (let i = 0; i < s.length; i++) h = (h * 31 + s.charCodeAt(i)) | 0;
  return (h >>> 0).toString(36);
}

/* ── Events ───────────────────────────────────────────────────────────── */

export default function (pi: any) {
  if (process.env.TRELLIS_SUBAGENT_CHILD === "1") return;

  pi.on?.("session_start", (event: any, ctx: any) => {
    send("SessionStart", { reason: event?.reason || "startup" }, ctx);
  });

  pi.on?.("before_agent_start", (event: any, ctx: any) => {
    const prompt =
      typeof event?.prompt === "string" && event.prompt.trim()
        ? event.prompt.trim()
        : undefined;
    if (!prompt) return;
    send("UserPromptSubmit", { prompt }, ctx);
  });

  pi.on?.("tool_call", (event: any, ctx: any) => {
    const toolName =
      (typeof event?.toolName === "string" && event.toolName) ||
      (typeof event?.tool_name === "string" && event.tool_name) ||
      "";
    const input = event?.input ?? event?.toolInput ?? {};
    const toolInput: Record<string, unknown> =
      typeof input === "object" && input !== null
        ? { ...input }
        : { text: String(input) };
    if (toolName === "trellis_subagent") {
      if (typeof toolInput.agent === "string" && !toolInput.subagentType) {
        toolInput.subagentType = toolInput.agent;
      }
      if (
        typeof toolInput.prompt === "string" &&
        !toolInput.description &&
        typeof toolInput.agent === "string"
      ) {
        toolInput.description = `trellis_subagent: ${toolInput.agent}`;
      }
    } else if (toolName === "copy" || toolName === "move") {
      const dest = toolInput.to ?? toolInput.dest ?? toolInput.destination;
      if (typeof dest === "string" && dest.trim()) {
        toolInput.filePath = dest.trim();
      } else if (
        !String(toolInput.file_path ?? "").trim() &&
        !String(toolInput.filePath ?? "").trim() &&
        !String(toolInput.path ?? "").trim() &&
        typeof toolInput.target === "string" &&
        toolInput.target.trim()
      ) {
        toolInput.filePath = toolInput.target.trim();
      }
    } else if (
      !String(toolInput.file_path ?? "").trim() &&
      !String(toolInput.filePath ?? "").trim() &&
      !String(toolInput.path ?? "").trim()
    ) {
      const target = toolInput.target ?? toolInput.to ?? toolInput.dest ?? toolInput.destination;
      if (typeof target === "string" && target.trim()) {
        toolInput.filePath = target.trim();
      }
    }
    const command =
      (typeof toolInput.command === "string" ? toolInput.command : "") ||
      (typeof input === "string" ? input : "") ||
      "";
    send(
      "PreToolUse",
      {
        tool_name: toolName,
        tool_input: toolInput,
        command,
      },
      ctx,
    );
  });

  // Observe tool completion so the card can mark activity settling.
  pi.on?.("tool_execution_end", (event: any, ctx: any) => {
    const toolName =
      (typeof event?.toolName === "string" && event.toolName) || "";
    send("PostToolUse", { tool_name: toolName, is_error: Boolean(event?.isError) }, ctx);
  });

  pi.on?.("agent_end", (_event: any, ctx: any) => {
    send("Stop", {}, ctx);
  });

  pi.on?.("session_shutdown", (_event: any, ctx: any) => {
    send("SessionEnd", {}, ctx);
  });
}
