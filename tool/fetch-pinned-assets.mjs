// Downloads the pinned Mihomo kernel and region-data snapshot for 云弦.
// Usage:
//   node tool/fetch-pinned-assets.mjs
//   node tool/fetch-pinned-assets.mjs --mirror=https://gh-proxy.com/
//   node tool/fetch-pinned-assets.mjs --only=core|geo
//
// Every artifact is verified against the SHA-256 recorded in
// client/assets/core/manifest.json before it is installed. The mirror only
// changes where bytes come from; it never changes what is accepted.
import { createHash } from 'node:crypto';
import { copyFileSync, createWriteStream, existsSync, mkdirSync, readFileSync, readdirSync, renameSync, rmSync, statSync, writeFileSync, createReadStream } from 'node:fs';
import { get } from 'node:https';
import { spawnSync } from 'node:child_process';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

const root = resolve(dirname(fileURLToPath(import.meta.url)), '..');
const coreDir = join(root, 'client', 'assets', 'core');
const geoDir = join(coreDir, 'geodata');
const manifest = JSON.parse(readFileSync(join(coreDir, 'manifest.json'), 'utf8'));
const args = process.argv.slice(2);
const mirror = (args.find((a) => a.startsWith('--mirror=')) ?? '--mirror=').slice('--mirror='.length);
const only = (args.find((a) => a.startsWith('--only=')) ?? '--only=').slice('--only='.length);
const cache = join(root, '.cache', 'pinned-assets');
mkdirSync(cache, { recursive: true });

// Temp cache and the repository can live on different Windows volumes, where
// rename() returns EXDEV. Move by copy + delete in that case.
function moveIntoPlace(from, to) {
  try {
    renameSync(from, to);
  } catch (error) {
    if (error.code !== 'EXDEV') throw error;
    copyFileSync(from, to);
    rmSync(from, { force: true });
  }
}
mkdirSync(geoDir, { recursive: true });

function sha256File(path) {
  return new Promise((ok, fail) => {
    const hash = createHash('sha256');
    createReadStream(path).on('data', (d) => hash.update(d)).on('end', () => ok(hash.digest('hex'))).on('error', fail);
  });
}

function request(url, headers, redirects = 0) {
  return new Promise((ok, fail) => {
    const req = get(url, { headers: { 'User-Agent': 'yunxian-asset-fetch', ...headers }, timeout: 30000 }, (res) => {
      if (res.statusCode >= 300 && res.statusCode < 400 && res.headers.location) {
        res.resume();
        if (redirects > 6) return fail(new Error('too many redirects'));
        const next = new URL(res.headers.location, url).toString();
        return ok(request(next, headers, redirects + 1));
      }
      ok(res);
    });
    req.on('timeout', () => req.destroy(new Error('request timeout')));
    req.on('error', fail);
  });
}

async function downloadChunk(url, start, end, part, attempt = 0) {
  if (existsSync(part) && statSync(part).size === end - start + 1) return;
  try {
    const res = await request(url, { Range: `bytes=${start}-${end}` });
    if (res.statusCode !== 206 && !(res.statusCode === 200 && start === 0)) {
      res.resume();
      throw new Error(`HTTP ${res.statusCode}`);
    }
    await new Promise((ok, fail) => {
      const out = createWriteStream(part);
      res.pipe(out);
      res.on('error', fail);
      out.on('error', fail);
      out.on('finish', ok);
    });
    if (statSync(part).size !== end - start + 1) throw new Error(`short chunk ${part} ${statSync(part).size}`);
  } catch (error) {
    if (attempt >= 6) throw error;
    await new Promise((r) => setTimeout(r, 1000 * (attempt + 1)));
    return downloadChunk(url, start, end, part, attempt + 1);
  }
}

