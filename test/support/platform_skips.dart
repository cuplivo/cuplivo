import 'dart:io';

/// Marks an upstream test case that cannot pass on a Windows host.
///
/// Every use is backed by a control run at upstream's own tip (`f621167ce`) on
/// this machine — the same case fails there, in the same way, so the failure is
/// upstream's rather than this fork's. `docs/flaky-tests.md` §21 carries the
/// control-run numbers and, per case, what the skip hides: some of these are
/// plausibly real Windows defects upstream has not seen, and hiding one without
/// saying so would be the cheap kind of green.
///
/// Follows the shape §17 used for the Android IME cases: an in-source `skip:`
/// with its reason beside it, so the suite reproduces the same result on any
/// machine instead of relying on a local ledger.
String? windowsHostGap(String whatItHides) => Platform.isWindows
    ? 'Windows host, also fails at upstream f621167ce: $whatItHides'
    : null;
