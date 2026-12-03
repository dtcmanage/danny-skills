#!/usr/bin/node
// Closed native dispatch used only by route-policy.test.mjs. Never fall through.
import fs from 'node:fs';
import path from 'node:path';
import crypto from 'node:crypto';
import { homedir } from 'node:os';
import { pathToFileURL } from 'node:url';

const root = process.env.RP_RUN_ROOT;
const cache = process.env.DANNY_ROUTE_SMOKE_TEST_ROOT ?? path.join(homedir(), '.cache/danny-browser-smoke/route-policy');
if (!path.isAbsolute(cache) || path.resolve(cache) !== cache) throw new Error('Noncanonical test cache root');
const owner = path.join(cache, 'runtime/driver-');
if (!root?.startsWith(owner) || !/^[A-Za-z0-9]+$/.test(root.slice(owner.length)) || path.resolve(root) !== root || fs.realpathSync(root) !== root) throw new Error('Unowned fake dispatch root');
const pin = JSON.parse(fs.readFileSync(path.join(root, 'dispatch.json'), 'utf8'));
// The copied fake receives exact source locators as controlled invocation data.
const source = process.env.DANNY_BROWSER_SMOKE_DIR;
if (!source || !path.isAbsolute(source) || path.resolve(source) !== source || fs.realpathSync(source) !== source ||
    pin.fixturePath !== path.join(source, 'test/fixture.mjs') || fs.realpathSync(pin.fixturePath) !== pin.fixturePath || pin.harness !== path.join(source, 'smoke.mjs') ||
    !/^[a-f0-9]{64}$/.test(pin.fixtureSha256) || crypto.createHash('sha256').update(fs.readFileSync(pin.fixturePath)).digest('hex') !== pin.fixtureSha256) throw new Error('Unpinned fixture/harness locator');
const { ownedProcess } = await import(pathToFileURL(pin.fixturePath).href);
const args = process.argv.slice(2);
const tool = path.basename(process.argv[1]);
const record = { tool, args };
fs.appendFileSync(path.join(root, 'native.jsonl'), JSON.stringify(record) + '\n');
const same = expected => JSON.stringify(args) === JSON.stringify(expected);
function fail() { console.error('Unknown synthetic native dispatch: ' + JSON.stringify(record)); process.exit(97); }

if (tool === 'git') {
  const prefix = ['-C', root];
  if (same([...prefix, 'rev-parse', '--is-inside-work-tree'])) console.log('true');
  else if (same([...prefix, 'worktree', 'list', '--porcelain'])) console.log(`worktree ${root}\nHEAD ${pin.commit}\nbranch refs/heads/main\n`);
  else if (same([...prefix, 'rev-parse', '--abbrev-ref', 'HEAD'])) console.log('main');
  else if (same([...prefix, 'status', '--porcelain'])) console.log('');
  else if (same([...prefix, 'rev-parse', 'main'])) console.log(pin.commit);
  else fail();
} else if (tool === 'pwsh') {
  if (args.length !== 4 || args[0] !== '-NoProfile' || args[1] !== '-NonInteractive' || args[2] !== '-EncodedCommand' ||
      Buffer.from(args[3], 'base64').toString('utf16le') !== `'${pin.commit}'`) fail();
  console.log(pin.commit);
} else if (tool === 'node') {
  // Old driver forwards only URL; new driver adds owned output and optional policy.
  if (args[0] !== pin.harness || args[1] !== '--url' || !pin.routes.includes(args[2])) fail();
  const url = args[2];
  let i = 3;
  const forwarded = args.slice();
  if (args[i] === '--out-dir') {
    const out = args[i + 1];
    const prefix = root + '/tmp/';
    if (!out?.startsWith(prefix) || !/^dt-ship-[0-9]{8}-[0-9]{6}-[0-9]+\/smoke$/.test(out.slice(prefix.length)) || path.resolve(out) !== out) fail();
    // Reject symlinks at every existing component, including the final output.
    let component = '/';
    for (const part of out.split('/').filter(Boolean)) {
      component = path.join(component, part);
      try { if (fs.lstatSync(component).isSymbolicLink()) fail(); }
      catch (e) { if (e.code !== 'ENOENT') throw e; }
    }
    i += 2;
  } else {
    if (args.length !== 3) fail();
    const out = path.join(root, 'old-driver-output');
    try { if (fs.lstatSync(out).isSymbolicLink()) fail(); } catch (e) { if (e.code !== 'ENOENT') throw e; }
    forwarded.push('--out-dir', out);
  }
  if (args[i] === '--route-policy-json') {
    if (url !== pin.routes[1] || args[i + 1] !== JSON.stringify(pin.policy)) fail();
    i += 2;
  }
  if (i !== args.length) fail();
  const child = await ownedProcess('/usr/bin/node', forwarded, { root, env: process.env });
  fs.appendFileSync(path.join(root, 'harness.jsonl'), JSON.stringify({ route: url, status: child.code, stdout: child.stdout, stderr: child.stderr, cancelled: child.cancelled }) + '\n');
  process.stdout.write(child.stdout ?? ''); process.stderr.write(child.stderr ?? '');
  process.exit(child.code ?? 98);
} else fail();
