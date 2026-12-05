import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs/promises';
import path from 'node:path';
import crypto from 'node:crypto';
import { fileURLToPath, pathToFileURL } from 'node:url';

const here = path.dirname(fileURLToPath(import.meta.url));
const browserSmokeDir = process.env.DANNY_BROWSER_SMOKE_DIR ?? path.resolve(here, '../../../../../00_Resources/tools/browser-smoke');
if (!path.isAbsolute(browserSmokeDir) || path.resolve(browserSmokeDir) !== browserSmokeDir || await fs.realpath(browserSmokeDir) !== browserSmokeDir) throw new Error('Noncanonical browser-smoke source directory');
const fixturePath = path.join(browserSmokeDir, 'test/fixture.mjs');
const fixtureSha256 = crypto.createHash('sha256').update(await fs.readFile(fixturePath)).digest('hex');
const { fixture, ownedProcess, testCacheRoot: owner } = await import(pathToFileURL(fixturePath).href);
const harness = path.join(browserSmokeDir, 'smoke.mjs');
const candidate = path.resolve(here, '../scripts/ship.ps1');
const old = process.env.DANNY_ROUTE_SMOKE_OLD_DRIVER;
if (old && (!path.isAbsolute(old) || path.resolve(old) !== old || await fs.realpath(old) !== old)) throw new Error('Noncanonical one-off baseline path');
const commit = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
const pins = [
  ['/usr/bin/node', '67ca5783febb8bf85736c79fcdd92c8d6d465a0eb2a082672bcdfa76a506751c'],
  ['/opt/microsoft/powershell/7/pwsh', '873de21f04b6a0269c220f9c8396ff5cd639e8deb058a32cc26df54b69bbff8d'],
  ...(old ? [[old, '708586284ba683864e78d5c621aa59d36b2e89f2b3be885b749e18938e03ef89']] : []),
];
async function assertPins() {
  for (const [file, sha] of pins) assert.equal(crypto.createHash('sha256').update(await fs.readFile(file)).digest('hex'), sha, file);
}
async function driverFixture(targetPath = '/') {
  const locked = await fixture({ targetPath });
  const strict = await fixture({ plain: true });
  return { ...locked, strictOrigin: strict.origin, strictRequests: strict.requests, async close() {
    await locked.close(); await strict.close();
  } };
}
async function invoke(driver, config, f, label, controls = {}) {
  await assertPins();
  const root = await fs.mkdtemp(path.join(owner, 'runtime/driver-'));
  await fs.mkdir(path.join(root, 'bin'));
  await fs.mkdir(path.join(root, 'tmp'));
  const bin = path.join(root, 'bin');
  const fake = await fs.readFile(path.join(here, 'route-policy-native.mjs'));
  // Every executable name visible to candidate driver resolves to the closed fake.
  for (const tool of ['git', 'node', 'pwsh', 'ssh', 'bash', 'sh', 'python', 'python3', 'deploy', 'taskkill.exe', 'ps', 'dt-job', 'claude', 'codex']) {
    await fs.writeFile(path.join(bin, tool), fake, { mode: 0o700 });
  }
  const routes = [f.origin + '/health', f.url, f.strictOrigin + '/health', f.strictOrigin + '/', f.strictOrigin + '/d/', f.strictOrigin + '/p/'];
  const policy = { kind: 'anonymous-locked-cc-v1', targetUrl: f.url };
  const cfg = { deployCommand: "throw 'synthetic deploy must never run'", prodCommitProbe: { command: `'${commit}'` }, smokeHarnessPath: harness, smokeRoutes: routes, ...config(policy, routes) };
  await fs.writeFile(path.join(root, 'dispatch.json'), JSON.stringify({ commit, harness, fixturePath, fixtureSha256, routes, policy }));
  await fs.writeFile(path.join(root, 'config.json'), JSON.stringify(cfg));
  const env = { ...process.env, PATH: bin, TMPDIR: path.join(root, 'tmp'), TMP: path.join(root, 'tmp'), TEMP: path.join(root, 'tmp'), RP_RUN_ROOT: root,
    DANNY_BROWSER_SMOKE_DIR: browserSmokeDir, DANNY_ROUTE_SMOKE_TEST_ROOT: owner, DT_WORKSPACE_ROOT: path.resolve(browserSmokeDir, '../../../..'), DT_BUILD_STATE_DIR: path.join(root, 'no-registry'), NO_COLOR: '1' };
  // PowerShell prepends PSHOME during startup: reset PATH after the pinned entry
  // starts, then call the unchanged stock script with only owned literal data.
  const psLiteral = value => "'" + value.replaceAll("'", "''") + "'";
  const bootstrap = `$ErrorActionPreference = 'Stop'
$env:PATH = ${psLiteral(bin)}
$selected = (Get-Command pwsh -CommandType Application -ErrorAction Stop).Source
if ($selected -cne ${psLiteral(path.join(bin, 'pwsh'))}) { throw 'Synthetic pwsh binding mismatch' }
$binding = [ordered]@{ effectivePath = $env:PATH; selectedPwsh = $selected; driver = ${psLiteral(driver)} }
[IO.File]::WriteAllText(${psLiteral(path.join(root, 'bootstrap-binding.json'))}, ($binding | ConvertTo-Json -Compress))
& ${psLiteral(driver)} -RepoRoot ${psLiteral(root)} -Branch main -ConfigPath ${psLiteral(path.join(root, 'config.json'))} -SkipGate -SkipDeploy -SkipPush -Json
exit $LASTEXITCODE`;
  const args = ['-NoProfile', '-NonInteractive', '-EncodedCommand', Buffer.from(bootstrap, 'utf16le').toString('base64')];
  const result = await ownedProcess('/opt/microsoft/powershell/7/pwsh', args, { root, env, ...controls });
  await fs.writeFile(path.join(root, 'driver-result.json'), JSON.stringify({ label, driver, args, ...result, requests: f.requests, strictRequests: f.strictRequests }, null, 2));
  const binding = JSON.parse(await fs.readFile(path.join(root, 'bootstrap-binding.json'), 'utf8'));
  assert.deepEqual(binding, { effectivePath: bin, selectedPwsh: path.join(bin, 'pwsh'), driver });
  const native = (await fs.readFile(path.join(root, 'native.jsonl'), 'utf8')).trim().split('\n').map(JSON.parse);
  let harnessRows = [];
  try { harnessRows = (await fs.readFile(path.join(root, 'harness.jsonl'), 'utf8')).trim().split('\n').map(JSON.parse); } catch (error) { if (error.code !== 'ENOENT') throw error; }
  return { ...result, summary: result.cancelled ? null : JSON.parse(result.stdout), native, harnessRows, routes, root };
}

