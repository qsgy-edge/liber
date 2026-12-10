import 'dart:ffi';
import 'dart:io';
import 'dart:math' as math;

abstract interface class WindowsResourceCollector {
  WindowsResourceSnapshot collect({bool includeProcesses = false});
}

final class WindowsBuildProcess {
  const WindowsBuildProcess(this.name, this.pid, this.parentPid);

  final String name;
  final int pid;
  final int parentPid;

  Map<String, Object> toJson() =>
      {'name': name, 'pid': pid, 'parentPid': parentPid};
}

final class WindowsResourceSnapshot {
  const WindowsResourceSnapshot({
    required this.capturedAtUtc,
    this.physicalAvailableBytes,
    this.physicalTotalBytes,
    this.commitTotalBytes,
    this.commitLimitBytes,
    this.commitAvailableBytes,
    this.processCount,
    this.threadCount,
    this.handleCount,
    this.pageSizeBytes,
    this.processes,
    this.error,
  });

  factory WindowsResourceSnapshot.fromPages({
    required DateTime capturedAtUtc,
    required int pageSizeBytes,
    required int physicalAvailablePages,
    required int physicalTotalPages,
    required int commitTotalPages,
    required int commitLimitPages,
    required int processCount,
    required int threadCount,
    required int handleCount,
    List<WindowsBuildProcess>? processes,
    String? error,
  }) =>
      WindowsResourceSnapshot(
        capturedAtUtc: capturedAtUtc,
        physicalAvailableBytes: physicalAvailablePages * pageSizeBytes,
        physicalTotalBytes: physicalTotalPages * pageSizeBytes,
        commitTotalBytes: commitTotalPages * pageSizeBytes,
        commitLimitBytes: commitLimitPages * pageSizeBytes,
        commitAvailableBytes:
            math.max(0, commitLimitPages - commitTotalPages) * pageSizeBytes,
        processCount: processCount,
        threadCount: threadCount,
        handleCount: handleCount,
        pageSizeBytes: pageSizeBytes,
        processes: processes,
        error: error,
      );

  final DateTime capturedAtUtc;
  final int? physicalAvailableBytes;
  final int? physicalTotalBytes;
  final int? commitTotalBytes;
  final int? commitLimitBytes;
  final int? commitAvailableBytes;
  final int? processCount;
  final int? threadCount;
  final int? handleCount;
  final int? pageSizeBytes;
  final List<WindowsBuildProcess>? processes;
  final String? error;

  Map<String, Object?> toJson() => {
        'capturedAtUtc': capturedAtUtc.toUtc().toIso8601String(),
        'physicalAvailableBytes': physicalAvailableBytes,
        'physicalTotalBytes': physicalTotalBytes,
        'commitTotalBytes': commitTotalBytes,
        'commitLimitBytes': commitLimitBytes,
        'commitAvailableBytes': commitAvailableBytes,
        'processCount': processCount,
        'threadCount': threadCount,
        'handleCount': handleCount,
        'pageSizeBytes': pageSizeBytes,
        'processes': processes?.map((process) => process.toJson()).toList(),
        'error': error,
      };

  String toSummaryString() {
    final failure = error?.replaceAll(RegExp(r'[\r\n]+'), ' ');
    return '${capturedAtUtc.toUtc().toIso8601String()} '
        'physicalAvailableBytes=${physicalAvailableBytes ?? 'unavailable'} '
        'commitAvailableBytes=${commitAvailableBytes ?? 'unavailable'} '
        'processCount=${processCount ?? 'unavailable'}'
        '${failure == null ? '' : ' (snapshot unavailable or partial: $failure)'}';
  }
}

/// The field layout of Win32 PERFORMANCE_INFORMATION (psapi.h).
final class PerformanceInformation extends Struct {
  @Uint32()
  external int cb;

  @IntPtr()
  external int commitTotal;
  @IntPtr()
  external int commitLimit;
  @IntPtr()
  external int commitPeak;
  @IntPtr()
  external int physicalTotal;
  @IntPtr()
  external int physicalAvailable;
  @IntPtr()
  external int systemCache;
  @IntPtr()
  external int kernelTotal;
  @IntPtr()
  external int kernelPaged;
  @IntPtr()
  external int kernelNonpaged;
  @IntPtr()
  external int pageSize;

