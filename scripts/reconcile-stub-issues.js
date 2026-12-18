#!/usr/bin/env node
/**
 * Reconcile open auto-priority stub issues with the current source tree.
 *
 * A stub issue is closeable only when its body carries a *stable* fingerprint
 * (`stub:<file>:<kind>:<hash>:<occurrence>`, introduced by #1358) and that
 * fingerprint is absent from a fresh `--scan-only` run. Legacy line-number
 * fingerprints are skipped: a marker that moved would otherwise look removed.
 *
 * Usage:
 *   node scripts/reconcile-stub-issues.js                 # dry run
 *   node scripts/reconcile-stub-issues.js --apply         # comment + close
 *   node scripts/reconcile-stub-issues.js --apply --max-close 10
 *
 * Environment:
 *   GITHUB_TOKEN          - required with --apply
 *   GITHUB_REPOSITORY     - owner/repo (default: origin remote)
 */

'use strict';

const fs = require('fs');
const os = require('os');
const path = require('path');
const { execFileSync } = require('child_process');

const ROOT = path.resolve(__dirname, '..');
const GENERATOR = path.join(__dirname, 'generate-priority-issues.js');
const STABLE_STUB_RE = /^stub:[^:]+:[^:]+:[0-9a-f]+:\d+$/;

function parseArgs(argv) {
  const args = {
    apply: false,
    maxClose: 25,
    includeCommented: false,
    repo: null,
  };
  for (let i = 0; i < argv.length; i++) {
    const a = argv[i];
    if (a === '--apply') args.apply = true;
    else if (a === '--dry-run') args.apply = false;
    else if (a === '--include-commented') args.includeCommented = true;
    else if (a === '--max-close') args.maxClose = parseInt(argv[++i], 10);
    else if (a === '--repo') args.repo = argv[++i];
    else if (a === '--help' || a === '-h') {
      console.log(fs.readFileSync(__filename, 'utf8').split('*/')[0].replace('/**', '').trim());
      process.exit(0);
    }
  }
  if (!Number.isFinite(args.maxClose) || args.maxClose < 0) {
    throw new Error('--max-close must be a non-negative integer');
  }
  return args;
}

function parseFingerprint(body) {
  const match = String(body || '').match(/- \*\*Fingerprint\*\*: `([^`]+)`/);
  return match ? match[1].trim() : null;
}

function isStableStubFingerprint(fingerprint) {
  return typeof fingerprint === 'string' && STABLE_STUB_RE.test(fingerprint);
}

function classifyStubIssue(issue, currentFingerprints, options = {}) {
  const fingerprint = parseFingerprint(issue.body);
  if (!fingerprint) return { action: 'skip', reason: 'no-fingerprint', fingerprint: null };
  if (!isStableStubFingerprint(fingerprint)) {
    return { action: 'skip', reason: 'legacy-fingerprint', fingerprint };
  }
  if (currentFingerprints.has(fingerprint)) {
    return { action: 'keep', reason: 'marker-present', fingerprint };
  }
  if ((issue.comments || 0) > 0 && !options.includeCommented) {
    return { action: 'skip', reason: 'has-comments', fingerprint };
  }
  if (!String(issue.body || '').includes('scripts/generate-priority-issues.js')) {
    return { action: 'skip', reason: 'not-generated', fingerprint };
  }
  return { action: 'close', reason: 'marker-absent', fingerprint };
}

function repoSlug(explicit) {
  if (explicit) return explicit;
  if (process.env.GITHUB_REPOSITORY) return process.env.GITHUB_REPOSITORY;
  const remote = execFileSync('git', ['remote', 'get-url', 'origin'], { cwd: ROOT, encoding: 'utf8' }).trim();
  const match = remote.match(/github\.com[:/]([^/]+)\/([^/]+?)(?:\.git)?$/);
  if (!match) throw new Error(`cannot derive owner/repo from origin remote: ${remote}`);
  return `${match[1]}/${match[2]}`;
}

function scanCurrentStubs() {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'crystalcog-stub-reconcile-'));
  const output = path.join(dir, 'findings.json');
  execFileSync(process.execPath, [GENERATOR, '--scan-only', '--output', output], {
    cwd: ROOT,
    encoding: 'utf8',
    env: { ...process.env, GITHUB_TOKEN: '' },
  });
  const findings = JSON.parse(fs.readFileSync(output, 'utf8')).findings || [];
  return new Set(
    findings
      .filter((finding) => finding.type === 'incomplete_stub' && isStableStubFingerprint(finding.fingerprint))
      .map((finding) => finding.fingerprint)
  );
}

async function github(pathname, token, options = {}) {
  const response = await fetch(`https://api.github.com${pathname}`, {
    ...options,
    headers: {
      Accept: 'application/vnd.github+json',
      Authorization: `Bearer ${token}`,
      'User-Agent': 'crystalcog-stub-reconciler',
      ...(options.headers || {}),
    },
  });
  if (!response.ok) {
    throw new Error(`${options.method || 'GET'} ${pathname} -> ${response.status}: ${await response.text()}`);
  }
  return response.status === 204 ? null : response.json();
}

