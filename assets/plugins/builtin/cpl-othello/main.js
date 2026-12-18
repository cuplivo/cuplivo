// The model-facing tool handler for cpl-othello. The page itself is
// ui/index.html.
//
// The board is the game. `game.json` holds the 64 cells and whose turn it is;
// the score is never stored — it is counted from the cells on every call, and
// the page counts the cells it draws again. So no number in this file can
// disagree with the board on screen.
//
// The line is the model's, not this file's: every call must carry `line`, it is
// appended to `steps` beside the move it belongs to, and the page reads the
// entry its own result names. A line invented here would be dialogue the model
// never said.

var SIZE = 8;
var FILES = 'abcdefgh';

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

function isBoard(board) {
  if (!Array.isArray(board) || board.length !== SIZE * SIZE) return false;
  for (var i = 0; i < board.length; i++) {
    var cell = board[i];
    if (cell !== '' && cell !== 'black' && cell !== 'white') return false;
  }
  return true;
}

// One entry per successful call, in order: the line it carried and the move it
// played (null when it only looked). The index is the call's address into this
// log, which is what a page opened from an older card reads.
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

// The stored document, or a fresh opening.
//
// A 0.1.x file stored a painted score and no cells, so it is replaced — a game
// with no board cannot be played. A 0.2.x file has a board but one shared
// `line` instead of a `steps` log; its board is kept and the log starts empty,
// because moving a field is not a reason to throw away a game in progress.
function normalize(stored) {
  if (!isBoard(stored.board)) return null;
  if (stored.turn !== 'black' && stored.turn !== 'white' && stored.turn !== '') {
    return null;
  }
  return {
    version: 3,
    board: stored.board,
    turn: stored.turn,
    last: stored.last && typeof stored.last === 'object' ? stored.last : null,
    skipped: stored.skipped === true,
    steps: isSteps(stored.steps) ? stored.steps : [],
    // A11d: whose move the game is waiting for. True means the model has just
    // played and only the user may move now.
    pendingUser: stored.pendingUser === true
  };
}

async function loadGame() {
  var stored = await cuplivo.store('get', 'game.json');
  if (stored && typeof stored === 'object') {
    var normalized = normalize(stored);
    if (normalized) return normalized;
  }
  var fresh = {
    version: 3,
    board: opening(),
    turn: 'black',
    last: null,
    skipped: false,
    steps: [],
    pendingUser: false
  };
  await cuplivo.store('set', 'game.json', fresh);
  return fresh;
}

// The same game with one more step. The steps array is copied rather than
// appended to, so the document the handler is caching and the one a caller
// holds never change under each other.
function withStep(game, line, move) {
  var steps = game.steps.slice();
  steps.push({ line: line, move: move });
  return {
    version: 3,
    board: game.board,
    turn: game.turn,
    last: game.last,
    skipped: game.skipped,
    steps: steps,
    pendingUser: game.pendingUser === true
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
    version: 3,
    board: board,
    turn: turn,
    last: { move: nameOf(index), color: mover, flipped: flips.length },
    skipped: skipped,
    steps: game.steps,
    pendingUser: game.pendingUser === true
  };
}

// What the model and the page see: the cells themselves, the score counted
// from them, and the moves that are actually available. The line is not here —
// `step` names the entry in the store's log that a page reads its own line from,
// so the result cannot put words in the model's mouth and an older card keeps
// the line that call actually used.
function viewOf(game) {
  var score = scoreOf(game.board);
  var over = game.turn === '';
  return {
    ok: true,
    board: game.board,
    black: score.black,
    white: score.white,
    turn: game.turn,
    over: over,
    legal: over ? [] : legalMoves(game.board, game.turn),
    last: game.last,
    skipped: !!game.skipped,
    step: game.steps.length - 1,
    pendingUser: game.pendingUser === true
  };
}

window.cuplivoTool = async function (name, args) {
  if (name !== 'board') {
    return { ok: false, error: 'unknown tool: ' + name };
  }
  args = args || {};
  var line = typeof args.line === 'string' ? args.line.replace(/^\s+|\s+$/g, '') : '';
  if (!line) {
    return {
      ok: false,
      error: '缺少「line」：这一步你要说的一句话（非空字符串）。'
    };
  }
  // Read the document on every call: the page writes the same file when the
  // user moves, and a cached copy here would keep refusing that move as
  // "waiting for the user" long after the user made it.
  var game = await loadGame();
  var move = args.move;
  if (move === undefined || move === null || move === '') {
    // Looking only: the board does not move, but the line is still this step's.
    var looked = withStep(game, line, null);
    await cuplivo.store('set', 'game.json', looked);
    return viewOf(looked);
  }
  if (typeof move !== 'string') {
    return { ok: false, error: '「move」要用坐标写法，例如 d3（列 a–h、行 1–8）。' };
  }
  var index = parseSquare(move);
  if (index === null) {
    return {
      ok: false,
      error: '「' + move + '」不是一个格子：列用 a–h，行用 1–8，例如 d3。'
    };
  }
  var score = scoreOf(game.board);
  if (game.turn === '') {
    return {
      ok: false,
      error: '这一局已经结束（黑 ' + score.black + ' : 白 ' + score.white +
        '），不再接受着法。'
    };
  }
  if (game.pendingUser) {
    // A11d, one move per turn: after the model plays, the next move is the
    // user's, taken on the page. A second move in the same generation would be
    // the model playing against itself.
    return {
      ok: false,
      error: 'waiting for the user\'s move: the page has to play this turn.'
    };
  }
  if (game.board[index] !== '') {
    return { ok: false, error: nameOf(index) + ' 上已经有棋子了。' };
  }
  if (!flipsFor(game.board, index, game.turn)) {
    return {
      ok: false,
      error: nameOf(index) + ' 不是合法着法：必须夹住对方至少一子（现在轮到' +
        (game.turn === 'black' ? '黑方' : '白方') + '）。'
    };
  }
  var played = play(game, index);
  if (!played) {
    return { ok: false, error: nameOf(index) + ' 不是合法着法。' };
  }
  var stepped = withStep(played, line, nameOf(index));
  // The model just moved: the game is now waiting for the user's move.
  stepped.pendingUser = true;
  await cuplivo.store('set', 'game.json', stepped);
  return viewOf(stepped);
};
