'use strict';

// Runs scripts/sync.sh and the publishing gate (scripts/lib/validate.js) against a
// GitHub made of this file's fixtures. What is under test is the promise the App Store
// relies on (machbase/neo#1587): a version is published with what its package.json
// says, or not yet; never with "says nothing" because a read failed.
//
//   npm test                                  (needs yq and jq, like sync.sh itself)
//   SYNC_SH=/path/to/other/sync.sh npm test   (the same table on another revision)

const { test, before, after, beforeEach } = require('node:test');
const assert = require('node:assert/strict');
const { spawn } = require('node:child_process');
const fs = require('node:fs');
const http = require('node:http');
const os = require('node:os');
const path = require('node:path');

const SYNC_SH = process.env.SYNC_SH || path.join(__dirname, '..', 'sync.sh');
const VALIDATE = path.join(__dirname, '..', 'lib', 'validate.js');

const PKG = { minServerVersion: '8.7.0', maxServerVersion: '8.9.x', neoDependencies: { 'neo-pkg-core': '^1.0.0' }, neoTypes: ['app', 'library'] };
const ROW = { version: '1.0.0', minServer: '8.5.0', released_at: '2026-01-01T00:00:00Z' };
const NEW_ROW = { version: 'v1.1.0', minServer: '8.7.0', maxServer: '8.9.x', neoDependencies: { 'neo-pkg-core': '^1.0.0' }, released_at: '2026-02-01T00:00:00Z' };

let server;
let api;
let dir;
// path → { status, body } for whatever differs from a healthy GitHub
let broken;
// repo → { release, pkg }
let repos;

const answer = (url, raw) => {
    const [, repo, rest = ''] = url.pathname.match(/^\/repos\/machbase\/([^/]+)(\/.*)?$/) || [];
    const it = repos[repo];
    if (!it) return { status: 404 };
    if (rest === '') {
        return { status: 200, body: { description: `${repo} today`, default_branch: 'main', full_name: `machbase/${repo}`, html_url: `https://github.com/machbase/${repo}`, language: 'JS', license: null, stargazers_count: 0, forks_count: 0 } };
    }
    if (rest === '/releases/latest') return it.release ? { status: 200, body: { tag_name: it.release, published_at: NEW_ROW.released_at } } : { status: 404 };
    if (rest === '/contents/icon.svg') return { status: 200, body: { name: 'icon.svg' } };
    if (rest === '/contents/package.json' && it.pkg && url.searchParams.get('ref') === it.release) {
        const text = JSON.stringify(it.pkg);
        return { status: 200, body: raw ? text : { content: Buffer.from(text).toString('base64') } };
    }
    return { status: 404 };
};

before(async () => {
    server = http.createServer((req, res) => {
        const url = new URL(req.url, 'http://github');
        const { status, body = { message: 'x' }, cut } = broken[url.pathname] || answer(url, /raw/.test(req.headers.accept || ''));
        if (cut) return req.socket.destroy();
        res.writeHead(status, { 'content-type': 'application/json' });
        res.end(typeof body === 'string' ? body : JSON.stringify(body));
    });
    await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
    api = `http://127.0.0.1:${server.address().port}`;
});
after(() => server.close());

beforeEach(() => {
    dir = fs.mkdtempSync(path.join(os.tmpdir(), 'hub-sync-'));
    // the pauses between retries are not under test
    fs.writeFileSync(path.join(dir, 'sleep'), '#!/bin/sh\n', { mode: 0o755 });
    broken = {};
    repos = { 'neo-pkg-core': { release: '1.0.0', pkg: { minServerVersion: '8.5.0', neoTypes: ['library'] } }, 'neo-pkg-app': { release: 'v1.1.0', pkg: PKG } };
    yaml(['neo-pkg-core', 'neo-pkg-app']);
    publish([entry('neo-pkg-core', { neoTypes: ['library'] }), entry('neo-pkg-app', { neoTypes: ['app'] })]);
});

const file = (name) => path.join(dir, name);
const yaml = (names, extra = '') =>
    fs.writeFileSync(file('packages.yaml'), `packages:\n${names.map((n) => `  - name: ${n}\n    organization: machbase\n    repo: ${n}\n    experiment: false\n${extra}`).join('')}`);
const entry = (name, extra = {}) => ({ name, description: `${name} yesterday`, version: ROW.version, icon: 'https://example.com/icon.svg', experiment: false, released_at: ROW.released_at, versions: [ROW], ...extra });
const publish = (entries) => ['packages.json', 'packages-all.json'].forEach((f) => fs.writeFileSync(file(f), JSON.stringify(entries)));

const run = (cmd, args) =>
    new Promise((resolve) => {
        const env = { PATH: `${dir}:${process.env.PATH}`, HOME: dir, PACKAGES_YAML: file('packages.yaml'), OUTPUT_JSON: file('packages.json'), ALL_JSON: file('packages-all.json'), GH_API: api };
        const child = spawn(cmd, args, { env });
        let out = '';
        child.stdout.on('data', (d) => (out += d));
        child.stderr.on('data', (d) => (out += d));
        child.on('close', (code) => resolve({ code, out }));
    });

// One nightly run: sync, then the gate that decides whether the result is pushed.
const nightly = async () => {
    const sync = await run('bash', [SYNC_SH]);
    const gate = await run(process.execPath, [VALIDATE, file('packages.json')]);
    const published = JSON.parse(fs.readFileSync(file('packages.json'), 'utf8'));
    return { code: sync.code, out: sync.out, gate: gate.code, app: published.find((p) => p.name === 'neo-pkg-app'), core: published.find((p) => p.name === 'neo-pkg-core') };
};

