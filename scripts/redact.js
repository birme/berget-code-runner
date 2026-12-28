#!/usr/bin/env node
// Masks credentials in the runner's own log output. One printed line stays one
// line, and a line without a credential is passed through byte for byte.
//
//   redact.js                    stdin -> stdout
//   redact.js --config           same, for a raw config service answer
//   redact.js --run -- cmd ...   run cmd, mask its stdout and stderr, exit with its status
//   redact.js --run-stderr -- cmd ...   as --run, but leave stdout to the caller
//
// Known values are read from the environment when the process starts, so start
// it after the variables are set.

'use strict';

const fs = require('fs');
const os = require('os');

const REDACTED = '[REDACTED]';

/** Credential variables of the runners. */
const CREDENTIAL_VARS = [
  'ANTHROPIC_API_KEY',
  'CLAUDE_CODE_OAUTH_TOKEN',
  'CODEX_API_KEY',
  'OPENAI_API_KEY',
  'BERGET_API_KEY',
  'GIT_TOKEN',
  'GITHUB_TOKEN',
  'GH_TOKEN',
  'GIT_TOKEN_REFRESH',
  'OSC_ACCESS_TOKEN',
  'CONFIG_API_KEY'
];

/** Run settings that stay readable even when the config service provides them. */
const NOT_SECRET_VARS = new Set([
  'SOURCE_URL',
  'GITHUB_URL',
  'PROMPT',
  'MODEL',
  'SUB_PATH',
  'CONFIG_SVC',
  'OSC_ENV',
  'OSC_MCP_URL',
  'BERGET_BASE_URL'
]);

const MIN_SECRET_LENGTH = 8;
/** A credential shorter than this is too likely to be an ordinary word. */
const MIN_WORD_LENGTH = 4;