  @Uint32()
  external int handleCount;
  @Uint32()
  external int processCount;
  @Uint32()
  external int threadCount;
}

final class _ProcessEntry32W extends Struct {
  @Uint32()
  external int size;
  @Uint32()
  external int usage;
  @Uint32()
  external int processId;
  @UintPtr()
  external int defaultHeapId;
  @Uint32()
  external int moduleId;
  @Uint32()
  external int threads;
  @Uint32()
  external int parentProcessId;
  @Int32()
  external int priorityClassBase;
  @Uint32()
  external int flags;
  @Array(260)
  external Array<Uint16> executable;

  String get name => String.fromCharCodes([
        for (var i = 0; i < 260 && executable[i] != 0; i++) executable[i],
      ]);
}

typedef _Counters = ({
  int physicalAvailable,
  int physicalTotal,
  int commitTotal,
  int commitLimit,
  int pageSize,
  int processes,
  int threads,
  int handles,
});

final class NativeWindowsResourceCollector implements WindowsResourceCollector {
  NativeWindowsResourceCollector({DynamicLibrary Function()? openLibrary})
      : _openLibrary =
            openLibrary ?? (() => DynamicLibrary.open('kernel32.dll'));

  final DynamicLibrary Function() _openLibrary;
  late final _WindowsResourceApi _api = _WindowsResourceApi(_openLibrary());

  @override
  WindowsResourceSnapshot collect({bool includeProcesses = false}) {
    final capturedAtUtc = DateTime.now().toUtc();
    if (!Platform.isWindows) {
      return WindowsResourceSnapshot(
          capturedAtUtc: capturedAtUtc,
          error: 'Win32 APIs require a Windows host');
    }
    _Counters? counters;
    List<WindowsBuildProcess>? processes;
    final errors = <String>[];
    try {
      counters = _api.readCounters();
    } catch (error) {
      errors.add('Windows counters: $error');
    }
    if (includeProcesses) {
      try {
        processes = _api.readProcesses();
      } catch (error) {
        errors.add('Windows process list: $error');
      }
    }
    final error = errors.isEmpty ? null : errors.join('; ');
    if (counters == null) {
      return WindowsResourceSnapshot(
          capturedAtUtc: capturedAtUtc, processes: processes, error: error);
    }
    return WindowsResourceSnapshot.fromPages(
      capturedAtUtc: capturedAtUtc,
      pageSizeBytes: counters.pageSize,
      physicalAvailablePages: counters.physicalAvailable,
      physicalTotalPages: counters.physicalTotal,
      commitTotalPages: counters.commitTotal,
      commitLimitPages: counters.commitLimit,
      processCount: counters.processes,
      threadCount: counters.threads,
      handleCount: counters.handles,
      processes: processes,
      error: error,
    );
  }
}

final class _WindowsResourceApi {
  _WindowsResourceApi(this._library);

  final DynamicLibrary _library;
  // The last-error value is thread-local. Keep the short enumeration calls
  // and its read on leaf stubs, without a VM transition between them.
  late final _lastError =
      _library.lookupFunction<Uint32 Function(), int Function()>('GetLastError',
          isLeaf: true);
  late final _getHeap = _library.lookupFunction<Pointer<Void> Function(),
      Pointer<Void> Function()>('GetProcessHeap');
  late final _alloc = _library.lookupFunction<
      Pointer<Void> Function(Pointer<Void>, Uint32, UintPtr),
      Pointer<Void> Function(Pointer<Void>, int, int)>('HeapAlloc');
  late final _free = _library.lookupFunction<
      Int32 Function(Pointer<Void>, Uint32, Pointer<Void>),
      int Function(Pointer<Void>, int, Pointer<Void>)>('HeapFree');
  late final _performanceInfo = _library.lookupFunction<
      Int32 Function(Pointer<PerformanceInformation>, Uint32),
      int Function(
          Pointer<PerformanceInformation>, int)>('K32GetPerformanceInfo');
  late final _snapshot = _library.lookupFunction<
      IntPtr Function(Uint32, Uint32),
      int Function(int, int)>('CreateToolhelp32Snapshot');
  late final _firstProcess = _library.lookupFunction<
      Int32 Function(IntPtr, Pointer<_ProcessEntry32W>),
      int Function(
          int, Pointer<_ProcessEntry32W>)>('Process32FirstW', isLeaf: true);
  late final _nextProcess = _library.lookupFunction<
      Int32 Function(IntPtr, Pointer<_ProcessEntry32W>),
      int Function(
          int, Pointer<_ProcessEntry32W>)>('Process32NextW', isLeaf: true);
  late final _closeHandle = _library
      .lookupFunction<Int32 Function(IntPtr), int Function(int)>('CloseHandle');

