/**
 * End-to-end check of the built site in a real browser.
 *
 * `zig build verify` proves the snippets run under Node's WASI. This proves
 * the other half: that the published pages actually execute them in a browser,
 * that compile-only snippets render without a Run button, and that every
 * internal link resolves.
 *
 *   npm run e2e --prefix web            # serves web/dist itself
 *   npm run e2e --prefix web <baseUrl>  # tests an already-running server
 */
import { chromium } from "playwright";
import { createServer } from "node:http";
import { readFile } from "node:fs/promises";
import { join, extname, dirname, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { legacyRedirects } from "../legacy-urls.mjs";
import { parsePng, fnv1a32 } from "../../tools/picture.mjs";

const DIST = resolve(dirname(fileURLToPath(import.meta.url)), "..", "dist");
const SNIPPETS = resolve(dirname(fileURLToPath(import.meta.url)), "..", "..", "snippets");

/**
 * Snippets whose browser output is known to differ from what CI pinned, and
 * why. Keep this short: every entry is a page where the reader's Run button
 * and the verified output disagree.
 */
const BROWSER_OUTPUT_DIFFERS = new Map([
  // The shim reports its console streams as a character device, so isTty()
  // says true in the browser and false under `zig build verify`, where stdout
  // is a temp file. Found when this check was added on 2026-09-30.
  ["14-os.standard-streams", "stdout and stderr report as a TTY in the browser"],
]);

/**
 * The `.expected` lines for a snippet, or null when it pins no output. The
 * playground shows stdout and stderr interleaved and `.expected` is stdout
 * alone, so the browser output must contain these lines in order, with any
 * stderr lines allowed in between.
 */
async function expectedLines(slug) {
  const dot = slug.indexOf(".");
  try {
    const text = await readFile(join(SNIPPETS, slug.slice(0, dot), `${slug.slice(dot + 1)}.expected`), "utf8");
    // An empty expectation renders as "(no output)", so there is no line to find.
    return text.trim() === "" ? null : text.replace(/\n$/, "").split("\n");
  } catch {
    return null;
  }
}

function containsInOrder(output, want) {
  const lines = output.split("\n");
  let at = 0;
  for (const line of want) {
    while (at < lines.length && lines[at].trimEnd() !== line.trimEnd()) at++;
    if (at === lines.length) return line;
    at++;
  }
  return null;
}

const TYPES = {
  ".html": "text/html",
  ".js": "text/javascript",
  ".css": "text/css",
  ".json": "application/json",
  ".wasm": "application/wasm",
  ".svg": "image/svg+xml",
  ".md": "text/markdown",
  ".txt": "text/plain",
  ".xml": "application/xml",
};

// For a GitHub Pages project site the build embeds a path prefix in every
// absolute URL, so the test server has to mount `dist` under that same prefix
// or every link 404s.
const PREFIX = (process.env.BASE_PATH ?? "/").replace(/\/+$/, "");

/** Minimal static server so the test has no external dependency to orchestrate. */
async function serve(root) {
  const server = createServer(async (req, res) => {
    let path = decodeURIComponent(new URL(req.url, "http://x").pathname);
    if (PREFIX) {
      // Must be strict: GitHub Pages serves a project site ONLY under its
      // prefix. Accepting unprefixed paths here would let a link that 404s in
      // production pass locally — which is exactly what happened once.
      if (path !== PREFIX && !path.startsWith(`${PREFIX}/`)) {
        res.writeHead(404).end("not found");
        return;
      }
      path = path.slice(PREFIX.length) || "/";
    }
    // Directory URLs map to their index.html, matching the deployed layout.
    const file = join(root, path.endsWith("/") ? `${path}index.html` : path);
    try {
      const body = await readFile(file);
      res.writeHead(200, { "content-type": TYPES[extname(file)] ?? "application/octet-stream" });
      res.end(body);
    } catch {
      res.writeHead(404).end("not found");
    }
  });
  await new Promise((ok) => server.listen(0, ok));
  return { server, url: `http://localhost:${server.address().port}` };
}

const given = process.argv[2] ?? process.env.BASE;
const hosted = given ? null : await serve(DIST);
const BASE = (given ?? hosted.url).replace(/\/$/, "");

const browser = await chromium.launch();
/**
 * The YouTube riddle player (src/scripts/riddle.ts) starts by itself once its
 * card is half on screen, which on a short chapter is at load. Stubbed with an
 * empty page for the same reasons as the ads: no gate run reaches YouTube or
 * waits on it.
 */
async function stubThirdParty(target) {
  await target.route(
    /(googlesyndication|googletagservices|googleadservices|doubleclick|googletagmanager|google-analytics)\.(com|net)/,
    (route) => route.fulfill({ status: 200, contentType: "text/javascript", body: "" }),
  );
  await target.route(/youtube(-nocookie)?\.com|ytimg\.com/, (route) =>
    route.fulfill({ status: 200, contentType: "text/html", body: "<!doctype html><title>stub</title>" }),
  );
}

const page = await browser.newPage();
// Festive decorations off for the main walk, whatever day the gate runs on.
// Petals falling over a page being screenshotted, clicked and measured would
// make every check here depend on the calendar. The festive block below fakes
// the clock and checks the decorations on their own.
await page.addInitScript(() => {
  try {
    localStorage.setItem("festive", "off");
  } catch {}
});

// Stub the ad network and analytics out. Both are third-party and
// non-deterministic: left live they would make every `networkidle` wait on an
// ad auction or a beacon, their own console noise would fail a gate that
// exists to test the snippets, and every gate run would report itself as
// traffic. An empty 200 rather than an abort, because a blocked request is
// itself logged as a console error.
await stubThirdParty(page);

const consoleErrors = new Set();
page.on("pageerror", (e) => consoleErrors.add(`pageerror: ${e.message}`));
page.on("console", (m) => {
  if (m.type() === "error") consoleErrors.add(`console: ${m.text()}`);
});

await page.goto(`${BASE}${PREFIX}/`, { waitUntil: "networkidle" });
// Every sidebar link is a chapter and gets walked as one: it must carry a
// pager, and following `next` from the first must reach all of them. The one
// exception is marked `nav-extra` (References), which is a view of the guide
// rather than a stop in it, like `/paths/`. It is checked below with the other
// non-chapter pages instead.
const chapters = await page.$$eval(".sidebar a:not(.nav-extra)", (as) =>
  as.map((a) => a.getAttribute("href")),
);
if (chapters.length === 0) {
  console.error("No chapters found in the sidebar — is the site built?");
  process.exit(2);
}

const failures = [];
const internalLinks = new Set();
const visited = new Set();
const pagers = new Map();
/** Chapter URL to the `.md` twin its head advertises. */
const markdownLinks = new Map();
let playgrounds = 0;
let expectedFailures = 0;
let outputChecked = 0;
let pictures = 0;
let compileOnly = 0;
let sourceQuotes = 0;
let traceFigures = 0;

/**
 * What a crawler and a link preview read. None of it is visible on the page,
 * so a missing canonical or an empty description would never be noticed by
 * looking at the site — exactly the failure mode this gate exists for.
 */
async function checkHead(href) {
  const head = await page.evaluate(() => ({
    title: document.title,
    description: document.querySelector('meta[name="description"]')?.content ?? "",
    canonical: document.querySelector('link[rel="canonical"]')?.href ?? "",
    ogTitle: document.querySelector('meta[property="og:title"]')?.content ?? "",
    ogImage: document.querySelector('meta[property="og:image"]')?.content ?? "",
    jsonLd: [...document.querySelectorAll('script[type="application/ld+json"]')].map(
      (s) => s.textContent,
    ),
    h1: document.querySelectorAll("h1").length,
    markdown: document.querySelector('link[rel="alternate"][type="text/markdown"]')?.getAttribute("href") ?? "",
    feed: document.querySelector('link[rel="alternate"][type="application/rss+xml"]')?.getAttribute("href") ?? "",
  }));

  if (!head.title.trim()) failures.push(`${href} has no <title>`);
  if (!head.description.trim()) failures.push(`${href} has no meta description`);
  if (!head.ogTitle.trim()) failures.push(`${href} has no og:title`);
  if (!head.ogImage.trim()) failures.push(`${href} has no og:image`);
  if (head.h1 !== 1) failures.push(`${href} has ${head.h1} <h1> elements, want exactly 1`);

  // The canonical must name this page. A layout that emitted one fixed URL
  // would tell Google every chapter is a duplicate of the home page.
  if (!head.canonical) {
    failures.push(`${href} has no canonical link`);
  } else if (new URL(head.canonical).pathname !== new URL(BASE + href).pathname) {
    failures.push(`${href} canonical points at ${new URL(head.canonical).pathname}`);
  }

  if (head.jsonLd.length !== 1) {
    failures.push(`${href} has ${head.jsonLd.length} JSON-LD blocks, want exactly 1`);
  }
  // Set from a top-level graph node, not from the text of the block. A section
  // index is a CollectionPage that lists a TechArticle per chapter under
  // `hasPart`, so any test that just looks for the word calls all 13 indexes
  // chapters and then demands a `.md` twin none of them has.
  let isChapter = false;
  for (const block of head.jsonLd) {
    try {
      const parsed = JSON.parse(block);
      const nodes = parsed["@graph"] ?? [];
      const types = nodes.map((n) => n["@type"]);
      if (!types.includes("BreadcrumbList")) {
        failures.push(`${href} JSON-LD has no BreadcrumbList`);
      }

      // Dates come from `git log`. On a shallow clone git-dates emits none at
      // all rather than 145 identical ones, so an article with no dateModified
      // is the visible symptom of a checkout without fetch-depth: 0 — which is
      // otherwise a silent, total loss of the freshness signal.
      const article = nodes.find((n) => n["@type"] === "TechArticle");
      if (article) {
        isChapter = true;
        for (const field of ["datePublished", "dateModified"]) {
          if (!article[field]) {
            failures.push(
              `${href} TechArticle has no ${field} ` +
                `(git-dates found nothing: shallow clone, or no .git?)`,
            );
          } else if (Number.isNaN(Date.parse(article[field]))) {
            failures.push(`${href} TechArticle ${field} is not a date: ${article[field]}`);
          }
        }
      }
    } catch (e) {
      failures.push(`${href} JSON-LD is not valid JSON: ${e.message}`);
    }
  }

  // The plain-Markdown twin every chapter advertises. Checked here rather than
  // in the link sweep below, which only collects hrefs from `main`.
  if (head.markdown) {
    markdownLinks.set(href, head.markdown);
  } else if (isChapter) {
    failures.push(`${href} is a chapter but advertises no text/markdown alternate`);
  }
  if (!head.feed) failures.push(`${href} has no RSS alternate link`);

  visited.add(new URL(BASE + href).pathname);
}

/**
 * The sidebar has to show you where you are. Opening the current section is
 * only half of it: the sidebar is its own scroll container, so on a page far
 * down the list the active link can sit below the fold and the reader arrives
 * looking at whatever the previous page left on screen. Nothing else here
 * would catch that, because every link still resolves and the page still
 * renders. Also assert the document did not scroll, which is how this would
 * break if someone reached for `scrollIntoView`.
 */
/**
 * A quoted declaration has to be the whole declaration.
 *
 * `SnippetSource` and `GameSource` cut a declaration out of a file by name, so
 * a chapter cannot describe code that has been deleted. What neither of them
 * can tell you is that the cut stopped in the wrong place. A half-quoted
 * function renders, validates, links to the right file and reads as
 * deliberate. Six chapters shipped a bare `fn advance(` with no body for
 * weeks, because the extractor read a signature broken across lines as a
 * declaration that had no body at all.
 *
 * Nothing here knows what the right lines are. It knows that a declaration
 * ends on a closing brace or a semicolon, and that a block stopping anywhere
 * else was cut short. The `fields` form ends `};` and passes.
 */
async function checkSourceQuotes(href) {
  const blocks = await page.evaluate(() =>
    [...document.querySelectorAll("figure.source-quote")].map((figure) => ({
      decl: figure.querySelector(".decl")?.textContent?.trim() ?? "",
      last: (figure.querySelector("pre")?.textContent ?? "")
        .trimEnd()
        .split("\n")
        .pop()
        .trim(),
    })),
  );

  for (const block of blocks) {
    sourceQuotes += 1;
    // A whole file ends wherever it ends. `fetch-raylib.sh` finishes on an
    // `echo`, and only a declaration cut out of a file can stop early.
    if (!block.decl) continue;
    if (block.last.endsWith("}") || block.last.endsWith(";")) continue;
    failures.push(
      `${href} quotes ${block.decl} but the block stops at ` +
        `"${block.last}", so it was cut short`,
    );
  }
}

/**
 * Stepped figures (`<TraceFigure>`). Each is built from verified output at
 * build time, so the drawing is checked there. What only a browser shows is
 * whether the embed mounted and whether a step moves: a figure that loaded its
 * final frame and ignored "Next step" would look correct to every other check.
 */
async function checkTraceFigures(href) {
  const figures = page.locator(".trace-figure");
  const count = await figures.count();
  for (let i = 0; i < count; i++) {
    traceFigures += 1;
    const figure = figures.nth(i);
    const where = `${href} trace figure ${i + 1}`;
    try {
      await figure.locator(".tf-ctl").waitFor({ timeout: 5000 });
    } catch {
      failures.push(`${where}: the step controls never mounted`);
      continue;
    }
    const caption = figure.locator(".tf-ctl-caption");
    const before = (await caption.textContent())?.trim() ?? "";
    if (!before) failures.push(`${where}: no caption at the first step`);
    await figure.scrollIntoViewIfNeeded();
    await figure.getByRole("button", { name: "Next step" }).click();
    let after = before;
    for (let t = 0; t < 30 && after === before; t++) {
      await page.waitForTimeout(100);
      after = (await caption.textContent())?.trim() ?? "";
    }
    if (after === before) failures.push(`${where}: "Next step" did not change the caption ("${before}")`);

    // A scenario figure: the second choice must become the selected one.
    const choices = figure.locator(".tf-ctl-choices input");
    if ((await choices.count()) > 1) {
      await figure.locator(".tf-ctl-choice").nth(1).click();
      if (!(await choices.nth(1).isChecked())) failures.push(`${where}: selecting the second scenario did not select it`);
    }
  }
}

async function checkSidebarSync(href) {
  const state = await page.evaluate(() => {
    const sidebar = document.querySelector(".sidebar");
    const link = sidebar?.querySelector('a[aria-current="page"]');
    if (!sidebar || !link) return null;
    const top = link.getBoundingClientRect().top - sidebar.getBoundingClientRect().top;
    return {
      visible: top >= 0 && top + link.offsetHeight <= sidebar.clientHeight,
      top: Math.round(top),
      height: sidebar.clientHeight,
      pageScrollY: Math.round(window.scrollY),
    };
  });

  if (!state) {
    failures.push(`${href} has no sidebar link marked aria-current="page"`);
    return;
  }
  if (!state.visible) {
    failures.push(
      `${href} sidebar did not scroll its active link into view ` +
        `(at ${state.top}px in a ${state.height}px sidebar)`,
    );
  }
  if (state.pageScrollY !== 0) {
    failures.push(`${href} scrolled the document to ${state.pageScrollY} on load`);
  }
}

/**
 * Press Run on every playground on the current page, and hold its output to
 * the snippet's `.expected` file. Chapters and blog posts both call it: a post
 * embeds the same snippets a chapter does, so its Run button is held to the
 * same contract.
 */
async function runPlaygrounds(href) {
  const blocks = page.locator("zig-playground");
  const count = await blocks.count();

  for (let i = 0; i < count; i++) {
    const block = blocks.nth(i);
    const name = await block.getAttribute("data-name");
    playgrounds++;

    await block.locator("button.pg-run").click();
    await block.locator(".pg-output").waitFor({ state: "visible", timeout: 30000 });
    // The status still reads "running…" until the run settles.
    await page.waitForFunction(
      (idx) =>
        !document
          .querySelectorAll("zig-playground")
          [idx].querySelector(".pg-status")
          .textContent.includes("ing…"),
      i,
      { timeout: 30000 },
    );

    const status = (await block.locator(".pg-status").textContent()).trim();
    const output = (await block.locator(".pg-output").textContent()).trim();

    // A `//! fails` snippet is on the page because it stops. Asserting exit 0
    // for it would be asserting that the demonstration no longer demonstrates
    // anything, and CI already pins the exact message it must stop with.
    if ((await block.getAttribute("data-expect-fail")) === "true") {
      expectedFailures++;
      if (status.startsWith("exit 0")) {
        failures.push(`${href} [${name}] was supposed to fail and exited 0\n${output}`);
      }
      // A trap with nothing written is not a demonstration. The reader has to
      // see why it stopped, and CI pins the wording separately.
      if (output.length === 0) {
        failures.push(`${href} [${name}] failed without printing anything`);
      }
    } else if (!status.startsWith("exit 0")) {
      failures.push(`${href} [${name}] ${status}\n${output}`);
    } else if (!BROWSER_OUTPUT_DIFFERS.has(name)) {
      // Exit 0 is not the same output. CI ran this wasm under Node and diffed
      // stdout; this is the same wasm under the browser shim, and the two
      // runners implement WASI separately. The Working with Files chapters
      // depend on their filesystems agreeing, so check the text, not the code.
      // Untrimmed: `output` above is trimmed for the failure messages, which
      // strips the leading spaces off the first line of every ASCII drawing.
      const want = await expectedLines(name);
      const raw = await block.locator(".pg-output").textContent();
      const missing = want ? containsInOrder(raw, want) : null;
      if (missing !== null) {
        failures.push(`${href} [${name}] browser output differs from .expected; first missing line: ${JSON.stringify(missing)}\n${output}`);
      } else if (want) {
        outputChecked++;
      }
    }

    // A painted picture is output too, and it is the one the reader looks at
    // first. Hash what is actually on each canvas and require the line the
    // snippet printed for that file. CI already held the file to the same line,
    // so a match here means the browser's parser and painter agree with it.
    const painted = await block.locator(".pg-picture canvas").evaluateAll((canvases) =>
      canvases.map((c) => {
        const { data } = c.getContext("2d").getImageData(0, 0, c.width, c.height);
        let h = 0x811c9dc5;
        for (let i = 0; i < data.length; i += 4) {
          for (let k = 0; k < 3; k++) h = Math.imul(h ^ data[i + k], 0x01000193) >>> 0;
        }
        return `wrote ${c.dataset.name}: ${c.width}x${c.height}, fnv1a ${h.toString(16).padStart(8, "0")}`;
      }),
    );
    const printed = (await block.locator(".pg-output").textContent()).split("\n");
    for (const line of painted) {
      if (printed.includes(line)) pictures++;
      else failures.push(`${href} [${name}] painted picture does not match its printed hash; canvas gives: ${line}`);
    }
    // The reverse: a printed picture line with nothing painted means the
    // playground dropped a file the program wrote.
    const announced = printed.filter((l) => /^wrote \S+\.(ppm|png): /.test(l)).length;
    if (announced !== painted.length) {
      failures.push(`${href} [${name}] printed ${announced} picture line(s) but painted ${painted.length}`);
    }
  }
}

for (const href of chapters) {
  const response = await page.goto(BASE + href, { waitUntil: "networkidle" });
  if (!response || !response.ok()) {
    failures.push(`${href} -> HTTP ${response?.status() ?? "no response"}`);
    continue;
  }
  await checkHead(href);
  await checkSidebarSync(href);
  await checkSourceQuotes(href);
  await checkTraceFigures(href);
  compileOnly += await page.locator(".pg-static").count();

  pagers.set(
    href,
    await page.evaluate(() => ({
      prev: document.querySelector(".pager-prev")?.getAttribute("href") ?? null,
      next: document.querySelector(".pager-next")?.getAttribute("href") ?? null,
    })),
  );

  for (const link of await page.$$eval("main a[href^='/']", (as) =>
    as.map((a) => a.getAttribute("href")),
  )) {
    internalLinks.add(link);
  }

  await runPlaygrounds(href);
}

// The pages outside the chapter list still have to carry correct metadata.
// `/learn/` is one of them: it is the chapter list rather than a chapter, so
// like `/paths/` it is a view of the guide and not a stop in the pager.
for (const href of [
  `${PREFIX}/`,
  `${PREFIX}/learn/`,
  `${PREFIX}/paths/`,
  `${PREFIX}/references/`,
  `${PREFIX}/whats-new/`,
  `${PREFIX}/blog/`,
  `${PREFIX}/about/`,
  `${PREFIX}/verification/`,
  `${PREFIX}/contact/`,
  `${PREFIX}/privacy/`,
]) {
  const res = await page.goto(BASE + href, { waitUntil: "domcontentloaded" });
  if (!res?.ok()) {
    failures.push(`${href} -> HTTP ${res?.status() ?? "no response"}`);
    continue;
  }
  await checkHead(href);

  // These are the only pages whose links are not also a chapter's links, and
  // two of them (reading paths, what's new) are almost entirely links, so
  // collect them here too.
  for (const link of await page.$$eval("main a[href^='/']", (as) =>
    as.map((a) => a.getAttribute("href")),
  )) {
    internalLinks.add(link);
  }
}

/**
 * Every blog post, found the way a reader finds them: from `/blog/`. A post is
 * outside the sidebar and the pager, so nothing above would reach one, and a
 * post that rendered without a title or a canonical would ship unnoticed.
 *
 * The line under the title is checked too. It names the compiler the post was
 * written against, which is the one thing that makes a dated page with
 * unchecked code honest, so a post without it is a failure, not a style nit.
 */
let blogPosts = 0;
{
  await page.goto(`${BASE}${PREFIX}/blog/`, { waitUntil: "domcontentloaded" });
  const hrefs = await page.$$eval(".post-list h2 a", (as) => as.map((a) => a.getAttribute("href")));
  if (hrefs.length === 0) failures.push("/blog/ lists no posts");
  for (const href of hrefs) {
    const res = await page.goto(BASE + href, { waitUntil: "networkidle" });
    if (!res?.ok()) {
      failures.push(`${href} -> HTTP ${res?.status() ?? "no response"}`);
      continue;
    }
    await checkHead(href);
    await checkSourceQuotes(href);
    await runPlaygrounds(href);
    blogPosts++;
    const meta = await page.$eval("main .chapter-meta", (p) => p.textContent).catch(() => "");
    if (!/Written against Zig \d+\.\d+\.\d+/.test(meta ?? "")) {
      failures.push(`${href} does not say which Zig it was written against`);
    }
    for (const link of await page.$$eval("main a[href^='/']", (as) =>
      as.map((a) => a.getAttribute("href")),
    )) {
      internalLinks.add(link);
    }
  }

  // The feed has to list exactly the posts the index does, or one of the two
  // is lying about what has been published.
  const feed = await page.request.get(`${BASE}${PREFIX}/blog/rss.xml`);
  if (!feed.ok()) {
    failures.push(`blog/rss.xml -> HTTP ${feed.status()}`);
  } else {
    const links = [...(await feed.text()).matchAll(/<link>([^<]+)<\/link>/g)]
      .map((m) => new URL(m[1]).pathname)
      .filter((path) => path !== `${PREFIX}/blog/`);
    if (links.join(" ") !== hrefs.join(" ")) {
      failures.push(`blog/rss.xml lists ${links.length} posts in a different order or set from /blog/ (${hrefs.length})`);
    }
  }
}

/**
 * The Edit button, which nothing above touches: the loop over every playground
 * presses Run on unedited source, so the entire editing path could break and
 * this gate would stay green. It renders correctly and only fails once a
 * reader types, which is the worst kind of regression to ship.
 *
 * Deliberately written to pass in both worlds. `zig.wasm` cannot currently be
 * built for `wasm32-wasi`, so `data-can-compile` is false everywhere today and
 * the contract is "say so plainly and offer a way out". If the compiler ever
 * lands, the flag flips and the same check asserts that an edit actually
 * compiles and runs. Neither branch is allowed to silently do nothing.
 *
 * One page is enough. This is the mechanism, not the content, and loading
 * CodeMirror on all 133 playgrounds would cost minutes to learn nothing.
 */
const EDIT_PAGE = `${PREFIX}/learn/getting-started/hello-world/`;
let editPath = "not run";
let editorLooks = 0;
{
  await page.goto(BASE + EDIT_PAGE, { waitUntil: "networkidle" });
  const block = page.locator("zig-playground").first();
  const canCompile = (await block.getAttribute("data-can-compile")) === "true";

  await block.locator("button.pg-edit").click();
  await page.waitForFunction(() => document.querySelector(".cm-content") !== null, null, {
    timeout: 30000,
  });

  /*
   * What the editor looks like, which no other check here would notice.
   *
   * Pressing Edit must not change a colour. The editor is built in the browser
   * so Shiki has emitted nothing for it, and its theme restates the same two
   * GitHub high-contrast themes as `--code-*`; if those tokens drift from what
   * Shiki actually emits, the snippet changes colour under the reader's hands
   * and every other assertion here still passes. It shipped that way for as
   * long as Edit has existed, in One Dark, which on a light page turned the
   * block black.
   *
   * The palette leg is the other half. The code island is deliberately outside
   * the palette axis, so the editor must be too: an editor that followed the
   * palette while the block beside it did not is the quieter version of the
   * same bug.
   */
  for (const theme of ["light", "dark"]) {
    await page.evaluate((t) => {
      document.documentElement.dataset.theme = t;
      delete document.documentElement.dataset.palette;
    }, theme);

    const look = await page.evaluate(() => {
      const srgb = (c) => (c <= 0.03928 ? c / 12.92 : ((c + 0.055) / 1.055) ** 2.4);
      const parse = (s) => (s.match(/[\d.]+/g) ?? []).map(Number);
      const lum = ([r, g, b]) =>
        0.2126 * srgb(r / 255) + 0.7152 * srgb(g / 255) + 0.0722 * srgb(b / 255);

      const view = document.querySelector(".cm-editor");
      const root = getComputedStyle(document.documentElement);
      const bg = getComputedStyle(view).backgroundColor;
      const bgL = lum(parse(bg));

      const worst = { ratio: Infinity, color: null, sample: "" };
      for (const span of view.querySelectorAll(".cm-content span")) {
        const text = (span.textContent ?? "").trim();
        if (!text || span.querySelector("span")) continue;
        const color = getComputedStyle(span).color;
        const [hi, lo] = [lum(parse(color)), bgL].sort((a, b) => b - a);
        const ratio = (hi + 0.05) / (lo + 0.05);
        if (ratio < worst.ratio) Object.assign(worst, { ratio, color, sample: text.slice(0, 20) });
      }

      // The same probe with a palette in force. The editor must not move.
      document.documentElement.dataset.palette = "nord";
      const underPalette = getComputedStyle(view).backgroundColor;
      delete document.documentElement.dataset.palette;

      return { bg, worst, underPalette };
    });

    editorLooks++;
    if (look.bg !== look.underPalette) {
      failures.push(
        `${theme} editor: a palette moved its background (${look.bg} -> ${look.underPalette})`,
      );
    }
    if (!Number.isFinite(look.worst.ratio)) {
      failures.push(`${theme} editor: nothing highlighted, so nothing was measured`);
    } else if (look.worst.ratio < 4.5) {
      failures.push(
        `${theme} editor: "${look.worst.sample}" ${look.worst.ratio.toFixed(2)}:1 ` +
          `needs 4.5:1 (${look.worst.color} on ${look.bg})`,
      );
    }
  }
  await page.evaluate(() => delete document.documentElement.dataset.theme);

  // Entering the editor has to state what Run will do, before anything is
  // typed. Promising a recompile that cannot happen is the bug this replaced.
  const opened = (await block.locator(".pg-status").textContent()).trim();
  const promises = /Run will recompile/.test(opened);
  if (promises !== canCompile) {
    failures.push(
      `${EDIT_PAGE} editor status ${JSON.stringify(opened)} does not match ` +
        `data-can-compile=${canCompile}`,
    );
  }

  await block.locator(".cm-content").click();
  await page.keyboard.type("// edited by the gate\n");
  await block.locator("button.pg-run").click();
  await page.waitForFunction(
    () =>
      !document
        .querySelector("zig-playground .pg-status")
        .textContent.includes("ing…"),
    null,
    { timeout: 60000 },
  );

  const status = (await block.locator(".pg-status").textContent()).trim();
  const output = (await block.locator(".pg-output").textContent()).trim();

  if (canCompile) {
    if (!status.startsWith("exit 0")) {
      failures.push(`${EDIT_PAGE} edited source did not compile and run: ${status}\n${output}`);
    }
  } else {
    // No stack trace, no HTTP status, and no build script the reader does not
    // have: the message is the only thing they get, so it has to read as an
    // explanation rather than an error.
    if (!/needs a Zig compiler in the browser/.test(output)) {
      failures.push(`${EDIT_PAGE} edited source gave no plain explanation: ${output}`);
    }
    if ((await block.locator(".pg-escape").count()) === 0) {
      failures.push(`${EDIT_PAGE} edited source offered no way to run it elsewhere`);
    }
  }

  // Revert has to restore the CI-verified artifact, not merely the text. This
  // is the path most at risk from any change to how edits are detected.
  await block.locator("button.pg-revert").click();
  await block.locator("button.pg-run").click();
  await page.waitForFunction(
    () =>
      !document
        .querySelector("zig-playground .pg-status")
        .textContent.includes("ing…"),
    null,
    { timeout: 30000 },
  );
  const reverted = (await block.locator(".pg-status").textContent()).trim();
  if (!reverted.startsWith("exit 0")) {
    failures.push(`${EDIT_PAGE} Revert then Run did not run the verified wasm: ${reverted}`);
  }

  editPath = canCompile ? "compiles" : "explains";
}

/**
 * The pager and the sidebar are generated from one ordering, and this is what
 * proves they stayed that way: every page carries a link, each "next" is
 * answered by the matching "previous", and following "next" from the first
 * page reaches every page the sidebar lists. A pager that skipped a chapter,
 * or led into a loop, would still look perfectly reasonable on any single page.
 */
let ends = 0;
for (const [href, pager] of pagers) {
  if (!pager.prev) ends++;
  if (!pager.next) ends++;
  if (!pager.prev && !pager.next) failures.push(`${href} has no previous or next link`);
  if (pager.next && pagers.has(pager.next) && pagers.get(pager.next).prev !== href) {
    failures.push(
      `${href} points next at ${pager.next}, which points back at ` +
        `${pagers.get(pager.next).prev ?? "nothing"}`,
    );
  }
}
if (ends !== 2) {
  failures.push(`${ends} pages are missing a previous or next link, want exactly 2 (the ends)`);
}

let walked = 0;
const first = [...pagers].find(([, pager]) => !pager.prev)?.[0];
for (let at = first; at && walked <= pagers.size; walked++) {
  at = pagers.get(at)?.next;
}
if (walked !== pagers.size) {
  failures.push(`walking "next" from the first page reached ${walked} of ${pagers.size} pages`);
}

/**
 * WCAG AA contrast, measured on the rendered page in both themes.
 *
 * Reading computed styles rather than the stylesheet is the point: it resolves
 * `light-dark()`, composites the semi-transparent `color-mix` backgrounds
 * against whatever is actually behind them, and picks up Shiki's per-token
 * custom properties, none of which can be read off the source. A palette edit
 * that drops a colour below AA is invisible on the page to anyone who is not
 * already struggling to read it, so nothing else here would catch it.
 */
/**
 * The topbar at every width it changes shape at.
 *
 * This bug has now shipped twice. The badges beside the wordmark cannot shrink
 * and `.brand-wrap` can, so once a badge is revealed below the width it needs,
 * it spills out of the shrunken box and the search box paints over it. The
 * first fix moved one element from 560 to 640px and the row still overlapped
 * at 700. Nothing here would have noticed either time: the pages build, every
 * link resolves, the contrast pass reads colours rather than geometry, and a
 * screenshot at one width looks perfectly reasonable.
 *
 * Each width gets its own page load. Resizing one page and re-measuring is far
 * cheaper and gives different answers: Chromium does not reflow the flex row
 * the way it does on a fresh layout, so a resize sweep reported the wordmark
 * whole at 460 (it is ellipsized) and clipped at 388 (it is not). Both
 * readings were wrong in opposite directions, which is worse than no check.
 *
 * The wordmark rule is the one that matters most and is the easiest to lose:
 * every badge up there is restated in the footer, but the site's own name
 * ellipsized to "Zi..." reads as a broken page.
 */
const HEADER_WIDTHS = [
  320, 360, 390, 430, 470, 480, 570, 580, 690, 700, 860, 1030, 1040, 1130,
  1140, 1280, 1440,
];
/**
 * Every width is measured twice: once as the machine renders it, and once with
 * every string in the row widened by letter-spacing.
 *
 * The first pass alone is not a check, it is a check of one font. `system-ui`
 * is whatever fontconfig hands the browser, and the same wordmark is 136px in
 * Noto Sans and 146px in DejaVu Sans. The widths above were measured on a
 * machine with the first and every one of them had exactly zero slack, so CI,
 * whose system-ui is the second, rendered "Zig Guide Li..." at four of them and
 * the pass here went green on the machine they were taken on. A check that only
 * agrees with the machine it was calibrated on is the failure mode this whole
 * block exists to close.
 *
 * 0.75px per character is the stand-in: it is deterministic, it needs no font
 * to be installed, and across the wordmark it is worth ~12px, more than the
 * 10px between the narrowest and widest system-ui in the wild. It is a proxy
 * for headroom rather than a real font, which is the point. Passing means the
 * row survives a system font wider than the one that rendered it.
 */
const HEADER_SPACINGS = [0, 0.75];
let headerWidths = 0;
for (const spacing of HEADER_SPACINGS) {
  for (const width of HEADER_WIDTHS) {
    const page2 = await browser.newPage({ viewport: { width, height: 800 } });
    if (spacing) {
      await page2.addInitScript((ls) => {
        document.addEventListener("DOMContentLoaded", () => {
          const s = document.createElement("style");
          s.textContent = `.topbar, .topbar * { letter-spacing: ${ls}px !important; }`;
          document.head.appendChild(s);
        });
      }, spacing);
    }
    await page2.goto(`${BASE}${PREFIX}/learn/language-basics/pointers/`, {
      waitUntil: "domcontentloaded",
    });
    const seen = await page2.evaluate(() => {
      const boxes = [...document.querySelectorAll(".topbar > *, .brand-wrap > *")]
        .filter((e) => getComputedStyle(e).display !== "none")
        .filter((e) => !e.classList.contains("brand-wrap"))
        .map((e) => ({ name: (e.className || e.tagName).toString().split(" ")[0], ...e.getBoundingClientRect().toJSON() }))
        .filter((b) => b.width > 0)
        .sort((a, b) => a.left - b.left);

      let collision = null;
      for (let i = 1; i < boxes.length; i++) {
        if (boxes[i].left < boxes[i - 1].right - 0.5) {
          collision = `${boxes[i - 1].name} overlaps ${boxes[i].name}`;
        }
      }

      const brand = document.querySelector(".brand");
      // Own computed display, not visibility: the nav panel holding the
      // fallback copy is closed on a phone, which is not the same as absent.
      const shown = (sel) => {
        const el = document.querySelector(sel);
        return el !== null && getComputedStyle(el).display !== "none";
      };
      const bar = document.querySelector(".topbar");
      const last = boxes[boxes.length - 1];
      return {
        collision,
        truncated: brand.scrollWidth > brand.clientWidth + 1,
        // Where the overflow goes once the wordmark stops absorbing it. The
        // row shrinking the search box is the intended degradation; the row
        // pushing its last control past the viewport is not, and it is
        // invisible in a screenshot because the body clips it.
        spill: Math.round(last.right - bar.getBoundingClientRect().right),
        migrationReachable: shown(".topbar-link") || shown(".nav-aside"),
        // The footer carries it at every width, but the footer is the bottom
        // of a long chapter. The topbar or the nav panel has to have it too.
        blogReachable: shown('.topbar a[href$="/blog/"]') || shown(".nav-aside"),
      };
    });

    headerWidths++;
    const at = `topbar at ${width}px${spacing ? ` (+${spacing}px letter-spacing)` : ""}`;
    if (seen.collision) failures.push(`${at}: ${seen.collision}`);
    // No width exemption. There used to be one below 388px, where the wordmark
    // was said not to fit at all, but 388 was itself a measurement of one font.
    // The brand no longer shrinks at any width, so the rule is simply that the
    // site's name is never rendered as "Zig Guide Li...".
    if (seen.truncated) failures.push(`${at}: the wordmark is ellipsized`);
    if (seen.spill > 1) {
      failures.push(`${at}: the row spills ${seen.spill}px past the viewport`);
    }
    if (!seen.migrationReachable) {
      failures.push(`${at}: "On an older Zig?" is on no surface`);
    }
    if (!seen.blogReachable) {
      failures.push(`${at}: "Blog" is in neither the topbar nor the nav panel`);
    }
    await page2.close();
  }
}

const THEME_PAGES = [
  `${PREFIX}/`,
  `${PREFIX}/learn/language-basics/optionals/`,
  `${PREFIX}/learn/networking/`,
  // Carries a compile-only playground, so it is the only one of these that
  // measures `.pg-note` and `.pg-try`. Both sit on small muted text, which is
  // exactly where a palette edit stops being legible first.
  `${PREFIX}/learn/os/signals/`,
];

/*
 * Both axes, every combination. A palette is a block of token overrides and a
 * theme picks a column out of each one, so the two multiply rather than
 * overlap: a pair that clears AA in Zig dark says nothing about the same pair
 * in Nord dark, where a lighter accent sits on a lighter surface.
 *
 * One page load serves all twelve, and that is not a shortcut. Nothing here
 * measures loading; it reads computed styles, and both attributes are pure CSS
 * switches that the browser has fully resolved by the time the next evaluate
 * runs. Reloading per combination would have turned 4 loads into 48 to learn
 * the same thing.
 */
const PALETTES = ["studio", "paper", "zig", "nord", "washi", "arcade"];

let contrastChecks = 0;
for (const href of THEME_PAGES) {
  await page.goto(BASE + href, { waitUntil: "networkidle" });
  for (const palette of PALETTES) {
  for (const theme of ["light", "dark"]) {
    await page.evaluate(({ t, p }) => {
      document.documentElement.dataset.theme = t;
      // "studio" is the absence of the attribute, exactly as the picker writes
      // it, so this measures the default state rather than a value no block
      // in the stylesheet defines.
      if (p === "studio") delete document.documentElement.dataset.palette;
      else document.documentElement.dataset.palette = p;
      // The festive footer row, when this build carries one. Its colours do
      // not depend on the date, so it is revealed and measured pressed here
      // rather than only on the days the real clock says it shows.
      const festive = document.querySelector(".festive-pick");
      if (festive) {
        festive.hidden = false;
        festive.querySelector(".festive-switch")?.setAttribute("aria-pressed", "true");
      }
    }, { t: theme, p: palette });

    const results = await page.evaluate(() => {
      const srgb = (c) => (c <= 0.03928 ? c / 12.92 : ((c + 0.055) / 1.055) ** 2.4);
      const parse = (s) => {
        const n = (s.match(/[\d.]+/g) ?? []).map(Number);
        if (!s.startsWith("color(")) return n;
        // Chromium serialises the result of `color-mix()` as
        // `color(srgb r g b / a)`, and those channels run 0 to 1 rather than
        // 0 to 255. Read as though they were 0 to 255 every translucent accent
        // fill composited as near-black, which moved the measured ratio in
        // opposite directions in the two themes: too harsh on light, where the
        // text is dark, and too generous on dark, where it is not. Any colour
        // space but srgb is refused rather than guessed at, because scaling a
        // display-p3 channel into sRGB is wrong without saying so.
        if (!s.startsWith("color(srgb")) throw new Error(`unhandled colour space: ${s}`);
        return [n[0] * 255, n[1] * 255, n[2] * 255, ...n.slice(3)];
      };
      const lum = ([r, g, b]) =>
        0.2126 * srgb(r / 255) + 0.7152 * srgb(g / 255) + 0.0722 * srgb(b / 255);
      const over = (fg, bg) => {
        const a = fg[3] ?? 1;
        return [0, 1, 2].map((i) => fg[i] * a + bg[i] * (1 - a));
      };

      // Walk up compositing every translucent layer until something opaque.
      const backdrop = (el) => {
        const layers = [];
        for (let n = el; n; n = n.parentElement) {
          const c = parse(getComputedStyle(n).backgroundColor);
          if (c.length && (c[3] ?? 1) > 0) {
            layers.push(c);
            if ((c[3] ?? 1) === 1) break;
          }
        }
        layers.push([255, 255, 255]);
        return layers.reduceRight((acc, c) => over(c, acc));
      };

      const out = [];
      const seen = new Set();
      const selectors = [
        "main p",
        "main li",
        "main a",
        ".section-index span",
        ".sidebar a",
        ".nav-track",
        ".status-sub",
        ".status-sub a",
        ".pg-status",
        ".pg-note",
        ".pg-run",
        ".unofficial",
        ".theme-toggle",
        ".festive-greeting",
        ".festive-switch",
        ".astro-code span",
      ];

      for (const sel of selectors) {
        let n = 0;
        for (const el of document.querySelectorAll(sel)) {
          if (n >= 12) break;
          const text = (el.textContent ?? "").trim();
          if (!text) continue;
          const cs = getComputedStyle(el);
          if (cs.visibility === "hidden" || cs.display === "none") continue;
          if (!el.getClientRects().length) continue;

          const fg = parse(cs.color);
          if (!fg.length) continue;
          const composed = over(fg, backdrop(el));
          const [hi, lo] = [lum(composed), lum(backdrop(el))].sort((a, b) => b - a);
          const ratio = (hi + 0.05) / (lo + 0.05);

          // WCAG large text: 24px, or 18.66px at 700+.
          const size = parseFloat(cs.fontSize);
          const weight = parseInt(cs.fontWeight, 10) || 400;
          const large = size >= 24 || (size >= 18.66 && weight >= 700);
          const need = large ? 3 : 4.5;

          const key = `${sel}|${cs.color}|${ratio.toFixed(2)}`;
          if (seen.has(key)) continue;
          seen.add(key);
          n++;
          out.push({ sel, ratio, need, color: cs.color, sample: text.slice(0, 28) });
        }
      }
      return out;
    });

    for (const r of results) {
      contrastChecks++;
      if (r.ratio < r.need) {
        failures.push(
          `${palette} ${theme} ${href} "${r.sel}" ${r.ratio.toFixed(2)}:1 ` +
            `needs ${r.need}:1 (${r.color}, "${r.sample}")`,
        );
      }
    }
  }
  }
}

/*
 * `--code-*` against what Shiki actually emits.
 *
 * Those tokens exist because Shiki puts its colours on the elements it
 * rendered and nowhere else, so the browser-built editor cannot read them and
 * has to be told. Told once, they are a copy, and a copy goes stale in silence:
 * a Shiki version bump that retuned `github-dark-high-contrast` would leave
 * every pre-rendered block on the site correct and every editor a shade off,
 * with nothing failing anywhere. So the copy is checked against the original,
 * in the direction that matters. A token the editor holds and the page never
 * uses is harmless; a colour the page paints and the editor does not have is
 * the drift.
 */
let codeTokens = 0;
for (const href of [
  `${PREFIX}/learn/language-basics/optionals/`,
  `${PREFIX}/learn/getting-started/hello-world/`,
]) {
  await page.goto(BASE + href, { waitUntil: "domcontentloaded" });
  for (const theme of ["light", "dark"]) {
    await page.evaluate((t) => {
      document.documentElement.dataset.theme = t;
    }, theme);

    const drift = await page.evaluate(() => {
      // Compared as painted, not as written: `#A0111F` and `#a0111f` are the
      // same colour and only the browser agrees on how to say so.
      const probe = document.createElement("span");
      document.body.appendChild(probe);
      const paint = (value) => {
        probe.style.color = "";
        probe.style.color = value;
        return getComputedStyle(probe).color;
      };

      const root = getComputedStyle(document.documentElement);
      const known = new Set(
        ["fg", "comment", "keyword", "string", "literal", "name", "call"].map((n) =>
          paint(root.getPropertyValue(`--code-${n}`).trim()),
        ),
      );

      const used = new Map();
      for (const span of document.querySelectorAll(".astro-code span")) {
        if ((span.textContent ?? "").trim() && !span.querySelector("span")) {
          const c = getComputedStyle(span).color;
          if (!used.has(c)) used.set(c, (span.textContent ?? "").trim().slice(0, 20));
        }
      }

      const block = document.querySelector(".astro-code");
      const out = {
        blockBg: block ? getComputedStyle(block).backgroundColor : null,
        codeBg: paint(root.getPropertyValue("--code-bg").trim()),
        missing: [...used].filter(([c]) => !known.has(c)),
        counted: used.size,
      };
      probe.remove();
      return out;
    });

    codeTokens++;
    if (!drift.counted) failures.push(`${href} has no highlighted code to check --code-* against`);
    if (drift.blockBg !== drift.codeBg) {
      failures.push(
        `${theme} ${href} --code-bg ${drift.codeBg} is not the block's ${drift.blockBg}`,
      );
    }
    for (const [color, sample] of drift.missing) {
      failures.push(
        `${theme} ${href} Shiki paints ${color} ("${sample}") and no --code-* token has it`,
      );
    }
  }
  await page.evaluate(() => delete document.documentElement.dataset.theme);
}

/*
 * The palette picker, and with it the progressive-enhancement contract the
 * search box and the theme toggle keep.
 *
 * Two failures live here and neither one is visible in a screenshot. The first
 * is the picker not working: a row of three buttons that set nothing looks
 * exactly like a row of three buttons that do. The second is the opposite and
 * is the reason `[hidden]` carries an `!important` in the stylesheet: `[hidden]`
 * is a user-agent rule, so any author `display` on the same element beats it,
 * and every control revealed by script sets one. Without that rule the JS-off
 * page renders all of them, inert, which is precisely what shipping them
 * hidden was meant to prevent.
 */
let pickerChecks = 0;
{
  const href = `${PREFIX}/learn/language-basics/optionals/`;
  await page.goto(BASE + href, { waitUntil: "networkidle" });

  const wired = await page.evaluate(() => {
    const row = document.querySelector(".palette-pick");
    const buttons = [...document.querySelectorAll("[data-palette-set]")];
    return {
      revealed: row !== null && !row.hidden,
      count: buttons.length,
      pressed: buttons.filter((b) => b.getAttribute("aria-pressed") === "true").length,
      // Nothing chosen yet, so the default is the attribute's absence.
      attr: document.documentElement.dataset.palette ?? null,
    };
  });
  pickerChecks++;
  if (!wired.revealed) failures.push("palette picker: never revealed by its script");
  if (wired.count !== 6) failures.push(`palette picker: ${wired.count} swatches, expected 6`);
  if (wired.pressed !== 1) failures.push(`palette picker: ${wired.pressed} pressed, expected 1`);
  if (wired.attr !== null) failures.push(`palette picker: default wrote data-palette="${wired.attr}"`);

  for (const id of ["nord", "zig", "paper", "washi", "arcade", "studio"]) {
    await page.click(`[data-palette-set="${id}"]`);
    const after = await page.evaluate((chosen) => {
      const button = document.querySelector(`[data-palette-set="${chosen}"]`);
      return {
        attr: document.documentElement.dataset.palette ?? null,
        pressed: button.getAttribute("aria-pressed") === "true",
        others: [...document.querySelectorAll("[data-palette-set]")]
          .filter((b) => b.getAttribute("aria-pressed") === "true").length,
        stored: localStorage.getItem("palette"),
      };
    }, id);

    // Paper is the default and so is written as no attribute at all, which is
    // what makes it survive a later change to the base tokens.
    const want = id === "studio" ? null : id;
    pickerChecks++;
    if (after.attr !== want) {
      failures.push(`palette picker: clicking ${id} left data-palette=${after.attr}`);
    }
    if (!after.pressed || after.others !== 1) {
      failures.push(`palette picker: clicking ${id} left ${after.others} swatch(es) pressed`);
    }
    if (after.stored !== id) {
      failures.push(`palette picker: clicking ${id} stored "${after.stored}"`);
    }
  }

  // The choice has to outlive the page, and it has to be applied before the
  // stylesheet resolves a single `light-dark()` or every navigation flashes.
  await page.evaluate(() => localStorage.setItem("palette", "nord"));
  await page.goto(BASE + `${PREFIX}/learn/networking/`, { waitUntil: "domcontentloaded" });
  const restored = await page.evaluate(() => document.documentElement.dataset.palette ?? null);
  pickerChecks++;
  if (restored !== "nord") {
    failures.push(`palette picker: choice did not survive navigation (${restored})`);
  }
  await page.evaluate(() => localStorage.removeItem("palette"));

  // A value no block in the stylesheet defines must not reach <html>, or the
  // reader is left on a palette made of whatever the base tokens happen to be.
  await page.evaluate(() => localStorage.setItem("palette", "solarized"));
  await page.goto(BASE + href, { waitUntil: "domcontentloaded" });
  const junk = await page.evaluate(() => document.documentElement.dataset.palette ?? null);
  pickerChecks++;
  if (junk !== null) failures.push(`palette picker: accepted unknown palette "${junk}"`);
  await page.evaluate(() => localStorage.removeItem("palette"));

  // A shared link carries a look: the query string applies it before first
  // paint, stores it so the next page keeps it, and leaves the address bar.
  await page.goto(BASE + href + "?theme=dark&palette=washi#top", { waitUntil: "domcontentloaded" });
  const linked = await page.evaluate(() => ({
    theme: document.documentElement.dataset.theme ?? null,
    palette: document.documentElement.dataset.palette ?? null,
    stored: [localStorage.getItem("theme"), localStorage.getItem("palette")].join(","),
    search: location.search,
    hash: location.hash,
  }));
  pickerChecks++;
  if (linked.theme !== "dark" || linked.palette !== "washi") {
    failures.push(`look from URL: got theme=${linked.theme} palette=${linked.palette}`);
  }
  if (linked.stored !== "dark,washi") failures.push(`look from URL: stored "${linked.stored}"`);
  if (linked.search !== "" || linked.hash !== "#top") {
    failures.push(`look from URL: address left as "${linked.search}${linked.hash}"`);
  }

  // `palette=studio` has to clear a stored palette, and a junk value must
  // neither reach <html> nor overwrite what is stored.
  await page.goto(BASE + href + "?palette=studio&theme=sepia", { waitUntil: "domcontentloaded" });
  const reset = await page.evaluate(() => ({
    theme: document.documentElement.dataset.theme ?? null,
    palette: document.documentElement.dataset.palette ?? null,
    stored: [localStorage.getItem("theme"), localStorage.getItem("palette")].join(","),
  }));
  pickerChecks++;
  if (reset.palette !== null || reset.theme !== "dark" || reset.stored !== "dark,studio") {
    failures.push(`look from URL: studio/junk gave ${JSON.stringify(reset)}`);
  }
  await page.evaluate(() => {
    localStorage.removeItem("palette");
    localStorage.removeItem("theme");
  });
}

/*
 * The paint studio (src/components/PaintStudio.astro, src/scripts/paint.ts).
 *
 * `zig build verify` already checked that the wasm draws the engine's demo
 * picture with the pixels the native tests pinned. What only a browser can
 * check is the front end: that pointer events reach the engine, and that the
 * canvas shows exactly what the engine holds. So after every action the
 * canvas is hashed and compared with the engine's own hash of its display.
 * A saved PNG is decoded by tools/picture.mjs, which shares no code with the
 * engine's encoder, and must hold the same pixels.
 */
let paintChecks = 0;
{
  const chapter = `${PREFIX}/learn/paint/a-paint-program/`;
  const check = (ok, message) => {
    paintChecks++;
    if (!ok) failures.push(`paint: ${message}`);
  };
  const context = await browser.newContext({ viewport: { width: 1280, height: 900 }, acceptDownloads: true });
  await stubThirdParty(context);
  const tab = await context.newPage();
  await tab.goto(BASE + chapter + "?festive=off", { waitUntil: "networkidle" });

  await tab.locator(".paint-start").click();
  await tab
    .waitForFunction(() => document.querySelector(".paint")?.dataset.ready === "true", null, { timeout: 15000 })
    .catch(() => {});
  const ready = await tab.evaluate(() => document.querySelector(".paint")?.dataset.ready === "true");
  check(ready, "the studio did not start");

  if (ready) {
    const settle = () => tab.evaluate(() => new Promise((r) => requestAnimationFrame(() => requestAnimationFrame(r))));
    const canvasHash = () =>
      tab.evaluate(() => {
        const c = document.querySelector(".paint-canvas");
        const d = c.getContext("2d").getImageData(0, 0, c.width, c.height).data;
        let h = 0x811c9dc5;
        for (let i = 0; i < d.length; i += 4) for (let k = 0; k < 3; k++) h = Math.imul(h ^ d[i + k], 0x01000193) >>> 0;
        return h;
      });
    const engineHash = () => tab.evaluate(() => document.querySelector(".paint").engineHash());
    const agrees = async (when) => {
      await settle();
      const c = await canvasHash();
      check(c === (await engineHash()), `the canvas differs from the engine's display ${when}`);
      return c;
    };

    check(await tab.evaluate(() => document.querySelector(".paint").engineSelfTest()), "the browser build drew the demo picture differently from the native tests");
    const blank = await agrees("on a new document");

    const box = await tab.locator(".paint-canvas").boundingBox();
    const at = (x, y) => [box.x + (x * box.width) / 640, box.y + (y * box.height) / 400];
    const drag = async (points) => {
      await tab.mouse.move(...at(...points[0]));
      await tab.mouse.down();
      for (const p of points.slice(1)) await tab.mouse.move(...at(...p));
      await tab.mouse.up();
    };

    await drag(Array.from({ length: 25 }, (_, i) => [60 + i * 20, 100 + (i % 5) * 12]));
    const stroked = await agrees("after a stroke");
    check(stroked !== blank, "a stroke did not change the canvas");

    await tab.keyboard.press("Control+z");
    check((await agrees("after Ctrl+Z")) === blank, "Ctrl+Z did not return to the blank page");
    await tab.locator('[data-control="redo"]').click();
    check((await agrees("after Redo")) === stroked, "Redo did not bring the stroke back");

    // A fill and an erase on the top layer.
    await tab.selectOption('[data-control="layer"]', "1");
    await tab.locator('input[name="paint-tool"][value="fill"]').check();
    await tab.mouse.click(...at(600, 380));
    await agrees("after a fill");
    await tab.locator('input[name="paint-tool"][value="eraser"]').check();
    await drag([[20, 250], [320, 250], [620, 250]]);
    const erased = await agrees("after erasing");

    // A stroke interrupted by losing focus is dropped, not committed.
    await tab.locator('input[name="paint-tool"][value="brush"]').check();
    await tab.mouse.move(...at(300, 40));
    await tab.mouse.down();
    await tab.mouse.move(...at(420, 60));
    await tab.evaluate(() => window.dispatchEvent(new Event("blur")));
    await tab.mouse.up();
    check((await agrees("after an interrupted stroke")) === erased, "an interrupted stroke was committed");

    const [download] = await Promise.all([
      tab.waitForEvent("download"),
      tab.locator('[data-control="save"]').click(),
    ]);
    const bytes = await readFile(await download.path());
    try {
      const png = parsePng(new Uint8Array(bytes));
      check(png.width === 640 && png.height === 400, `saved PNG is ${png.width}x${png.height}`);
      check(parseInt(fnv1a32(png.pixels), 16) === erased, "the saved PNG does not hold the pixels on the canvas");
    } catch (err) {
      check(false, `the saved PNG does not decode: ${err.message}`);
    }

    // A project saved and opened again must give back the same picture. A
    // damaged copy must be refused and leave the picture as it was.
    const [projectDownload] = await Promise.all([
      tab.waitForEvent("download"),
      tab.locator('[data-control="project-save"]').click(),
    ]);
    const project = await readFile(await projectDownload.path());
    check(project.subarray(0, 4).toString() === "ZPNT", "a saved project does not start with ZPNT");
    await tab.locator('[data-control="undo"]').click(); // change the picture first
    await tab.locator('[data-control="project-file"]').setInputFiles({ name: "painting.zpaint", mimeType: "application/octet-stream", buffer: project });
    await tab.waitForFunction(() => /^Opened /.test(document.querySelector(".paint-status").textContent), null, { timeout: 5000 }).catch(() => {});
    check((await agrees("after opening a project")) === erased, "opening a saved project did not restore the picture");

    const damaged = Buffer.from(project);
    damaged[damaged.length - 5] ^= 0xff;
    await tab.locator('[data-control="project-file"]').setInputFiles({ name: "bad.zpaint", mimeType: "application/octet-stream", buffer: damaged.subarray(0, damaged.length - 3) });
    await tab.waitForFunction(() => /^Not opened/.test(document.querySelector(".paint-status").textContent), null, { timeout: 5000 }).catch(() => {});
    check(/^Not opened/.test(await tab.locator(".paint-status").textContent()), "a damaged project was not refused");
    check((await agrees("after refusing a damaged project")) === erased, "a refused project changed the picture");

    // A brush saved as a preset loads back and shows up in the Brush menu.
    await tab.selectOption('[data-control="preset"]', "calligraphy");
    const [presetDownload] = await Promise.all([
      tab.waitForEvent("download"),
      tab.locator('[data-control="preset-save"]').click(),
    ]);
    const presetJson = JSON.parse(await readFile(await presetDownload.path(), "utf8"));
    // Exactly 0.2: the engine writes the shortest decimal, not the widened f32.
    check(presetJson.version === 1 && presetJson.brush.aspect === 0.2, `a saved preset does not hold the calligraphy brush (aspect ${presetJson.brush.aspect})`);
    presetJson.name = "Gate nib";
    await tab.locator('[data-control="preset-file"]').setInputFiles({ name: "nib.json", mimeType: "application/json", buffer: Buffer.from(JSON.stringify(presetJson)) });
    await tab.waitForFunction(() => /^Loaded the brush/.test(document.querySelector(".paint-status").textContent), null, { timeout: 5000 }).catch(() => {});
    check((await tab.locator('[data-control="preset"] option:checked').textContent()) === "Gate nib", "a loaded preset is not selected in the Brush menu");
  }
  await context.close();

  // The watercolour lab, on its own chapter. Its grid is 80 by 50 and the
  // canvas holds exactly that, so the canvas must equal the engine's render.
  // Steps run in the browser build must keep every bit of pigment.
  {
    const wcTab = await (await browser.newContext()).newPage();
    await stubThirdParty(wcTab.context());
    await wcTab.goto(BASE + `${PREFIX}/learn/paint/watercolour/?festive=off`, { waitUntil: "networkidle" });
    await wcTab.locator(".wc-start").click();
    await wcTab
      .waitForFunction(() => document.querySelector(".wc")?.dataset.ready === "true", null, { timeout: 15000 })
      .catch(() => {});
    const wcReady = await wcTab.evaluate(() => document.querySelector(".wc")?.dataset.ready === "true");
    check(wcReady, "the watercolour lab did not start");
    if (wcReady) {
      await wcTab.evaluate(() => document.querySelector(".wc").wcPause());
      // A locator click scrolls the canvas into view first; a raw mouse
      // click at its box lands outside the window when it is below the fold.
      await wcTab.locator(".wc-canvas").click();
      const before = await wcTab.evaluate(() => document.querySelector(".wc").wcPigment());
      check(before > 0, "a click dropped no pigment");
      await wcTab.evaluate(() => document.querySelector(".wc").wcStep(90));
      const after = await wcTab.evaluate(() => document.querySelector(".wc").wcPigment());
      check(Math.abs(after - before) <= before * 1e-4, `pigment changed over 90 steps: ${before} -> ${after}`);
      const same = await wcTab.evaluate(() => {
        const c = document.querySelector(".wc-canvas");
        const d = c.getContext("2d").getImageData(0, 0, c.width, c.height).data;
        let h = 0x811c9dc5;
        for (let i = 0; i < d.length; i += 4) for (let k = 0; k < 3; k++) h = Math.imul(h ^ d[i + k], 0x01000193) >>> 0;
        return h === document.querySelector(".wc").wcHash();
      });
      check(same, "the watercolour canvas differs from the engine's grid");
      await wcTab.locator('[data-control="clear"]').click();
      check((await wcTab.evaluate(() => document.querySelector(".wc").wcPigment())) === 0, "Clear left pigment behind");
    }
    await wcTab.context().close();
  }

  // With scripting off, nothing in the studio may be offered.
  const bare = await browser.newContext({ javaScriptEnabled: false });
  const off = await bare.newPage();
  await off.goto(BASE + chapter, { waitUntil: "domcontentloaded" });
  const shown = await off.$$eval(".paint-start, .paint-bar, .paint-canvas", (nodes) =>
    nodes.filter((n) => getComputedStyle(n).display !== "none").map((n) => n.className),
  );
  check(shown.length === 0, `JS off: studio control(s) rendered anyway: ${shown.join(", ")}`);
  await bare.close();
}

/*
 * Search lands on a sidebar that shows where you are (src/scripts/search.ts,
 * src/scripts/nav-state.ts). A reader who expanded other sections earlier
 * searches, opens a result in a different section, and must find exactly one
 * open branch: the one that holds the chapter, with the chapter marked and in
 * view. Then the pager must not fold anything again, because the flag is read
 * once.
 */
let searchChecks = 0;
{
  const context = await browser.newContext({ viewport: { width: 1400, height: 900 } });
  await stubThirdParty(context);
  const page = await context.newPage();
  await page.goto(BASE + `${PREFIX}/learn/getting-started/hello-world/`, { waitUntil: "load" });
  await page.evaluate(() =>
    localStorage.setItem("nav-open", JSON.stringify({ "language-basics": true, "standard-library": true, networking: true })),
  );
  await page.locator(".search-input").first().fill("union find");
  await page.waitForSelector(".search-hit");
  const href = await page.locator(".search-hit").first().getAttribute("href");
  await Promise.all([page.waitForNavigation(), page.locator(".search-hit").first().click()]);
  await page.waitForTimeout(200);
  const state = await page.evaluate(() => {
    const sidebar = document.querySelector(".sidebar");
    const link = sidebar?.querySelector('a[aria-current="page"]');
    const open = [...document.querySelectorAll("details[data-nav-key]")].filter((d) => d.open);
    const top = link ? link.getBoundingClientRect().top - sidebar.getBoundingClientRect().top : -1;
    return {
      open: open.map((d) => d.dataset.navKey),
      strayOpen: open.filter((d) => !d.querySelector('[aria-current="page"]')).map((d) => d.dataset.navKey),
      marked: !!link,
      inView: !!link && top >= 0 && top + link.offsetHeight <= sidebar.clientHeight,
      bar: link ? getComputedStyle(link).boxShadow : "",
    };
  });
  searchChecks++;
  if (!href?.endsWith("/union-find/")) failures.push(`search: "union find" opened ${href}, not the Union-Find chapter`);
  searchChecks++;
  if (state.strayOpen.length) failures.push(`search: sections still open after a search: ${state.strayOpen.join(", ")}`);
  searchChecks++;
  if (!state.marked || !state.inView) failures.push(`search: the chapter is ${state.marked ? "marked but out of view" : "not marked"} in the sidebar`);
  searchChecks++;
  if (!/inset/.test(state.bar)) failures.push(`search: the current chapter has no accent bar (box-shadow "${state.bar}")`);
  // The flag is read once: a reader who opens a section again keeps it.
  await page.evaluate(() => {
    const d = document.querySelector('details[data-nav-key="networking"]');
    if (d) d.open = true;
  });
  await page.waitForTimeout(100);
  const next = await page.locator(".pager-next").first().getAttribute("href");
  if (next) {
    await page.goto(BASE + next, { waitUntil: "load" });
    const kept = await page.evaluate(() => document.querySelector('details[data-nav-key="networking"]')?.open ?? false);
    searchChecks++;
    if (!kept) failures.push("search: the fold happened again on the next page; the flag must be read once");
  }
  await context.close();
}

/* Every script-revealed control, with scripting off. */
let jsOffChecks = 0;
{
  const context = await browser.newContext({ javaScriptEnabled: false });
  const bare = await context.newPage();
  await bare.goto(BASE + `${PREFIX}/learn/language-basics/optionals/`, {
    waitUntil: "domcontentloaded",
  });
  const visible = await bare.$$eval(
    ".palette-pick, .theme-toggle, .festive-toran, [hidden]",
    (nodes) =>
      nodes
        .filter((n) => getComputedStyle(n).display !== "none")
        .map((n) => (n.className || n.tagName).toString().split(" ")[0]),
  );
  jsOffChecks++;
  if (visible.length) {
    failures.push(`JS off: inert control(s) rendered anyway: ${visible.join(", ")}`);
  }
  // The floor the whole site stands on: a snippet is still readable code.
  const readable = await bare.$$eval(".astro-code", (n) => n.length);
  jsOffChecks++;
  if (!readable) failures.push("JS off: no snippet rendered as a code block");

  // A stepped figure is its final frame with scripting off: the drawing and
  // the caption, and no controls.
  await bare.goto(BASE + `${PREFIX}/learn/competitive-programming/binary-search/`, {
    waitUntil: "domcontentloaded",
  });
  const frame = await bare.$$eval(".trace-figure", (figures) =>
    figures.map((f) => ({
      parts: f.querySelectorAll("svg [data-tinyfly]").length,
      caption: f.querySelector("figcaption")?.textContent?.trim() ?? "",
      controls: f.querySelectorAll(".tf-ctl").length,
    })),
  );
  jsOffChecks++;
  if (frame.length === 0) failures.push("JS off: the binary search chapter shows no trace figure");
  for (const f of frame) {
    if (!f.parts || !f.caption || f.controls) {
      failures.push(`JS off: a trace figure has ${f.parts} drawn parts, caption "${f.caption}", ${f.controls} controls`);
    }
  }
  await context.close();
}

/*
 * Riddle shorts (src/channels.ts, src/scripts/riddle.ts).
 *
 * The privacy page makes a promise this checks by watching every request:
 * nothing from YouTube loads until a chapter's card is half on screen, or a
 * card's Play is pressed. Then:
 *
 * - On a chapter, scrolling to the card starts a muted player inside it, and
 *   the card does not change height, so the pager below does not jump.
 * - With reduced motion it does not start; Play does, with sound.
 * - The home page cards never start by themselves; Play embeds the player.
 *
 * The chapter has to be long enough that its card starts below the fold, or
 * "nothing before the scroll" would be checking nothing, so that is asserted.
 */
let riddleChecks = 0;
{
  const chapter = `${PREFIX}/learn/language-basics/optionals/`;
  const open = async (options = {}) => {
    const context = await browser.newContext(options);
    const youtube = [];
    context.on("request", (r) => {
      if (/youtube(-nocookie)?\.com|ytimg\.com/.test(r.url())) youtube.push(r.url());
    });
    await stubThirdParty(context);
    return { context, tab: await context.newPage(), youtube };
  };
  const check = (ok, message) => {
    riddleChecks++;
    if (!ok) failures.push(`riddle: ${message}`);
  };
  const playerSrc = (tab) =>
    tab
      .locator("[data-short-card] iframe.riddle-player")
      .first()
      .getAttribute("src", { timeout: 5000 })
      .catch(() => null);

  // Autoplay on a chapter.
  {
    const { context, tab, youtube } = await open();
    await tab.goto(BASE + chapter, { waitUntil: "networkidle" });
    const card = tab.locator(".riddle-break");
    check((await card.count()) === 1, `${chapter} has no riddle card`);
    const below = await card.evaluate((n) => n.getBoundingClientRect().top > innerHeight);
    check(below, `${chapter} card is on screen at load; pick a longer chapter for this check`);
    check(youtube.length === 0, `${chapter} contacted YouTube before the card was on screen: ${youtube[0]}`);
    const before = await card.evaluate((n) => n.getBoundingClientRect().height);
    await card.scrollIntoViewIfNeeded();
    const src = await playerSrc(tab);
    check(
      !!src?.startsWith("https://www.youtube-nocookie.com/embed/") && /[?&]mute=1\b/.test(src),
      `${chapter} scrolling to the card did not start a muted player (src ${src})`,
    );
    const after = await card.evaluate((n) => n.getBoundingClientRect().height);
    check(Math.abs(after - before) < 1, `${chapter} card changed height when the video loaded: ${before} -> ${after}`);
    await context.close();
  }

  // Reduced motion: a button, and nothing moves until it is pressed.
  {
    const { context, tab, youtube } = await open({ reducedMotion: "reduce" });
    await tab.goto(BASE + chapter, { waitUntil: "networkidle" });
    await tab.locator(".riddle-break").scrollIntoViewIfNeeded();
    await tab.waitForTimeout(500);
    check(youtube.length === 0, `reduced motion: ${chapter} loaded YouTube without a click: ${youtube[0]}`);
    await tab.locator("a[data-short]").first().click();
    const src = await playerSrc(tab);
    check(
      !!src?.startsWith("https://www.youtube-nocookie.com/embed/") && !/[?&]mute=1\b/.test(src),
      `reduced motion: Play did not embed an unmuted player (src ${src})`,
    );
    check(tab.url() === BASE + chapter, `reduced motion: Play navigated away to ${tab.url()}`);
    await context.close();
  }

  // The home page strip never starts by itself.
  {
    const home = `${PREFIX}/`;
    const { context, tab, youtube } = await open();
    await tab.goto(BASE + home, { waitUntil: "networkidle" });
    const play = tab.locator(".riddle-strip a[data-short]").first();
    check((await play.count()) === 1, "the home page has no riddle strip");
    const href = await play.getAttribute("href");
    check(
      /^https:\/\/www\.youtube\.com\/shorts\/[\w-]{11}$/.test(href ?? ""),
      `home Play link is not a YouTube short: ${href}`,
    );
    await play.scrollIntoViewIfNeeded();
    await tab.waitForTimeout(500);
    check(youtube.length === 0, `home loaded YouTube without a click: ${youtube[0]}`);
    await play.click();
    const src = await playerSrc(tab);
    check(!!src?.startsWith("https://www.youtube-nocookie.com/embed/"), `home Play did not embed the player (src ${src})`);
    check(tab.url() === BASE + home, `home Play navigated away to ${tab.url()}`);
    await context.close();
  }
}

/*
 * Festive decorations, against a faked clock.
 *
 * The build decides whether a festival is carried at all, and the page says
 * which in `<meta name="festival">`. When it carries none the block is skipped,
 * so the gate does not start failing the day after a festival ends. When it
 * carries one, every check runs at an instant chosen from that window rather
 * than at whatever time CI happens to run.
 *
 * Each case gets its own context: `sessionStorage` is what keeps petals to one
 * fall per session, and `reducedMotion` is fixed when a context is created.
 */
let festiveChecks = 0;
{
  const probe = await page.request.get(`${BASE}${PREFIX}/`);
  const meta = (await probe.text()).match(/<meta name="festival" content="(\S+) (\S+) (\S+)"/);
  if (!meta) {
    console.log("festive: no festival in this build, skipped");
  } else {
    const [, id, start, end] = meta;
    const inside = Date.parse(start) + 24 * 60 * 60 * 1000;
    const chapter = `${BASE}${PREFIX}/learn/language-basics/optionals/`;
    const other = `${BASE}${PREFIX}/learn/language-basics/slices/`;
    const fail = (m) => failures.push(`festive: ${m}`);

    const open = async (time, options = {}) => {
      const context = await browser.newContext(options);
      await stubThirdParty(context);
      await context.clock.install({ time });
      const p = await context.newPage();
      const tinyfly = [];
      const errors = [];
      p.on("response", (r) => {
        if (r.url().includes("/vendor/tinyfly/")) tinyfly.push(r.status());
      });
      p.on("pageerror", (e) => errors.push(e.message));
      p.on("console", (m) => {
        if (m.type() === "error" || m.type() === "warning") errors.push(m.text());
      });
      return { context, p, tinyfly, errors };
    };
    const state = (p) =>
      p.evaluate(() => ({
        attr: document.documentElement.dataset.festive ?? null,
        toran: getComputedStyle(document.querySelector(".festive-toran")).display !== "none",
        row: !document.querySelector(".festive-pick")?.hidden,
        pressed: document.querySelector(".festive-switch")?.getAttribute("aria-pressed"),
        petals: document.querySelectorAll(".festive-petals").length,
        mouse: document.querySelector(".festive-mouse")?.style.transform ?? null,
        overflow: document.scrollingElement.scrollWidth > window.innerWidth,
      }));

    // Inside the window: garland, switch, one fall of petals that clears.
    {
      const { context, p, tinyfly, errors } = await open(inside);
      await p.goto(chapter, { waitUntil: "load" });
      // The page's timers run on the fake clock and the script fetch on the
      // real one, so advance both until the petals are up or 5s have passed.
      for (let i = 0; i < 50; i++) {
        await p.clock.runFor(100);
        if (await p.evaluate(() => document.querySelector(".festive-petals"))) break;
        await new Promise((ok) => setTimeout(ok, 100));
      }
      const s = await state(p);
      festiveChecks++;
      if (s.attr !== id) fail(`inside the window data-festive is ${s.attr}, expected ${id}`);
      if (!s.toran) fail("inside the window the garland is not painted");
      if (!s.row || s.pressed !== "true") fail("inside the window the footer switch is not shown pressed");
      if (!tinyfly.length || tinyfly.some((c) => c !== 200)) {
        fail(`tinyfly was not served (${JSON.stringify(tinyfly)})`);
      }
      if (!(await p.evaluate(() => typeof window.tinyfly?.fromTo === "function"))) {
        fail("tinyfly loaded without a fromTo on its global");
      }
      if (s.petals !== 1) fail("no petal layer on the first page of a session");
      if (s.overflow) fail("the decorations widen the page");
      // Mushak's lap: tinyfly is writing a transform, and it changes.
      await p.clock.runFor(2000);
      const lapA = (await state(p)).mouse;
      await p.clock.runFor(1000);
      const lapB = (await state(p)).mouse;
      festiveChecks++;
      if (!lapA || lapA === lapB) fail(`the mouse is not running (${lapA} then ${lapB})`);
      // The lap is capped at 16s after a 0.6s start; petals end sooner.
      await p.clock.runFor(18_000);
      festiveChecks++;
      if ((await state(p)).petals !== 0) fail("the petal layer is still there after the lap");

      // Second page of the same session: garland, but no second fall.
      await p.goto(other, { waitUntil: "load" });
      await p.clock.runFor(1000);
      const again = await state(p);
      festiveChecks++;
      if (again.attr !== id || again.petals !== 0) {
        fail("petals fell again on the second page of a session");
      }

      // ...until a minute of visible time has passed, on any page.
      await p.clock.runFor(60_000);
      let repeated = false;
      for (let i = 0; i < 30 && !repeated; i++) {
        await p.clock.runFor(100);
        repeated = (await state(p)).petals === 1;
        if (!repeated) await new Promise((ok) => setTimeout(ok, 100));
      }
      festiveChecks++;
      if (!repeated) fail("the celebration did not come round again after a minute");

      // The switch: off survives navigation, and on comes back.
      await p.click(".festive-switch");
      const off = await state(p);
      festiveChecks++;
      if (off.attr !== null || off.toran || off.pressed !== "false") {
        fail("switching decorations off left them painted");
      }
      await p.goto(chapter, { waitUntil: "load" });
      const stillOff = await state(p);
      festiveChecks++;
      if (stillOff.attr !== null || !stillOff.row) {
        fail("switching decorations off did not survive navigation, or hid the switch");
      }
      await p.click(".festive-switch");
      festiveChecks++;
      if ((await state(p)).attr !== id) fail("switching decorations back on did nothing");
      // Switching on replays the petals and the mouse.
      let replayed = false;
      for (let i = 0; i < 30 && !replayed; i++) {
        await p.clock.runFor(100);
        replayed = (await state(p)).petals === 1;
        if (!replayed) await new Promise((ok) => setTimeout(ok, 100));
      }
      festiveChecks++;
      if (!replayed) fail("switching decorations back on did not replay the celebration");
      if (errors.length) fail(`console: ${errors.join(" | ")}`);
      await context.close();
    }

    // Either side of the window: nothing painted, nothing fetched.
    for (const [label, time] of [
      ["a minute before the start", Date.parse(start) - 60_000],
      ["a minute after the end", Date.parse(end) + 60_000],
    ]) {
      const { context, p, tinyfly } = await open(time);
      await p.goto(chapter, { waitUntil: "load" });
      await p.clock.runFor(2000);
      // Real time too, so a script fetch that was started has had its chance.
      await new Promise((ok) => setTimeout(ok, 500));
      const s = await state(p);
      festiveChecks++;
      if (s.attr !== null || s.toran || s.row || tinyfly.length) {
        fail(`${label}: decorations showed (${JSON.stringify({ ...s, tinyfly })})`);
      }
      await context.close();
    }

    // Reduced motion: the garland stays, the animation and its script do not.
    {
      const { context, p, tinyfly } = await open(inside, { reducedMotion: "reduce" });
      await p.goto(chapter, { waitUntil: "load" });
      // Past the repeat interval too, which must not start anything either.
      await p.clock.runFor(65_000);
      // Real time too, so a script fetch that was started has had its chance.
      await new Promise((ok) => setTimeout(ok, 500));
      const s = await state(p);
      festiveChecks++;
      if (!s.toran) fail("reduced motion: the garland is missing");
      if (s.petals || tinyfly.length) fail("reduced motion: tinyfly was loaded or petals fell");
      await context.close();
    }
  }
}

let brokenLinks = 0;
for (const href of internalLinks) {
  const res = await page.request.get(BASE + href);
  if (!res.ok()) {
    brokenLinks++;
    failures.push(`broken link ${href} -> HTTP ${res.status()}`);
  }
}

/**
 * Every address the guide has ever had still lands on the page that replaced
 * it. Nothing on the site links to any of them, and none of them appears in
 * the sitemap, so this is the only thing that will ever look: the failure mode
 * is a chapter moving, its redirect quietly pointing at a 404, and the only
 * report of it arriving months later in Search Console.
 *
 * Checked as documents rather than by following them. A zero-delay meta
 * refresh is what a crawler reads, and asserting the URL it names is what
 * proves the base path made it into the destination — a redirect built without
 * the prefix would still load fine in a browser here and 404 in production.
 */
const legacy = Object.entries(legacyRedirects(`${PREFIX}/`));
let redirectsChecked = 0;
const destinations = new Set();
for (const [from, to] of legacy) {
  const res = await page.request.get(`${BASE}${PREFIX}${from}/`);
  if (!res.ok()) {
    failures.push(`legacy URL ${PREFIX}${from}/ -> HTTP ${res.status()}, want a redirect`);
    continue;
  }
  const html = await res.text();
  const refresh = html.match(/http-equiv="refresh" content="\d+;url=([^"]+)"/)?.[1];
  if (refresh !== to) {
    failures.push(`legacy URL ${PREFIX}${from}/ redirects to ${refresh ?? "nothing"}, want ${to}`);
    continue;
  }
  // The opposite of what this used to assert, and the reason is in
  // plugins/indexable-redirects.mjs: `noindex` on a page whose whole purpose
  // is to be followed tells Google to drop the old address rather than pass
  // what it earned to the new one. On a host that could issue a 301 the tag
  // would never be read. This one cannot, so the tag has to go, and the
  // canonical is what does the consolidating instead.
  if (/name="robots" content="noindex"/.test(html)) {
    failures.push(
      `legacy URL ${PREFIX}${from}/ still carries noindex, so Google will drop ` +
        `it instead of passing its ranking to ${to}`,
    );
  }
  const canonical = html.match(/rel="canonical" href="([^"]+)"/)?.[1];
  if (!canonical?.endsWith(to)) {
    failures.push(
      `legacy URL ${PREFIX}${from}/ has canonical ${canonical ?? "(none)"}, want one naming ${to}`,
    );
  }
  destinations.add(to);
  redirectsChecked++;
}
for (const to of destinations) {
  const res = await page.request.get(BASE + to);
  if (!res.ok()) failures.push(`legacy redirect destination ${to} -> HTTP ${res.status()}`);
}

