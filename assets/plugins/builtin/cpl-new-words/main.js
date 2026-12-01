// cpl-new-words: keep the word the user selected and bring it back on a
// 1/3/7/21-day schedule.
//
// The entry point is `selection.actions`: the host passes the selected text as
// `inputs.text`. The same `render` draws both the panel and that confirmation,
// and `slot` is what tells them apart.
//
// No `os` in the sandbox: time comes from `cuplivo.clock()`, storage from
// `cuplivo.store`.

var STORE = 'words.json';
// Indexed by how many times the word has been reviewed: 0 (just saved) is due
// now, then 1, 3, 7, 21 days.
var GAPS = [0, 1, 3, 7, 21];

function nextGap(reviews) {
  return GAPS[reviews + 1];
}

async function loadAll() {
  var raw = await cuplivo.store('get', STORE);
  if (!Array.isArray(raw)) return [];
  return raw.filter(function (record) {
    return record && typeof record.text === 'string';
  });
}

// Selecting the same word again is "remember this", not a counter: it is one
// entry, updated.
function findWord(records, text) {
  for (var i = 0; i < records.length; i++) {
    if (records[i].text === text) return i;
  }
  return -1;
}

function daysBetween(fromIso, toIso) {
  if (typeof fromIso !== 'string' || typeof toIso !== 'string') return null;
  var a = /^(\d+)-(\d+)-(\d+)$/.exec(fromIso);
  var b = /^(\d+)-(\d+)-(\d+)$/.exec(toIso);
  if (!a || !b) return null;
  // Date only: selecting the same word twice in one day is not a new day.
  return (b[1] - a[1]) * 365 + (b[2] - a[2]) * 30 + (b[3] - a[3]);
}

function dueList(records, today) {
  var due = [];
  var later = [];
  records.forEach(function (record) {
    var reviews = Number(record.reviews) || 0;
    var gap = nextGap(reviews);
    if (gap === undefined) {
      later.push({ record: record, label: '已掌握' });
      return;
    }
    var elapsed = daysBetween(record.lastAt || record.at, today);
    if (elapsed === null || elapsed >= gap) {
      due.push(record);
    } else {
      later.push({ record: record, label: (gap - elapsed) + ' 天后' });
    }
  });
  return { due: due, later: later };
}

// The first word-looking run in the selection: split on word boundaries for
// Latin scripts, take the whole run (up to 12 characters) otherwise.
function pickWord(text) {
  var trimmed = (text || '').trim();
  if (!trimmed) return null;
  var latin = /^[A-Za-z][A-Za-z'\-]*/.exec(trimmed);
  if (latin) return latin[0];
  return trimmed.length > 12 ? trimmed.slice(0, 12) : trimmed;
}

// The sentence the word came from, truncated: its job is to remind the user of
// the context, not to reproduce the page.
function sentenceAround(text, word) {
  text = text || '';
  var at = text.indexOf(word);
  if (at === -1) return text;
  var before = text.slice(0, at);
  var after = text.slice(at + word.length);
  var left = /([^.!?。！？]*)$/.exec(before);
  var right = /^([^.!?。！？]*)/.exec(after);
  var sentence = ((left ? left[1] : before) + word + (right ? right[1] : after)).trim();
  return sentence.length > 160 ? sentence.slice(0, 160) : sentence;
}

// Returns the stored word and its review count.
async function remember(text, today, epochMs) {
  var word = pickWord(text);
  if (word === null) return null;
  var records = await loadAll();
  var index = findWord(records, word);
  if (index !== -1) {
    // Selecting it again is a review: advance the interval and keep the
    // sentence from this sighting.
    var reviews = (Number(records[index].reviews) || 0) + 1;
    records[index].reviews = reviews;
    records[index].lastAt = today;
    records[index].sentence = sentenceAround(text, word);
    // The merge clock: when two devices reviewed the same word, the larger
    // number wins.
    records[index].updatedAt = epochMs;
    await cuplivo.store('set', STORE, records);
    return { word: word, reviews: reviews };
  }
  records.push({
    text: word,
    sentence: sentenceAround(text, word),
    at: today,
    lastAt: today,
    reviews: 0,
    updatedAt: epochMs
  });
  await cuplivo.store('set', STORE, records);
  return { word: word, reviews: 0 };
}

// One generation: the word as "meaning" and "origin", two lines. Without a model
// bound to the role this returns null and the card shows only what it knows.
async function defineWithModel(word, sentence) {
  var prompt = [
    'Explain the English word "' + word + '" for a Chinese learner.',
    'Context sentence: ' + (sentence || ''),
    'Reply with exactly three lines and nothing else:',
    '1) the word',
    '2) 中文释义 | English definition (one short line each)',
    '3) 词源助记: one sentence on the origin or a memory hook'
  ].join('\n');
  var answer;
  try {
    answer = await cuplivo.llm(prompt, 'define');
  } catch (error) {
    return null;
  }
  if (typeof answer !== 'string') return null;
  var lines = answer.split(/[\r\n]+/).map(function (line) {
    return line.replace(/^\s*\d+\)\s*/, '').trim();
  }).filter(function (line) { return line !== ''; });
  if (lines.length < 2) return null;
  return { meaning: lines[1], origin: lines[2] };
}

