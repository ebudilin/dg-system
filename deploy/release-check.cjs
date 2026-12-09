'use strict';
// Выполняется на остановленной копии БД, отдельно от боевой CRM.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const { execFileSync } = require('node:child_process');
const { DatabaseSync } = require('node:sqlite');

const [baseDir, candidateDir, restoredDb] = process.argv.slice(2);
const db = new DatabaseSync(restoredDb, { readOnly: true });
try {
  assert.equal(db.prepare('PRAGMA integrity_check').get().integrity_check, 'ok');
  const user = db.prepare("SELECT * FROM users WHERE active=1 AND role='owner' ORDER BY id LIMIT 1").get();
  assert.ok(user, 'No active owner');
  const before = require(path.join(baseDir, 'src/crm')).crmLoad(db, user);
  const after = require(path.join(candidateDir, 'src/crm')).crmLoad(db, user);
  // Сравниваем идентификаторы: формат вывода может меняться от релиза к релизу.
  for (const key of ['objects', 'tasks', 'deals', 'clients']) {
    assert.deepEqual(after[key].map(x => x.id).sort(), before[key].map(x => x.id).sort(), key);
  }
  console.log('REHEARSAL_DATA_OK');
} finally {
  db.close();
}

for (const name of fs.readdirSync(path.join(candidateDir, 'src'))) {
  if (name.endsWith('.js')) execFileSync(process.execPath, ['--check', path.join(candidateDir, 'src', name)]);
}
for (const name of fs.readdirSync(path.join(candidateDir, 'public'))) {
  if (!name.endsWith('.html')) continue;
  const html = fs.readFileSync(path.join(candidateDir, 'public', name), 'utf8');
  for (const [, script] of html.matchAll(/<script(?:\s[^>]*)?>([\s\S]*?)<\/script>/gi)) {
    if (script.trim()) new vm.Script(script, { filename: name });
  }
}
require(path.join(candidateDir, 'src/max')).start = () => {};
require(path.join(candidateDir, 'src/novofon')).start = () => {};
const server = require(path.join(candidateDir, 'src/server'));
server.once('listening', async () => {
  try {
    const baseUrl = 'http://127.0.0.1:' + server.address().port;
    const health = await fetch(baseUrl + '/health');
    assert.equal(health.status, 200);
    assert.equal(await health.text(), 'ok');
    assert.equal(health.headers.get('x-dg-release'), process.env.DG_RELEASE);
    const login = await fetch(baseUrl + '/login');
    assert.equal(login.status, 200);
    assert.match(await login.text(), /<title>Вход/);
    console.log('REHEARSAL_OK');
  } catch (error) {
    console.error(error);
    process.exitCode = 1;
  } finally {
    server.close();
  }
});