// The page the host serves for everything else. GitHub Pages wants it at this
// exact path, and Astro only puts it there because of the filename.
const notFound = await page.request.get(`${BASE}${PREFIX}/404.html`);
if (!notFound.ok()) {
  failures.push(`404.html -> HTTP ${notFound.status()}; GitHub Pages will serve its own`);
} else {
  const html = await notFound.text();
  if (!/name="robots" content="noindex/.test(html)) failures.push("404.html is indexable");
  if (!html.includes(`href="${PREFIX}/learn/"`)) {
    failures.push("404.html does not link to the guide index, which is the way back in");
  }
}

/**
 * The sitemap is generated from the content collection, so it cannot list a
 * page that does not exist — but it can silently *omit* one, which is how a
 * whole section stays unindexed with nothing failing. Assert both directions:
 * every page this run reached is listed, and everything listed resolves.
 */
const sitemapRes = await page.request.get(`${BASE}${PREFIX}/sitemap.xml`);
let sitemapCount = 0;
if (!sitemapRes.ok()) {
  failures.push(`sitemap.xml -> HTTP ${sitemapRes.status()}`);
} else {
  const xml = await sitemapRes.text();
  const locs = [...xml.matchAll(/<loc>([^<]+)<\/loc>/g)].map((m) => m[1]);
  sitemapCount = locs.length;
  const listed = new Set(locs.map((loc) => new URL(loc).pathname));

  for (const path of visited) {
    if (!listed.has(path)) failures.push(`${path} is not listed in sitemap.xml`);
  }
  for (const path of listed) {
    const res = await page.request.get(BASE + path);
    if (!res.ok()) failures.push(`sitemap entry ${path} -> HTTP ${res.status()}`);
  }

  // Every entry needs a real `lastmod`, and none may carry `changefreq` or
  // `priority`. Google ignores the latter two and discounts a file that abuses
  // them, so re-adding them would quietly devalue the one hint it does read.
  const entries = [...xml.matchAll(/<url>([\s\S]*?)<\/url>/g)].map((m) => m[1]);
  const undated = entries.filter((e) => !/<lastmod>/.test(e)).length;
  if (undated > 0) {
    failures.push(
      `${undated} of ${entries.length} sitemap entries have no <lastmod> ` +
        `(git-dates found nothing: shallow clone, or no .git?)`,
    );
  }
  for (const [, date] of xml.matchAll(/<lastmod>([^<]+)<\/lastmod>/g)) {
    if (Number.isNaN(Date.parse(date))) failures.push(`sitemap lastmod is not a date: ${date}`);
  }
  if (/<changefreq>|<priority>/.test(xml)) {
    failures.push("sitemap.xml emits <changefreq> or <priority>; Google ignores both");
  }
}

// robots.txt has to point at the sitemap that exists, on the origin the site
// is actually deployed to.
const robotsRes = await page.request.get(`${BASE}${PREFIX}/robots.txt`);
if (!robotsRes.ok()) {
  failures.push(`robots.txt -> HTTP ${robotsRes.status()}`);
} else {
  const robots = await robotsRes.text();
  const sitemapLine = robots.match(/^Sitemap:\s*(\S+)$/m);
  if (!sitemapLine) {
    failures.push("robots.txt has no Sitemap: line");
  } else if (new URL(sitemapLine[1]).pathname !== `${PREFIX}/sitemap.xml`) {
    failures.push(
      `robots.txt points at ${new URL(sitemapLine[1]).pathname}, want ${PREFIX}/sitemap.xml`,
    );
  }
  if (/^Disallow:\s*\/\s*$/m.test(robots)) {
    failures.push("robots.txt disallows the whole site");
  }
  // The AI crawlers are named on purpose, and a `Disallow` under any of them
  // would be a policy reversal rather than a typo. Assert the intent both ways.
  for (const agent of ["GPTBot", "OAI-SearchBot", "ClaudeBot", "PerplexityBot", "Google-Extended"]) {
    const block = robots.match(new RegExp(`^User-agent: ${agent}$\\n((?:(?!User-agent:)[^\\n]*\\n)*)`, "m"));
    if (!block) failures.push(`robots.txt does not name ${agent}`);
    else if (/^Disallow:\s*\//m.test(block[1])) failures.push(`robots.txt disallows ${agent}`);
  }
}

/**
 * The machine-readable surfaces: `llms.txt`, `llms-full.txt`, the `.md` twin of
 * every chapter, the feed, and the IndexNow key.
 *
 * None of these is reachable by clicking, none is visible on any page, and all
 * of them are generated from the same collection the site is. That combination
 * is exactly how one of them ends up empty, or listing a URL that 404s, for
 * months without anyone noticing.
 */
const machine = { llms: 0, mdPages: 0, feedItems: 0 };

const llmsRes = await page.request.get(`${BASE}${PREFIX}/llms.txt`);
if (!llmsRes.ok()) {
  failures.push(`llms.txt -> HTTP ${llmsRes.status()}`);
} else {
  const llms = await llmsRes.text();
  // The convention is an H1, then a blockquote summary, then link sections.
  if (!llms.startsWith("# ")) failures.push("llms.txt does not start with an H1");
  if (!/^> /m.test(llms)) failures.push("llms.txt has no blockquote summary");

  const links = [...llms.matchAll(/\]\((https?:\/\/[^)]+)\)/g)].map((m) => m[1]);
  machine.llms = links.length;

  // Every chapter, by name rather than by count. The index is generated from
  // `navTracks()` and a track or section that came back empty would still be
  // valid Markdown and still have plenty of links in it; what would be missing
  // is a specific set of chapters, so that is what to say. Compared against the
  // `.md` twins the pages themselves advertise, not against the sidebar, which
  // also lists the section indexes and those have no Markdown form.
  const listed = new Set(links.map((l) => new URL(l).pathname));
  const missing = [...markdownLinks.values()].filter(
    (md) => !listed.has(new URL(BASE + md).pathname),
  );
  if (missing.length > 0) {
    failures.push(
      `llms.txt omits ${missing.length} of ${markdownLinks.size} chapters: ` +
        `${missing.slice(0, 5).join(", ")}${missing.length > 5 ? ", ..." : ""}`,
    );
  }
  for (const link of links) {
    const res = await page.request.get(BASE + new URL(link).pathname);
    if (!res.ok()) failures.push(`llms.txt link ${new URL(link).pathname} -> HTTP ${res.status()}`);
  }
}

