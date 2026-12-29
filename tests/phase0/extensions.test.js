const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const cases = require('./cases.json');
const root = process.env.VD_SOURCE || path.resolve(__dirname, '../..');
const read = (name, file) => fs.readFileSync(path.join(root, name, file), 'utf8');
const families = ['chrome-extension', 'firefox-extension'];

for (const name of families) {
  test(name + ' routing, guest, store and native envelope', async () => {
    const jobs = [], queries = [];
    const event = {addListener() {}};
    const chrome = {
      runtime: {onStartup:event, onInstalled:event, onMessage:event,
        sendNativeMessage(host, job, reply) { jobs.push({host, job}); reply({ok:true}); }},
      contextMenus: {onClicked:event},
      cookies: {getAll(q, reply) { queries.push(q); reply([]); }}
    };
    const ctx = {chrome, URL};
    vm.runInNewContext(read(name, 'background.js'), ctx);
    for (const row of cases.routes) assert.equal(ctx.detectSite(row.url), row.site);
    for (const url of cases.invalid) assert.equal((await ctx.launchDownload(url)).ok, false);
    assert.equal(queries.length + jobs.length, 0);
    const url = cases.routes[0].url;
    for (const mode of cases.modes) {
      await ctx.launchDownload(url, '中文', mode, 'dark', 'fixture-1');
      assert.deepEqual({...queries.shift()}, {domain:'bilibili.com', storeId:'fixture-1'});
      const {host, job} = jobs.shift();
      assert.equal(host, cases.host);
      assert.deepEqual({...job}, {action:'download',url,title:'中文',mode,theme:'dark',site:'Bilibili',
        hasLoginCookie:false,cookiesNetscape:''});
    }
    assert.equal(queries.length + jobs.length, 0);
  });
  test(name + ' minimal UI source guards', () => {
    const js = read(name, 'content.js');
    assert.match(js, /isTrusted/);
    assert.match(js, /VD_LAUNCH/);
    assert.doesNotMatch(js + read(name,'content.css') + read(name,'background.js'), /snackbar/i);
  });
}
test('common extension files agree', () => {
  for (const f of ['background.js','content.js','content.css','popup.js','popup.css','popup.html']) {
    assert.equal(read(families[0],f), read(families[1],f), f);
  }
});
