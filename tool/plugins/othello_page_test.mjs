// What this guards: the bundled `cpl-othello` page talking to the shipped
// bridge shim, with a fake host and a tiny DOM standing in for the WebView.
//
// It exists because of a real device failure (round A11g, third run): the page
// read `cuplivo.reply(...)` as an `{ok:…}` envelope, but the shim has already
// unwrapped the host's `result` and **throws** on a refusal. Every move was in
// fact answered — the model played on — while the page reported failure and
// never advanced its own board, so the user only saw their move when the next
// result was pushed.
//
// It also guards round A11j: the board is 64 squares that keep their identity
// (so a stone can animate), only the cells that changed are touched, and the
// animation classes land on exactly the squares this result moved.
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

// ---------------------------------------------------------------------------
// A DOM small enough to read: elements, classes, attributes, children.
// ---------------------------------------------------------------------------
function matches(node, selector) {
  if (!node || !node.tagName) return false;
  if (selector.startsWith('.')) return node.classList.contains(selector.slice(1));
  if (selector.startsWith('[data-i]')) return node.attrs['data-i'] !== undefined;
  if (selector.startsWith('#')) return node.attrs.id === selector.slice(1);
  return node.tagName === selector.toUpperCase();
}

class Element {
  constructor(tag) {
    this.tagName = String(tag).toUpperCase();
    this.children = [];
    this.parent = null;
    this.attrs = {};
    this._classes = new Set();
    this._text = '';
    this._html = '';
    this.hidden = false;
    this.dataset = {};
    this._listeners = {};
    const values = {};
    this.style = {
      setProperty: (name, value) => {
        values[name] = String(value);
      },
      removeProperty: (name) => {
        delete values[name];
      },
      getPropertyValue: (name) => (name in values ? values[name] : ''),
    };
  }

  get className() {
    return Array.from(this._classes).join(' ');
  }

  set className(value) {
    this._classes = new Set(
      String(value)
        .split(/\s+/)
        .filter((part) => part.length > 0),
    );
  }

  get classList() {
    const classes = this._classes;
    return {
      add: (name) => classes.add(name),
      remove: (name) => classes.delete(name),
      contains: (name) => classes.has(name),
    };
  }

  get textContent() {
    return this._text;
  }

  set textContent(value) {
    this._text = String(value);
  }

  get innerHTML() {
    return this._html;
  }

  set innerHTML(value) {
    this._html = String(value);
    this.children = [];
  }

  appendChild(child) {
    child.parent = this;
    this.children.push(child);
    return child;
  }

  addEventListener(type, handler) {
    (this._listeners[type] = this._listeners[type] || []).push(handler);
  }

  setAttribute(name, value) {
    this.attrs[name] = String(value);
    if (name.startsWith('data-')) this.dataset[name.slice(5)] = String(value);
  }

  getAttribute(name) {
    return this.attrs[name] === undefined ? null : this.attrs[name];
  }

  removeAttribute(name) {
    delete this.attrs[name];
  }

  get offsetWidth() {
    return 1;
  }

  closest(selector) {
    let node = this;
    while (node) {
      if (matches(node, selector)) return node;
      node = node.parent;
    }
    return null;
  }

  querySelectorAll(selector) {
    const found = [];
    const walk = (node) => {
      for (const child of node.children) {
        if (matches(child, selector)) found.push(child);
        walk(child);
      }
    };
    walk(this);
    return found;
  }

  querySelector(selector) {
    return this.querySelectorAll(selector)[0] || null;
  }
}

// The opening after black played d3: the user's turn, three legal squares, and
// one stone that a user move can turn over (d4 by c3).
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
  flippedCells: ['d4'],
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
  last: { move: 'd3', color: 'black', flipped: 1 },
  flipped: ['d4'],
  moves: 2,
  skipped: false,
  step: 1,
};

