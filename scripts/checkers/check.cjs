// qark syntax checker: reads [{"name","text"}] as json on stdin, compiles each text
// without running it, and prints [{"ok"} | {"ok":false,"line","col","msg"}] in order.
// with --serve [idle_seconds] it answers one json line per request line, and exits
// when stdin closes or when no request arrives for idle_seconds.
// Installed as check.cjs so Node always loads this helper as CommonJS even when the
// target workspace or an ancestor directory has package.json with "type": "module".
'use strict';
const vm = require('vm');
const fs = require('fs');
const os = require('os');
const path = require('path');
const moduleApi = require('module');
const { spawnSync } = require('child_process');

const origEmitWarning = process.emitWarning;
process.emitWarning = function (warning, type, ...rest) {
  if (type === 'ExperimentalWarning' || (warning && warning.name === 'ExperimentalWarning')) return;
  return origEmitWarning.call(process, warning, type, ...rest);
};

const WORKSPACE_ROOT = path.resolve(__dirname, '../..');

function lineCount(text) {
  const n = text.split('\n').length;
  return text.endsWith('\n') ? n - 1 : n;
}

function normKey(p) {
  const resolved = path.normalize(path.resolve(p));
  return process.platform === 'win32' ? resolved.toLowerCase() : resolved;
}

function parseDiag(raw, text, lineOffset) {
  const lines = String(raw || '').split(/\r?\n/);
  const first = lines[0] || '';
  const m = /:(\d+)\s*$/.exec(first);
  let line = 0;
  if (m) {
    const rawLine = Number(m[1]) + (lineOffset || 0);
    line = Math.max(1, Math.min(rawLine, Math.max(1, lineCount(text))));
  }
  let col = 0;
  for (let i = 1; i < Math.min(lines.length, 6); i++) {
    const cm = /^(\s*)\^+\s*$/.exec(lines[i]);
    if (cm) {
      col = cm[1].length + 1;
      break;
    }
  }
  const errLine = lines.find((l) => /(SyntaxError|ReferenceError|TypeError|Error):/.test(l));
  const msg = errLine ? errLine.trim() : 'syntax error';
  return { ok: false, line, col, msg };
}

function resolvePackageMode(relName, wsRoot, pkgMap) {
  const baseRoot = wsRoot || WORKSPACE_ROOT;
  let dir = path.dirname(path.resolve(baseRoot, relName || 'index.js'));
  while (true) {
    const pkgPath = path.join(dir, 'package.json');
    const key = normKey(pkgPath);
    let raw = null;
    let found = false;
    if (pkgMap && pkgMap.has(key)) {
      const ov = pkgMap.get(key);
      if (!ov.deleted) {
        raw = String(ov.text || '');
        found = true;
      }
    } else if (fs.existsSync(pkgPath)) {
      try {
        raw = fs.readFileSync(pkgPath, 'utf8');
        found = true;
      } catch (_) {
        return { mode: 'invalid', msg: 'SyntaxError: Unable to read package.json' };
      }
    }
    if (found) {
      if (typeof raw === 'string' && raw.charCodeAt(0) === 0xfeff) {
        raw = raw.slice(1);
      }
      let pkg;
      try {
        pkg = JSON.parse(raw);
      } catch (e) {
        return { mode: 'invalid', msg: 'SyntaxError: Invalid package.json (' + (e && e.message ? e.message : 'malformed JSON') + ')' };
      }
      if (!pkg || typeof pkg !== 'object' || Array.isArray(pkg)) {
        return { mode: 'invalid', msg: 'SyntaxError: Invalid package.json root' };
      }
      if (pkg.type === undefined) {
        return { mode: 'untyped', pkgText: raw };
      }
      if (typeof pkg.type !== 'string') {
        return { mode: 'invalid', msg: 'SyntaxError: Invalid package.json "type" value' };
      }
      if (pkg.type === 'module') {
        return { mode: 'module' };
      }
      if (pkg.type === 'commonjs') {
        return { mode: 'commonjs' };
      }
      return { mode: 'untyped', pkgText: raw };
    }
    if (path.basename(dir).toLowerCase() === 'node_modules') break;
    const parent = path.dirname(dir);
    if (!parent || parent === dir) break;
    dir = parent;
  }
  return { mode: 'untyped', pkgText: '{}' };
}

function checkModule(name, text) {
  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'qark-esm-'));
  try {
    try {
      fs.chmodSync(tmpDir, 0o700);
    } catch (_) {}
    const tmpFile = path.join(tmpDir, 'candidate.mjs');
    fs.writeFileSync(tmpFile, text, { encoding: 'utf8', mode: 0o600, flag: 'wx' });
    const r = spawnSync(process.execPath, ['--check', tmpFile], { encoding: 'utf8' });
    if (r.status === 0) return { ok: true };
    return parseDiag(r.stderr || r.stdout, text, 0);
  } finally {
    fs.rmSync(tmpDir, { recursive: true, force: true });
  }
}

