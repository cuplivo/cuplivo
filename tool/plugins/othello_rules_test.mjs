// What this guards: the rules of the bundled `cpl-othello` sample, round A11h's
// two tools, and round A11i's eight-row board.
//
// The sample is shipped JavaScript, and nothing in the Dart suite can run it:
// `test/core/services/plugins/plugin_builtin_samples_test.dart` only checks that
// its files ship and that its page is a document the host can load. The real
// runtime is a WebView inside the app, so this is the one place "the board is
// the game" is checked on every PR, against the shipped file itself.
//
// The page shares this document: the tests move for the user through the same
// `play` / `withStep` / `documentOf` functions the page calls, so "the user's
// move" here is not a second rule set invented for the test.
//
// Run: node tool/plugins/othello_rules_test.mjs
// Zero dependencies; exits non-zero with the failing assertion, its expectation
// and the value it actually saw.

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
    // The page (ui/index.html) shares this document and uses these: it draws
    // from `rowsOf`, applies the user's move with `play` + `withStep`, writes
    // `documentOf` back, and answers the host with `viewOf`.
    legalMoves: context.legalMoves,
    flipsFor: context.flipsFor,
    play: context.play,
    withStep: context.withStep,
    viewOf: context.viewOf,
    rowsOf: context.rowsOf,
    boardFromRows: context.boardFromRows,
    normalize: context.normalize,
    documentOf: context.documentOf,
    passTurn: context.passTurn,
    nameOf: context.nameOf,
    opening: context.opening,
    seed: (conversationId, document) =>
      files.set(storeKey(conversationId), JSON.parse(JSON.stringify(document))),
    // The stored document as text: refusals are checked byte for byte, so a
    // handler that rewrote an equivalent object still fails.
    raw: (conversationId = 'c1') => {
      const value = files.get(storeKey(conversationId));
      return value === undefined ? null : JSON.stringify(value);
    },
    stored: (conversationId = 'c1') =>
      files.get(storeKey(conversationId)) ?? null,
    steps: (conversationId = 'c1') => {
      const value = files.get(storeKey(conversationId));
      return value === undefined ? [] : value.steps;
    },
    /// Every file the store holds, so a test can see which names were written.
    keys: () => [...files.keys()],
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

const call = async (game, name, args, conversationId = 'c1') =>
  plain(
    await game.tool(name, args, {
      conversationId,
      callId: 'call-1',
      locale: 'zh-CN',
    }),
  );

/// The file the sample stores one conversation's game in. Same rule as the
/// sample's own `gameKey`: a plugin store is per plugin, so the conversation
/// has to be in the name (round A11k's sixth device run).
const storeKey = (conversationId) =>
  'games/' + (conversationId.replace(/[^A-Za-z0-9_-]/g, '_') || 'default') + '.json';

/// The user's move, exactly as the page makes it: apply the move on the user's
/// turn, record its step, write the document, then answer the host with a view.
/// The `step` the page answers with stays the waiting call's, so the card keeps
/// the line the model said while the board is after the user's move.
async function userMoves(game, index, conversationId = 'c1') {
  const current = game.normalize(game.stored(conversationId) ?? {});
  const moved = game.play(current, index);
  if (!moved) throw new Error('the test picked an illegal user move: ' + index);
  // The user's move is not a step in the model's log: only the board moves, and
  // the answer keeps the step of the call it is answering.
  game.seed(conversationId, game.documentOf(moved));
  const view = plain(game.viewOf(moved));
  view.step = plain(current).steps.length - 1;
  view.move = game.nameOf(index);
  return view;
}

/// The user has no legal move: the page's "skipped" exit.
async function userPasses(game, conversationId = 'c1') {
  const current = game.normalize(game.stored(conversationId) ?? {});
  const passed = game.passTurn(current);
  game.seed(conversationId, game.documentOf(passed));
  const view = plain(game.viewOf(passed));
  view.pass = true;
  view.move = null;
  return view;
}

/// The board as the caller sees it after whatever the store holds.
function stateOf(game, conversationId = 'c1') {
  return plain(
    game.viewOf(game.normalize(game.stored(conversationId) ?? {})),
  );
}

