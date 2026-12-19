// The model-facing tool handlers for cpl-othello. The page itself is
// ui/index.html.
//
// The board is the game. One file per conversation (`games/<conversation>.json`)
// holds the 64 cells and whose turn it is;
// the score is never stored — it is counted from the cells on every call, and
// the page counts the cells it draws again. So no number in this file can
// disagree with the board on screen.
//
// Round A11i: what the model and the page read is eight rows of `.BW`, not a 64
// entry JSON array. The rules still use 64 cells internally — the encoding is a
// wire shape, not a second board — and `rowsOf` / `boardFromRows` are the only
// two places that translate.
//
// Round A11h: there are two tools, and the difference is whether the call
// blocks. `wait` opens the board and does not return until the user moves there;
// its result IS the user's move. `play` returns immediately with the new board.
// One name for both jobs was what made the model ask the user for coordinates.

var SIZE = 8;
var FILES = 'abcdefgh';

// The model plays black (the opening side); the user plays white on the page.
var MODEL = 'black';
var USER = 'white';

// A plugin's store is per *plugin*, so one `game.json` was one game for every
// conversation: a finished game in one chat answered "这一局已经结束了" in the
// next one with a fresh board (round A11k's sixth device run). One file per
// conversation fixes that, and this is the only place the name is built.
//
// The page calls this too — the entry is inlined into the document — so the tool
// and the page cannot drift into two different files. The id is reduced to
// `[A-Za-z0-9_-]` because the store takes a relative path and a colon or a
// separator in an id must not become a directory.
var CONVERSATION_KEY_MAX = 96;

function gameKey(conversationId) {
  var id = typeof conversationId === 'string' ? conversationId : '';
  id = id.replace(/[^A-Za-z0-9_-]/g, '_').slice(0, CONVERSATION_KEY_MAX);
  return 'games/' + (id || 'default') + '.json';
}

// The eight lines through a square, as [file, rank] steps.
var DIRECTIONS = [
  [-1, -1], [-1, 0], [-1, 1],
  [0, -1], [0, 1],
  [1, -1], [1, 0], [1, 1]
];

function other(color) {
  return color === 'black' ? 'white' : 'black';
}

function square(file, rank) {
  return rank * SIZE + file;
}

function nameOf(index) {
  return FILES.charAt(index % SIZE) + String(Math.floor(index / SIZE) + 1);
}

// The standard opening: d4 and e5 white, e4 and d5 black. Black plays first,
// so an untouched game is exactly two pieces each.
function opening() {
  var board = [];
  for (var i = 0; i < SIZE * SIZE; i++) board.push('');
  board[square(3, 3)] = 'white'; // d4
  board[square(4, 4)] = 'white'; // e5
  board[square(4, 3)] = 'black'; // e4
  board[square(3, 4)] = 'black'; // d5
  return board;
}

function scoreOf(board) {
  var black = 0;
  var white = 0;
  for (var i = 0; i < board.length; i++) {
    if (board[i] === 'black') black++;
    else if (board[i] === 'white') white++;
  }
  return { black: black, white: white };
}

// What playing [index] for [color] would flip, or null when the move is not
// legal there. A line only counts when it closes on one of this player's own
// pieces, which is the whole rule.
function flipsFor(board, index, color) {
  if (board[index] !== '') return null;
  var file = index % SIZE;
  var rank = Math.floor(index / SIZE);
  var foe = other(color);
  var flips = [];
  for (var d = 0; d < DIRECTIONS.length; d++) {
    var f = file + DIRECTIONS[d][0];
    var r = rank + DIRECTIONS[d][1];
    var line = [];
    while (f >= 0 && f < SIZE && r >= 0 && r < SIZE) {
      var piece = board[r * SIZE + f];
      if (piece === foe) {
        line.push(r * SIZE + f);
      } else {
        if (piece === color && line.length > 0) flips = flips.concat(line);
        break;
      }
      f += DIRECTIONS[d][0];
      r += DIRECTIONS[d][1];
    }
  }
  return flips.length > 0 ? flips : null;
}

function legalMoves(board, color) {
  var moves = [];
  for (var i = 0; i < board.length; i++) {
    if (flipsFor(board, i, color)) moves.push(nameOf(i));
  }
  return moves;
}

// "d3" in any case, with optional spaces. Null for anything else.
function parseSquare(text) {
  if (typeof text !== 'string') return null;
  var match = /^([a-hA-H])\s*([1-8])$/.exec(text.replace(/^\s+|\s+$/g, ''));
  if (!match) return null;
  return square(FILES.indexOf(match[1].toLowerCase()), Number(match[2]) - 1);
}

// 64 cells -> the eight rows the model reads. Row 0 is rank 1 (the top of the
// page), so a1 is the first character of the first line.
function rowsOf(board) {
  var rows = [];
  for (var r = 0; r < SIZE; r++) {
    var line = '';
    for (var f = 0; f < SIZE; f++) {
      var cell = board[r * SIZE + f];
      line += cell === 'black' ? 'B' : cell === 'white' ? 'W' : '.';
    }
    rows.push(line);
  }
  return rows;
}