// A board with one empty square: white plays h8, which turns g8 and leaves no
// empty square at all, so the game ends on that click. Used to prove the
// settlement card appears on the page the last move happened on.
function terminalFixture() {
  const cells = [];
  for (let i = 0; i < 64; i++) cells.push(i % 3 === 0 ? 'white' : 'black');
  cells[63] = ''; // h8 — the only empty square
  cells[62] = 'black'; // g8 — what h8 turns over
  cells[61] = 'white'; // f8 — the stone that brackets it
  const rows = [];
  for (let r = 0; r < 8; r++) {
    let line = '';
    for (let f = 0; f < 8; f++) {
      const cell = cells[r * 8 + f];
      line += cell === 'black' ? 'B' : cell === 'white' ? 'W' : '.';
    }
    rows.push(line);
  }
  const steps = Array.from({ length: 50 }, () => ({ line: '', move: null }));
  return {
    rows,
    game: {
      version: 4,
      board: rows,
      turn: 'white',
      last: { move: 'g1', color: 'black', flipped: 1 },
      flippedCells: [],
      skipped: false,
      steps,
    },
    params: {
      ok: true,
      board: rows,
      black: 0,
      white: 0,
      turn: 'white',
      over: false,
      legal: ['h8'],
      last: { move: 'g1', color: 'black', flipped: 1 },
      flipped: [],
      moves: 50,
      skipped: false,
      step: 49,
    },
  };
}

// ---------------------------------------------------------------------------
// A page, mounted the way the host mounts it.
// ---------------------------------------------------------------------------
function mount({
  game = OPENING_GAME,
  params = OPENING_PARAMS,
  replyAnswer,
  reducedMotion = false,
} = {}) {
  // One file per conversation, named by the entry's own `gameKey`: the page and
  // the tool must agree on it (round A11k's sixth device run).
  const fileKey = 'games/conv-1.json';
  const files = new Map([[fileKey, JSON.parse(JSON.stringify(game))]]);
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

  const elements = new Map();
  function element(id) {
    if (!elements.has(id)) {
      const created = new Element(id === 'board' ? 'div' : 'p');
      created.setAttribute('id', id);
      elements.set(id, created);
    }
    return elements.get(id);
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
    document: {
      getElementById: (id) => element(id),
      createElement: (tag) => new Element(tag),
    },
    addEventListener(name, fn) {
      if (name === 'flutterInAppWebViewPlatformReady') readyListener = fn;
    },
    dispatchEvent() {},
    matchMedia: (query) => ({ matches: reducedMotion && /reduce/.test(query) }),
  };
  // In a browser `window` *is* the global object, and the page relies on that:
  // the shim sets `window.cuplivo` and the page reads the bare name.
  context.window = context;

  vm.createContext(context);
  vm.runInContext(shimSource(), context, { filename: 'plugin_web_bridge.dart' });

  context.window.flutter_inappwebview = {
    callHandler: (name, message) => Promise.resolve(host(message)),
  };
  assert.ok(readyListener, 'the shim must wait for the platform-ready event');
  readyListener();

  vm.runInContext(entry, context, { filename: 'cpl-othello/main.js' });
  vm.runInContext(pageScript(), context, { filename: 'cpl-othello/ui/index.html' });

  const board = element('board');
  const squares = () => board.querySelectorAll('.sq');

  return {
    context,
    replies,
    logs,
    files,
    element,
    board,
    squares,
    fileKey,
    html: () => element('foot').textContent,
    waitingText: () => element('waiting').textContent,
    pieces: () => board.querySelectorAll('.piece'),
    drop: () => board.querySelectorAll('.drop'),
    flip: () => board.querySelectorAll('.flip'),
    click(index) {
      const handler = (board._listeners.click || [])[0];
      assert.ok(handler, 'the page attached no click handler');
      const square = squares()[index];
      handler({ target: square });
    },
    setWaiting(value) {
      waiting = value;
    },
    text: (id) => element(id).textContent,
  };
}