test('DR01 real old stock forwarding red vs candidate forwarding green; all six routes retained', async t => {
  await fs.mkdir(path.join(owner, 'runtime'), { recursive: true });
  const f = await driverFixture();
  try {
    await t.test('OLD-RED one-off original stock driver', { skip: old ? false : 'DANNY_ROUTE_SMOKE_OLD_DRIVER absent; one-off baseline not requested' }, async () => {
      const red = await invoke(old, policy => ({ smokeRoutePolicies: [policy] }), f, 'old-forwarding-red');
      assert.equal(red.code, 1, red.stderr); assert.equal(red.summary.failed_step, 'smoke');
      assert.equal(red.harnessRows.length, 6); assert.deepEqual(red.summary.smoke.map(x => x.route), red.routes);
      assert(red.native.filter(x => x.tool === 'node').every(x => !x.args.includes('--route-policy-json')));
    });
    const green = await invoke(candidate, policy => ({ smokeRoutePolicies: [policy] }), f, 'new-forwarding-green');
    assert.equal(green.code, 0, green.stderr + green.stdout);
    assert.equal(green.harnessRows.length, 6); assert(green.summary.smoke.every(x => x.pass));
    assert.deepEqual(green.summary.smoke.map(x => x.route), green.routes);
    assert.equal(green.native.filter(x => x.tool === 'node' && x.args.includes('--route-policy-json')).length, 1);
    assert.deepEqual(green.summary.skipped.sort(), ['deploy', 'gate', 'merge', 'purge', 'push'].sort());
    const locked = green.harnessRows.map(x => JSON.parse(x.stdout)).find(x => x.policyEvidence);
    assert(locked.ok); assert(locked.consoleErrors.length > 0); assert.equal(locked.policyEvidence.probes.length, 0);
    assert.equal(green.native.filter(x => x.tool === 'pwsh').length, 1, 'only synthetic commit probe');
  } finally { await f.close(); }
});