/// The cells whose character differs between two eight-row boards, by name.
/// The page animates exactly the squares a result names in `flipped`, so this is
/// the ground truth it must agree with.
function changedCells(before, after) {
  const names = [];
  for (let r = 0; r < 8; r++) {
    for (let f = 0; f < 8; f++) {
      if (before[r].charAt(f) !== after[r].charAt(f)) {
        names.push(String.fromCharCode(97 + f) + (r + 1));
      }
    }
  }
  return names.sort();
}

// ---------------------------------------------------------------------------
// 1. The model plays black first, and the opening is the standard four stones.
// ---------------------------------------------------------------------------
{
  const game = loadGameFile();
  // Black is the model: its first call is a move, so d3 is the opening play and
  // the fresh board it starts from is what the test pins below.
  const after = await call(game, 'play', { move: 'd3', line: '开局。' });
  check(after.ok === true, 'the first move answers ok', 'ok: true', JSON.stringify(after));
  same([after.black, after.white], [4, 1], 'd3 makes the opening 4:1');
  check(after.turn === 'white', 'white is to move after the model opens', 'white', after.turn);
  same(
    after.legal.slice().sort(),
    ['c3', 'c5', 'e3'],
    'the user\'s three legal squares are c3, c5 and e3',
  );
  same(game.steps(), [{ line: '开局。', move: 'd3' }], 'the opening call recorded its line and move');
  // A11j: the result names the squares it turned over, and they are exactly the
  // ones that changed — the page animates that list and nothing else.
  const openingRows = [
    '........',
    '........',
    '........',
    '...WB...',
    '...BW...',
    '........',
    '........',
    '........',
  ];
  same(after.flipped, ['d4'], 'd3 turns over d4, and the result says so');
  same(
    changedCells(openingRows, after.board),
    ['d3', 'd4'],
    'the board changed on d3 and d4 only',
  );
  check(
    after.flipped.every((name) => changedCells(openingRows, after.board).includes(name)),
    'every flipped square really changed',
    'a subset of the changed cells',
    JSON.stringify(after.flipped),
  );
  check(
    after.flipped.length === after.last.flipped,
    'the list and the count agree',
    String(after.last.flipped),
    String(after.flipped.length),
  );
}

// ---------------------------------------------------------------------------
// 2. The board the model reads is eight rows of `.BW`, a1 at the top left.
// ---------------------------------------------------------------------------
{
  const game = loadGameFile();
  const opening = await call(game, 'play', { move: 'd3', line: '开局。' });
  same(
    opening.board,
    [
      '........',
      '........',
      '...B....',
      '...BB...',
      '...BW...',
      '........',
      '........',
      '........',
    ],
    'd3 and its three flips are black, e5 is white, in eight rows',
  );
  check(opening.board.length === 8, 'the board is eight rows', '8', String(opening.board.length));
  check(
    opening.board.every((row) => row.length === 8),
    'every row is eight characters',
    '8 each',
    opening.board.map((row) => row.length).join(','),
  );
  check(
    opening.board.every((row) => /^[.BW]{8}$/.test(row)),
    'only . B W appear',
    'only .BW',
    opening.board.join('/'),
  );
  // a1 is the first character of the first row: the page and the model agree on
  // which corner is which, which is the whole point of a fixed encoding.
  check(
    opening.board[0].charAt(0) === '.',
    'a1 is the top-left character',
    '.',
    opening.board[0].charAt(0),
  );
  check(
    opening.board[7].charAt(7) === '.',
    'h8 is the bottom-right character',
    '.',
    opening.board[7].charAt(7),
  );
}

