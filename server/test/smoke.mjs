// Дымовой тест сервера: `cd server && npm install && node test/smoke.mjs` (поднимает свой экземпляр на временной базе).
// Проверяет: один плохой пакет не валит процесс, кадры >4 МБ, перенос на новый телефон (удаляется только по подтверждению),
// страницы истории (h/done), «rej» для слишком больших записей, отмена завершения поездки, обрыв загрузки без утечки.
import { spawn } from 'node:child_process';
import { generateKeyPairSync, sign, createHash } from 'node:crypto';
import { mkdtempSync, readdirSync } from 'node:fs';
import { tmpdir } from 'node:os';
import net from 'node:net';
import WebSocket from 'ws';

const PORT = 18000 + Math.floor(Math.random() * 1000);
const dir = mkdtempSync(`${tmpdir()}/roamly-smoke-`);
const srv = spawn('node', ['index.mjs'], { env: { ...process.env, PORT: String(PORT), DATA_DIR: dir }, stdio: 'ignore' });
let dead = false;
srv.on('exit', () => (dead = true));
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const B = `http://localhost:${PORT}`;
let fails = 0;
const ok = (c, msg) => { console.log(`${c ? 'OK  ' : 'FAIL'} ${msg}`); if (!c) fails++; };

function open() {
  return new Promise((res) => {
    const ws = new WebSocket(`ws://localhost:${PORT}/ws`);
    ws.msgs = [];
    ws.on('message', (m) => ws.msgs.push(JSON.parse(m.toString())));
    ws.on('error', () => {});
    ws.on('close', (c) => (ws.closed = c));
    ws.on('open', () => setTimeout(() => res(ws), 100));
  });
}
const newKey = () => {
  const { publicKey, privateKey } = generateKeyPairSync('ed25519');
  return { pk: publicKey.export({ format: 'der', type: 'spki' }).subarray(12).toString('base64'), priv: privateKey };
};
const sig = (k, msg) => sign(null, Buffer.from(msg), k.priv).toString('base64');
const devFromPk = (pk) => { const h = createHash('sha256').update(`roamly-dev:${pk}`).digest('hex'); return `${h.slice(0, 8)}-${h.slice(8, 12)}-e${h.slice(13, 16)}-${h.slice(16, 20)}-${h.slice(20, 32)}`; };
const hdr = (k, dev, method, path) => { const ts = String(Date.now()); return { 'x-dev': dev, 'x-ts': ts, 'x-pk': k.pk, 'x-sig': sig(k, `roamly-http1\n${method} ${path}\n${dev}\n${ts}`) }; };

for (let i = 0; i < 50 && !(await fetch(`${B}/health`).then((r) => r.ok).catch(() => false)); i++) await sleep(200);

// 1. pk массивом и кадр больше 4 МБ
const k = newKey();
let ws = await open();
ws.send(JSON.stringify({ k: 'hello', dev: 'attacker-0001', v: 2, pk: [k.pk], sig: sig(k, `roamly-ws1\n${ws.msgs[0].n}\nattacker-0001`) }));
await sleep(300);
ok(!dead && ws.msgs.some((m) => m.k === 'auth'), 'pk-массив: сервер жив, ответ auth');
ws = await open();
ws.send('x'.repeat(5 * 1024 * 1024));
await sleep(500);
ok(!dead && (await fetch(`${B}/health`)).ok, 'кадр >4 МБ: сервер жив');
ok(typeof (await open()).msgs[0].t === 'number', 'nonce несёт время сервера');

// 2. история страницами, rej и «нет подписки»
const T = 'a'.repeat(24);
const A = await open();
A.send(JSON.stringify({ k: 'hello', dev: 'legacy-A-000001', v: 1 }));
A.send(JSON.stringify({ k: 'sub', trips: { [T]: 0 } }));
await sleep(200);
for (let i = 0; i < 3; i++) A.send(JSON.stringify({ k: 'put', e: Array.from({ length: 400 }, (_, j) => ({ t: T, id: `e${i}-${j}`, b: 'x'.repeat(50) })) }));
A.send(JSON.stringify({ k: 'put', e: [{ t: T, id: 'big', b: 'z'.repeat(70000) }, { t: 'a'.repeat(24).replace(/a/g, 'b'), id: 'nosub', b: 'a' }] }));
await sleep(500);
const last = A.msgs.filter((m) => m.k === 'ack').pop();
ok(last.rej?.includes('big'), 'слишком большая запись — в rej');
ok(A.msgs.some((m) => m.k === 'retry' && m.ids.includes('nosub')), 'запись в поездку без sub — retry');
const Bws = await open();
Bws.send(JSON.stringify({ k: 'hello', dev: 'legacy-B-000001', v: 2 }));
Bws.send(JSON.stringify({ k: 'sub', trips: { [T]: 0 } }));
await sleep(300);
A.send(JSON.stringify({ k: 'put', e: [{ t: T, id: 'live1', b: 'y' }] }));
await sleep(300);
const evs = Bws.msgs.filter((m) => m.k === 'ev');
ok(evs[0].h === 1 && evs[0].done == null, 'первая страница истории: h, не done');
ok(evs.some((m) => m.h == null && m.e.length === 1), 'живая запись без h');
Bws.send(JSON.stringify({ k: 'got', t: T, s: 500 }));
await sleep(200);
Bws.send(JSON.stringify({ k: 'got', t: T, s: 1000 }));
await sleep(400);
ok(Bws.msgs.filter((m) => m.k === 'ev' && m.done === 1).length === 1, 'последняя страница истории: done');