  static const _heapZeroMemory = 0x00000008;
  static const _snapProcess = 0x00000002;
  static const _invalidHandle = -1;
  static const _noMoreFiles = 18;
  static const _compilerProcesses = {
    'cl.exe',
    'link.exe',
    'lib.exe',
    'rc.exe',
    'cvtres.exe',
    'mspdbsrv.exe',
    'vctip.exe',
    'cargo.exe',
    'rustc.exe',
    'rustup.exe',
    'msbuild.exe',
    'cmake.exe',
    'dart.exe',
    'flutter.exe',
  };
  static final _buildScript = RegExp(r'^build[-_]script[-_]build.*\.exe$');

  T _withHeap<T>(int bytes, T Function(Pointer<Void>) use) {
    final lastError = _lastError;
    final allocate = _alloc;
    final free = _free;
    final heap = _getHeap();
    if (heap == nullptr) {
      throw StateError('GetProcessHeap failed (Win32 ${lastError()})');
    }
    final memory = allocate(heap, _heapZeroMemory, bytes);
    if (memory == nullptr) {
      // HeapAlloc does not set last error on failure.
      throw StateError('HeapAlloc failed');
    }
    try {
      return use(memory);
    } finally {
      if (free(heap, 0, memory) == 0) {
        throw StateError('HeapFree failed (Win32 ${lastError()})');
      }
    }
  }

  _Counters readCounters() {
    final size = sizeOf<PerformanceInformation>();
    return _withHeap(size, (memory) {
      final info = memory.cast<PerformanceInformation>();
      final lastError = _lastError;
      info.ref.cb = size;
      if (_performanceInfo(info, size) == 0) {
        throw StateError('K32GetPerformanceInfo failed (Win32 ${lastError()})');
      }
      final value = info.ref;
      return (
        physicalAvailable: value.physicalAvailable,
        physicalTotal: value.physicalTotal,
        commitTotal: value.commitTotal,
        commitLimit: value.commitLimit,
        pageSize: value.pageSize,
        processes: value.processCount,
        threads: value.threadCount,
        handles: value.handleCount,
      );
    });
  }

  List<WindowsBuildProcess> readProcesses() {
    final size = sizeOf<_ProcessEntry32W>();
    final lastError = _lastError;
    final close = _closeHandle;
    final first = _firstProcess;
    final next = _nextProcess;
    // Resolve the Dart FFI call stub before the first status-sensitive call.
    lastError();
    return _withHeap(size, (memory) {
      final entry = memory.cast<_ProcessEntry32W>();
      entry.ref.size = size;
      final handle = _snapshot(_snapProcess, 0);
      if (handle == _invalidHandle) {
        throw StateError(
            'CreateToolhelp32Snapshot failed (Win32 ${lastError()})');
      }
      try {
        if (first(handle, entry) == 0) {
          throw StateError('Process32FirstW failed (Win32 ${lastError()})');
        }
        final processes = <WindowsBuildProcess>[];
        do {
          final value = entry.ref;
          final name = value.name;
          final normalized = name.toLowerCase();
          if (_compilerProcesses.contains(normalized) ||
              _buildScript.hasMatch(normalized)) {
            processes.add(WindowsBuildProcess(
                name, value.processId, value.parentProcessId));
          }
        } while (next(handle, entry) != 0);
        var status = lastError();
        if (status == 0) {
          // Dart can observe a cleared thread-local status at the FFI edge.
          // Confirm exhaustion on the same immutable snapshot without opening
          // a new handle, rather than treating an unknown status as success.
          if (next(handle, entry) != 0) {
            throw StateError('Process32NextW returned an inconsistent status');
          }
          status = lastError();
        }
        if (status != _noMoreFiles) {
          throw StateError('Process32NextW failed (Win32 $status)');
        }
        return processes;
      } finally {
        if (close(handle) == 0) {
          throw StateError('CloseHandle failed (Win32 ${lastError()})');
        }
      }
    });
  }
}