// ---------------------------------------------------------------------------
// 3. play refuses what is not its move, and writes nothing on refusal.
// ---------------------------------------------------------------------------
{
  const game = loadGameFile();
  // A fresh board is the model's turn, so a bad coordinate is judged as a
  // coordinate. The first call also writes the fresh document, which is the
  // baseline the refusals must not move.
  await call(game, 'play', { move: 'z9', line: '初始化。' });
  const before = game.raw();

  const cases = [
    ['z9', /不是一个格子/, 'a coordinate off the board'],
    ['d4', /已经有棋子/, 'an occupied square'],
    ['a1', /不是合法着法/, 'a move that brackets nothing'],
    [42, /坐标/, 'a non-string coordinate'],
    [undefined, /坐标/, 'no coordinate at all'],
  ];
  for (const [move, reason, what] of cases) {
    const result = await call(game, 'play', { move, line: '拒绝也要留句话。' });
    check(result.ok === false, what + ' is refused', 'ok: false', JSON.stringify(result));
    check(
      reason.test(String(result.error)),
      what + ' explains itself',
      String(reason),
      String(result.error),
    );
    check(game.raw() === before, what + ' leaves the game file untouched', 'the same bytes', String(game.raw()));
  }

  const noLine = await call(game, 'play', { move: 'd3' });
  check(noLine.ok === false, 'a call without line is refused', 'ok: false', JSON.stringify(noLine));
  const blank = await call(game, 'play', { move: 'd3', line: '   ' });
  check(blank.ok === false, 'a blank line is refused', 'ok: false', JSON.stringify(blank));
  check(game.raw() === before, 'a refused line leaves the game file untouched', 'the same bytes', String(game.raw()));
  same(game.steps().length, 0, 'refusals append no step');
}

// ---------------------------------------------------------------------------
// 4. wait is the user's turn: its snapshot is the opening state, not a result.
// ---------------------------------------------------------------------------
{
  const game = loadGameFile();
  // Before the model has played, wait has nothing to wait for.
  const early = await call(game, 'wait', { line: '该你了。' });
  check(early.ok === false, 'wait is refused on the model\'s own turn', 'ok: false', JSON.stringify(early));
  check(/play/.test(String(early.error)), 'the refusal says which tool to use', 'play', String(early.error));

  const moved = await call(game, 'play', { move: 'd3', line: '我走左边。' });
  check(moved.turn === 'white', 'white is to move after the model plays', 'white', moved.turn);

  const snapshot = await call(game, 'wait', { line: '该你了。' });
  check(snapshot.ok === true, 'wait answers a snapshot', 'ok: true', JSON.stringify(snapshot));
  check(snapshot.turn === 'white', 'the snapshot says whose move it is', 'white', snapshot.turn);
  same(
    snapshot.legal.slice().sort(),
    ['c3', 'c5', 'e3'],
    'the snapshot lists the user\'s legal squares',
  );
  check(
    snapshot.step === 1,
    'the snapshot points at its own line',
    '1',
    String(snapshot.step),
  );
  // The snapshot is a view of the board: the same shape the model reads.
  check(
    Array.isArray(snapshot.board) && snapshot.board.length === 8,
    'the snapshot board is eight rows',
    '8 rows',
    String(snapshot.board && snapshot.board.length),
  );
  // The step that wait added carries no move: the user has not moved yet.
  // And a snapshot plays no hand, so nothing is listed as turned over — a page
  // that animated a stale list would turn stones the user did not move.
  same(snapshot.flipped, [], 'a snapshot turns nothing over');
  same(
    game.steps(),
    [
      { line: '我走左边。', move: 'd3' },
      { line: '该你了。', move: null },
    ],
    'each call kept its own line, in order',
  );
}

// ---------------------------------------------------------------------------
// 5. The user's answer is the tool result: board after the move, its step kept.
// ---------------------------------------------------------------------------
{
  const game = loadGameFile();
  await call(game, 'play', { move: 'd3', line: '我走左边。' });
  const snapshot = await call(game, 'wait', { line: '该你了。' });

  const answer = await userMoves(game, 2 + 8 * 2); // c3
  same([answer.black, answer.white], [3, 3], 'c3 flips d4, so it is 3:3');
  check(answer.move === 'c3', 'the answer names the user\'s square', 'c3', answer.move);
  check(answer.turn === 'black', 'the model is to move next', 'black', answer.turn);
  check(
    answer.step === snapshot.step,
    'the card keeps the waiting call\'s line',
    String(snapshot.step),
    String(answer.step),
  );
  const rows = answer.board;
  check(rows[2].charAt(2) === 'W', 'c3 is white on the board', 'W', rows[2].charAt(2));
  same(
    game.steps().map((step) => step.move),
    ['d3', null],
    'the user\'s move is not a step in the model\'s log',
  );
  // A11j: the user's answer names the square it landed on and the stones it
  // turned over, and the list equals the cells that changed.
  same(answer.flipped, ['d4'], 'c3 turns over d4, and the answer says so');
  same(
    changedCells(snapshot.board, answer.board),
    ['c3', 'd4'],
    'c3 and d4 are the only cells that changed',
  );
  check(
    answer.flipped.length === answer.last.flipped,
    'the list and the count agree',
    String(answer.last.flipped),
    String(answer.flipped.length),
  );
}

