#!/usr/bin/env node
/**
 * codex-bridge-mcp
 *
 * A local MCP server that exposes OpenAI Codex CLI (`codex exec`) as
 * structured tools, so an orchestrating model (Claude) can drive a
 * design -> review -> implement -> verify loop against Codex without
 * a human relaying messages by hand.
 *
 * Transport: stdio (works with Claude Code / Claude Desktop config).
 * Requires: `codex` CLI installed and authenticated on this machine.
 */

import { McpServer } from "@modelcontextprotocol/sdk/server/mcp.js";
import { StdioServerTransport } from "@modelcontextprotocol/sdk/server/stdio.js";
import { z } from "zod";
import { spawn } from "node:child_process";
import { mkdtemp, writeFile, appendFile, mkdir, readFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import path from "node:path";
import { existsSync } from "node:fs";

// ---------------------------------------------------------------------------
// Config
// ---------------------------------------------------------------------------

const DEFAULT_REPO_DIR = process.env.CODEX_BRIDGE_REPO_DIR || process.cwd();
const CODEX_BIN = process.env.CODEX_BIN || "codex";
const DEFAULT_TIMEOUT_MS = 10 * 60 * 1000; // 10 min ceiling per call

function logPath(repoDir) {
  return path.join(repoDir, ".codex-bridge", "log.jsonl");
}

async function appendLog(repoDir, entry) {
  const dir = path.join(repoDir, ".codex-bridge");
  if (!existsSync(dir)) await mkdir(dir, { recursive: true });
  await appendFile(
    logPath(repoDir),
    JSON.stringify({ ts: new Date().toISOString(), ...entry }) + "\n",
    "utf8"
  );
}

// ---------------------------------------------------------------------------
// Core executor: run `codex exec` as a subprocess, no shell interpolation.
// ---------------------------------------------------------------------------

function runCodexExec({ repoDir, prompt, sandbox, jsonOutput, outputSchemaPath, timeoutMs }) {
  return new Promise((resolve, reject) => {
    const args = ["exec"];
    if (sandbox) args.push("--sandbox", sandbox);
    if (jsonOutput) args.push("--json");
    if (outputSchemaPath) args.push("--output-schema", outputSchemaPath);
    args.push("-C", repoDir);
    args.push(prompt);

    const child = spawn(CODEX_BIN, args, {
      cwd: repoDir,
      env: process.env,
      // Critical: 'ignore' on stdin. Without this, Node leaves an open pipe
      // to the child's stdin with nothing ever written or closed. codex exec
      // can wait indefinitely for that pipe's EOF (it supports reading a
      // prompt from stdin), producing a hang with near-zero CPU usage even
      // though the same command run manually in a terminal (a real TTY, not
      // a pipe) completes normally. Confirmed root cause of MCP calls hanging
      // for minutes while raw CLI calls finished in ~20-40s.
      stdio: ["ignore", "pipe", "pipe"],
    });

    let stdout = "";
    let stderr = "";
    const timer = setTimeout(() => {
      child.kill("SIGKILL");
      reject(new Error(`codex exec timed out after ${timeoutMs}ms`));
    }, timeoutMs || DEFAULT_TIMEOUT_MS);

    child.stdout.on("data", (d) => (stdout += d.toString()));
    child.stderr.on("data", (d) => (stderr += d.toString()));

    child.on("error", (err) => {
      clearTimeout(timer);
      reject(err);
    });

    child.on("close", (code) => {
      clearTimeout(timer);
      resolve({ code, stdout, stderr });
    });
  });
}

function runGit(repoDir, args) {
  return new Promise((resolve, reject) => {
    const child = spawn("git", ["-C", repoDir, ...args], { env: process.env });
    let stdout = "";
    let stderr = "";
    child.stdout.on("data", (d) => (stdout += d.toString()));
    child.stderr.on("data", (d) => (stderr += d.toString()));
    child.on("error", reject);
    child.on("close", (code) => resolve({ code, stdout, stderr }));
  });
}

// ---------------------------------------------------------------------------
// MCP server + tools
// ---------------------------------------------------------------------------

const server = new McpServer({
  name: "codex-bridge",
  version: "1.1.0",
});

// --- codex_review ------------------------------------------------------

server.registerTool(
  "codex_review",
  {
    title: "Codex design review",
    description:
      "Have Codex review a spec/design file (e.g. SPEC.md) from an implementation " +
      "perspective and return structured findings (issues, risks, missing details, " +
      "suggested changes). Does not modify any files — read-only sandbox.",
    inputSchema: {
      repo_dir: z.string().optional().describe("Path to the repo. Defaults to configured repo dir."),
      spec_file: z.string().default("SPEC.md").describe("Path (relative to repo_dir) of the spec/design doc to review."),
      focus: z.string().optional().describe("Optional: narrow the review to a specific area, e.g. 'concurrency edge cases'."),
    },
  },
  async ({ repo_dir, spec_file, focus }) => {
    const repoDir = repo_dir || DEFAULT_REPO_DIR;
    const specPath = path.join(repoDir, spec_file);
    if (!existsSync(specPath)) {
      return {
        content: [{ type: "text", text: `Error: spec file not found at ${specPath}` }],
        isError: true,
      };
    }

    const schema = {
      type: "object",
      properties: {
        overall_assessment: { type: "string" },
        blocking: { type: "boolean" },
        findings: {
          type: "array",
          items: {
            type: "object",
            properties: {
              severity: { type: "string", enum: ["blocking", "major", "minor", "note"] },
              area: { type: "string" },
              issue: { type: "string" },
              suggestion: { type: "string" },
            },
            required: ["severity", "area", "issue", "suggestion"],
            additionalProperties: false,
          },
        },
      },
      required: ["overall_assessment", "blocking", "findings"],
      additionalProperties: false,
    };

    const tmp = await mkdtemp(path.join(tmpdir(), "codex-review-"));
    const schemaPath = path.join(tmp, "schema.json");
    await writeFile(schemaPath, JSON.stringify(schema, null, 2), "utf8");

    const prompt =
      `Read ${spec_file} in this repository. Act as a senior implementation reviewer, ` +
      `not the author. Identify technical issues, missing details, risks, better ` +
      `approaches, and implementation constraints the design may have overlooked. ` +
      (focus ? `Focus especially on: ${focus}. ` : "") +
      `Do not edit any files. Return ONLY JSON conforming to the provided schema.`;

    const result = await runCodexExec({
      repoDir,
      prompt,
      sandbox: "read-only",
      jsonOutput: true,
      outputSchemaPath: schemaPath,
    });

    await appendLog(repoDir, {
      tool: "codex_review",
      spec_file,
      focus: focus || null,
      exit_code: result.code,
    });

    if (result.code !== 0) {
      return {
        content: [
          { type: "text", text: `codex exec failed (code ${result.code}).\nstderr:\n${result.stderr}` },
        ],
        isError: true,
      };
    }

    return {
      content: [{ type: "text", text: result.stdout.trim() }],
    };
  }
);

// --- codex_implement -----------------------------------------------------

server.registerTool(
  "codex_implement",
  {
    title: "Codex implementation task",
    description:
      "Give Codex a concrete, scoped implementation task with write access to the repo. " +
      "Returns Codex's summary AND the actual git diff it produced, so results can be " +
      "verified rather than taken on Codex's word. Keep tasks small and specific — " +
      "one reviewable chunk at a time, not the whole feature in one call.",
    inputSchema: {
      repo_dir: z.string().optional().describe("Path to the repo. Defaults to configured repo dir."),
      task: z.string().describe("Concrete implementation instructions for this one chunk of work."),
      spec_file: z.string().default("SPEC.md").describe("Spec file Codex should treat as ground truth alongside the task."),
      sandbox: z.enum(["workspace-write", "danger-full-access"]).default("workspace-write"),
    },
  },
  async ({ repo_dir, task, spec_file, sandbox }) => {
    const repoDir = repo_dir || DEFAULT_REPO_DIR;

    const prompt =
      `Ground truth for this task is ${spec_file} in this repository — stay within its ` +
      `stated goals and acceptance criteria; do not expand scope beyond it. ` +
      `Implementation task: ${task}`;

    const result = await runCodexExec({
      repoDir,
      prompt,
      sandbox,
      jsonOutput: false,
    });

    const diff = await runGit(repoDir, ["diff"]);
    const status = await runGit(repoDir, ["status", "--porcelain"]);

    await appendLog(repoDir, {
      tool: "codex_implement",
      task,
      exit_code: result.code,
      files_changed: status.stdout.split("\n").filter(Boolean).length,
    });

    if (result.code !== 0) {
      return {
        content: [
          { type: "text", text: `codex exec failed (code ${result.code}).\nstderr:\n${result.stderr}` },
        ],
        isError: true,
      };
    }

    return {
      content: [
        { type: "text", text: `--- Codex summary ---\n${result.stdout.trim()}` },
        { type: "text", text: `--- git status (working tree) ---\n${status.stdout || "(clean)"}` },
        { type: "text", text: `--- git diff ---\n${diff.stdout || "(no diff)"}` },
      ],
    };
  }
);

// --- codex_diff ------------------------------------------------------

server.registerTool(
  "codex_diff",
  {
    title: "Inspect working tree diff",
    description:
      "Show the current git diff and status for the repo, without invoking Codex. " +
      "Use to check the working tree before or after a codex_implement call.",
    inputSchema: {
      repo_dir: z.string().optional().describe("Path to the repo. Defaults to configured repo dir."),
    },
  },
  async ({ repo_dir }) => {
    const repoDir = repo_dir || DEFAULT_REPO_DIR;
    const diff = await runGit(repoDir, ["diff"]);
    const status = await runGit(repoDir, ["status", "--porcelain"]);
    return {
      content: [
        { type: "text", text: `--- git status ---\n${status.stdout || "(clean)"}` },
        { type: "text", text: `--- git diff ---\n${diff.stdout || "(no diff)"}` },
      ],
    };
  }
);

// --- codex_revert ------------------------------------------------------

server.registerTool(
  "codex_revert",
  {
    title: "Revert Codex's uncommitted changes",
    description:
      "Discard uncommitted working-tree changes (git checkout -- / git clean for untracked), " +
      "for when a codex_implement result is rejected and needs to be thrown away before retrying.",
    inputSchema: {
      repo_dir: z.string().optional().describe("Path to the repo. Defaults to configured repo dir."),
      paths: z.array(z.string()).optional().describe("Specific paths to revert. Omit to revert everything tracked."),
      remove_untracked: z.boolean().default(false).describe("Also remove new untracked files created by Codex."),
    },
  },
  async ({ repo_dir, paths, remove_untracked }) => {
    const repoDir = repo_dir || DEFAULT_REPO_DIR;
    const checkoutArgs = paths && paths.length ? ["checkout", "--", ...paths] : ["checkout", "--", "."];
    const checkout = await runGit(repoDir, checkoutArgs);

    let clean = { stdout: "", code: 0 };
    if (remove_untracked) {
      clean = await runGit(repoDir, ["clean", "-fd", ...(paths || [])]);
    }

    await appendLog(repoDir, { tool: "codex_revert", paths: paths || "all", remove_untracked });

    return {
      content: [
        { type: "text", text: `checkout: ${checkout.stdout}${checkout.stderr}` },
        ...(remove_untracked ? [{ type: "text", text: `clean: ${clean.stdout}${clean.stderr}` }] : []),
      ],
    };
  }
);

// --- codex_history ------------------------------------------------------

server.registerTool(
  "codex_history",
  {
    title: "Codex bridge run history",
    description:
      "Read the log of prior codex_review / codex_implement / codex_revert calls for this repo, " +
      "most recent last. Use to recall what's already been tried in this session or a prior one.",
    inputSchema: {
      repo_dir: z.string().optional().describe("Path to the repo. Defaults to configured repo dir."),
      last_n: z.number().int().positive().default(20),
    },
  },
  async ({ repo_dir, last_n }) => {
    const repoDir = repo_dir || DEFAULT_REPO_DIR;
    const p = logPath(repoDir);
    if (!existsSync(p)) {
      return { content: [{ type: "text", text: "(no history yet)" }] };
    }
    const raw = await readFile(p, "utf8");
    const lines = raw.split("\n").filter(Boolean).slice(-last_n);
    return { content: [{ type: "text", text: lines.join("\n") }] };
  }
);

// ---------------------------------------------------------------------------

const transport = new StdioServerTransport();
await server.connect(transport);
