import 'package:Cuplivo/features/settings/pages/log_viewer_page.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('sync logs land in the sync tab, never the app bucket', () {
    expect(logViewerBucketFor('sync_logs.txt'), LogViewerBucket.sync);
    expect(
      logViewerBucketFor('sync_logs_2026-12-10.txt'),
      LogViewerBucket.sync,
    );
    expect(logViewerBucketFor('context_logs.txt'), LogViewerBucket.context);
    expect(logViewerBucketFor('logs.txt'), LogViewerBucket.request);
    expect(logViewerBucketFor('flutter_logs.txt'), LogViewerBucket.app);
    expect(logViewerBucketFor('something_else.txt'), LogViewerBucket.app);
    expect(
      logViewerBucketFor('SYNC_LOGS.TXT'),
      LogViewerBucket.sync,
      reason: 'the scan lowercases the name before classifying it',
    );
  });
}
