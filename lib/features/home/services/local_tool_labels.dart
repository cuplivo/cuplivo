import 'package:flutter/widgets.dart';

import 'package:Cuplivo/icons/lucide_adapter.dart';
import 'package:Cuplivo/l10n/app_localizations.dart';

import 'local_tools_service.dart';

/// Ids of the local tools offered on this platform, in the order the assistant
/// "Local tools" tab lists them.
///
/// `await_job`, `send_message` and `interrupt` are not listed: they belong to
/// 子代理, registered and switched together with `delegate`, and a second row
/// would let a user turn off the half a delegation needs to report back or be
/// steered.
List<String> availableLocalToolIds() => [
  for (final id in LocalToolNames.all)
    if (id != LocalToolNames.awaitJob &&
        id != LocalToolNames.sendMessage &&
        id != LocalToolNames.interrupt &&
        LocalToolsService.isAvailableOnThisPlatform(id))
      id,
];

IconData localToolIcon(String id) {
  switch (id) {
    case LocalToolNames.generateImage:
      return Lucide.Palette;
    case LocalToolNames.timeInfo:
      return Lucide.clock;
    case LocalToolNames.clipboard:
      return Lucide.Clipboard;
    case LocalToolNames.textToSpeech:
      return Lucide.Volume2;
    case LocalToolNames.askUser:
      return Lucide.MessageCircleQuestionMark;
    case LocalToolNames.calculate:
      return Lucide.Calculator;
    case LocalToolNames.screenTime:
      return Lucide.Smartphone;
    case LocalToolNames.calendarQuery:
      return Lucide.Calendar;
    case LocalToolNames.calendarCreate:
      return Lucide.CalendarPlus;
    case LocalToolNames.currentLocation:
      return Lucide.MapPin;
    case LocalToolNames.phoneControl:
      return Lucide.Smartphone;
    case LocalToolNames.browser:
      return Lucide.AppWindow;
    case LocalToolNames.weather:
      return Lucide.CloudSun;
    case LocalToolNames.healthSummary:
      return Lucide.HeartPulse;
    case LocalToolNames.remindersQuery:
      return Lucide.ListTodo;
    case LocalToolNames.remindersCreate:
      return Lucide.ListPlus;
    case LocalToolNames.remindersComplete:
      return Lucide.CheckCircle;
    case LocalToolNames.generateImage:
      return Lucide.Image;
    case LocalToolNames.delegate:
      return Lucide.Bot;
    case LocalToolNames.awaitJob:
      return Lucide.Hourglass;
    case LocalToolNames.sendMessage:
      return Lucide.MessageCircle;
    case LocalToolNames.interrupt:
      return Lucide.CircleStop;
    default:
      return Lucide.Wrench;
  }
}

String localToolTitle(AppLocalizations l10n, String id) {
  switch (id) {
    case LocalToolNames.generateImage:
      return l10n.creationLocalToolTitle;
    case LocalToolNames.timeInfo:
      return l10n.assistantEditLocalToolTimeInfoTitle;
    case LocalToolNames.clipboard:
      return l10n.assistantEditLocalToolClipboardTitle;
    case LocalToolNames.textToSpeech:
      return l10n.assistantEditLocalToolTextToSpeechTitle;
    case LocalToolNames.askUser:
      return l10n.assistantEditLocalToolAskUserTitle;
    case LocalToolNames.calculate:
      return l10n.assistantEditLocalToolCalculateTitle;
    case LocalToolNames.screenTime:
      return l10n.assistantEditLocalToolScreenTimeTitle;
    case LocalToolNames.calendarQuery:
      return l10n.assistantEditLocalToolCalendarQueryTitle;
    case LocalToolNames.calendarCreate:
      return l10n.assistantEditLocalToolCalendarCreateTitle;
    case LocalToolNames.currentLocation:
      return l10n.assistantEditLocalToolLocationTitle;
    case LocalToolNames.phoneControl:
      return l10n.phoneControlTitle;
    case LocalToolNames.browser:
      return l10n.browserToolTitle;
    case LocalToolNames.weather:
      return l10n.assistantEditLocalToolWeatherTitle;
    case LocalToolNames.healthSummary:
      return l10n.assistantEditLocalToolHealthTitle;
    case LocalToolNames.remindersQuery:
      return l10n.assistantEditLocalToolRemindersQueryTitle;
    case LocalToolNames.remindersCreate:
      return l10n.assistantEditLocalToolRemindersCreateTitle;
    case LocalToolNames.remindersComplete:
      return l10n.assistantEditLocalToolRemindersCompleteTitle;
    case LocalToolNames.generateImage:
      return l10n.assistantEditLocalToolImageTitle;
    case LocalToolNames.delegate:
      return l10n.assistantEditLocalToolDelegateTitle;
    case LocalToolNames.awaitJob:
      return l10n.assistantEditLocalToolAwaitJobTitle;
    default:
      return id;
  }
}
