import 'dart:async';
import 'dart:io';

import 'package:Cuplivo/core/models/chat_message.dart';
import 'package:Cuplivo/core/models/conversation.dart';
import 'package:Cuplivo/core/providers/settings_provider.dart';
import 'package:Cuplivo/core/services/chat/chat_service.dart';
import 'package:Cuplivo/features/chat/utils/pdf_export_fonts.dart';
import 'package:Cuplivo/features/chat/utils/pdf_export_options.dart';
import 'package:Cuplivo/features/chat/widgets/pdf_export_dialog.dart';
import 'package:Cuplivo/features/intelligent_ui/host/ui_export_capture.dart';
import 'package:Cuplivo/l10n/app_localizations.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:provider/provider.dart';
import 'package:syncfusion_flutter_pdf/pdf.dart' as syncfusion;

import '../../../support/business_test_harness.dart';

/// The formula pipeline from a message to the exported PDF.
///
/// The rasterizer's own tests pin the screenshot; this drives the real
/// [exportChatMessagesPdf] they feed, so the request cannot silently go back to
/// carrying no rasters and printing the TeX instead.
void main() {
  testWidgets('a decorated formula reaches the exported PDF as a raster', (
    tester,
  ) async {
    const formula = r'''\fcolorbox{#304060}{#182438}{\begin{tabular}{ll}
\rowcolor{#285448}\multicolumn{2}{c}{\textcolor{white}{Header}}\\
\cellcolor{#ef9999}Cell & \text{Body}\\
\end{tabular}}''';
    final message = ChatMessage(
      id: 'formula-message',
      role: 'assistant',
      conversationId: 'formula-conversation',
      timestamp: DateTime(2026, 1, 2, 3, 4, 5),
      content: 'Before\n\n\$\$$formula\$\$\n\nAfter',
    );
    final capture = UiExportCapture(
      messages: <ChatMessage>[message],
      projections: const {},
    );
    final previousPaths = PathProviderPlatform.instance;
    final temp = Directory.systemTemp.createTempSync('cuplivo-pdf-export-');
    Directory('${temp.path}/tmp').createSync(recursive: true);
    addTearDown(() {
      PathProviderPlatform.instance = previousPaths;
      if (temp.existsSync()) temp.deleteSync(recursive: true);
    });
    PathProviderPlatform.instance = _TempPaths('${temp.path}/tmp');
    final settings = SettingsProvider(createBusinessTestPreferences());
    await settings.loaded;
    addTearDown(settings.dispose);
    final done = Completer<ExportedPdf?>();

    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<SettingsProvider>.value(value: settings),
          ChangeNotifierProvider<ChatService>(create: (_) => ChatService()),
        ],
        child: MaterialApp(
          locale: const Locale('en'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () {
                  exportChatMessagesPdf(
                    context,
                    conversation: Conversation(
                      id: 'formula-conversation',
                      title: 'Formula',
                    ),
                    messages: <ChatMessage>[message],
                    uiCaptures: capture,
                    options: PdfExportOptions(),
                    resolver: _NoFonts(),
                  ).then(done.complete, onError: done.completeError);
                },
                child: const Text('export'),
              ),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('export'));
    await tester.pump();
    for (var attempt = 0; attempt < 600 && !done.isCompleted; attempt++) {
      // The capture waits on frames, and `toImage`, the isolate hop and the
      // temporary-file write wait on real asynchronous work. Let both advance
      // until the export's future settles.
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(done.isCompleted, isTrue, reason: 'PDF export did not settle');
    final exported = await done.future;
    expect(exported, isNotNull);
    expect(exported!.result.degradedMath, isEmpty);
    final bytes = exported.result.bytes;
    expect(_imagesIn(bytes), greaterThan(0));
    // The formula's transparent capture stays an image mask; the writer's
    // alpha handling is part of the path that makes it sit on the page tint.
    expect(String.fromCharCodes(bytes), contains('/SMask'));
    final document = syncfusion.PdfDocument(inputBytes: bytes);
    addTearDown(document.dispose);
    final text = syncfusion.PdfTextExtractor(
      document,
    ).extractText().replaceAll(RegExp(r'\s+'), ' ');
    expect(text, contains('Before'));
    expect(text, contains('After'));
    expect(text, isNot(contains('rowcolor')));
    expect(text, isNot(contains('Header')));
  });
}

int _imagesIn(List<int> bytes) =>
    RegExp(r'/Subtype\s*/Image').allMatches(String.fromCharCodes(bytes)).length;

/// The resolver only needs to answer with the built-in face here: the test is
/// about the formula picture, not about enumerating this machine's fonts.
class _NoFonts extends PdfFontResolver {
  @override
  Future<PdfExportFonts> resolve({
    PdfFontChoice body = const PdfFontAuto(),
    PdfFontChoice mono = const PdfFontAuto(),
    PdfFontChoice emoji = const PdfFontAuto(),
    String? appFontPath,
    String? codeFontPath,
    bool allowDownload = true,
  }) async => const PdfExportFonts(
    body: null,
    mono: null,
    emoji: null,
    status: <PdfFontRole, PdfFontStatus>{},
  );
}

/// The export writes its working copy through `path_provider`; keep that write
/// in this test's own directory instead of the machine's temporary folder.
class _TempPaths extends PathProviderPlatform {
  _TempPaths(this.path);

  final String path;

  @override
  Future<String?> getTemporaryPath() async => path;
}
