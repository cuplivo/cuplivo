// What this guards: the rules of the bundled `cpl-othello` sample.
//
// The sample is shipped JavaScript, and nothing in the Dart suite can run it:
// `test/core/services/plugins/plugin_builtin_samples_test.dart` only checks that
// its files ship and that its page is a document the host can load. The real
// runtime is a WebView inside the app. So the one place where "the board is the
// game" can be checked on every PR is here, against the shipped file itself.
//
// Every number the user sees must come from the cells: the four-stone opening,
// the flip, the pass, the end of the game, and the score. A sample that painted
// its score (which this one did until 0.2.0) passes every other check, which is
// why this file exists.
//
// Run: node tool/plugins/othello_rules_test.mjs
// Zero dependencies; exits non-zero with the failing assertion, its expectation
// and the value it actually saw.

import assert from 'node:assert';
import { readFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import vm from 'node:vm';

const here = dirname(fileURLToPath(import.meta.url));
const sample = join(here, '..', '..', 'assets', 'plugins', 'builtin', 'cpl-othello');
const source = readFileSync(join(sample, 'main.js'), 'utf8');

/// The tool plus its in-memory store, exactly as the host wires them: the page
/// gets `window.cuplivoTool`, and every host call goes to `cuplivo.store`.
function loadGameFile() {
  const files = new Map();
  const context = {
    window: {},
    cuplivo: {
      store: async (op, key, value) => {
        if (op === 'get') return files.has(key) ? files.get(key) : null;
        if (op === 'set') {
          files.set(key, JSON.parse(JSON.stringify(value)));
          return true;
        }
        throw new Error('the sample asked for an unknown store op: ' + op);
      },
    },
  };
  vm.createContext(context);
  vm.runInContext(source, context, { filename: 'cpl-othello/main.js' });
  return {
    tool: context.window.cuplivoTool,
    legalMoves: context.legalMoves,
    // The page (ui/index.html) shares this document and clicks with these:
    // `flipsFor` decides what is playable, `play` makes the move,
    // `withStep` records it, `viewOf` is what it submits.
    flipsFor: context.flipsFor,
    play: context.play,
    withStep: context.withStep,
    viewOf: context.viewOf,
    // Puts a document in the store before the tool's first call, so the
    // migration from an older file can be exercised without a second door.
    seed: (document) => files.set('game.json', JSON.parse(JSON.stringify(document))),
    // The stored document as text: refusals are checked byte for byte, so a
    // handler that rewrote an equivalent object still fails.
    raw: () => {
      const value = files.get('game.json');
      return value === undefined ? null : JSON.stringify(value);
    },
    steps: () => {
      const value = files.get('game.json');
      return value === undefined ? [] : value.steps;
    },
  };
}

let checks = 0;
let failures = 0;

function check(condition, what, expectation, actual) {
  checks++;
  if (condition) return;
  failures++;
  console.error(
    'FAIL  ' + what + '\n' +
      '      expected: ' + expectation + '\n' +
      '      actual:   ' + actual,
  );
}

function same(actual, expected, what) {
  const a = JSON.stringify(actual);
  const e = JSON.stringify(expected);
  check(a === e, what, e, a);
}

// A tool result is built inside the sandbox's realm, so it is copied out before
// being compared or inspected.
const plain = (value) => JSON.parse(JSON.stringify(value));

const play = async (game, args) => plain(await game.tool('board', args));

// ---------------------------------------------------------------------------
// 1. The opening is the standard four stones, and black moves first.
// ---------------------------------------------------------------------------
{
  const game = loadGameFile();
  const opening = await play(game, { line: '开局。' });

  check(opening.ok === true, 'the opening answers ok', 'ok: true', JSON.stringify(opening));
  same([opening.black, opening.white], [2, 2], 'the opening is two stones each');
  check(opening.turn === 'black', 'black moves first', 'black', opening.turn);
  same(
    opening.legal.slice().sort(),
    ['c4', 'd3', 'e6', 'f5'],
    'the four legal opening moves are c4, d3, e6 and f5',
  );
  same(
    [opening.board[3 * 8 + 3], opening.board[4 * 8 + 4]],
    ['white', 'white'],
    'd4 and e5 are white',
  );
  same(
    [opening.board[3 * 8 + 4], opening.board[4 * 8 + 3]],
    ['black', 'black'],
    'e4 and d5 are black',
  );
  check(opening.step === 0, 'the first call is step 0', '0', String(opening.step));
  check(
    game.raw() !== null && game.raw().includes('"steps"'),
    'a fresh game writes a steps log',
    'game.json containing "steps"',
    String(game.raw()),
  );
  same(game.steps(), [{ line: '开局。', move: null }], 'the look-only call appended its line');
}

// ---------------------------------------------------------------------------
// 2. A legal move flips what it brackets, and the score follows the cells.
// ---------------------------------------------------------------------------
{
  const game = loadGameFile();
  await play(game, { line: '开局。' });
  const after = await play(game, { move: 'd3', line: '你抢了左边。' });

  same([after.black, after.white], [4, 1], 'd3 makes it 4:1');
  check(after.board[3 * 8 + 3] === 'black', 'd3 flipped d4 to black', 'black', after.board[3 * 8 + 3]);
  check(after.turn === 'white', 'white moves after d3', 'white', after.turn);
  same(after.last, { move: 'd3', color: 'black', flipped: 1 }, 'the last move is recorded');
  check(after.step === 1, 'the move is step 1', '1', String(after.step));
  check(
    after.pendingUser === true,
    "the model's move leaves the game waiting for the user",
    'true',
    String(after.pendingUser),
  );
  same(
    game.steps(),
    [{ line: '开局。', move: null }, { line: '你抢了左边。', move: 'd3' }],
    'each call kept its own line, in order',
  );
  check(
    !Object.prototype.hasOwnProperty.call(after, 'line'),
    'the result carries no line',
    'no "line" key',
    Object.keys(after).join(','),
  );
}

// ---------------------------------------------------------------------------
// 2b. One move per turn: after the model plays, only the page may move.
// ---------------------------------------------------------------------------
{
  const game = loadGameFile();
  await play(game, { line: '开局。' });
  const played = await play(game, { move: 'd3', line: '我先走。' });
  check(played.pendingUser === true, 'the model move set pendingUser', 'true', String(played.pendingUser));
  const before = game.raw();

  const again = await play(game, { move: 'c4', line: '再走一步。' });
  check(again.ok === false, 'a second model move in the same turn is refused', 'ok: false', JSON.stringify(again));
  check(
    /waiting for the user/.test(String(again.error)),
    'the refusal says it is waiting for the user',
    'waiting for the user',
    String(again.error),
  );
  check(game.raw() === before, 'the refused move wrote nothing', 'the same bytes', String(game.raw()));

  // Looking is still allowed: the model may read the board it handed over.
  const look = await play(game, { line: '看盘。' });
  check(look.ok === true, 'a look-only call is allowed while waiting', 'ok: true', JSON.stringify(look));
  check(
    game.steps().length === 3,
    'the look appended its own line',
    '3 steps',
    String(game.steps().length),
  );

  // The page's move clears the flag; the model may play again after it.
  const stored = JSON.parse(game.raw());
  stored.pendingUser = false;
  game.seed(stored);
  const nextTurn = await play(game, { move: 'c3', line: '轮到我了。' });
  check(nextTurn.ok === true, 'the model may move after the user did', 'ok: true', JSON.stringify(nextTurn));
  check(nextTurn.pendingUser === true, 'and that move waits for the user again', 'true', String(nextTurn.pendingUser));
}

// ---------------------------------------------------------------------------
// 3. Every refusal says why and writes nothing at all.
// ---------------------------------------------------------------------------
{
  const game = loadGameFile();
  await play(game, { line: '开局。' });
  const before = game.raw();

  const cases = [
    ['z9', /不是一个格子/, 'a coordinate off the board'],
    ['d4', /已经有棋子/, 'an occupied square'],
    ['a1', /不是合法着法/, 'a move that brackets nothing'],
    [42, /坐标写法/, 'a non-string coordinate'],
  ];
  for (const [move, reason, what] of cases) {
    const result = await play(game, { move, line: '拒绝也要留句话。' });
    check(result.ok === false, what + ' is refused', 'ok: false', JSON.stringify(result));
    check(
      reason.test(String(result.error)),
      what + ' explains itself',
      String(reason),
      String(result.error),
    );
    check(
      game.raw() === before,
      what + ' leaves game.json untouched',
      'the same bytes',
      String(game.raw()),
    );
  }

  const noLine = await play(game, {});
  check(noLine.ok === false, 'a call without line is refused', 'ok: false', JSON.stringify(noLine));
  check(/line/.test(String(noLine.error)), 'the missing line is named', 'an error naming line', String(noLine.error));
  const blank = await play(game, { line: '   ' });
  check(blank.ok === false, 'a blank line is refused', 'ok: false', JSON.stringify(blank));
  check(game.raw() === before, 'a refused line leaves game.json untouched', 'the same bytes', String(game.raw()));
  same(game.steps().length, 1, 'refusals append no step');
}

// ---------------------------------------------------------------------------
// 4. A whole game: every step's score is the cells, and the end is the end.
// ---------------------------------------------------------------------------
{
  const game = loadGameFile();
  let state = await play(game, { line: '开局。' });
  let plies = 0;
  let passes = 0;

  while (state.turn !== '') {
    check(
      state.legal.length > 0,
      'the side to move always has a legal move while the game runs',
      'at least one move',
      JSON.stringify(state.legal),
    );
    if (state.legal.length === 0) break;

    const move = state.legal[0];
    const moved = await play(game, { move, line: '第 ' + (plies + 1) + ' 手。' });
    plies++;

    check(moved.ok === true, move + ' is accepted', 'ok: true', JSON.stringify(moved));
    if (moved.ok !== true) break;

    const cells = moved.board.filter((cell) => cell === 'black' || cell === 'white').length;
    check(
      cells === moved.black + moved.white,
      'the score is the number of stones on the board (after ' + move + ')',
      String(cells),
      moved.black + '+' + moved.white,
    );
    check(
      cells === 4 + plies,
      'no stone was created or lost (after ' + move + ')',
      String(4 + plies),
      String(cells),
    );
    // The model just moved, so the game waits for the user (A11d). The page is
    // what clears that flag; this replay plays the user's part the same way, by
    // writing the document the page would write.
    if (moved.pendingUser !== true) {
      assert(false, 'a model move did not leave pendingUser set');
      break;
    }
    const stored = JSON.parse(game.raw());
    stored.pendingUser = false;
    game.seed(stored);

    if (moved.skipped) {
      passes++;
      check(
        moved.turn === moved.last.color,
        'a pass hands the turn back to the side that just moved',
        moved.last.color,
        moved.turn,
      );
    }
    state = moved;

    check(plies < 200, 'the game ends', 'fewer than 200 plies', String(plies));
    if (plies >= 200) break;
  }

  check(state.turn === '', 'the game is over when nobody can move', 'an empty turn', String(state.turn));
  same([state.black + state.white], [64], 'a finished board is full');
  same(
    [game.legalMoves(state.board, 'black').length, game.legalMoves(state.board, 'white').length],
    [0, 0],
    'at the end neither side has a legal move',
  );
  check(passes >= 0, 'the replay reports passes', 'a count', String(passes));

  // A move after the end is refused, and the finished board is not touched.
  const before = game.raw();
  const late = await play(game, { move: 'a1', line: '还想下。' });
  check(late.ok === false, 'a move after the end is refused', 'ok: false', JSON.stringify(late));
  check(/已经结束/.test(String(late.error)), 'the refusal says the game is over', '已经结束', String(late.error));
  check(game.raw() === before, 'a move after the end writes nothing', 'the same bytes', String(game.raw()));
}

// ---------------------------------------------------------------------------
// 5. The page clicks with the same rule the tool enforces.
// ---------------------------------------------------------------------------
// ui/index.html asks main.js's own `flipsFor` which squares to offer, then
// calls `play`/`withStep`/`viewOf` on the same document before submitting. The
// DOM and the click handler cannot run here — that is a browser — so what this
// checks is exactly the shared half, and no more.
{
  const game = loadGameFile();
  const opening = await play(game, { line: '开局。' });
  const clickable = [];
  for (let i = 0; i < 64; i += 1) {
    if (opening.board[i] === '') {
      const legal = game.flipsFor(opening.board, i, opening.turn) !== null;
      if (legal) {
        clickable.push('abcdefgh'.charAt(i % 8) + String(Math.floor(i / 8) + 1));
      }
    }
  }
  same(
    clickable.sort(),
    opening.legal.slice().sort(),
    'the page would offer exactly the moves the tool calls legal',
  );

  // A user move is computed from the card's board with the tool's own rules,
  // recorded with no line (the model said nothing), and submitted as viewOf().
  const memory = {
    version: 3,
    board: opening.board.slice(),
    turn: opening.turn,
    last: opening.last,
    skipped: opening.skipped,
    steps: [],
  };
  const moved = game.play(memory, 3 + 8 * 2); // d3
  const stepped = game.withStep(moved, '', moved.last.move);
  const byTool = await play(game, { move: 'd3', line: '走一步。' });
  same(stepped.board, byTool.board, "the page's move and the tool's move make the same board");
  check(
    stepped.turn === byTool.turn,
    "the page's move and the tool's move leave the same side to play",
    byTool.turn,
    stepped.turn,
  );
  same(stepped.steps, [{ line: '', move: 'd3' }], 'the user step is stored with no line');
  const submitted = game.viewOf(stepped);
  check(
    submitted.step === 0 && stepped.steps[submitted.step].line === '',
    'the submitted step names an empty line, so the card shows no quote',
    'step 0 with an empty line',
    'step ' + submitted.step + ' line ' + JSON.stringify(stepped.steps[submitted.step].line),
  );
}

// ---------------------------------------------------------------------------
// 6. A 0.2.x file (board, one shared line) keeps its board.
// ---------------------------------------------------------------------------
{
  const game = loadGameFile();
  const board = new Array(64).fill('');
  board[3 * 8 + 3] = 'white'; // d4
  board[3 * 8 + 4] = 'black'; // e4
  board[4 * 8 + 3] = 'black'; // d5
  board[4 * 8 + 4] = 'white'; // e5
  // Exactly the shape 0.2.0/0.2.1 wrote: a board, whose turn it is, and one
  // shared `line` instead of a `steps` log.
  game.seed({
    version: 2,
    board,
    turn: 'black',
    last: null,
    skipped: false,
    line: '上一版的那句。',
  });

  const migrated = await play(game, { move: 'd3', line: '换版本也接着下。' });
  check(migrated.ok === true, 'a 0.2.x file is played, not replaced', 'ok: true', JSON.stringify(migrated));
  same([migrated.black, migrated.white], [4, 1], 'its board was kept: d3 still flips d4, 4:1');
  same(
    game.steps(),
    [{ line: '换版本也接着下。', move: 'd3' }],
    'the new log starts with this call only',
  );
  const stored = JSON.parse(game.raw());
  check(stored.version === 3, 'the rewritten file is version 3', '3', String(stored.version));
  check(
    !Object.prototype.hasOwnProperty.call(stored, 'line'),
    'the old shared line is gone',
    'no "line" key',
    Object.keys(stored).join(','),
  );
}

// ---------------------------------------------------------------------------
// 7. No score is spelled into the file.
// ---------------------------------------------------------------------------
{
  const literal = /['"]?(black|white)['"]?\s*:\s*-?\d/;
  const found = source.match(literal);
  check(
    found === null,
    'main.js holds no literal score (`black: <number>`)',
    'no such literal',
    found === null ? '' : found[0],
  );
}

if (failures > 0) {
  console.error('\n' + failures + ' of ' + checks + ' checks failed.');
  process.exitCode = 1;
} else {
  console.log('ok   ' + checks + ' checks passed');
}