// The shapes below are the ones the platform masks when a run log is read.
// Two differences from those: a token is also found right after an escape
// ("\n", "\t") or a colour code, and "[Bearer x]" masks x.
const CREDENTIAL_HEADER =
  /((?<![A-Za-z0-9_](?<!\\[nrt])(?<!\[[0-9;]{0,16}m))(?:authorization|x-pat-jwt|x-jwt)(?:\\*["'])?[ \t]*:[ \t]*(?:\\*["'`\[(])*(?:(?:bearer|basic|token)[ \t]+)?)(?!(?:bearer|basic|token)(?![^\s"'`\\,;]))(?!\$|\{\{|\[|\()[^\s"'`\\,;\])]+/gi;
const GITHUB_TOKEN =
  /(?<![A-Za-z0-9](?<!\\[nrt])(?<!\[[0-9;]{0,16}m))(?:ghs_[A-Za-z0-9_-]{16,}(?:\.[A-Za-z0-9_-]+)*|gh[pour]_[A-Za-z0-9]{16,}|github_pat_[A-Za-z0-9_]{22,})/g;
// Anchored on "://": matching the whole scheme backtracks quadratically. The
// password may hold "@" or be empty, and ends where the authority ends.
const URL_PASSWORD = /(?<=[a-z0-9+.-]:\/\/)[^\s/@:"'`<>?#]*:[^\s/"'`<>?#]*@/gi;
const HTTP_TOKEN_USERINFO =
  /\b(https?:\/\/)(?!\$|\{\{|\[REDACTED\])[^\s/@:"'`<>?#]+@/gi;

/** Masks JWT shaped strings in one pass, without backtracking. */
function maskJwts(line) {
  return line.replace(/[\w.-]+/g, (run) => {
    const parts = run.split('.');
    const out = [];
    for (let i = 0; i < parts.length; i++) {
      const match = /eyJ/.exec(parts[i]);
      if (
        match &&
        parts[i].length - match.index >= 'eyJ'.length + 8 &&
        (parts[i + 1] || '').length >= 8 &&
        (parts[i + 2] || '').length >= 8
      ) {
        out.push(parts[i].slice(0, match.index) + REDACTED);
        i += 2;
      } else {
        out.push(parts[i]);
      }
    }
    return out.join('.');
  });
}

function escapeRegExp(value) {
  return value.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
}

/**
 * encoding 'latin1' is for streams read byte by byte, 'utf8' for decoded text.
 */
function createRedactor(env = process.env, encoding = 'utf8') {
  const values = new Set();
  const add = (value, minLength) => {
    if (!value) return;
    const lines = String(value).split(/\r?\n/);
    for (const line of lines) {
      const part = lines.length > 1 ? line.trim() : line;
      if (part.trim().length < (lines.length > 1 ? MIN_SECRET_LENGTH : minLength)) continue;
      // also the form the value has inside a JSON string
      for (const form of [part, JSON.stringify(part).slice(1, -1)]) {
        values.add(Buffer.from(form, 'utf8').toString(encoding));
      }
    }
  };

  let matcher;
  const rebuild = () => {
    if (values.size === 0) return;
    const alternatives = [...values]
      .sort((a, b) => b.length - a.length)
      .map((v) =>
        v.length >= MIN_SECRET_LENGTH
          ? escapeRegExp(v)
          : `(?<![A-Za-z0-9_])${escapeRegExp(v)}(?![A-Za-z0-9_])`
      );
    matcher = new RegExp(alternatives.join('|'), 'g');
  };

  for (const name of CREDENTIAL_VARS) add(env[name], MIN_WORD_LENGTH);
  for (const value of (env.RUNNER_MASK_EXTRA || '').split('\n')) add(value, MIN_WORD_LENGTH);
  for (const name of (env.RUNNER_CONFIG_VARS || '').split(/\s+/)) {
    if (name && !NOT_SECRET_VARS.has(name)) add(env[name], MIN_SECRET_LENGTH);
  }
  rebuild();

  // The token file is rewritten during long runs; older tokens stay masked.
  let tokenFileSeen = 0;
  const readTokenFile = () => {
    if (!env.GIT_TOKEN_FILE) return;
    try {
      const { mtimeMs } = fs.statSync(env.GIT_TOKEN_FILE);
      if (mtimeMs === tokenFileSeen) return;
      tokenFileSeen = mtimeMs;
      add(fs.readFileSync(env.GIT_TOKEN_FILE, 'utf8').trim(), MIN_WORD_LENGTH);
      rebuild();
    } catch {
      // no token file (yet)
    }
  };

  const redactLine = (line) => {
    let out = matcher ? line.replace(matcher, REDACTED) : line;
    out = out
      .replace(CREDENTIAL_HEADER, `$1${REDACTED}`)
      .replace(URL_PASSWORD, `${REDACTED}@`)
      .replace(HTTP_TOKEN_USERINFO, `$1${REDACTED}@`)
      .replace(GITHUB_TOKEN, REDACTED);
    return maskJwts(out);
  };

  return (text) => {
    readTokenFile();
    return String(text).split('\n').map(redactLine).join('\n');
  };
}

/**
 * A raw config service answer holds values that were never loaded, so they are
 * not known yet: mask every exported value and every secret looking assignment.
 */
function createConfigRedactor(redact) {
  let inQuote = false;
  const trackQuotes = (text) => {
    for (let i = 0; i < text.length; i++) {
      if (inQuote) inQuote = text[i] !== "'";
      else if (text[i] === '\\') i++;
      else if (text[i] === "'") inQuote = true;
    }
  };
  return (line) => {
    if (inQuote) {
      trackQuotes(line);
      return REDACTED;
    }
    const exported = /^(.*?\bexport\s+[^=\s]+=)(.+)$/.exec(line);
    if (exported) {
      trackQuotes(exported[2]);
      return redact(exported[1]) + REDACTED;
    }
    return redact(line).replace(
      /((?:token|key|secret|password|passwd|credential)[A-Za-z0-9_]{0,40}["']?[ \t]*[:=][ \t]*["']?)(?!\[REDACTED\])[^\s"',}]+/gi,
      `$1${REDACTED}`
    );
  };
}

/** Feeds `input` to `output` one masked line at a time. */
function pipeLines(input, output, redact) {
  let pending = '';
  input.setEncoding('latin1');
  input.on('data', (chunk) => {
    const lines = (pending + chunk).split('\n');
    pending = lines.pop();
    if (lines.length) output.write(lines.map((l) => redact(l) + '\n').join(''), 'latin1');
  });
  const flush = () => {
    if (pending) output.write(redact(pending), 'latin1');
    pending = '';
  };
  input.on('end', flush);
  return flush;
}

/** How long to wait for output after the command has exited. */
const DRAIN_MS = 2000;

function run(command, args, maskStdout, redact) {
  const { spawn } = require('child_process');
  const env = { ...process.env };
  delete env.RUNNER_MASK_EXTRA;
  const child = spawn(command, args, {
    env,
    stdio: ['inherit', maskStdout ? 'pipe' : 'inherit', 'pipe']
  });
  const flushers = [pipeLines(child.stderr, process.stderr, redact)];
  if (maskStdout) flushers.push(pipeLines(child.stdout, process.stdout, redact));

  for (const signal of ['SIGINT', 'SIGTERM', 'SIGHUP']) {
    process.on(signal, () => child.kill(signal));
  }

  let status = 0;
  let finished = false;
  let timer;
  const finish = () => {
    if (finished) return;
    finished = true;
    clearTimeout(timer);
    for (const flush of flushers) flush();
    // exit only once both streams have taken what was written
    process.stdout.write('', () => process.stderr.write('', () => process.exit(status)));
  };

  child.on('error', (err) => {
    process.stderr.write(`${command}: ${err.message}\n`);
    status = err.code === 'ENOENT' ? 127 : 126;
    finish();
  });
  child.on('exit', (code, signal) => {
    status = signal ? 128 + os.constants.signals[signal] : code;
    // a background process may keep the pipes open
    timer = setTimeout(finish, DRAIN_MS);
  });
  child.on('close', finish);
}

function main(argv) {
  const redact = createRedactor(process.env, 'latin1');
  for (const stream of [process.stdout, process.stderr]) stream.on('error', () => {});

  if (argv[0] === '--run' || argv[0] === '--run-stderr') {
    const [command, ...args] = argv.slice(argv.indexOf('--') + 1);
    run(command, args, argv[0] === '--run', redact);
    return;
  }
  const lineRedact = argv[0] === '--config' ? createConfigRedactor(redact) : redact;
  pipeLines(process.stdin, process.stdout, lineRedact);
}

module.exports = { createRedactor, createConfigRedactor };

if (require.main === module) main(process.argv.slice(2));