function quote(text) {
  return String(text).replace(/\\/g, '\\\\').replace(/"/g, '\\"');
}

function confirmSurface(word, reviews, hint) {
  var gap = nextGap(reviews || 0);
  var when = gap === 0 ? '现在就可以复习' : (gap ? gap + ' 天后再见' : '已掌握');
  var lines = [];
  var names = [];
  function add(source) {
    var name = 'n' + names.length;
    names.push(name);
    lines.push(name + ' = ' + source);
    return name;
  }
  add('Text(text="' + quote(word) + '", variant="title")');
  if (hint && hint.meaning) add('Text(text="' + quote(hint.meaning) + '", variant="body")');
  if (hint && hint.origin) {
    add('Text(text="' + quote(hint.origin) + '", variant="caption", tone="neutral")');
  }
  add('Text(text="已记下 · ' + when + '", variant="caption", tone="success")');
  lines.push('root = Column(gap="small", children=[' + names.join(',') + '])');
  return lines.join('\n');
}

function panelSurface(records, today) {
  if (!records.length) {
    return 'root = Text(text="还没有生词。选中一个词，点工具条上的「生词本」。", ' +
      'variant="caption", tone="neutral")';
  }
  var lists = dueList(records, today);
  var due = lists.due;
  var later = lists.later;
  var lines = [];
  var names = [];
  function add(source) {
    var name = 'n' + names.length;
    names.push(name);
    lines.push(name + ' = ' + source);
    return name;
  }
  add('Text(text="今天要复习 · ' + due.length + '", variant="caption", tone="' +
    (due.length > 0 ? 'warning' : 'neutral') + '")');
  if (!due.length) add('Text(text="都复习过了。", variant="caption", tone="success")');
  due.forEach(function (record) {
    var word = add('Text(text="' + quote(record.text) + '", variant="body")');
    var sentence = add('Text(text="' + quote(record.sentence || '') +
      '", variant="caption", tone="neutral")');
    add('Column(gap="none", children=[' + word + ',' + sentence + '])');
  });
  if (later.length) {
    add('Text(text="之后 · ' + later.length + '", variant="caption", tone="neutral")');
    later.forEach(function (entry) {
      var word = add('Text(text="' + quote(entry.record.text) + '", variant="body")');
      var label = add('Text(text="' + quote(entry.label) +
        '", variant="caption", tone="neutral")');
      add('Row(gap="small", children=[' + word + ',' + label + '])');
    });
  }
  lines.push('root = Column(gap="small", children=[' + names.join(',') + '])');
  return lines.join('\n');
}

async function render(slot, inputs) {
  var clock = await cuplivo.clock();
  var today = clock.localDate || '';
  inputs = inputs || {};

  if (slot === 'selection.actions') {
    var stored = await remember(inputs.text, today, clock.epochMs);
    if (stored === null) {
      return 'root = Text(text="没有可保存的文字", variant="caption", tone="warning")';
    }
    var hint = await defineWithModel(stored.word, inputs.text || '');
    return confirmSurface(stored.word, stored.reviews, hint);
  }

  return panelSurface(await loadAll(), today);
}