const fullRes = await page.request.get(`${BASE}${PREFIX}/llms-full.txt`);
if (!fullRes.ok()) {
  failures.push(`llms-full.txt -> HTTP ${fullRes.status()}`);
} else {
  const full = await fullRes.text();
  // Every chapter's heading, and the code that is the reason to fetch this at
  // all. A Playground that failed to expand would leave the component tag.
  if (!full.includes("```zig")) failures.push("llms-full.txt contains no zig code blocks");
  if (full.includes("<Playground")) {
    failures.push("llms-full.txt still contains raw <Playground> tags");
  }
  if (/^import\s/m.test(full)) failures.push("llms-full.txt still contains MDX import lines");
  if (full.length < 100_000) {
    failures.push(`llms-full.txt is only ${full.length} bytes; the whole guide should be larger`);
  }
}

for (const [href, md] of markdownLinks) {
  const res = await page.request.get(BASE + md);
  if (!res.ok()) {
    failures.push(`${href} markdown alternate ${md} -> HTTP ${res.status()}`);
    continue;
  }
  const body = await res.text();
  machine.mdPages++;
  if (!body.startsWith("# ")) failures.push(`${md} does not start with an H1`);
  if (body.includes("<Playground")) failures.push(`${md} still contains a raw <Playground> tag`);
  if (/^import\s/m.test(body)) failures.push(`${md} still contains an MDX import line`);
}