async function fetchVerified(label, sourceUrl, sha256, target) {
  if (existsSync(target) && (await sha256File(target)) === sha256) {
    console.log(`[ok] ${label} already present and verified`);
    return;
  }
  const assembled = join(cache, `${label}.assembled`);
  if (existsSync(assembled) && (await sha256File(assembled)) === sha256) {
    moveIntoPlace(assembled, target);
    console.log(`[ok] ${label} reused from verified download cache`);
    return;
  }
  const url = mirror ? mirror + sourceUrl : sourceUrl;
  console.log(`[get] ${label} <- ${url}`);
  let size;
  for (let attempt = 0; attempt < 8; attempt++) {
    const head = await request(url, { Range: 'bytes=0-0' });
    if (head.statusCode !== 206 && head.statusCode !== 200) {
      head.resume();
      throw new Error(`HEAD range failed for ${label}: HTTP ${head.statusCode}`);
    }
    const range = head.headers['content-range'];
    if (range) size = Number(range.split('/').pop());
    else if (head.headers['content-length']) size = Number(head.headers['content-length']);
    else if (head.statusCode === 200) {
      // Server ignored Range: fall back to a single stream.
      await new Promise((ok, fail) => {
        const out = createWriteStream(target);
        head.pipe(out);
        head.on('error', fail);
        out.on('error', fail);
        out.on('finish', ok);
      });
      head.resume();
      if ((await sha256File(target)) === sha256) {
        console.log(`[ok] ${label}`);
        return;
      }
      rmSync(target, { force: true });
      break;
    }
    head.resume();
    if (!size) throw new Error(`no size for ${label}`);
    break;
  }
  if (!size) throw new Error(`could not determine size for ${label}`);
  const partsDir = join(cache, `${label}-${sha256.slice(0, 8)}`);
  mkdirSync(partsDir, { recursive: true });
  const chunk = 512 * 1024;
  const jobs = [];
  let index = 0;
  for (let start = 0; start < size; start += chunk, index++) {
    const end = Math.min(size - 1, start + chunk - 1);
    const part = join(partsDir, `${index}.part`);
    jobs.push((async () => {
      if (existsSync(part) && statSync(part).size !== end - start + 1) rmSync(part, { force: true });
      await downloadChunk(url, start, end, part);
    })());
    if (jobs.length >= 8) {
      await Promise.race(jobs);
    }
  }
  let done = 0;
  await Promise.all(jobs.map((p) => p.then(() => { done++; if (done % 8 === 0) console.log(`  ${label}: ${done}/${index} chunks`); })));
  const partial = join(cache, `${label}.assembled`);
  const out = createWriteStream(partial);
  for (let i = 0; i < index; i++) {
    await new Promise((ok, fail) => {
      const input = createReadStream(join(partsDir, `${i}.part`));
      input.on('data', (d) => out.write(d));
      input.on('end', ok);
      input.on('error', fail);
    });
  }
  await new Promise((ok) => out.end(ok));
  const actual = await sha256File(partial);
  if (actual !== sha256) {
    rmSync(partial, { force: true });
    throw new Error(`checksum mismatch for ${label}: got ${actual}, expected ${sha256}`);
  }
  moveIntoPlace(partial, target);
  rmSync(partsDir, { recursive: true, force: true });
  console.log(`[ok] ${label} (${size} bytes, sha256 ${sha256.slice(0, 12)}…)`);
}

const core = manifest.mihomo;
const coreZip = join(cache, core.asset);
if (!only || only === 'core') {
  await fetchVerified('mihomo-core', core.url, core.sha256, coreZip);
  const exe = join(coreDir, 'mihomo.exe');
  if (existsSync(exe) && (await sha256File(exe)) === core.binarySha256) {
    console.log('[ok] mihomo.exe already extracted and verified');
  } else {
    const unpack = join(cache, 'core-unpack');
    rmSync(unpack, { recursive: true, force: true });
    mkdirSync(unpack, { recursive: true });
    const tar = spawnSync('tar', ['-xf', coreZip, '-C', unpack], { stdio: 'inherit' });
    if (tar.status !== 0) throw new Error('tar extraction failed');
    const executable = readdirSync(unpack).filter((name) => name.toLowerCase().endsWith('.exe'));
    if (executable.length !== 1) throw new Error(`expected one executable in archive, found ${executable.join(', ')}`);
    const extracted = join(unpack, executable[0]);
    const actual = await sha256File(extracted);
    if (!core.binarySha256) {
      // One-time bootstrap: pin the hash of the binary inside the verified archive.
      core.binarySha256 = actual;
      core.binarySize = statSync(extracted).size;
      writeFileSync(join(coreDir, 'manifest.json'), JSON.stringify(manifest, null, 2) + '\n');
      console.log(`[pin] recorded mihomo.exe sha256 ${actual}`);
    } else if (actual !== core.binarySha256) {
      throw new Error(`unexpected mihomo.exe checksum ${actual}`);
    }
    moveIntoPlace(extracted, exe);
    console.log('[ok] extracted mihomo.exe');
  }
}

if (!only || only === 'geo') {
  for (const [name, info] of Object.entries(manifest.geodata.files)) {
    const target = name === 'country.mmdb' ? join(coreDir, name) : join(geoDir, name);
    await fetchVerified(name, info.url, info.sha256, target);
  }
}
console.log('done. Run `mihomo.exe -v` to confirm the pinned version.');