const ticks = (n = 1) => new Promise((resolve) => setTimeout(resolve, n * 5));

async function settle(page, predicate) {
  for (let i = 0; i < 200; i++) {
    if (predicate()) return;
    await ticks(1);
  }
  assert.fail(
    'the page never settled; foot=' + page.text('foot') +
    ' note=' + page.text('note') + ' waiting=' + page.waitingText() +
    ' logs=' + page.logs.join(' | '),
  );
}

// ---------------------------------------------------------------------------
// 1. The bridge contract the page must code against.
// ---------------------------------------------------------------------------
{
  const page = mount();
  await settle(page, () => page.text('foot').length > 0);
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
  await settle(refused, () => refused.text('foot').length > 0);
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
  await settle(page, () => page.text('turn') === '轮到你');
  assert.strictEqual(page.text('score-black'), '黑 4', 'the board is drawn from the params');

  page.click(18); // c3
  await settle(page, () => page.replies.length > 0);
  await settle(page, () => page.text('note').length > 0);

  assert.strictEqual(page.replies.length, 1, 'exactly one answer per move');

  // The page wrote the conversation's file, and it is the one the tool side
  // names: a plugin's store is per plugin, so the conversation has to be in the
  // name or two chats share one game.
  assert.strictEqual(
    page.context.gameKey('conv-1'),
    page.fileKey,
    'the page and the tool compute the same file',
  );
  assert.ok(page.files.has(page.fileKey), 'the move was written to ' + page.fileKey);
  assert.ok(!page.files.has('game.json'), 'nothing writes the shared file any more');

  const answer = page.replies[0].payload;
  assert.strictEqual(answer.move, 'c3');
  assert.strictEqual(answer.step, 1, 'the answer keeps the step of the call it answers');
  assert.strictEqual(answer.board.length, 8, 'the answer carries eight rows');
  assert.strictEqual(answer.turn, 'black', 'the model moves next');
  assert.strictEqual(page.files.get(page.fileKey).turn, 'black');

  // This is the defect of the third device run: the answer was accepted, so the
  // page must not paint it as a failure.
  assert.ok(
    !page.text('note').includes('没交回去'),
    'an answered move is not a failure — the shim already unwrapped the result: ' +
      page.text('note'),
  );
  // And its own board must show the move it just made, without waiting for a
  // pushed result.
  assert.strictEqual(page.text('score-black'), '黑 3', 'the page counted its own flip');
  assert.strictEqual(page.text('score-white'), '白 3');
  assert.strictEqual(page.text('turn'), '轮到模型');
}

// ---------------------------------------------------------------------------
// 3. Only the cells that changed are touched, and only they animate.
// ---------------------------------------------------------------------------
{
  const page = mount();
  await settle(page, () => page.squares().length === 64);
  await settle(page, () => page.text('turn') === '轮到你');
  const before = page.squares();
  assert.strictEqual(before.length, 64, 'the board is 64 squares');
  assert.strictEqual(page.drop().length + page.flip().length, 0, 'the first paint does not animate');

  page.click(18); // c3: the new stone, and d4 turns over
  await settle(page, () => page.replies.length > 0);
  await settle(page, () => page.text('note').length > 0);

  const drops = page.drop();
  const flips = page.flip();
  assert.strictEqual(drops.length, 1, 'exactly one stone falls');
  assert.strictEqual(flips.length, 1, 'exactly one stone turns over');
  assert.strictEqual(drops[0].parent.getAttribute('data-i'), '18', 'the fallen stone is c3');
  assert.strictEqual(flips[0].parent.getAttribute('data-i'), '27', 'the turned stone is d4');
  assert.strictEqual(
    flips[0].style.getPropertyValue('--flip-delay'),
    '0ms',
    'the first turned stone waits for nobody',
  );

  // The DOM identity is what makes the animation possible: the same 64 elements
  // are still there after the move, not 64 new ones.
  const after = page.squares();
  assert.strictEqual(after.length, 64);
  for (let i = 0; i < 64; i++) {
    assert.strictEqual(after[i], before[i], 'square ' + i + ' kept its element');
  }
}