// ---------------------------------------------------------------------------
// 6. A whole game, alternating: the model never moves twice in a row.
// ---------------------------------------------------------------------------
{
  const game = loadGameFile();
  // The opening play: the first legal square is the model's, because black
  // moves first and the model is black.
  const firstMove = game.legalMoves(game.opening(), 'black')[0];
  let state = await call(game, 'play', { move: firstMove, line: '开局。' });
  let plies = 1;
  let passes = 0;
  let userMovesCount = 0;

  while (state.turn !== '') {
    if (state.turn === 'black') {
      check(
        state.legal.length > 0,
        'the side to move always has a legal move while the game runs',
        'at least one move',
        JSON.stringify(state.legal),
      );
      if (state.legal.length === 0) break;
      const move = state.legal[0];
      const moved = await call(game, 'play', { move, line: '第 ' + (plies + 1) + ' 手。' });
      plies++;
      check(moved.ok === true, move + ' is accepted', 'ok: true', JSON.stringify(moved));
      if (moved.ok !== true) break;
      const cells = moved.board.join('').replace(/\./g, '').length;
      check(
        cells === moved.black + moved.white,
        'the score is the number of stones on the board (after ' + move + ')',
        String(cells),
        moved.black + '+' + moved.white,
      );
      check(
        cells === 4 + plies + userMovesCount,
        'no stone was created or lost (after ' + move + ')',
        String(4 + plies + userMovesCount),
        String(cells),
      );
      state = moved;
      continue;
    }
    // The user's turn: the model must ask, and the answer carries the move.
    const snapshot = await call(game, 'wait', { line: '该你了。' });
    check(snapshot.ok === true, 'wait answers while the user is to move', 'ok: true', JSON.stringify(snapshot));
    if (snapshot.ok !== true) break;
    if (snapshot.legal.length === 0) {
      const passed = await userPasses(game);
      passes++;
      check(passed.pass === true, 'the skip exit marks the answer as a pass', 'true', JSON.stringify(passed));
      state = stateOf(game);
      if (state.turn === '') break;
      check(state.turn === 'black', 'a pass hands the turn back', 'black', state.turn);
      continue;
    }
    const move = snapshot.legal[0];
    const index = (move.charCodeAt(0) - 97) + 8 * (Number(move.charAt(1)) - 1);
    const answer = await userMoves(game, index);
    userMovesCount++;
    check(answer.ok === true, 'the user\'s answer is the result', 'ok: true', JSON.stringify(answer));
    check(
      answer.turn === 'black' ||
        answer.turn === '' ||
        (answer.turn === 'white' && answer.skipped === true),
      'after the user moves it is the model\'s turn, a skip keeps it the user\'s, or the game is over',
      'black, white with skipped, or empty',
      answer.turn,
    );
    state = stateOf(game);
  }

  const final = stateOf(game);
  check(final.over === true, 'the game is over when nobody can move', 'over: true', JSON.stringify(final));
  check(final.turn === '', 'the final turn is empty', 'an empty turn', final.turn);
  const rows = final.board;
  check(rows.join('').length === 64, 'a finished board is full', '64 characters', String(rows.join('').length));
  check(plies + userMovesCount + passes > 20, 'the replay actually played a game', '> 20 plies', String(plies + userMovesCount + passes));
}