test('a new release is published with what its package.json says', async () => {
    const { code, gate, app } = await nightly();
    assert.equal(code, 0);
    assert.equal(gate, 0);
    assert.deepEqual(app.versions, [NEW_ROW, ROW]);
    assert.equal(app.version, 'v1.1.0');
    assert.deepEqual(app.neoTypes, ['app', 'library']);
});

test('a release whose package.json is not there, or says nothing, is published saying nothing', async () => {
    for (const pkg of [undefined, {}]) {
        repos['neo-pkg-app'].pkg = pkg;
        publish([entry('neo-pkg-app')]);
        const { code, app } = await nightly();
        assert.equal(code, 0);
        assert.deepEqual(app.versions, [{ version: 'v1.1.0', minServer: '', released_at: NEW_ROW.released_at }, ROW]);
        assert.equal('neoTypes' in app, false);
    }
});

const PACKAGE_JSON = '/repos/machbase/neo-pkg-app/contents/package.json';
const RELEASE = '/repos/machbase/neo-pkg-app/releases/latest';
const REPO = '/repos/machbase/neo-pkg-app';

for (const [what, at, how] of [
    ['package.json answers 500', PACKAGE_JSON, { status: 500 }],
    ['package.json is rate limited', PACKAGE_JSON, { status: 403 }],
    ['package.json does not answer', PACKAGE_JSON, { cut: true }],
    ['package.json is not JSON', PACKAGE_JSON, { status: 200, body: '{"minServerVersion": ' }],
    ['the latest release answers 500', RELEASE, { status: 500 }],
    ['the latest release does not answer', RELEASE, { cut: true }],
    ['the repository is gone', REPO, { status: 404 }],
]) {
    test(`${what}: the package stays as it was published, the run says so, and the next run catches up`, async () => {
        broken[at] = how;
        const first = await nightly();
        assert.deepEqual(first.app, entry('neo-pkg-app', { neoTypes: ['app'] }));
        assert.equal(first.core.description, 'neo-pkg-core today', 'the other packages are refreshed');
        assert.equal(first.code, 2);
        assert.match(first.out, /WARNING[\s\S]*neo-pkg-app/);
        assert.equal(first.gate, 0);

        broken = {};
        const second = await nightly();
        assert.equal(second.code, 0);
        assert.deepEqual(second.app.versions, [NEW_ROW, ROW]);
        assert.deepEqual(second.app.neoTypes, ['app', 'library']);
    });

    test(`${what}, for a package never published: it is left out, and the others are still published`, async () => {
        publish([entry('neo-pkg-core')]);
        broken[at] = how;
        const { code, gate, app, core } = await nightly();
        assert.equal(app, undefined);
        assert.equal(core.description, 'neo-pkg-core today');
        assert.equal(code, 2);
        assert.equal(gate, 0);
    });
}

test('a file with two JSON documents in it is not JSON', async () => {
    broken[PACKAGE_JSON] = { status: 200, body: `${JSON.stringify(PKG)}\n${JSON.stringify(PKG)}` };
    const { code, app, core } = await nightly();
    assert.equal(code, 2);
    assert.deepEqual(app, entry('neo-pkg-app', { neoTypes: ['app'] }));
    assert.equal(core.description, 'neo-pkg-core today');
});

test('a package that leaves experiment mode with nothing published yet is left out until it can be read', async () => {
    publish([entry('neo-pkg-core'), entry('neo-pkg-app', { version: null, experiment: true, released_at: null, versions: [] })]);
    broken[PACKAGE_JSON] = { status: 500 };
    const first = await nightly();
    assert.equal(first.code, 2);
    assert.equal(first.gate, 0);
    assert.equal(first.app, undefined);
    assert.equal(first.core.description, 'neo-pkg-core today');

    broken = {};
    const second = await nightly();
    assert.equal(second.code, 0);
    assert.deepEqual(second.app.versions, [NEW_ROW]);
});

test('the package.json of the release is asked for by its tag, whatever is in the tag', async () => {
    repos['neo-pkg-app'].release = 'v1.1.0+site.2';
    const { code, app } = await nightly();
    assert.equal(code, 0);
    assert.deepEqual(app.versions, [{ ...NEW_ROW, version: 'v1.1.0+site.2' }, ROW]);
});

test('one failed answer is asked again, and is not a failure', async () => {
    let left = 1;
    Object.defineProperty(broken, PACKAGE_JSON, { get: () => (left-- > 0 ? { status: 502 } : undefined) });
    const { code, app } = await nightly();
    assert.equal(code, 0);
    assert.deepEqual(app.versions, [NEW_ROW, ROW]);
});

test('no release any more: what was published stays', async () => {
    repos['neo-pkg-app'].release = undefined;
    const { code, app } = await nightly();
    assert.equal(code, 0);
    assert.deepEqual(app.versions, [ROW]);
    assert.equal(app.version, ROW.version);
});

test('types written in packages.yaml win, and a published version then needs no package.json', async () => {
    yaml(['neo-pkg-app'], '    neoTypes: [app]\n');
    repos['neo-pkg-app'].release = ROW.version;
    broken[PACKAGE_JSON] = { status: 500 };
    const { code, app } = await nightly();
    assert.equal(code, 0);
    assert.deepEqual(app.neoTypes, ['app']);
    assert.deepEqual(app.versions, [ROW]);
});