const rssRes = await page.request.get(`${BASE}${PREFIX}/rss.xml`);
if (!rssRes.ok()) {
  failures.push(`rss.xml -> HTTP ${rssRes.status()}`);
} else {
  const rss = await rssRes.text();
  const items = [...rss.matchAll(/<item>([\s\S]*?)<\/item>/g)].map((m) => m[1]);
  machine.feedItems = items.length;
  if (items.length === 0) failures.push("rss.xml has no items");

  // The channel's own URLs, which no reader of the site ever clicks. `rel=self`
  // is how an aggregator re-fetches the feed, so one built without the base
  // path points a project site's subscribers at a 404 on the host root, and
  // every page of the site still looks perfect.
  for (const [what, url] of [
    ["atom:link rel=self", rss.match(/<atom:link href="([^"]+)" rel="self"/)?.[1]],
    ["channel link", rss.match(/<channel>[\s\S]*?<link>([^<]+)<\/link>/)?.[1]],
  ]) {
    if (!url) {
      failures.push(`rss.xml has no ${what}`);
      continue;
    }
    const res = await page.request.get(BASE + new URL(url).pathname);
    if (!res.ok()) failures.push(`rss ${what} ${new URL(url).pathname} -> HTTP ${res.status()}`);
  }
  // Every prefix is declared: an undeclared one makes the whole document
  // ill-formed, and most readers drop the feed silently rather than complain.
  for (const [, prefix] of rss.matchAll(/<(\w+):[\w-]+/g)) {
    if (!rss.includes(`xmlns:${prefix}=`)) {
      failures.push(`rss.xml uses the ${prefix}: namespace without declaring it`);
      break;
    }
  }
  for (const item of items) {
    const link = item.match(/<link>([^<]+)<\/link>/)?.[1];
    if (!link) {
      failures.push("rss.xml has an item with no <link>");
      continue;
    }
    const res = await page.request.get(BASE + new URL(link).pathname);
    if (!res.ok()) failures.push(`rss item ${new URL(link).pathname} -> HTTP ${res.status()}`);
  }
}

