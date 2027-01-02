// Loads the production build in headless Chromium against a mocked Earshot
// (/stat lists one stream, /dash serves a manifest and the 16-channel Opus
// track's header but no segments) and fails if the page throws or does not draw
// one gain slider per channel. Once with a manifest as FFmpeg writes it and once
// as GPAC does, with a Period per encoder run. Then a page opened on a stream
// that has ended, alone and with the next show after it, and the count of the
// page's timers. It exists because the unit tests run under Node, where a missing
// browser shim or a bad CommonJS import goes unnoticed and the page is blank.
import { readFileSync, statSync } from "node:fs";
import { createServer } from "node:http";
import { extname, join, normalize } from "node:path";
import { fileURLToPath } from "node:url";
import { chromium } from "playwright";

const root = fileURLToPath(new URL("..", import.meta.url));
const buildDir = join(root, "build");
// 16 channels of Opus, mapping family 2, as FFmpeg writes it
const INIT = readFileSync(join(root, "smoke", "init-audio.mp4"));
const STAT = `<?xml version="1.0" encoding="utf-8" ?><rtmp><server><application><name>live</name><live><stream><name>smoke</name><publishing/></stream><nclients>1</nclients></live></application></server></rtmp>`;
const TYPES = {
  ".html": "text/html",
  ".js": "text/javascript",
  ".css": "text/css",
  ".png": "image/png",
  ".json": "application/json",
  ".woff2": "font/woff2",
  ".woff": "font/woff",
  ".ttf": "font/ttf",
};

let fixture;
let initMissing = false;
const server = createServer((req, res) => {
  const { pathname } = new URL(req.url, "http://localhost");
  if (pathname === "/stat")
    return res.writeHead(200, { "Content-Type": "application/xml" }).end(STAT);
  if (pathname === "/nginxInfo")
    return res
      .writeHead(200, { "Content-Type": "application/json" })
      .end('{"ffmpegFlags":"-c:v copy","dashName":"smoke"}');
  if (pathname === "/dash/smoke.mpd")
    return res
      .writeHead(200, { "Content-Type": "application/dash+xml" })
      .end(fixture);
  if (
    !initMissing &&
    /^\/dash\/(run0002-init-stream1\.mp4|init-stream1\.m4s)$/.test(pathname)
  )
    return res.writeHead(200, { "Content-Type": "audio/mp4" }).end(INIT);
  if (pathname.startsWith("/webtools/")) {
    const rel = normalize(pathname.slice("/webtools/".length) || "index.html");
    const file = join(buildDir, rel);
    try {
      if (file.startsWith(buildDir) && statSync(file).isFile()) {
        return res
          .writeHead(200, {
            "Content-Type": TYPES[extname(file)] || "application/octet-stream",
          })
          .end(readFileSync(file));
      }
    } catch {
      // fall through to 404
    }
  }
  return res.writeHead(404).end();
});
await new Promise((resolve) => {
  server.listen(0, "127.0.0.1", resolve);
});
const url = `http://127.0.0.1:${server.address().port}/webtools/`;

