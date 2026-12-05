import 'package:Cuplivo/features/chat/utils/export_document.dart';
import 'package:Cuplivo/features/chat/utils/markdown_pdf_emitter.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../../support/pdf_content_stream.dart';

/// The PDF page sets prose at 10.5 where the chat surface sets it at 15.5, so
/// the code size the user chose for the screen follows that same ratio.
void main() {
  const bodyOnPage = 10.5;
  const bodyOnScreen = 15.5;

  PdfExportRequest request({double? codeFontSize}) => PdfExportRequest(
    title: 'Title',
    thinkingLabel: 'Thinking',
    accent: kPdfPageAccent,
    muted: kPdfPageMuted,
    userLabel: 'User',
    codeFontSize: codeFontSize,
    messages: <ExportMessage>[
      ExportMessage(
        time: '2026-01-02 03:04:05',
        roleName: 'Assistant',
        speaker: ExportSpeaker.assistant,
        blocks: <ExportBlock>[
          const ExportText(
            'Prose with `inline` code.\n\n'
            '```dart\n'
            'final x = 1;\n'
            '```\n',
          ),
        ],
      ),
    ],
  );

  test('code runs follow the chosen code font size', () async {
    final defaultSizes = pdfFontSizes(
      (await buildConversationPdf(request())).bytes,
    );
    final chosenSizes = pdfFontSizes(
      (await buildConversationPdf(request(codeFontSize: 20))).bytes,
    );

    expect(
      defaultSizes,
      contains(closeTo(13 * bodyOnPage / bodyOnScreen, 0.01)),
      reason: 'unset code size uses the screen default of 13 beside 15.5 prose',
    );
    expect(
      chosenSizes,
      contains(closeTo(20 * bodyOnPage / bodyOnScreen, 0.01)),
      reason: 'both code fences and inline code take the chosen size',
    );
    expect(
      defaultSizes,
      isNot(contains(closeTo(20 * bodyOnPage / bodyOnScreen, 0.01))),
      reason: 'the default document never sets the chosen code size',
    );
    // Prose keeps its own size regardless of the code preference.
    expect(chosenSizes, contains(closeTo(bodyOnPage, 0.01)));
    expect(defaultSizes, contains(closeTo(bodyOnPage, 0.01)));
  });
}