test('DR02 candidate legacy default strict stays red; every configured route executes', async () => {
  await fs.mkdir(path.join(owner, 'runtime'), { recursive: true });
  const f = await driverFixture();
  try {
    const r = await invoke(candidate, () => ({}), f, 'candidate-default-strict');
    assert.equal(r.code, 1); assert.equal(r.summary.failed_step, 'smoke');
    assert.deepEqual(r.summary.smoke.map(x => x.route), r.routes); assert.equal(r.harnessRows.length, 6);
  } finally { await f.close(); }
});

test('DR03 malformed policy mappings fail before any harness/probe callee', async () => {
  await fs.mkdir(path.join(owner, 'runtime'), { recursive: true });
  const f = await driverFixture();
  try {
    for (const config of [p => ({ smokeRoutePolicies: [p, p] }), p => ({ smokeRoutePolicies: [{ ...p, extra: true }] }),
      p => ({ smokeRoutePolicies: [{ ...p, kind: 'unknown' }] }), p => ({ smokeRoutePolicies: [{ ...p, targetUrl: p.targetUrl + 'health' }] }),
      p => ({ smokeRoutePolicies: p }), () => ({ smokeRoutePolicies: null }), () => ({ smokeRoutePolicies: [null] })]) {
      const r = await invoke(candidate, config, f, 'malformed-mapping');
      assert.equal(r.code, 1, r.stdout); assert.equal(r.summary.failed_step, 'config');
      assert.equal(r.harnessRows.length, 0); assert(r.native.every(x => x.tool === 'git'));
    }
  } finally { await f.close(); }
});

test('DR04 closed fake rejects dot/parent/duplicate/escape/symlink and unknown argv before harness', async () => {
  await assertPins();
  await fs.mkdir(path.join(owner, 'runtime'), {recursive:true});
  const root = await fs.mkdtemp(path.join(owner, 'runtime/driver-'));
  const bin = path.join(root, 'bin');
  await fs.mkdir(bin); await fs.mkdir(path.join(root, 'tmp'));
  await fs.writeFile(path.join(bin, 'node'), await fs.readFile(path.join(here, 'route-policy-native.mjs')), {mode:0o700});
  const url = 'http://127.0.0.1:1/'; // invalid dispatches must never launch harness
  const policy = {kind:'anonymous-locked-cc-v1', targetUrl:url};
  await fs.writeFile(path.join(root, 'dispatch.json'), JSON.stringify({commit,harness,fixturePath,fixtureSha256,routes:[url,url],policy}));
  const prefix = [path.join(bin, 'node'), harness, '--url', url];
  const valid = path.join(root, 'tmp', 'dt-ship-20261203-120000-123', 'smoke');
  const symlink = path.join(root, 'tmp', 'dt-ship-20261203-120000-124');
  await fs.mkdir(path.join(root, 'symlink-target'));
  await fs.symlink(path.join(root, 'symlink-target'), symlink);
  const badPaths = [valid.replace('/smoke','/./smoke'), valid.replace('/smoke','/../smoke'),
    valid.replace('/smoke','//smoke'), root + '/tmp/dt-ship-x/../../../../outside/smoke',
    path.join(symlink, 'smoke')];
  const tails = [...badPaths.map(p => ['--out-dir',p]), ['--out-dir',valid,'--out-dir',valid],
    ['--unknown'], ['--out-dir',valid,'--route-policy-json','{}'], ['--out-dir',valid,'--no-screenshot']];
  const env = {...process.env, DANNY_BROWSER_SMOKE_DIR:browserSmokeDir, DANNY_ROUTE_SMOKE_TEST_ROOT:owner, RP_RUN_ROOT:root, TMPDIR:path.join(root,'tmp')};
  for (const tail of tails) {
    const r = await ownedProcess('/usr/bin/node', [...prefix,...tail], {root,env});
    assert.equal(r.code,97,r.stderr);
  }
  await assert.rejects(fs.stat(path.join(root,'harness.jsonl')), {code:'ENOENT'});
  assert.deepEqual(await fs.readdir(path.join(root,'symlink-target')), []);
});

