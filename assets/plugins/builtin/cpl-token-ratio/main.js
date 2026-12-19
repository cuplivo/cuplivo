// cpl-token-ratio: today's tokens, the current price window, and how long until
// it flips. The numbers come from the ledger the host appends, which outlives
// the messages a user deletes.
//
// The sandbox has no `os`: the calendar and Beijing time arrive from
// `cuplivo.clock()`, so a billing hour never has to be computed here.

var PEAK_WINDOWS = [[9 * 60, 12 * 60], [14 * 60, 18 * 60]];

function fmtTokens(n) {
  // Round to the next unit before choosing one, so 999,999 does not read
  // "1000K" while 1,000,000 reads "1.0M".
  if (n >= 999500) return (n / 1000000).toFixed(1) + 'M';
  if (n >= 999.5) return Math.round(n / 1000) + 'K';
  return String(Math.floor(n));
}

function minutesOf(hour, minute) {
  return hour * 60 + minute;
}

// Weekdays 09:00-12:00 and 14:00-18:00 Beijing time are peak; weekends are not.
function peakAt(weekday, minutes) {
  if (weekday === 6 || weekday === 7) return false;
  for (var i = 0; i < PEAK_WINDOWS.length; i++) {
    if (minutes >= PEAK_WINDOWS[i][0] && minutes < PEAK_WINDOWS[i][1]) return true;
  }
  return false;
}

// How long until the next boundary, walking forward a minute at a time over at
// most eight days. Small enough to be cheap, and it needs no date arithmetic
// the sandbox cannot do.
function secondsToFlip(clock) {
  var weekday = clock.beijingWeekday || 1;
  var minutes = minutesOf(clock.beijingHour || 0, clock.beijingMinute || 0);
  var peak = peakAt(weekday, minutes);
  for (var step = 1; step <= 8 * 24 * 60; step++) {
    var m = minutes + step;
    var day = ((weekday - 1) + Math.floor(m / 1440)) % 7 + 1;
    if (peakAt(day, m % 1440) !== peak) return step * 60;
  }
  return null;
}

function fmtCountdown(seconds) {
  if (!seconds) return '—';
  var h = Math.floor(seconds / 3600);
  var m = Math.floor((seconds % 3600) / 60);
  if (h >= 24) return Math.floor(h / 24) + 'd ' + (h % 24) + 'h';
  if (h > 0) return h + 'h ' + m + 'm';
  return m + 'm';
}

// The host writes one summary per day (a few dozen bytes); the footer reads only
// that. Reading the day's detail records used to overflow the old kernel's
// 64 KiB reply buffer once a user had enough of them.
//
// A generated event carries this round's numbers too. They are kept in memory
// only: the durable record is the host's ledger, and the count in its summary
// is what tells the next render whether the event is already in it. No event
// means no write; a reload reads the ledger exactly as before.
var pending = { input: 0, output: 0, cacheRead: 0, total: 0 };
var lastLedgerCount = -1;

function zeroPending() {
  pending = { input: 0, output: 0, cacheRead: 0, total: 0 };
}

if (cuplivo && typeof cuplivo.on === 'function') {
  cuplivo.on('generated', function (event) {
    var usage = (event && event.usage) || {};
    pending.input += Number(usage.input) || 0;
    pending.output += Number(usage.output) || 0;
    pending.cacheRead += Number(usage.cacheRead) || 0;
    pending.total += Number(usage.total) || 0;
  }).catch(function () {
    // The host refuses events when the grant is missing; the ledger still
    // renders, so a refusal only means "no live update".
  });
}

async function todayTotals(clock) {
  var day = clock.localDate || '';
  var summary = await cuplivo.store('get', 'ledger/' + day + '.sum.json');
  if (summary && typeof summary === 'object') {
    var count = Number(summary.count) || 0;
    if (count > lastLedgerCount) {
      // The host already folded this round into the ledger; adding the event
      // here as well would count it twice.
      lastLedgerCount = count;
      zeroPending();
    }
    return {
      input: (Number(summary.input) || 0) + pending.input,
      output: (Number(summary.output) || 0) + pending.output,
      cacheRead: (Number(summary.cacheRead) || 0) + pending.cacheRead,
      total: (Number(summary.total) || 0) + pending.total
    };
  }
  return {
    input: pending.input,
    output: pending.output,
    cacheRead: pending.cacheRead,
    total: pending.total
  };
}

// The host says which language the app is showing (`clock().locale`); the
// footer is one line, so it carries only the two it needs.
var COPY = {
  zh: {
    today: '今日', tokens: 'tokens', peak: '峰价', valley: '谷价',
    switchIn: function (countdown) { return countdown + ' 后切换'; }
  },
  en: {
    today: 'Today', tokens: 'tokens', peak: 'Peak', valley: 'Off-peak',
    switchIn: function (countdown) { return 'switches in ' + countdown; }
  }
};

function copyFor(clock) {
  var locale = String((clock && clock.locale) || 'en').toLowerCase();
  return locale.indexOf('zh') === 0 ? COPY.zh : COPY.en;
}

async function render(slot) {
  var clock = await cuplivo.clock();
  var copy = copyFor(clock);
  var totals = await todayTotals(clock);

  var weekday = clock.beijingWeekday || 1;
  var minutes = minutesOf(clock.beijingHour || 0, clock.beijingMinute || 0);
  var peak = peakAt(weekday, minutes);

  // One line, nothing else (U-Footer): the sidebar is 232 px wide, and GenUI's
  // Row lays children out in equal columns, so several Text nodes stack instead
  // of sharing a line. A single Text wraps as prose and stays on one line.
  var line = copy.today + ' ' + fmtTokens(totals.total) + ' ' + copy.tokens + ' · ' +
    (peak ? copy.peak : copy.valley) + ' · ' +
    copy.switchIn(fmtCountdown(secondsToFlip(clock)));
  return 'root = Text(text="' + line + '", variant="caption", tone="' +
    (peak ? 'warning' : 'success') + '")';
}
