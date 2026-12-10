import 'dart:ffi';
import 'dart:io';

import 'package:build_tool/src/windows_resource_snapshot.dart';
import 'package:test/test.dart';

void main() {
  test('matches the Windows PERFORMANCE_INFORMATION layout', () {
    expect(sizeOf<PerformanceInformation>(), sizeOf<IntPtr>() == 8 ? 104 : 56);
  });

  test('reports byte counts and clamps only the commit headroom', () {
    final sample = WindowsResourceSnapshot.fromPages(
      capturedAtUtc: DateTime.utc(2026, 1, 2),
      pageSizeBytes: 4096,
      physicalAvailablePages: 2,
      physicalTotalPages: 20,
      commitTotalPages: 12,
      commitLimitPages: 10,
      processCount: 6,
      threadCount: 7,
      handleCount: 8,
    );
    expect(sample.toJson(), {
      'capturedAtUtc': '2026-01-02T00:00:00.000Z',
      'physicalAvailableBytes': 8192,
      'physicalTotalBytes': 81920,
      'commitTotalBytes': 49152,
      'commitLimitBytes': 40960,
      'commitAvailableBytes': 0,
      'processCount': 6,
      'threadCount': 7,
      'handleCount': 8,
      'pageSizeBytes': 4096,
      'processes': null,
      'error': null,
    });
    expect(sample.toSummaryString(), contains('physicalAvailableBytes=8192'));
    expect(sample.toSummaryString(), contains('commitAvailableBytes=0'));
    expect(sample.toSummaryString(), isNot(contains('\n')));
  });

  test('unavailable collection does not invent counters or process lists', () {
    final collector = NativeWindowsResourceCollector(openLibrary: () {
      throw StateError('Win32 fixture unavailable\nsecond line');
    });
    final sample = collector.collect(includeProcesses: true);
    expect(sample.error, isNotEmpty);
    if (Platform.isWindows) {
      expect(sample.error, contains('Win32 fixture unavailable'));
    }
    expect(sample.toJson()['commitAvailableBytes'], isNull);
    expect(sample.toJson()['physicalAvailableBytes'], isNull);
    expect(sample.toJson()['processCount'], isNull);
    expect(sample.toJson()['processes'], isNull);
    expect(sample.toSummaryString(), contains('unavailable'));
    expect(sample.toSummaryString(), isNot(contains('\n')));
  });

  test('collects real Windows counters and related processes', () {
    final collector = NativeWindowsResourceCollector();
    final periodic = collector.collect();
    expect(periodic.error, isNull);
    expect(periodic.processes, isNull);
    final sample = collector.collect(includeProcesses: true);
    expect(sample.error, isNull);
    expect(sample.physicalAvailableBytes,
        inInclusiveRange(0, sample.physicalTotalBytes!));
    expect(sample.commitLimitBytes, greaterThan(0));
    expect(sample.commitAvailableBytes, greaterThanOrEqualTo(0));
    expect(sample.processCount, greaterThan(0));
    expect(sample.processes, isNotEmpty);
    expect(
        sample.processes,
        everyElement(isA<WindowsBuildProcess>()
            .having((process) => process.name.toLowerCase(), 'name',
                endsWith('.exe'))
            .having((process) => process.pid, 'pid', greaterThan(0))
            .having((process) => process.parentPid, 'parentPid',
                greaterThanOrEqualTo(0))));
  }, skip: !Platform.isWindows);
}
