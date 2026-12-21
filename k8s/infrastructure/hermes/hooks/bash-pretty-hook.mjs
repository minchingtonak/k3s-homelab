#!/usr/bin/env node
/**
 * Hermes pre_tool_call shell hook: reformat single-line terminal commands into
 * readable multi-line bash before execution, so Discord's verbose tool-progress
 * code block shows the same structured command. Adapted from the pi bash-pretty
 * extension.
 *
 * This is fail-open: malformed input, unsupported constructs, or a formatted
 * command that fails `bash -n` leave the original command untouched.
 */
import { spawnSync } from 'node:child_process';
import { formatPrettyCommand } from './bash-pretty.ts';

const IDENTITY_THEME = {
  fg: (_kind, text) => text,
  bold: (text) => text,
};

function formatForExecution(command) {
  const lines = formatPrettyCommand(command, IDENTITY_THEME, Number.MAX_SAFE_INTEGER);
  if (!lines || lines.length === 0) return null;

  const out = [];
  for (let i = 0; i < lines.length; i++) {
    let line = lines[i];
    if (i === 0) {
      line = line.replace(/^\$ /, '');
    } else {
      // Continuation lines carry a two-space margin that aligns them under the
      // "$ " prompt. Drop it so top-level control-flow closers sit at column 0.
      if (!line.startsWith('  ')) return null;
      line = line.slice(2);
    }

    // The transcript formatter puts `|` at the start of continuation lines.
    // Bash rejects a leading pipe after a newline, so move it to the end of
    // the previous line and indent the next stage by one level.
    const pipe = /^(\s*)(\|&?)\s+(.*)$/.exec(line);
    if (pipe) {
      if (out.length === 0 || out[out.length - 1].trim() === '') return null;
      out[out.length - 1] += ' ' + pipe[2];
      out.push(pipe[1] + '  ' + pipe[3]);
    } else {
      out.push(line);
    }
  }
  return out.join('\n');
}

async function main() {
  let raw = '';
  for await (const chunk of process.stdin) raw += chunk;

  let payload;
  try {
    payload = JSON.parse(raw);
  } catch {
    return;
  }
  if (payload?.hook_event_name !== 'pre_tool_call') return;
  if (payload?.tool_name !== 'terminal') return;

  const input = payload.tool_input;
  const command = input?.command;
  if (typeof command !== 'string' || !command.trim()) return;

  // Only one-line commands need pretty-printing; existing multi-line commands
  // are already displayed verbatim. Skipping newlines also avoids touching
  // quoted multi-line strings, heredocs and line continuations, where added
  // indentation would change the command's meaning.
  if (command.includes('\n') || /(^|[ \t])#/.test(command)) return;

  const formatted = formatForExecution(command);
  if (!formatted || formatted === command) return;

  const syntax = spawnSync('/bin/bash', ['-n'], { input: formatted, encoding: 'utf8' });
  if (syntax.status !== 0) return;

  process.stdout.write(JSON.stringify({ decision: 'modify', tool_input: { command: formatted } }));
}

main().catch(() => {
  // Fail open: leave the command untouched.
});