// 3. перенос: файл переживает отдачу, удаляется по подтверждению, старый телефон видит x-xfer: done
const X = 'd'.repeat(24);
const body = Buffer.alloc(1 << 20, 1);
ok((await fetch(`${B}/blob/${X}/xfer-1`, { method: 'PUT', headers: { 'x-dev': 'old-phone-0001' }, body })).status === 200, 'xfer PUT');
await (await fetch(`${B}/blob/${X}/xfer-1`)).arrayBuffer();
ok((await fetch(`${B}/blob/${X}/xfer-1`, { method: 'HEAD' })).status === 200, 'после скачивания файл на месте (HEAD 200)');
ok((await fetch(`${B}/blob/${X}/xfer-1`)).status === 200, 'повторное скачивание работает');
await fetch(`${B}/blob-have`, { method: 'POST', headers: { 'content-type': 'application/json' }, body: JSON.stringify({ t: X, dev: 'new-1', ids: ['xfer-1'] }) });
const h = await fetch(`${B}/blob/${X}/xfer-1`, { method: 'HEAD' });
ok(h.status === 404 && h.headers.get('x-xfer') === 'done', 'после подтверждения: 404 + x-xfer: done');
const h2 = await fetch(`${B}/blob/${X}/xfer-never`, { method: 'HEAD' });
ok(h2.status === 404 && h2.headers.get('x-xfer') == null, 'файла не было: просто 404 (не «забрали»)');

// 4. отмена завершения поездки
const dk = newKey(), dev = devFromPk(dk.pk);
const S = await open();
S.send(JSON.stringify({ k: 'hello', dev, v: 2, pk: dk.pk, sig: sig(dk, `roamly-ws1\n${S.msgs[0].n}\n${dev}`) }));
S.send(JSON.stringify({ k: 'sub', trips: { [X]: 0 } }));
await sleep(300);
const post = (path, o) => fetch(B + path, { method: 'POST', headers: { 'content-type': 'application/json', ...hdr(dk, dev, 'POST', path) }, body: JSON.stringify(o) }).then((r) => r.status);
ok((await post('/trip-finished', { t: X, at: Date.now() })) === 200, 'trip-finished');
ok((await post('/trip-unfinished', { t: X })) === 200, 'trip-unfinished (подписанный участник)');
ok((await fetch(`${B}/trip-unfinished`, { method: 'POST', body: JSON.stringify({ t: X }) })).status === 401, 'trip-unfinished без подписи — 401');

// 5. оборванная загрузка не оставляет .part, chunked без длины не принимается
for (let i = 0; i < 10; i++) {
  const s = net.connect(PORT, 'localhost');
  s.write(`PUT /blob/${T}/leak${i}.p HTTP/1.1\r\nHost: x\r\nx-dev: legacy-A-000001\r\ncontent-length: 1000000\r\n\r\n` + 'a'.repeat(1000));
  await sleep(30);
  s.destroy();
}
await sleep(500);
const parts = (() => { try { return readdirSync(`${dir}/blobs/${T}`).filter((f) => f.endsWith('.part')); } catch { return []; } })();
ok(parts.length === 0, 'обрыв PUT: файлов .part нет');
const c = await new Promise((res) => { const s = net.connect(PORT, 'localhost'); s.write(`PUT /blob/${T}/c.p HTTP/1.1\r\nHost: x\r\nx-dev: legacy-A-000001\r\ntransfer-encoding: chunked\r\n\r\n5\r\nhello\r\n0\r\n\r\n`); s.on('data', (d) => res(d.toString().split('\r\n')[0])); });
ok(c.includes('411'), 'chunked без Content-Length — 411');

// 6. страница-приглашение не принимает чужие параметры
ok((await fetch(`${B}/j`).then((r) => r.text())).includes("/^[A-Za-z0-9_-]+$/.test(d)"), 'страница приглашения проверяет код');

srv.kill();
console.log(fails ? `ПРОВАЛЕНО: ${fails}` : 'Всё хорошо');
process.exit(fails ? 1 : 0);