/**
 * The IndexNow key file must be served at the host root and must contain the
 * key the deploy submits. If the two disagree every submission is rejected and
 * nothing anywhere fails, which is why both are generated from one constant and
 * why that is worth asserting rather than trusting.
 */
const keyMatch = (await readFile(resolve(DIST, "..", "src", "indexnow.ts"), "utf8")).match(
  /INDEXNOW_KEY\s*=\s*"([a-f0-9]+)"/,
);
if (!keyMatch) {
  failures.push("src/indexnow.ts does not define INDEXNOW_KEY as a hex string literal");
} else {
  // Under the prefix, matching the `keyLocation` the submitter sends. A key
  // file authorises the URLs beneath it, and every URL here is beneath this.
  const keyRes = await page.request.get(`${BASE}${PREFIX}/${keyMatch[1]}.txt`);
  if (!keyRes.ok()) {
    failures.push(`IndexNow key file /${keyMatch[1]}.txt -> HTTP ${keyRes.status()}`);
  } else if ((await keyRes.text()).trim() !== keyMatch[1]) {
    failures.push(`IndexNow key file does not contain the key from src/indexnow.ts`);
  }
}

// The preview card is referenced by absolute URL from every page; a rename
// would leave every share on every network showing a blank rectangle.
const ogRes = await page.request.get(`${BASE}${PREFIX}/og.png`);
if (!ogRes.ok()) failures.push(`og.png -> HTTP ${ogRes.status()}`);

