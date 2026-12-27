const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const vm = require("node:vm");
const root = process.env.VD_SOURCE || path.join(__dirname, "..");

for (const name of ["chrome-extension", "firefox-extension"]) {
  function setup() {
    const calls = [], jobs = [];
    const event = { addListener() {} };
    const chrome = {
      runtime: {
        onInstalled: event, onStartup: event, onMessage: event,
        sendNativeMessage(host, job, reply) {
          jobs.push(job);
          reply({ok: true});
        }
      },
      contextMenus: {onClicked: event},
      cookies: { getAll(query, reply) {
        calls.push(query.domain || query.url);
        reply([{name: "SID", value: "fixture", domain: "." + query.domain},
               {name: "expired", value: "old", domain: ".youtube.com", expirationDate: 1}]);
      }}
    };
    const context = {chrome, URL};
    vm.runInNewContext(fs.readFileSync(path.join(root, name, "background.js"), "utf8"), context);
    return {calls, jobs, ...context};
  }
  test(name + " uses host boundaries and limits credentials", async () => {
    const c = setup();
    const other = "https://box.com/?next=youtube.com";
    assert.equal(c.detectSite(other), "Other");
    assert.equal(c.detectSite("https://youtube.com.example.org/"), "Other");
    await c.launchDownload("https://m.youtube.com/watch?v=test", "test");
    assert.deepEqual(c.calls, ["youtube.com"]);
    assert.match(c.jobs[0].cookiesNetscape, /SID\tfixture/);
    assert.doesNotMatch(c.jobs[0].cookiesNetscape, /expired/);
  });
  test(name + " rejects malformed input before cookie lookup", async () => {
    const c = setup();
    for (const url of ["https://", "https://foo/\nbar", "file:///test", "http://a:b@example.org"]) {
      assert.equal((await c.launchDownload(url)).ok, false);
    }
    assert.equal(c.calls.length, 0);
    assert.equal(c.jobs.length, 0);
  });
  test(name + " preserves HttpOnly and rejects invalid Netscape fields", () => {
    const c = setup();
    const item = {domain: "example.org", hostOnly: true, httpOnly: true, name: "id", value: "mock"};
    const text = c.cookiesToNetscape([item, item, {...item, name:"bad", value:"bad\tvalue"}]);
    assert.match(text, /#HttpOnly_example.org\tFALSE/);
    assert.equal(text.match(/mock/g).length, 1);
    assert.doesNotMatch(text, /bad/);
  });
}
