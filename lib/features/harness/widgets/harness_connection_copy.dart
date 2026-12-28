import '../../../core/services/harness/harness_connection_probe.dart';
import '../../../l10n/app_localizations.dart';

/// The sentence for a failed DeepSeek Harness check.
///
/// One mapping for every surface that shows a failure: the settings instrument,
/// the list rows and the page title line must not grow three subtly different
/// phrasings of the same network fact.
String harnessConnectionFailureMessage(
  AppLocalizations l10n,
  HarnessConnectionFailure? failure,
) {
  switch (failure) {
    case HarnessConnectionFailure.invalidUrl:
      return l10n.assistantHarnessInvalidUrl;
    case HarnessConnectionFailure.missingToken:
      return l10n.assistantHarnessMissingToken;
    case HarnessConnectionFailure.rejected:
      return l10n.assistantHarnessRejected;
    case HarnessConnectionFailure.unreachable:
      return l10n.assistantHarnessUnreachable;
    case HarnessConnectionFailure.apiUnavailable:
      return l10n.assistantHarnessApiUnavailable;
    case HarnessConnectionFailure.invalidTailcatAddress:
      return l10n.assistantHarnessTailcatInvalidAddress;
    case HarnessConnectionFailure.tailcatUnavailable:
      return l10n.assistantHarnessTailcatUnavailable;
    case HarnessConnectionFailure.tailcatUnsupported:
      return l10n.assistantHarnessTailcatUnsupported;
    case null:
      return l10n.assistantHarnessConnectionFailed;
  }
}

/// The label for the path a proved connection takes, or `null` when the
/// transport could not report one.
String? harnessPathLabel(
  AppLocalizations l10n,
  bool? relayed,
  String? relayRegion,
) {
  if (relayed == null) return null;
  if (!relayed) return l10n.assistantHarnessPathDirect;
  return relayRegion == null
      ? l10n.assistantHarnessPathRelayed
      : '${l10n.assistantHarnessPathRelayed} · $relayRegion';
}