function checkUntypedJS(name, text, pkgText) {
  const cjsRes = checkCommonJS(name, text);
  if (cjsRes.ok) return cjsRes;
  const esmRes = checkModule(name, text);
  if (!esmRes.ok) return esmRes;
  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'qark-js-'));
  try {
    try {
      fs.chmodSync(tmpDir, 0o700);
    } catch (_) {}
    const pkgFile = path.join(tmpDir, 'package.json');
    fs.writeFileSync(pkgFile, pkgText || '{}', { encoding: 'utf8', mode: 0o600, flag: 'wx' });
    const tmpFile = path.join(tmpDir, 'candidate.js');
    fs.writeFileSync(tmpFile, text, { encoding: 'utf8', mode: 0o600, flag: 'wx' });
    const r = spawnSync(process.execPath, ['--check', tmpFile], { encoding: 'utf8' });
    if (r.status === 0) return { ok: true };
    return parseDiag(r.stderr || r.stdout, text, 0);
  } finally {
    fs.rmSync(tmpDir, { recursive: true, force: true });
  }
}

function checkCommonJS(name, text) {
  try {
    new vm.Script(
      '(function (exports, require, module, __filename, __dirname) {\n' + text + '\n});',
      { filename: name }
    );
    return { ok: true };
  } catch (e) {
    return parseDiag(e && e.stack, text, -1);
  }
}

function checkTypeScript(name, text, wsRoot, pkgMap) {
  if (typeof moduleApi.stripTypeScriptTypes !== 'function') {
    return { ok: false, line: 1, col: 1, msg: 'TypeScript type stripping unavailable in current Node runtime' };
  }
  let stripped;
  try {
    stripped = moduleApi.stripTypeScriptTypes(text, { mode: 'strip' });
  } catch (e) {
    const loc = e && e.stack ? parseDiag(e.stack, text, 0) : { ok: false, line: 1, col: 1, msg: 'SyntaxError' };
    return { ok: false, line: loc.line || 1, col: loc.col || 1, msg: (e && e.message) ? String(e.message) : loc.msg };
  }
  if (/\.mts$/i.test(name)) return checkModule(name, stripped);
  if (/\.cts$/i.test(name)) return checkCommonJS(name, stripped);
  const pkgMode = resolvePackageMode(name, wsRoot, pkgMap);
  if (pkgMode.mode === 'invalid') return { ok: false, line: 1, col: 1, msg: pkgMode.msg };
  if (pkgMode.mode === 'module') return checkModule(name, stripped);
  if (pkgMode.mode === 'commonjs') return checkCommonJS(name, stripped);
  return checkUntypedJS(name, stripped, pkgMode.pkgText);
}

function check(name, source, wsRoot, pkgMap) {
  let text = String(source || '');
  if (text.startsWith('#!')) text = '//' + text.slice(2);
  if (/\.(?:ts|mts|cts)$/i.test(name)) {
    return checkTypeScript(name, text, wsRoot, pkgMap);
  }
  if (/\.cjs$/i.test(name)) {
    return checkCommonJS(name, text);
  }
  if (/\.mjs$/i.test(name)) {
    return checkModule(name, text);
  }
  const pkgMode = resolvePackageMode(name, wsRoot, pkgMap);
  if (pkgMode.mode === 'invalid') {
    return { ok: false, line: 1, col: 1, msg: pkgMode.msg };
  }
  if (pkgMode.mode === 'module') {
    return checkModule(name, text);
  }
  if (pkgMode.mode === 'commonjs') {
    return checkCommonJS(name, text);
  }
  return checkUntypedJS(name, text, pkgMode.pkgText);
}

function buildPkgMap(files, wsRoot) {
  const map = new Map();
  if (!Array.isArray(files) || files.length === 0) return map;
  const first = files[0];
  if (first && Array.isArray(first.packages)) {
    for (const p of first.packages) {
      const pkgRel = p && (typeof p.name === 'string' ? p.name : typeof p.path === 'string' ? p.path : null);
      if (pkgRel) {
        const full = path.resolve(wsRoot, pkgRel);
        map.set(normKey(full), { deleted: Boolean(p.deleted), text: p.text || '' });
      }
    }
  }
  for (const f of files) {
    if (f && typeof f.name === 'string' && /(^|[\\/])package\.json$/i.test(f.name)) {
      const full = path.resolve(wsRoot, f.name);
      map.set(normKey(full), { deleted: Boolean(f.deleted), text: f.text || '' });
    }
  }
  return map;
}

function answer(raw) {
  const files = JSON.parse(raw);
  const wsRoot =
    Array.isArray(files) && files.length > 0 && files[0] && typeof files[0].root === 'string' && files[0].root
      ? path.resolve(files[0].root)
      : WORKSPACE_ROOT;
  const pkgMap = buildPkgMap(files, wsRoot);
  return JSON.stringify(files.map((f) => check(f.name, f.text, wsRoot, pkgMap)));
}

const serveAt = process.argv.indexOf('--serve');
if (serveAt >= 0) {
  const idle = Number(process.argv[serveAt + 1]) || 0;
  let timer = null;
  const arm = () => {
    if (idle > 0) {
      timer = setTimeout(() => process.exit(0), idle * 1000);
      timer.unref();
    }
  };
  const rl = require('readline').createInterface({ input: process.stdin, crlfDelay: Infinity });
  rl.on('line', (line) => {
    clearTimeout(timer);
    if (line.trim()) process.stdout.write(answer(line) + '\n');
    arm();
  });
  rl.on('close', () => process.exit(0));
  arm();
} else {
  const chunks = [];
  process.stdin.on('data', (c) => chunks.push(c));
  process.stdin.on('end', () => process.stdout.write(answer(Buffer.concat(chunks).toString('utf8'))));
}