// ---------------------------------------------------------------------------
// 4. A pushed result animates its own hand, and a push that changes nothing
//    animates nothing.
// ---------------------------------------------------------------------------
{
  const page = mount();
  await settle(page, () => page.text('foot').length > 0);

  // The model's next hand: e3 flips d4 and e4 (white plays e3? no — black plays
  // e6 in this position). Use a real hand computed from the entry's rules.
  const legal = JSON.parse(JSON.stringify(page.context.legalMoves(
    page.context.cellsOf(OPENING_ROWS),
    'white',
  )));
  assert.ok(legal.length > 0);
  const index = legal.indexOf('c3') >= 0 ? 18 : 18;
  const nextGame = page.context.play(
    page.context.normalize(JSON.parse(JSON.stringify(OPENING_GAME))),
    index,
  );
  const nextView = JSON.parse(JSON.stringify(page.context.viewOf(nextGame)));
  await page.context.window.cuplivoResult({ params: nextView });
  await settle(page, () => page.drop().length > 0);

  assert.strictEqual(page.drop().length, 1, 'the pushed hand drops one stone');
  assert.strictEqual(page.flip().length, nextView.flipped.length, 'and turns the listed stones');
  assert.ok(nextView.flipped.length >= 1, 'the pushed hand really did flip something');

  // Nothing changed: no class appears again.
  const drops = page.drop();
  const flips = page.flip();
  await page.context.window.cuplivoResult({ params: nextView });
  await settle(page, () => true);
  assert.deepStrictEqual(page.drop(), drops, 'a push that changes nothing animates nothing');
  assert.deepStrictEqual(page.flip(), flips);
}

// ---------------------------------------------------------------------------
// 5. Reduced motion: the board still moves, the animation classes do not.
// ---------------------------------------------------------------------------
{
  const page = mount({ reducedMotion: true });
  await settle(page, () => page.text('turn') === '轮到你');
  page.click(18);
  await settle(page, () => page.replies.length > 0);
  await settle(page, () => page.text('note').length > 0);

  assert.strictEqual(page.drop().length, 0, 'no drop under prefers-reduced-motion');
  assert.strictEqual(page.flip().length, 0, 'no flip under prefers-reduced-motion');
  assert.strictEqual(page.text('score-black'), '黑 3', 'the move still happened');
}

// ---------------------------------------------------------------------------
// 6. A refusal is readable, and its write is taken back.
// ---------------------------------------------------------------------------
{
  const page = mount({ replyAnswer: { ok: false, error: 'already answered' } });
  await settle(page, () => page.text('turn') === '轮到你');
  page.click(18);
  await settle(page, () => page.text('note').includes('这一手已经交过了'));

  assert.deepStrictEqual(
    page.files.get(page.fileKey),
    JSON.parse(JSON.stringify(OPENING_GAME)),
    'a refused move leaves game.json as it was',
  );
  assert.ok(!page.text('note').includes('没交回去'));
}

// ---------------------------------------------------------------------------
// 7. The footer is four short facts, not an explanation.
// ---------------------------------------------------------------------------
{
  const page = mount();
  await settle(page, () => page.text('foot').length > 0);
  assert.ok(page.text('foot').includes('轮到你'), 'the footer says whose move it is');
  assert.ok(page.text('foot').length <= 40, 'the footer stays one short line: ' + page.text('foot'));
  assert.ok(
    !pageHtml.includes('比分是这里画出来的'),
    'the mechanism explanation belongs in the docs, not under the board',
  );

  page.click(18);
  await settle(page, () => page.replies.length > 0);
  await settle(page, () => page.text('note').length > 0);
  const after = page.text('foot');
  assert.ok(after.includes('本步 c3'), 'the footer names the move just made: ' + after);
  assert.ok(after.length <= 40, 'still one short line: ' + after);
}