const browser = await chromium.launch({
  args: ["--mute-audio", "--autoplay-policy=no-user-gesture-required"],
});
let failed = false;
async function check(name) {
  fixture = readFileSync(join(root, "smoke", name));
  const errors = [];
  let sliders = 0;
  const page = await browser.newPage();
  try {
    page.on("pageerror", (err) => errors.push(err.stack || err.message));
    await page.goto(url);
    await page
      .getByText("smoke", { exact: true })
      .first()
      .waitFor({ timeout: 15000 });
    await page
      .waitForFunction(
        () => document.querySelectorAll('[role="slider"]').length >= 16,
        null,
        { timeout: 15000 }
      )
      .catch(() => {});
    sliders = await page.locator('[role="slider"]').count();
  } catch (err) {
    errors.push(err.message);
  } finally {
    await page.close();
  }
  if (errors.length > 0 || sliders !== 16) {
    failed = true;
    console.error(
      `smoke test FAILED with ${name}: ${sliders} gain sliders (expected 16)`
    );
    errors.forEach((e) => console.error(`  page error: ${e}`));
  } else {
    console.log(
      `smoke test passed with ${name}: stream listed, 16 gain sliders, no page errors`
    );
  }
}
// A page opened just after the end of a show: the manifest is static then and has
// neither a start time nor an update period.
async function checkEnded() {
  fixture = readFileSync(join(root, "smoke", "fixture-ended.mpd"));
  const errors = [];
  const page = await browser.newPage();
  page.on("pageerror", (err) => errors.push(err.stack || err.message));
  try {
    await page.goto(url);
    await page
      .getByText("The stream has ended", { exact: true })
      .waitFor({ timeout: 15000 });
  } catch (err) {
    errors.push(err.message);
  } finally {
    await page.close();
  }
  if (errors.length > 0) {
    failed = true;
    console.error("smoke test FAILED with fixture-ended.mpd");
    errors.forEach((e) => console.error(`  page error: ${e}`));
  } else {
    console.log("smoke test passed with fixture-ended.mpd: no page errors");
  }
}
// A page opened on a show that has ended, whose channel count cannot be read,
// stays open until the next show. It has to follow that one.
async function checkNextShow() {
  fixture = readFileSync(join(root, "smoke", "fixture-ended.mpd"));
  initMissing = true;
  const errors = [];
  const page = await browser.newPage();
  page.on("pageerror", (err) => errors.push(err.stack || err.message));
  try {
    await page.goto(url);
    await page
      .getByText("the channel count could not be read from the stream")
      .waitFor({ timeout: 15000 });
    fixture = readFileSync(join(root, "smoke", "fixture.mpd"));
    initMissing = false;
    await page.locator('[role="slider"]').nth(15).waitFor({ timeout: 15000 });
  } catch (err) {
    errors.push(err.message);
  } finally {
    initMissing = false;
    await page.close();
  }
  if (errors.length > 0) {
    failed = true;
    console.error("smoke test FAILED with the next show");
    errors.forEach((e) => console.error(`  page error: ${e}`));
  } else {
    console.log("smoke test passed with the next show: 16 gain sliders");
  }
}
// The page reads the buffer level once a second. That is one timer, however
// often dash.js loads a manifest: at each refresh, and here for the next show.
async function checkPolling() {
  fixture = readFileSync(join(root, "smoke", "fixture.mpd"));
  const page = await browser.newPage();
  let loads = 0;
  page.on("request", (req) => {
    if (req.resourceType() === "xhr" && req.url().endsWith("/smoke.mpd")) {
      loads += 1;
    }
  });
  await page.addInitScript(() => {
    window.timers = new Set();
    const { setInterval: set, clearInterval: clear } = window;
    window.setInterval = (fn, ms, ...rest) => {
      const id = set(fn, ms, ...rest);
      if (ms === 1000) window.timers.add(id);
      return id;
    };
    window.clearInterval = (id) => {
      window.timers.delete(id);
      clear(id);
    };
  });
  await page.goto(url);
  await page.locator('[role="slider"]').nth(15).waitFor({ timeout: 15000 });
  fixture = Buffer.from(
    fixture
      .toString()
      .replace(/availabilityStartTime="2026/, 'availabilityStartTime="2025')
  );
  await page.waitForTimeout(6000);
  const timers = await page.evaluate(() => window.timers.size);
  await page.close();
  if (timers !== 1 || loads < 2) {
    failed = true;
    console.error(
      `smoke test FAILED: ${timers} timers (expected 1) after ${loads} manifests`
    );
  } else {
    console.log(`smoke test passed: 1 timer after ${loads} manifests`);
  }
}
try {
  await check("fixture.mpd");
  await check("fixture-gpac.mpd");
  await checkEnded();
  await checkNextShow();
  await checkPolling();
} finally {
  await browser.close();
  server.close();
}
if (failed) {
  process.exit(1);
}