await browser.close();
hosted?.server.close();

console.log(
  `pages: ${chapters.length}  playgrounds: ${playgrounds}  ` +
    `compile-only: ${compileOnly}  expected failures: ${expectedFailures}  ` +
    `output matched .expected: ${outputChecked}  pictures: ${pictures}  ` +
    `edit path: ${editPath}  ` +
    `pager chain: ${walked}  contrast: ${contrastChecks}  ` +
    `picker: ${pickerChecks}  search: ${searchChecks}  js-off: ${jsOffChecks}  festive: ${festiveChecks}  riddle: ${riddleChecks}  paint: ${paintChecks}  ` +
    `editor: ${editorLooks}  code tokens: ${codeTokens}  ` +
    `header widths: ${headerWidths}  blog posts: ${blogPosts}  ` +
    `source quotes: ${sourceQuotes}  trace figures: ${traceFigures}  ` +
    `links: ${internalLinks.size}  ` +
    `broken: ${brokenLinks}  sitemap: ${sitemapCount}  ` +
    `legacy redirects: ${redirectsChecked}  ` +
    `llms.txt: ${machine.llms}  .md: ${machine.mdPages}  feed: ${machine.feedItems}  ` +
    `console errors: ${consoleErrors.size}`,
);

// A run that exercised nothing must not report success — that would turn a
// broken base path or a missing bundle into a green build.
if (playgrounds === 0) {
  failures.push(
    `no playgrounds were exercised across ${chapters.length} pages — ` +
      `the site is probably not being served at the expected path ` +
      `(BASE_PATH=${JSON.stringify(PREFIX)})`,
  );
}

// The triangle chapter paints a picture. If none was checked, the picture path
// broke somewhere between the runner and the canvas, and every check above
// would pass by having nothing to look at.
if (playgrounds > 0 && pictures === 0) {
  failures.push("no painted pictures were checked; 09-graphics.triangle writes one");
}

if (failures.length || consoleErrors.size) {
  console.error("\nFailures:");
  for (const f of failures) console.error(`  ${f}`);
  for (const e of consoleErrors) console.error(`  ${e}`);
  process.exit(1);
}

console.log("All playgrounds ran, all links resolved, no console errors.");