// The inverse. Null for anything that is not exactly eight rows of eight `.BW`
// characters — a half-read board is worse than a refused one.
function boardFromRows(rows) {
  if (!Array.isArray(rows) || rows.length !== SIZE) return null;
  var board = [];
  for (var r = 0; r < SIZE; r++) {
    var line = rows[r];
    if (typeof line !== 'string' || line.length !== SIZE) return null;
    for (var f = 0; f < SIZE; f++) {
      var ch = line.charAt(f);
      if (ch === 'B') board.push('black');
      else if (ch === 'W') board.push('white');
      else if (ch === '.') board.push('');
      else return null;
    }
  }
  return board;
}

// 64 cells, from either the current eight rows or the 64-entry array a 0.3.x
// file stored. Null for anything else.
function cellsOf(value) {
  if (!Array.isArray(value)) return null;
  if (value.length === SIZE && typeof value[0] === 'string') {
    return boardFromRows(value);
  }
  if (value.length !== SIZE * SIZE) return null;
  var board = [];
  for (var i = 0; i < value.length; i++) {
    var cell = value[i];
    if (cell !== '' && cell !== 'black' && cell !== 'white') return null;
    board.push(cell);
  }
  return board;
}

function turnIsPlayable(turn) {
  return turn === 'black' || turn === 'white';
}

// One entry per successful call, in order: the line it carried and the move it
// played (null when the user was asked to move). The index is the call's address
// into this log, which is what a page reads its own line from.
function isSteps(steps) {
  if (!Array.isArray(steps)) return false;
  for (var i = 0; i < steps.length; i++) {
    var step = steps[i];
    if (!step || typeof step !== 'object') return false;
    if (typeof step.line !== 'string') return false;
    if (step.move !== null && typeof step.move !== 'string') return false;
  }
  return true;
}

// The cells one result turned over, by coordinate. Anything else is no list:
// a page animating a stale or half-read list would turn the wrong stones.
function isCells(cells) {
  if (!Array.isArray(cells)) return false;
  for (var i = 0; i < cells.length; i++) {
    if (typeof cells[i] !== 'string' || parseSquare(cells[i]) === null) {
      return false;
    }
  }
  return true;
}

// The stored document, or null when it cannot be read.
//
// A 0.3.x file stored the board as 64 cells and a `pendingUser` flag; the cells
// are converted here (that flag is gone — a blocking call *is* the wait now), so
// a game in progress survives the upgrade. A game past that is refused, which
// starts a fresh one rather than playing half a board.
function normalize(stored) {
  var board = Array.isArray(stored.board) ? cellsOf(stored.board) : null;
  if (!board) return null;
  if (stored.turn !== 'black' && stored.turn !== 'white' && stored.turn !== '') {
    return null;
  }
  return {
    version: 4,
    board: board,
    turn: stored.turn,
    last: stored.last && typeof stored.last === 'object' ? stored.last : null,
    flippedCells: isCells(stored.flippedCells) ? stored.flippedCells : [],
    skipped: stored.skipped === true,
    steps: isSteps(stored.steps) ? stored.steps : []
  };
}

function documentOf(game) {
  return {
    version: 4,
    board: rowsOf(game.board),
    turn: game.turn,
    last: game.last,
    flippedCells: game.flippedCells || [],
    skipped: !!game.skipped,
    steps: game.steps
  };
}

async function loadGame(conversationId) {
  var key = gameKey(conversationId);
  var stored = await cuplivo.store('get', key);
  if (stored && typeof stored === 'object') {
    var normalized = normalize(stored);
    if (normalized) return normalized;
  }
  var fresh = {
    version: 4,
    board: opening(),
    turn: MODEL,
    last: null,
    flippedCells: [],
    skipped: false,
    steps: []
  };
  await cuplivo.store('set', key, documentOf(fresh));
  return fresh;
}

// The same game with one more step. The steps array is copied rather than
// appended to, so the document a caller holds never changes under it.
function withStep(game, line, move) {
  var steps = game.steps.slice();
  steps.push({ line: line, move: move });
  return {
    version: 4,
    board: game.board,
    turn: game.turn,
    last: game.last,
    skipped: game.skipped,
    steps: steps,
    // The same hand, one more log entry: whatever it turned over stays its own.
    flippedCells: game.flippedCells || []
  };
}

