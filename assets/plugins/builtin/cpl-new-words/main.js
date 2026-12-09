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

// One generation: the word's meaning and origin as JSON. A model that answers
// in prose, or not at all, must not cost the user the whole card — the caller
// shows `error` beside what it does know.
async function defineWithModel(word, sentence) {
  var prompt = [
    'Explain the English word "' + word + '" for a Chinese learner.',
    'Context sentence: ' + (sentence || ''),
    'Reply with one JSON object and nothing else:',
    '{"meaning": "中文释义 | English definition, one line",',
    ' "origin": "词源助记: one sentence on the origin or a memory hook"}'
  ].join('\n');
  var answer;
  try {
    answer = await cuplivo.llm(prompt, 'define');
  } catch (error) {
    // The host says why: no model configured, no model for the role, or the
    // provider's own error. It is more useful than silence.
    return { error: String(error && error.message ? error.message : error) };
  }
  if (typeof answer !== 'string' || !answer.trim()) {
    return { error: '模型没有返回内容' };
  }
  var parsed = parseDefinition(answer);
  if (!parsed) return { error: '模型的回答读不出释义' };
  return parsed;
}

// Accepts the JSON it asked for, and a fenced block around it: models add
// fences even when told not to. Anything else is a miss, not a crash.
function parseDefinition(answer) {
  var body = String(answer).trim();
  var fenced = /```(?:json)?\s*([\s\S]*?)```/i.exec(body);
  if (fenced) body = fenced[1].trim();
  var start = body.indexOf('{');
  var end = body.lastIndexOf('}');
  if (start === -1 || end <= start) return null;
  var parsed;
  try {
    parsed = JSON.parse(body.slice(start, end + 1));
  } catch (error) {
    return null;
  }
  if (!parsed || typeof parsed !== 'object') return null;
  var meaning = typeof parsed.meaning === 'string' ? parsed.meaning.trim() : '';
  var origin = typeof parsed.origin === 'string' ? parsed.origin.trim() : '';
  if (!meaning && !origin) return null;
  return { meaning: meaning, origin: origin };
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
  if (hint && hint.error) {
    // The word is saved either way; only the explanation is missing, and the
    // reason is the one thing that tells the user what to fix.
    add('Text(text="' + quote('释义未生成：' + hint.error) +
      '", variant="caption", tone="warning")');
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
