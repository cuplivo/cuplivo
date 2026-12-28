import 'package:flutter_test/flutter_test.dart';
import 'package:Cuplivo/core/utils/token_format.dart';

void main() {
  test('formatTokenCount scales with at most one decimal', () {
    expect(formatTokenCount(512), '512');
    expect(formatTokenCount(4096), '4k');
    expect(formatTokenCount(1500), '1.5k');
    expect(formatTokenCount(128000), '128k');
    expect(formatTokenCount(200000), '200k');
    expect(formatTokenCount(1048576), '1M');
    expect(formatTokenCount(2000000), '2M');
  });

  test('cache hit rates reserve 0% and 100% for exact endpoints', () {
    expect(formatCacheHitRate(0), '0%');
    expect(formatCacheHitRate(1 / 10000), '<0.1%');
    expect(formatCacheHitRate(1 / 1000), '0.1%');
    expect(formatCacheHitRate(1 / 400), '0.3%');
    expect(formatCacheHitRate(45 / 1000), '4.5%');
    expect(formatCacheHitRate(1 / 2), '50%');
    expect(formatCacheHitRate(999 / 1000), '99.9%');
    expect(formatCacheHitRate(9999 / 10000), '>99.9%');
    expect(formatCacheHitRate(1), '100%');
  });

  test('cache hit rates round decimal midpoints up', () {
    expect(formatCacheHitRate(724 / 10000), '7.2%');
    expect(formatCacheHitRate(29 / 400), '7.3%');
    expect(formatCacheHitRate(1001 / 2000), '50.1%');
  });

  test('invalid cache hit rates are unavailable', () {
    expect(formatCacheHitRate(double.infinity), '—');
    expect(formatCacheHitRate(1001 / 1000), '—');
  });
}