async function listOpenStubIssues(repo, token) {
  const issues = [];
  for (let page = 1; ; page++) {
    const batch = await github(
      `/repos/${repo}/issues?state=open&labels=auto-priority,incomplete-stub&per_page=100&page=${page}`,
      token
    );
    issues.push(...batch.filter((issue) => !issue.pull_request));
    if (batch.length < 100) break;
  }
  return issues;
}

function closureComment(fingerprint, sha, now) {
  return [
    `The stub marker for this issue is no longer present on the current tree.`,
    ``,
    `\`scripts/generate-priority-issues.js --scan-only\` did not emit the stable fingerprint \`${fingerprint}\` at \`${sha}\` on ${now}. Closing as stale.`,
    ``,
    `Only stable fingerprints are reconciled; legacy line-number fingerprints are skipped so a moved marker is not mistaken for a removed one. Reopen if the marker still exists.`,
  ].join('\n');
}

async function main() {
  const args = parseArgs(process.argv.slice(2));
  const token = process.env.GITHUB_TOKEN;
  if (args.apply && !token) {
    throw new Error('GITHUB_TOKEN is required with --apply');
  }

  const repo = repoSlug(args.repo);
  const current = scanCurrentStubs();
  const issues = token ? await listOpenStubIssues(repo, token) : [];
  const classified = issues.map((issue) => ({ issue, ...classifyStubIssue(issue, current, args) }));
  const closeable = classified.filter((entry) => entry.action === 'close');
  const skipped = classified.filter((entry) => entry.action === 'skip');
  const reasonCounts = skipped.reduce((counts, entry) => {
    counts[entry.reason] = (counts[entry.reason] || 0) + 1;
    return counts;
  }, {});

  console.log('Stub issue reconciliation');
  console.log(`  repository: ${repo}`);
  console.log(`  current stable stubs: ${current.size}`);
  console.log(`  open stub issues: ${issues.length}`);
  console.log(`  closeable: ${closeable.length}`);
  console.log(`  skipped: ${JSON.stringify(reasonCounts)}`);
  console.log(`  mode: ${args.apply ? 'apply' : 'dry-run'}`);

  for (const entry of closeable.slice(0, args.maxClose)) {
    console.log(`  ${args.apply ? 'closing' : 'would close'} #${entry.issue.number} ${entry.fingerprint}`);
  }
  if (closeable.length > args.maxClose) {
    console.log(`  capped at ${args.maxClose}; ${closeable.length - args.maxClose} left for a later run`);
  }

  if (!args.apply) return;

  const sha = execFileSync('git', ['rev-parse', 'HEAD'], { cwd: ROOT, encoding: 'utf8' }).trim();
  const now = new Date().toISOString().slice(0, 10);
  for (const entry of closeable.slice(0, args.maxClose)) {
    await github(`/repos/${repo}/issues/${entry.issue.number}/comments`, token, {
      method: 'POST',
      body: JSON.stringify({ body: closureComment(entry.fingerprint, sha, now) }),
    });
    await github(`/repos/${repo}/issues/${entry.issue.number}`, token, {
      method: 'PATCH',
      body: JSON.stringify({ state: 'closed', state_reason: 'not_planned' }),
    });
    console.log(`  closed #${entry.issue.number}`);
  }
}

if (require.main === module) {
  main().catch((error) => {
    console.error(error.message || error);
    process.exit(1);
  });
}

module.exports = {
  parseFingerprint,
  isStableStubFingerprint,
  classifyStubIssue,
};