// One move: place the stone, flip the bracketed pieces, then decide who moves
// next. A side with no legal move passes; when neither side has one, the game
// is over and `turn` is empty.
function play(game, index) {
  var flips = flipsFor(game.board, index, game.turn);
  if (!flips) return null;
  var mover = game.turn;
  var board = game.board.slice();
  board[index] = mover;
  for (var i = 0; i < flips.length; i++) board[flips[i]] = mover;
  var next = other(mover);
  var turn = next;
  var skipped = false;
  if (legalMoves(board, next).length === 0) {
    if (legalMoves(board, mover).length > 0) {
      turn = mover;
      skipped = true;
    } else {
      turn = '';
    }
  }
  return {
    version: 4,
    board: board,
    turn: turn,
    last: { move: nameOf(index), color: mover, flipped: flips.length },
    // Which squares this hand turned over, by name. `last.flipped` stays the
    // count (a test and the footer read it); the page needs the squares to
    // animate exactly those, and nothing else (round A11j).
    flippedCells: flips.map(nameOf),
    skipped: skipped,
    steps: game.steps
  };
}

// The transition that is not a move: the side to move has no legal square, so
// the other side continues. The page uses this for its "you have nothing to
// play, skipped" exit; if neither side can move the game is over.
function passTurn(game) {
  var next = other(game.turn);
  var otherHasMove = legalMoves(game.board, next).length > 0;
  return {
    version: 4,
    board: game.board,
    turn: otherHasMove ? next : '',
    last: game.last,
    flippedCells: [],
    skipped: otherHasMove,
    steps: game.steps
  };
}

// What the model and the page see: the board as eight rows, the score counted
// from the cells, and the moves that are actually available. The line is not
// here — `step` names the entry in the store's log that a page reads its own
// line from, so the result cannot put words in the model's mouth and an older
// card keeps the line that call actually used.
function viewOf(game) {
  var score = scoreOf(game.board);
  var over = game.turn === '';
  return {
    ok: true,
    board: rowsOf(game.board),
    black: score.black,
    white: score.white,
    turn: game.turn,
    over: over,
    // The squares this result turned over, and how many hands the game has had
    // (one step per hand: a `play`, or the `wait` that produced the user's move).
    flipped: game.flippedCells || [],
    moves: game.steps.length,
    legal: over ? [] : legalMoves(game.board, game.turn),
    last: game.last,
    skipped: !!game.skipped,
    step: game.steps.length - 1
  };
}

function lineOf(args) {
  var line = typeof args.line === 'string'
    ? args.line.replace(/^\s+|\s+$/g, '')
    : '';
  return line;
}

var MISSING_LINE = '缺少「line」：这一步你要说的一句话（非空字符串）。';

// `ctx` is the host's third argument: `{conversationId, callId, locale}`. Only
// the conversation id is used here — the game belongs to a conversation, not to
// the plugin. A tool run without a conversation (a try in the creator) gets ''
// and falls back to the single `games/default.json`.
window.cuplivoTool = async function (name, args, ctx) {
  if (name !== 'wait' && name !== 'play') {
    return { ok: false, error: 'unknown tool: ' + name };
  }
  var conversationId = ctx && typeof ctx.conversationId === 'string'
    ? ctx.conversationId
    : '';
  args = args || {};
  var line = lineOf(args);
  if (!line) return { ok: false, error: MISSING_LINE };

  // Read the document on every call: the page writes the same file when the
  // user moves, and a cached copy here would show a stale board.
  var game = await loadGame(conversationId);

  if (name === 'wait') {
    if (game.turn !== USER) {
      return {
        ok: false,
        error: game.turn === ''
          ? '这一局已经结束了。'
          : '现在轮到你（黑方）落子，用户还没有可走的这一手：先用 play 走一手。'
      };
    }
    // The line is this call's, and the snapshot is what the page opens on. The
    // result is not this: the call stays open until the page answers it.
    var asked = withStep(game, line, null);
    // A snapshot plays no hand: whatever the previous hand turned over is not
    // this result's to animate.
    asked.flippedCells = [];
    await cuplivo.store('set', gameKey(conversationId), documentOf(asked));
    return viewOf(asked);
  }

  if (game.turn !== MODEL) {
    return {
      ok: false,
      error: game.turn === ''
        ? '这一局已经结束了。'
        : '现在轮到用户（白方）：用 wait 让用户在棋盘上落子。'
    };
  }
  var move = args.move;
  if (typeof move !== 'string' || !move) {
    return { ok: false, error: '「move」要用坐标写法，例如 d3（列 a–h、行 1–8）。' };
  }
  var index = parseSquare(move);
  if (index === null) {
    return {
      ok: false,
      error: '「' + move + '」不是一个格子：列用 a–h，行用 1–8，例如 d3。'
    };
  }
  if (game.board[index] !== '') {
    return { ok: false, error: nameOf(index) + ' 上已经有棋子了。' };
  }
  if (!flipsFor(game.board, index, game.turn)) {
    return {
      ok: false,
      error: nameOf(index) + ' 不是合法着法：必须夹住对方至少一子。合法点：' +
        legalMoves(game.board, game.turn).join('、')
    };
  }
  var played = play(game, index);
  if (!played) return { ok: false, error: nameOf(index) + ' 不是合法着法。' };
  var stepped = withStep(played, line, nameOf(index));
  await cuplivo.store('set', gameKey(conversationId), documentOf(stepped));
  return viewOf(stepped);
};