test('DR05 explicit outer pwsh cancellation reaps recorded real detached Chromium and owns no foreign fixture', async () => {
  await fs.mkdir(path.join(owner, 'runtime'), {recursive:true});
  const f = await driverFixture();
  const controller = new AbortController();
  let browserSeen = false;
  try {
    const r = await invoke(candidate, p => ({smokeRoutePolicies:[p]}), f, 'cancel-outer-pwsh', {
      signal:controller.signal,
      onOwned(record) { if (record.rooted) { browserSeen = true; controller.abort(); } },
    });
    assert(browserSeen, 'cancel only after actual rooted Chromium is recorded');
    assert(r.cancelled); assert.equal(r.summary,null);
    const ledgers = (await fs.readdir(r.root)).filter(x => /^owned-/.test(x));
    assert(ledgers.length > 0);
    for (const file of ledgers) assert.deepEqual(JSON.parse(await fs.readFile(path.join(r.root,file),'utf8')).remaining, []);
    // Both separately owned HTTP fixtures remain usable until their own finally.
    const response = await fetch(f.strictOrigin + '/health');
    assert.equal(response.status,200);
  } finally { await f.close(); }
});

for (const targetPath of ['/d/', '/p/']) {
  test(`DR06 stock driver forwards exact ${targetPath} policy through closed native dispatch`, async () => {
    await fs.mkdir(path.join(owner, 'runtime'), { recursive: true });
    const f = await driverFixture(targetPath);
    try {
      const r = await invoke(candidate, p => ({ smokeRoutePolicies: [p] }), f, 'platform-' + targetPath[1]);
      assert.equal(r.code, 0, r.stderr + r.stdout);
      assert.deepEqual(r.summary.smoke.map(x => x.route), r.routes);
      assert.equal(r.harnessRows.length, 6);
      assert(r.summary.smoke.every(x => x.pass));
      const calls = r.native.filter(x => x.tool === 'node' && x.args.includes('--route-policy-json'));
      assert.equal(calls.length, 1);
      assert.equal(calls[0].args[2], f.url);
      assert.deepEqual(JSON.parse(calls[0].args.at(-1)), { kind: 'anonymous-locked-cc-v1', targetUrl: f.url });
      const locked = JSON.parse(r.harnessRows.find(x => x.route === f.url).stdout);
      assert.equal(locked.policyEvidence.originalLockedDOM.composite, true);
      assert(locked.policyEvidence.originalResponses.some(x => x.status === 401));
      assert(r.harnessRows.filter(x => x.route !== f.url).every(x => JSON.parse(x.stdout).policyEvidence === undefined));
    } finally { await f.close(); }
  });
}

test('DR07 nonliteral targets reject at config even when listed verbatim in smokeRoutes', async () => {
  await fs.mkdir(path.join(owner, 'runtime'), { recursive: true });
  const f = await driverFixture();
  try {
    for (const suffix of ['d', 'p', 'D/', 'P/', 'd/Child', 'p/Child', 'd/child', 'p/child',
      '/', 'd//', 'p//', '%64/', '%70/', 'd%2f', 'p%2F', 'd/../p/', 'd/*', 'p/*', 'd/?q=1', 'p/#x']) {
      const r = await invoke(candidate, (p, routes) => {
        const targetUrl = p.targetUrl + suffix;
        return { smokeRoutes: [...routes, targetUrl], smokeRoutePolicies: [{ ...p, targetUrl }] };
      }, f, 'nonliteral-target');
      assert.equal(r.code, 1, suffix + r.stdout);
      assert.equal(r.summary.failed_step, 'config');
      assert.equal(r.harnessRows.length, 0);
      assert(r.native.every(x => x.tool === 'git'));
    }
    for (const targetUrl of [f.origin.replace('http://', 'http://u:p@') + '/d/', f.origin + '/d/']) {
      const r = await invoke(candidate, p => ({ smokeRoutePolicies: [{ ...p, targetUrl }] }), f, 'credentials-or-unlisted');
      assert.equal(r.code, 1); assert.equal(r.summary.failed_step, 'config');
      assert.equal(r.harnessRows.length, 0); assert(r.native.every(x => x.tool === 'git'));
    }
  } finally { await f.close(); }
});
