#!/usr/bin/env node
// Format Pi JSONL events into bounded, human-readable log lines.
import { createInterface } from 'node:readline';
import { pathToFileURL } from 'node:url';

const DEFAULT_HEARTBEAT_MS = 30_000;

export function clip(text, max) {
  if (max <= 0) return '';
  if (text.length <= max) return text;
  if (max === 1) return '…';
  return `${text.slice(0, max - 1)}…`;
}

function createSanitizer(env) {
  const secretValues = Object.entries(env)
    .filter(([name, value]) =>
      /(TOKEN|_KEY|SECRET|PASSWORD)/i.test(name)
      && typeof value === 'string'
      && value.length >= 8
    )
    .map(([, value]) => value)
    .sort((a, b) => b.length - a.length);

  const redact = (value) => {
    let text = value == null ? '' : String(value);
    for (const secret of secretValues) {
      text = text.split(secret).join('[REDACTED]');
    }
    return text
      .replace(
        /\b((?:Authorization|x-api-key):\s*(?:(?:Bearer|Basic|token)\s+)?)[^\s'"]+/gi,
        '$1[REDACTED]',
      )
      .replace(/\b(Bearer\s+)[A-Za-z0-9._~+/=-]+/gi, '$1[REDACTED]')
      .replace(
        /\b(gh[pousr]_[A-Za-z0-9]{10,}|github_pat_[A-Za-z0-9_]{10,}|sk-[A-Za-z0-9_-]{10,})\b/g,
        '[REDACTED]',
      )
      .replace(/([?&](?:token|access_token|api_key|key)=)[^&\s]+/gi, '$1[REDACTED]');
  };

  const singleLine = (value, max = 300) => {
    const text = redact(value)
      .replace(/[\u0000-\u001f\u007f]+/g, ' ')
      .replace(/\s+/g, ' ')
      .trim();
    return clip(text, max);
  };

  const previewLines = (value, { maxLines = 3, maxChars = 400 } = {}) => {
    const text = redact(value)
      .replace(/\r\n?/g, '\n')
      .replace(/[\u0000-\u0009\u000b-\u001f\u007f]+/g, ' ');
    const lines = [];
    let used = 0;
    for (const raw of text.split('\n')) {
      const line = raw.trimEnd();
      if (!line.trim()) continue;
      if (lines.length >= maxLines || used >= maxChars) break;
      const clipped = clip(line, maxChars - used);
      lines.push(clipped);
      used += clipped.length;
    }
    return lines;
  };

  return { redact, singleLine, previewLines };
}

function summarizeArgs(toolName, args, singleLine) {
  if (args == null) return '';
  if (typeof args === 'string') return singleLine(args, 240);
  if (typeof args !== 'object') return singleLine(String(args), 240);

  const list = (value) => Array.isArray(value) ? value.join(' | ') : value;
  const first = (...keys) => keys.map((key) => args[key]).find((value) => value !== undefined);
  const compact = () => singleLine(JSON.stringify(args), 240);
  const summarize = (value, max) => value === undefined ? compact() : singleLine(list(value), max);

  switch (toolName) {
    case 'bash':
      return summarize(args.command, 260);
    case 'read': {
      if (typeof args.path !== 'string') return compact();
      const extras = [];
      if (args.offset !== undefined) extras.push(`offset=${args.offset}`);
      if (args.limit !== undefined) extras.push(`limit=${args.limit}`);
      return singleLine(extras.length ? `${args.path} (${extras.join(', ')})` : args.path, 240);
    }
    case 'web_search':
      return summarize(first('query', 'queries'), 220);
    case 'fetch_content':
      return summarize(first('url', 'urls'), 260);
    case 'get_search_content': {
      const id = args.responseId ?? args.id;
      const find = args.findText ?? args.query;
      if (id === undefined && find === undefined) return compact();
      return singleLine(
        [id, find].filter((value) => value !== undefined && value !== '').join(' '),
        220,
      );
    }
    case 'source_check':
      return summarize(first('claim', 'queries'), 240);
    case 'tool_search':
      return summarize(first('query', 'queries'), 220);
    case 'codemode':
      return summarize(first('code', 'script', 'source', 'title'), 260);
    default:
      return compact();
  }
}

function resultText(result) {
  const partText = (part) => {
    if (typeof part === 'string') return part;
    if (!part || typeof part !== 'object') return '';
    if (typeof part.text === 'string') return part.text;
    if (part.type === 'image') return '[image]';
    return '';
  };
  if (result == null) return '';
  if (typeof result === 'string') return result;
  if (Array.isArray(result)) return result.map(partText).filter(Boolean).join('\n');
  if (typeof result === 'object') {
    if (Array.isArray(result.content)) {
      return result.content.map(partText).filter(Boolean).join('\n');
    }
    if (typeof result.text === 'string') return result.text;
    if (typeof result.error === 'string') return result.error;
    if (typeof result.message === 'string') return result.message;
    const parts = [];
    if (typeof result.stdout === 'string' && result.stdout) parts.push(result.stdout);
    if (typeof result.stderr === 'string' && result.stderr) parts.push(result.stderr);
    if (parts.length) return parts.join('\n');
    try {
      return JSON.stringify(result);
    } catch {
      return String(result);
    }
  }
  return String(result);
}

function assistantText(message) {
  if (typeof message.content === 'string') return message.content;
  if (!Array.isArray(message.content)) return '';
  return message.content
    .filter((part) => part?.type === 'text' && typeof part.text === 'string')
    .map((part) => part.text)
    .join('\n');
}

function formatDuration(ms) {
  if (typeof ms !== 'number' || !Number.isFinite(ms)) return null;
  if (ms < 1000) return `${Math.round(ms)}ms`;
  return `${(ms / 1000).toFixed(1)}s`;
}

export async function formatEvents({
  input = process.stdin,
  output = process.stdout,
  heartbeatMs = DEFAULT_HEARTBEAT_MS,
  env = process.env,
} = {}) {
  const { singleLine, previewLines } = createSanitizer(env);
  const write = (line) => output.write(`${line}\n`);
  const toolCalls = new Map();
  const startedAt = Date.now();
  let lastEventAt = startedAt;
  let lastSummary = 'starting';
  let heartbeatTimer = null;

  const armHeartbeat = () => {
    if (!heartbeatMs || heartbeatMs <= 0) return;
    clearTimeout(heartbeatTimer);
    heartbeatTimer = setTimeout(() => {
      const now = Date.now();
      const elapsed = Math.floor((now - startedAt) / 1000);
      const idle = Math.floor((now - lastEventAt) / 1000);
      write(
        `[pi heartbeat] elapsed=${elapsed}s idle=${idle}s last=${singleLine(lastSummary, 160)}`,
      );
      armHeartbeat();
    }, heartbeatMs);
    heartbeatTimer.unref?.();
  };

  const activity = (summary) => {
    lastEventAt = Date.now();
    if (summary) lastSummary = summary;
    armHeartbeat();
  };

  const emitToolPreview = (text, isError) => {
    const lines = previewLines(text, {
      maxLines: isError ? 4 : 2,
      maxChars: isError ? 600 : 320,
    });
    for (const line of lines) write(`[pi tool]   | ${clip(line, 300)}`);
  };

  const handleEvent = (event) => {
    if (!event || typeof event !== 'object') return;
    switch (event.type) {
      case 'turn_start': {
        const turn = Number.isInteger(event.turnIndex) ? event.turnIndex + 1 : 1;
        write(`[pi turn] ${turn}`);
        activity(`turn ${turn}`);
        break;
      }
      case 'message_end': {
        const message = event.message;
        if (!message || message.role !== 'assistant') break;
        const text = assistantText(message);
        if (text.trim()) {
          const lines = previewLines(text, { maxLines: 4, maxChars: 600 });
          lines.forEach((line, index) => {
            write(index === 0 ? `[pi] ${clip(line, 400)}` : `[pi]   | ${clip(line, 400)}`);
          });
        }
        const model = singleLine(message.model ?? 'unknown', 100);
        const usage = message.usage ?? {};
        const bits = [`tokens=${Number(usage.totalTokens ?? 0)}`];
        if (typeof usage.cost?.total === 'number') {
          bits.push(`cost=$${usage.cost.total.toFixed(4)}`);
        }
        write(`[pi model] ${model} ${bits.join(' ')}`);
        if (
          message.stopReason === 'error' || message.stopReason === 'aborted' || message.errorMessage
        ) {
          const stop = singleLine(message.stopReason ?? 'error', 40);
          const error = message.errorMessage ? `: ${singleLine(message.errorMessage, 300)}` : '';
          write(`[pi error] stop=${stop}${error}`);
        }
        activity(`assistant ${model}`);
        break;
      }
      case 'tool_execution_start': {
        const toolName = singleLine(event.toolName ?? 'unknown', 80);
        const parent = event.parentToolCallId
          ? toolCalls.get(event.parentToolCallId)?.label
          : undefined;
        const label = parent ? `${parent} > ${toolName}` : toolName;
        toolCalls.set(event.toolCallId, { label });
        const summary = summarizeArgs(toolName, event.args, singleLine);
        write(`[pi tool] ${label}${summary ? `: ${summary}` : ''}`);
        activity(`tool ${toolName}${summary ? `: ${clip(summary, 80)}` : ''}`);
        break;
      }
      case 'tool_execution_end': {
        const toolName = singleLine(event.toolName ?? 'unknown', 80);
        const call = toolCalls.get(event.toolCallId);
        const parent = event.parentToolCallId
          ? toolCalls.get(event.parentToolCallId)?.label
          : undefined;
        const label = call?.label ?? (parent ? `${parent} > ${toolName}` : toolName);
        toolCalls.delete(event.toolCallId);
        const duration = formatDuration(event.durationMs);
        const status = event.isError ? 'failed' : 'ok';
        write(`[pi tool] ${label} ${status}${duration ? ` (${duration})` : ''}`);
        const text = resultText(event.result);
        if (text.trim()) emitToolPreview(text, event.isError);
        activity(`tool ${toolName} ${status}`);
        break;
      }
      case 'auto_retry_start': {
        const delay = typeof event.delayMs === 'number'
          ? Math.max(0, Math.round(event.delayMs / 1000))
          : 0;
        write(
          `[pi retry] attempt ${event.attempt}/${event.maxAttempts} in ${delay}s: ${
            singleLine(event.errorMessage ?? 'unknown error', 300)
          }`,
        );
        activity(`retry ${event.attempt}/${event.maxAttempts}`);
        break;
      }
      case 'auto_retry_end': {
        if (event.success) {
          write(`[pi retry] succeeded after ${event.attempt} attempt(s)`);
        } else {
          write(
            `[pi retry] failed after ${event.attempt} attempt(s): ${
              singleLine(event.finalError ?? 'unknown error', 300)
            }`,
          );
        }
        activity('retry finished');
        break;
      }
      case 'compaction_start': {
        write(`[pi compact] start reason=${singleLine(event.reason ?? 'unknown', 30)}`);
        activity('compaction');
        break;
      }
      case 'compaction_end': {
        const status = event.errorMessage ? 'failed' : event.aborted ? 'aborted' : 'ok';
        const error = event.errorMessage ? `: ${singleLine(event.errorMessage, 300)}` : '';
        write(
          `[pi compact] end ${status} reason=${singleLine(event.reason ?? 'unknown', 30)}${error}`,
        );
        activity('compaction finished');
        break;
      }
      case 'agent_settled': {
        if (event.aborted) {
          write('[pi settled] aborted');
          activity('aborted');
        }
        break;
      }
      default:
        break;
    }
  };

  const rl = createInterface({ input, crlfDelay: Infinity });
  armHeartbeat();
  for await (const line of rl) {
    if (!line.trim()) continue;
    let event;
    try {
      event = JSON.parse(line);
    } catch {
      write(`[pi raw] ${singleLine(line, 400)}`);
      activity('raw output');
      continue;
    }
    handleEvent(event);
  }
  clearTimeout(heartbeatTimer);
}

export async function formatStderr({
  input = process.stdin,
  output = process.stdout,
  env = process.env,
} = {}) {
  const { singleLine } = createSanitizer(env);
  const rl = createInterface({ input, crlfDelay: Infinity });
  for await (const line of rl) {
    if (!line.trim()) continue;
    output.write(`[pi stderr] ${singleLine(line, 500)}\n`);
  }
}

async function main() {
  if (process.argv.includes('--stderr')) {
    await formatStderr();
    return;
  }
  await formatEvents();
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  main().catch((error) => {
    process.stderr.write(
      `format-events: ${error instanceof Error ? error.stack ?? error.message : String(error)}\n`,
    );
    process.exitCode = 1;
  });
}