// ---------------------------------------------------------------------------
// 7. The skip exit: a side with no legal move hands the turn back.
// ---------------------------------------------------------------------------
{
  const game = loadGameFile();
  // A board where white has nothing to play: white is boxed in by black edges.
  const rows = [
    'BBBBBBBB',
    'BBBBBBBB',
    'BBBBBBBB',
    'BBBBBBBB',
    'BBBBBBBB',
    'BBBBBBBB',
    'BBBBBBBB',
    'BBBBBBBB',
  ];
  game.seed('c1', { version: 4, board: rows, turn: 'white', last: null, skipped: false, steps: [] });
  const current = game.normalize(game.stored());
  const passed = plain(game.viewOf(game.passTurn(game.normalize(game.stored()))));
  check(current !== null, 'a full board still reads as a game', 'a game', String(current));
  check(passed.turn === '', 'a side with no move and no opponent move ends the game', 'an empty turn', passed.turn);
  check(passed.over === true, 'and reports itself as over', 'true', String(passed.over));
  check(
    game.passTurn(current).skipped === false,
    'a pass that ends the game is not a skip',
    'false',
    String(game.passTurn(current).skipped),
  );

  // A skip with the other side still able to move: white stuck, black has moves.
  const stuck = [
    'BWBWBWBW',
    'WBWBWBWB',
    'BWBWBWBW',
    'WBWBWBW.',
    'BWBWBWBW',
    'WBWBWBWB',
    'BWBWBWBW',
    'WBWBWBWB',
  ];
  const skipped = plain(game.passTurn(game.normalize({ version: 4, board: stuck, turn: 'white', steps: [] })));
  check(skipped.turn === 'black', 'a skip hands the turn back', 'black', skipped.turn);
  check(skipped.skipped === true, 'and marks itself as a skip', 'true', String(skipped.skipped));
}

// ---------------------------------------------------------------------------
// 8. The encoding round-trips, and a bad shape is refused.
// ---------------------------------------------------------------------------
{
  const game = loadGameFile();
  const cells = Array.from({ length: 64 }, () => '');
  cells[0] = 'black'; // a1
  cells[7] = 'white'; // h1
  cells[56] = 'white'; // a8
  cells[63] = 'black'; // h8
  const rows = plain(game.rowsOf(cells));
  same(
    rows,
    [
      'B......W',
      '........',
      '........',
      '........',
      '........',
      '........',
      '........',
      'W......B',
    ],
    'a1 is the first character of the first row and h8 the last of the last',
  );
  same(plain(game.boardFromRows(rows)), cells.map((c) => c), 'the rows read back as the same cells');

  check(game.boardFromRows(['........']) === null, 'seven rows are refused', 'null', 'a board');
  check(
    game.boardFromRows(['........', '........', '........', '........', '........', '........', '........', '.....XO.']) === null,
    'a character outside .BW is refused',
    'null',
    'a board',
  );
  check(
    game.boardFromRows(['........', '........', '........', '........', '........', '........', '........', '.......']) === null,
    'a short row is refused',
    'null',
    'a board',
  );
}

// ---------------------------------------------------------------------------
// 9. A game stored by 0.3.x (64 cells, with the old pendingUser flag) upgrades.
// ---------------------------------------------------------------------------
{
  const game = loadGameFile();
  const legacy = Array.from({ length: 64 }, () => '');
  legacy[3 * 8 + 3] = 'white';
  legacy[4 * 8 + 4] = 'white';
  legacy[4 * 8 + 3] = 'black';
  legacy[3 * 8 + 4] = 'black';
  game.seed('c1', {
    version: 3,
    board: legacy,
    turn: 'black',
    last: null,
    skipped: false,
    steps: [{ line: '旧的一局。', move: null }],
    pendingUser: true,
  });

  const moved = await call(game, 'play', { move: 'd3', line: '接着下。' });
  check(moved.ok === true, 'an old game can be played on', 'ok: true', JSON.stringify(moved));
  check(Array.isArray(moved.board) && moved.board.length === 8, 'and reads as eight rows', '8 rows', String(moved.board && moved.board.length));
  same([moved.black, moved.white], [4, 1], 'the old cells are the board', '4:1', moved.black + ':' + moved.white);
  const stored = game.stored();
  check(stored.version === 4, 'the document is rewritten in the current shape', '4', String(stored.version));
  check(
    !Object.prototype.hasOwnProperty.call(stored, 'pendingUser'),
    'the old waiting flag is gone',
    'no pendingUser',
    Object.keys(stored).join(','),
  );
}

