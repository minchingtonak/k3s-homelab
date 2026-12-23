#!/usr/bin/env node
// Prepare bounded PR input and validate Pi's final reply without dependencies.
import { readFileSync, writeFileSync } from 'node:fs';

const fail = (message) => {
  throw new Error(`renovate-triage verdict: ${message}`);
};
const readJson = (path) => {
  try {
    return JSON.parse(readFileSync(path, 'utf8'));
  } catch (error) {
    fail(`${path}: ${error.message}`);
  }
};
const assertMetadata = (value) => {
  if (!value || typeof value !== 'object' || Array.isArray(value)) {
    fail('metadata is not an object');
  }
  if (!Number.isSafeInteger(value.number) || value.number < 1) fail('invalid PR number');
  if (typeof value.repo !== 'string' || !/^[A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+$/.test(value.repo)) {
    fail('invalid repository');
  }
  if (typeof value.base !== 'string' || !/^[A-Za-z0-9_.-]+$/.test(value.base)) {
    fail('invalid base branch');
  }
  if (!['k3s', 'hac', 'pac'].includes(value.profile)) fail('invalid repository profile');
  if (!/^[0-9a-f]{40}$/.test(value.head_sha)) fail('invalid head SHA');
  if (!['merge-now', 'read-first', 'hold'].includes(value.floor)) fail('invalid risk floor');
  for (const key of ['title', 'url', 'created_at']) {
    if (typeof value[key] !== 'string') fail(`invalid ${key}`);
  }
  if (typeof value.security !== 'boolean') fail('invalid security flag');
  if (!Number.isSafeInteger(value.policy_version) || value.policy_version < 1) {
    fail('invalid policy version');
  }
};
const checkedText = (value, name, max) => {
  if (typeof value !== 'string') fail(`${name} is not a string`);
  const text = value.trim();
  if (!text || text.length > max) fail(`${name} length must be 1-${max}`);
  if (/\u0000/.test(text)) fail(`${name} contains NUL`);
  return text;
};

const mode = process.argv[2];
if (mode === 'prepare') {
  const [, , , metadataPath, prPath, filesPath, outputPath] = process.argv;
  const metadata = readJson(metadataPath);
  const pr = readJson(prPath);
  const files = readJson(filesPath);
  assertMetadata(metadata);
  if (
    pr.number !== metadata.number
    || pr.head?.sha !== metadata.head_sha
    || pr.base?.ref !== metadata.base
    || pr.base?.repo?.full_name !== metadata.repo
  ) {
    fail('live PR repository/base/number/head changed after collection; refusing to triage');
  }
  if (!Array.isArray(files)) fail('files response is not an array');
  const body = typeof pr.body === 'string' ? pr.body : '';
  const { service_account: _serviceAccount, ...inputMetadata } = metadata;
  const input = {
    ...inputMetadata,
    labels: Array.isArray(pr.labels) ? pr.labels.map((label) => label.name) : [],
    body: body.slice(0, 12000),
    body_truncated: body.length > 12000,
    files: files.map((file) => file.filename),
    files_truncated: files.length === 100,
  };
  writeFileSync(outputPath, `${JSON.stringify(input, null, 2)}\n`, { mode: 0o600 });
} else if (mode === 'extract') {
  const [, , , eventsPath, inputPath, outputPath] = process.argv;
  const input = readJson(inputPath);
  assertMetadata(input);
  const lines = readFileSync(eventsPath, 'utf8').split('\n').filter(Boolean);
  const events = lines.map((line) => {
    try {
      return JSON.parse(line);
    } catch {
      fail('Pi emitted a non-JSON event line');
    }
  });
  const settled = events.findLast((event) => event.type === 'agent_settled');
  if (!settled || settled.aborted) fail('Pi did not settle normally');
  const finalMessage = events.findLast(
    (event) => event.type === 'message_end' && event.message?.role === 'assistant',
  )?.message;
  if (!finalMessage) fail('Pi emitted no final assistant message');
  const text = typeof finalMessage.content === 'string'
    ? finalMessage.content
    : (finalMessage.content || [])
      .filter((part) => part.type === 'text')
      .map((part) => part.text)
      .join('');
  const fenced = text.trim().match(/^```(?:json)?\s*\n([\s\S]*?)\n```$/);
  let verdict;
  try {
    verdict = JSON.parse(fenced ? fenced[1] : text.trim());
  } catch {
    fail('final assistant message was not one JSON object');
  }
  if (!verdict || typeof verdict !== 'object' || Array.isArray(verdict)) {
    fail('verdict is not an object');
  }
  if (verdict.schema_version !== 2) fail('unsupported schema_version');
  if (verdict.pr !== input.number || verdict.head_sha !== input.head_sha) {
    fail('verdict PR/head does not match its input');
  }
  if (!['merge-now', 'read-first', 'hold'].includes(verdict.verdict)) {
    fail('invalid verdict bucket');
  }
  const baseKeys = ['evidence', 'head_sha', 'pr', 'reason', 'schema_version', 'verdict'];
  const expectedKeys = verdict.verdict === 'hold'
    ? [...baseKeys, 'unblock_detail', 'unblock_kind'].sort()
    : baseKeys;
  if (JSON.stringify(Object.keys(verdict).sort()) !== JSON.stringify(expectedKeys)) {
    fail(`verdict keys must be exactly ${expectedKeys.join(',')}`);
  }
  const normalized = {
    schema_version: 2,
    pr: verdict.pr,
    head_sha: verdict.head_sha,
    verdict: verdict.verdict,
    reason: checkedText(verdict.reason, 'reason', 400),
    evidence: Array.isArray(verdict.evidence) ? verdict.evidence : fail('evidence is not an array'),
  };
  if (normalized.evidence.length < 1 || normalized.evidence.length > 4) {
    fail('evidence needs 1-4 entries');
  }
  normalized.evidence = normalized.evidence.map((entry, index) =>
    checkedText(entry, `evidence[${index}]`, 300)
  );
  if (verdict.verdict === 'hold') {
    if (
      !['repo-change', 'upstream', 'live-state', 'decision', 'not-worth'].includes(
        verdict.unblock_kind,
      )
    ) {
      fail('invalid unblock_kind');
    }
    normalized.unblock_kind = verdict.unblock_kind;
    normalized.unblock_detail = checkedText(verdict.unblock_detail, 'unblock_detail', 400);
  }
  writeFileSync(outputPath, `${JSON.stringify(normalized, null, 2)}\n`, { mode: 0o600 });
} else {
  fail('usage: verdict.mjs prepare|extract ...');
}
