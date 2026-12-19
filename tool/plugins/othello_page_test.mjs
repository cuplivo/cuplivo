// What this guards: the bundled `cpl-othello` page talking to the shipped
// bridge shim, with a fake host standing in for the Dart side.
//
// It exists because of a real device failure (round A11g, third run): the page
// read `cuplivo.reply(...)` as an `{ok:…}` envelope, but the shim has already
// unwrapped the host's `result` and **throws** on a refusal. Every move was in
// fact answered — the model played on — while the page reported failure and
// never advanced its own board, so the user only saw their move when the next
// result was pushed. Both halves of that contract are asserted here against the
// files that ship.
//
// Run: node tool/plugins/othello_page_test.mjs
// Zero dependencies; exits non-zero with the failing assertion, its expectation
// and the value it actually saw.

import assert from 'node:assert';
import { readFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import vm from 'node:vm';

const here = dirname(fileURLToPath(import.meta.url));
const root = join(here, '..', '..');
const sample = join(root, 'assets', 'plugins', 'builtin', 'cpl-othello');

/// The bridge exactly as the host injects it: the Dart string, not a copy.
function shimSource() {
  const dart = readFileSync(
    join(root, 'lib', 'core', 'services', 'plugins', 'plugin_web_bridge.dart'),
    'utf8',
  );
  const match = /const String pluginWebShim = r'''([\s\S]*?)''';/.exec(dart);
  assert.ok(match, 'the shim constant moved; this test reads it by name');
  return match[1];
}

const entry = readFileSync(join(sample, 'main.js'), 'utf8');
const pageHtml = readFileSync(join(sample, 'ui', 'index.html'), 'utf8');

/// The page's own script: the last `<script>` block in the document.
function pageScript() {
  const start = pageHtml.lastIndexOf('<script>');
  const end = pageHtml.lastIndexOf('</script>');
  assert.ok(start >= 0 && end > start, 'the page lost its own script block');
  return pageHtml.slice(start + '<script>'.length, end);
}

// A board both sides can read: the opening after black played d3, so it is the
// user's turn with three legal squares.
const OPENING_ROWS = [
  '........',
  '........',
  '...B....',
  '...BB...',
  '...BW...',
  '........',
  '........',
  '........',
];
const OPENING_GAME = {
  version: 4,
  board: OPENING_ROWS,
  turn: 'white',
  last: { move: 'd3', color: 'black', flipped: 1 },
  skipped: false,
  steps: [
    { line: '我走左边。', move: 'd3' },
    { line: '该你了。', move: null },
  ],
};
const OPENING_PARAMS = {
  ok: true,
  board: OPENING_ROWS,
  black: 4,
  white: 1,
  turn: 'white',
  over: false,
  legal: ['c3', 'e3', 'c5'],
  last: OPENING_GAME.last,
  skipped: false,
  step: 1,
};

// ---------------------------------------------------------------------------
// A page, mounted the way the host mounts it.
// ---------------------------------------------------------------------------
function mount({ game = OPENING_GAME, params = OPENING_PARAMS, replyAnswer } = {}) {
  const files = new Map([['game.json', JSON.parse(JSON.stringify(game))]]);
  const replies = [];
  const logs = [];
  let waiting = true;

  function host(message) {
    switch (message.op) {
      case 'context':
        return {
          ok: true,
          result: {
            conversationId: 'conv-1',
            conversationTitle: 'Othello',
            callId: 'call-9',
            anchor: { messageIndex: 1 },
            params,
            locale: 'zh-CN',
            waiting,
          },
        };
      case 'store': {
        const body = message.payload || {};
        if (body.op === 'get') {
          return {
            ok: true,
            result: files.has(body.key) ? files.get(body.key) : null,
          };
        }
        if (body.op === 'set') {
          files.set(body.key, JSON.parse(JSON.stringify(body.value)));
          return { ok: true, result: true };
        }
        return { ok: false, error: 'unknown store op' };
      }
      case 'tool.reply': {
        replies.push(JSON.parse(JSON.stringify(message.payload)));
        return replyAnswer || { ok: true, result: { answered: true } };
      }
      default:
        return { ok: false, error: 'unknown op ' + message.op };
    }
  }

  let readyListener = null;

  const context = {
    console: { log() {}, error: (m) => logs.push(String(m)), warn() {} },
    Promise,
    JSON,
    Number,
    String,
    Array,
    Object,
    Math,
    isFinite,
    setTimeout,
    clearTimeout,
    // The shim polls for the bridge; this test hands it one instead.
    setInterval: () => 0,
    clearInterval: () => {},
    document: { getElementById: (id) => element(id) },
    addEventListener(name, fn) {
      if (name === 'flutterInAppWebViewPlatformReady') readyListener = fn;
    },
    dispatchEvent() {},
  };
  // In a browser `window` *is* the global object, and the page relies on that:
  // the shim sets `window.cuplivo` and the page reads the bare name.
  context.window = context;

  const board = { _click: null, addEventListener(t, fn) { if (t === 'click') this._click = fn; } };
  const elements = new Map();
  function element(id) {
    if (!elements.has(id)) {
      elements.set(id, {
        id,
        innerHTML: '',
        textContent: '',
        querySelector(selector) { return selector === '.board' ? board : null; },
        addEventListener() {},
      });
    }
    return elements.get(id);
  }
  vm.createContext(context);
  vm.runInContext(shimSource(), context, { filename: 'plugin_web_bridge.dart' });

  context.window.flutter_inappwebview = {
    callHandler: (name, message) => Promise.resolve(host(message)),
  };
  assert.ok(readyListener, 'the shim must wait for the platform-ready event');
  readyListener();

  vm.runInContext(entry, context, { filename: 'cpl-othello/main.js' });
  vm.runInContext(pageScript(), context, { filename: 'cpl-othello/ui/index.html' });

  return {
    context,
    replies,
    logs,
    files,
    html: () => element('root').innerHTML,
    waitingText: () => element('waiting').textContent,
    click(index) {
      assert.ok(board._click, 'the page attached no click handler');
      board._click({ target: { closest: () => ({ getAttribute: () => String(index) }) } });
    },
    setWaiting(value) { waiting = value; },
  };
}

const ticks = (n = 1) => new Promise((resolve) => setTimeout(resolve, n * 5));

async function settle(page, predicate) {
  for (let i = 0; i < 200; i++) {
    if (predicate()) return;
    await ticks(1);
  }
  assert.fail(
    'the page never settled; html=' + page.html().slice(0, 120) +
    ' waiting=' + page.waitingText() + ' logs=' + page.logs.join(' | '),
  );
}

function footOf(html) {
  const match = /<p class="foot">([\s\S]*?)<\/p>/.exec(html);
  return match ? match[1] : '';
}

// ---------------------------------------------------------------------------
// 1. The bridge contract the page must code against.
// ---------------------------------------------------------------------------
{
  const page = mount();
  await settle(page, () => page.html().length > 0);
  const cuplivo = page.context.window.cuplivo;

  // `reply` resolves with the host's result, NOT with the envelope: a page that
  // checks `.ok` sees `undefined` and reports a failure that never happened.
  const answered = await cuplivo.reply({ move: 'd3' });
  assert.deepStrictEqual(
    JSON.parse(JSON.stringify(answered)),
    { answered: true },
    'cuplivo.reply must resolve the gate result, not the {ok,result} envelope',
  );
  const sent = page.replies[page.replies.length - 1];
  assert.deepStrictEqual(sent, { payload: { move: 'd3' } }, 'reply sends the payload only');

  // A refusal is a thrown Error carrying the host's reason, which is what the
  // page turns into its own sentence.
  const refused = mount({ replyAnswer: { ok: false, error: 'already answered' } });
  await settle(refused, () => refused.html().length > 0);
  await assert.rejects(
    () => refused.context.window.cuplivo.reply({ move: 'd3' }),
    /already answered/,
    'a refused reply must reject, not resolve falsy',
  );

  // `context` resolves the map itself (the page reads `ctx.params`).
  const ctx = await cuplivo.context();
  assert.strictEqual(ctx.waiting, true, 'context carries whether a call is waiting');
  assert.ok(ctx.params, 'context carries the tool params');
}

// ---------------------------------------------------------------------------
// 2. A move is answered once, and the page advances without waiting for a push.
// ---------------------------------------------------------------------------
{
  const page = mount();
  await settle(page, () => page.html().includes('该你了'));
  assert.ok(page.html().includes('黑 4'), 'the board is drawn from the params');

  page.click(18); // c3
  await settle(page, () => page.replies.length > 0);
  // Either note ends the click: "已交回模型" or the failure sentence. Waiting
  // for the failure message first makes the assertion name the real defect.
  await settle(page, () => page.html().includes('class="note'));

  assert.strictEqual(page.replies.length, 1, 'exactly one answer per move');

  // This is the defect the test exists for: the answer was accepted by the
  // host, so the page must not paint it as a failure.
  const html = page.html();
  assert.ok(
    !html.includes('没有交回去'),
    'an answered move is not a failure — the shim already unwrapped the result: ' +
      html,
  );

  const answer = page.replies[0].payload;
  assert.strictEqual(answer.move, 'c3');
  assert.strictEqual(answer.step, 1, 'the answer keeps the step of the call it answers');
  assert.strictEqual(answer.board.length, 8, 'the answer carries eight rows');
  assert.strictEqual(answer.turn, 'black', 'the model moves next');
  assert.strictEqual(page.files.get('game.json').turn, 'black');

  // The page's own board must show the move it just made, without waiting for a
  // pushed result.
  assert.ok(html.includes('黑 3') && html.includes('白 3'), 'the page counted its own flip');
  assert.ok(html.includes('等模型'), 'the page knows it handed the move back');
}

// ---------------------------------------------------------------------------
// 3. A refusal is readable, and its write is taken back.
// ---------------------------------------------------------------------------
{
  const page = mount({ replyAnswer: { ok: false, error: 'already answered' } });
  await settle(page, () => page.html().includes('该你了'));
  page.click(18);
  await settle(page, () => page.html().includes('这一手已经交过了'));

  assert.deepStrictEqual(
    page.files.get('game.json'),
    JSON.parse(JSON.stringify(OPENING_GAME)),
    'a refused move leaves game.json as it was',
  );
  assert.ok(page.html().includes('没有交回去') === false);
}

// ---------------------------------------------------------------------------
// 4. The footer is four short facts, not an explanation.
// ---------------------------------------------------------------------------
{
  const page = mount();
  await settle(page, () => page.html().length > 0);
  const foot = footOf(page.html());
  assert.ok(foot.includes('该你了'), 'the footer says whose move it is: ' + foot);
  assert.ok(foot.length <= 40, 'the footer stays one short line: ' + foot);
  assert.ok(
    !page.html().includes('比分是这里画出来的'),
    'the mechanism explanation belongs in the docs, not under the board',
  );

  page.click(18);
  await settle(page, () => page.replies.length > 0);
  await settle(page, () => page.html().includes('已交回模型'));
  const after = footOf(page.html());
  assert.ok(after.includes('本步 c3'), 'the footer names the move just made: ' + after);
  assert.ok(after.length <= 40, 'still one short line: ' + after);
}

// ---------------------------------------------------------------------------
// 5. The end of the game is visible on the page it happened on.
// ---------------------------------------------------------------------------
{
  const page = mount({
    params: {
      ok: true,
      board: OPENING_ROWS,
      black: 3,
      white: 3,
      turn: '',
      over: true,
      legal: [],
      last: { move: 'h8', color: 'white', flipped: 2 },
      skipped: false,
      step: 9,
    },
    game: Object.assign({}, OPENING_GAME, { turn: '', last: { move: 'h8', color: 'white', flipped: 2 } }),
  });
  await settle(page, () => page.html().includes('终局'));

  const html = page.html();
  assert.ok(html.includes('终局'), 'a finished game says so');
  assert.ok(html.includes('黑方胜'), 'and says who won: ' + footOf(html));
  assert.ok(footOf(html).includes('3:3') === false || html.includes('黑方胜'));
  assert.ok(footOf(html).length <= 40, 'the result is one short line: ' + footOf(html));

  // A draw is named as one.
  const drawn = mount({
    params: {
      ok: true,
      board: [
        '........',
        '........',
        '........',
        '...WB...',
        '...BW...',
        '........',
        '........',
        '........',
      ],
      black: 2,
      white: 2,
      turn: '',
      over: true,
      legal: [],
      last: null,
      skipped: false,
      step: 0,
    },
  });
  await settle(drawn, () => drawn.html().includes('终局'));
  assert.ok(drawn.html().includes('平局'), 'a drawn game is called a draw: ' + footOf(drawn.html()));
}

console.error('ok   the othello page and the bridge shim agree on every contract above');