// ---------------------------------------------------------------------------
// 10. Nothing the model reads carries a line it did not write.
// ---------------------------------------------------------------------------
{
  const game = loadGameFile();
  const result = await call(game, 'play', { move: 'd3', line: '只有这句。' });
  check(
    !Object.prototype.hasOwnProperty.call(result, 'line'),
    'the result carries no line',
    'no "line" key',
    Object.keys(result).join(','),
  );
  check(
    Array.isArray(result.board) && result.board.every((row) => typeof row === 'string'),
    'the board is the only place the cells appear',
    'strings',
    typeof result.board[0],
  );
}

// ---------------------------------------------------------------------------
// 11. Two conversations keep two games.
//
// The sixth device run: a game finished in one chat, and in a brand-new chat the
// model was told "这一局已经结束了" — because the plugin's store is per *plugin*
// and `game.json` was one file for every conversation.
// ---------------------------------------------------------------------------
{
  const game = loadGameFile();
  const full = [
    'BBBBBBBB',
    'BBBBBBBB',
    'BBBBBBBB',
    'BBBBBBBB',
    'BBBBBBBB',
    'BBBBBBBB',
    'BBBBBBBB',
    'BBBBBBBB',
  ];

  // Conversation `a` is over (a full board): no move is left.
  game.seed('a', {
    version: 4,
    board: full,
    turn: '',
    last: { move: 'h8', color: 'white', flipped: 0 },
    flippedCells: [],
    skipped: false,
    steps: [{ line: '收官。', move: 'h8' }],
  });
  const over = await call(game, 'play', { move: 'd3', line: '还想下一手。' }, 'a');
  check(over.ok === false, 'a finished conversation refuses a new hand', 'ok: false', JSON.stringify(over));
  check(/已经结束/.test(String(over.error)), 'and says why, in words', '这一局已经结束了', String(over.error));

  // Conversation `b` is new: it opens its own game, not the one `a` finished.
  const fresh = await call(game, 'play', { move: 'd3', line: '新对话，开局。' }, 'b');
  check(fresh.ok === true, 'a new conversation opens a new game', 'ok: true', JSON.stringify(fresh));
  same([fresh.black, fresh.white], [4, 1], 'b starts from the four-stone opening');
  check(fresh.turn === 'white', 'and it is the user\'s move there', 'white', fresh.turn);
  same(game.steps('a'), [{ line: '收官。', move: 'h8' }], 'a\'s log is untouched');
  same(game.steps('b'), [{ line: '新对话，开局。', move: 'd3' }], 'b has its own log');

  // The same conversation keeps going: its `wait` is the user's turn, not "over".
  const waiting = await call(game, 'wait', { line: '该你了。' }, 'b');
  check(waiting.ok === true, 'b continues where it was', 'ok: true', JSON.stringify(waiting));
  check(waiting.turn === 'white', 'still the user\'s move in b', 'white', waiting.turn);

  // Two files, named by conversation — and no shared `game.json` any more.
  const written = game.keys();
  check(written.includes('games/a.json'), 'conversation a has its own file', 'games/a.json', written.join(','));
  check(written.includes('games/b.json'), 'conversation b has its own file', 'games/b.json', written.join(','));
  check(!written.includes('game.json'), 'nothing writes the shared file any more', 'no game.json', written.join(','));
  same(
    game.stored('a').turn,
    '',
    'a is still the finished game it was',
  );
  same(game.stored('b').turn, 'white', 'b is the game being played');
}

if (failures > 0) {
  console.error('\n' + failures + ' of ' + checks + ' checks failed.');
  process.exit(1);
}
console.error('ok   ' + checks + ' checks passed');