// ---------------------------------------------------------------------------
// 8. The end of the game gets a settlement card, on the page it ended on.
// ---------------------------------------------------------------------------
{
  const fixture = terminalFixture();
  const page = mount({ game: fixture.game, params: fixture.params });
  await settle(page, () => page.text('turn') === '轮到你');
  assert.strictEqual(page.element('settle').hidden, true, 'no card while the game runs');

  page.click(63); // h8: the last hand
  await settle(page, () => page.text('note').length > 0);
  await settle(page, () => page.element('settle').hidden === false);

  // The card appears from the move itself — no host push afterwards.
  const stored = page.files.get(page.fileKey);
  const flat = stored.board.join('');
  const black = (flat.match(/B/g) || []).length;
  const white = (flat.match(/W/g) || []).length;
  assert.strictEqual(black + white, 64, 'the board is full: the game is over');
  assert.strictEqual(stored.turn, '', 'the document agrees the game ended');

  assert.strictEqual(
    page.text('settle-who'),
    black > white ? '黑方胜' : (black < white ? '白方胜' : '平局'),
    'the card names the winner the cells decide',
  );
  assert.strictEqual(
    page.text('settle-score'),
    '黑 ' + black + ' · 白 ' + white + ' · 共 50 手',
    'the card counts the same cells and the hands the log holds',
  );
  assert.strictEqual(page.text('turn'), '终局', 'the status line says the game is over');
  assert.ok(page.text('foot').includes('终局'), 'so does the footer: ' + page.text('foot'));

  // The board is still there and still 64 squares, below the card.
  assert.strictEqual(page.squares().length, 64);
  assert.strictEqual(page.element('board').hidden, false, 'the board stays visible');
}

// ---------------------------------------------------------------------------
// 9. A drawn game is called a draw, and a push can end the game too.
// ---------------------------------------------------------------------------
{
  const page = mount();
  await settle(page, () => page.text('turn') === '轮到你');
  await page.context.window.cuplivoResult({
    params: Object.assign({}, OPENING_PARAMS, {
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
      turn: '',
      over: true,
      legal: [],
      moves: 12,
      black: 2,
      white: 2,
    }),
  });
  await settle(page, () => page.element('settle').hidden === false);

  assert.strictEqual(page.text('settle-who'), '平局', 'a 2:2 board is a draw');
  assert.strictEqual(page.text('settle-score'), '黑 2 · 白 2 · 共 12 手');
  assert.strictEqual(page.text('turn'), '终局');
}

// ---------------------------------------------------------------------------
// 10. A page opened without a board says one short sentence, not a format lesson.
// ---------------------------------------------------------------------------
{
  // The fifth device run opened this page on the `wait` tool's refusal payload
  // and showed "需要 8 行 × 8 个 . B W" to the user. The host no longer opens a
  // page for a refusal; this is the last-resort copy if one ever arrives.
  const page = mount({
    params: { ok: false, error: '现在轮到你（黑方）落子：先用 play 走一手。' },
  });
  await settle(page, () => page.waitingText().length > 0);

  assert.strictEqual(
    page.waitingText(),
    '还没有棋盘，等模型先走一手。',
    'the user gets one sentence they can act on',
  );
  assert.ok(
    !page.waitingText().includes('8 行'),
    'the payload format is the host and plugin author\'s business, not the user\'s',
  );
  assert.strictEqual(page.squares().length, 64, 'the empty board is still laid out');
  assert.strictEqual(page.text('foot'), '', 'and nothing pretends the game started');
  assert.strictEqual(
    page.board.querySelectorAll('.piece.white').length +
      page.board.querySelectorAll('.piece.black').length,
    0,
    'no stone is painted on a board that never arrived',
  );
}

console.error('ok   the othello page and the bridge shim agree on every contract above');
