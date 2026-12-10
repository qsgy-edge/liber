import 'dart:collection';
import 'dart:typed_data';

import 'package:fjs/fjs.dart';
import 'package:pointycastle/digests/sha256.dart';

/// Lowercase 64-character hexadecimal SHA-256 of [bytes].
String sourceFontSha256Hex(Uint8List bytes) {
  final digest = SHA256Digest().process(bytes);
  final buffer = StringBuffer();
  for (final byte in digest) {
    buffer.write(byte.toRadixString(16).padLeft(2, '0'));
  }
  return buffer.toString();
}

/// Composite invalidation epoch for one source in [SourceFontCache].
///
/// Pairing the cache-wide [clear] epoch with the per-source [source] epoch
/// guarantees that an in-flight fetch started before either [SourceFontCache.clear]
/// or [SourceFontCache.deleteSource] — even for a source never cached before —
/// cannot publish stale handles afterwards.
typedef SourceFontGeneration = ({int clear, int source});

/// Reference-counted owner of one native [FontQuery].
///
/// A parsed font can be held by a source's in-memory cache and by one or more
/// running JavaScript executions at the same time. Releasing the underlying
/// FRB opaque handle only when the final owner drops it prevents both
/// use-after-dispose when cache eviction outlives an active execution and
/// native leaks at teardown.
final class SourceFontHandle {
  SourceFontHandle(this._font)
    : contentHash = _font.contentHash(),
      estimatedBytes = _font.estimatedBytes().toInt();

  final FontQuery _font;
  final String contentHash;
  final int estimatedBytes;
  int _refs = 1;
  bool _disposed = false;

  FontQuery get font {
    if (_disposed) {
      throw StateError('QueryTTF handle has been disposed');
    }
    return _font;
  }

  bool get isDisposed => _disposed;

  SourceFontHandle retain() {
    if (_disposed) {
      throw StateError('Cannot retain a disposed QueryTTF handle');
    }
    _refs++;
    return this;
  }

  void release() {
    if (_disposed) return;
    _refs--;
    if (_refs <= 0) {
      _disposed = true;
      _font.dispose();
    }
  }
}

/// Per-source, strictly in-memory LRU cache for parsed `QueryTTF` handles.
///
/// Font handles never persist to `data.db`. Each source owns its own URL-alias
/// and content-hash buckets (ADR 0011 §3), bounded by both per-source and
/// space-wide entry and resident-byte limits.
class SourceFontCache {
  SourceFontCache({
    this.maxFontsPerSource = 4,
    this.maxBytesPerSource = 16 * 1024 * 1024,
    this.maxUrlAliasesPerSource = 32,
    this.maxTotalFonts = 16,
    this.maxTotalBytes = 64 * 1024 * 1024,
  });

  final int maxFontsPerSource;
  final int maxBytesPerSource;
  final int maxUrlAliasesPerSource;
  final int maxTotalFonts;
  final int maxTotalBytes;

  // Weak references allow ephemeral runtimes/states to be garbage-collected
  // while still letting NativeLibrary.dispose() flush every live cache.
  static final List<WeakReference<SourceFontCache>> _activeCaches = [];

  /// Releases every cached font handle across all live spaces before
  /// process-wide native library disposal.
  static void releaseAll() {
    final snapshot = _activeCaches.toList();
    _activeCaches.clear();
    for (final ref in snapshot) {
      final cache = ref.target;
      if (cache == null) continue;
      cache._registered = false;
      cache.clear();
    }
  }

  final Map<String, _SourceFontBucket> _buckets = {};
  final LinkedHashMap<(String, String), SourceFontHandle> _globalOrder =
      LinkedHashMap<(String, String), SourceFontHandle>();
  final Map<String, int> _generations = {};
  int _clearEpoch = 0;
  int _totalBytes = 0;
  bool _registered = false;

  /// Current invalidation epoch for [sourceRef]. A fetch started before
  /// [deleteSource] or [clear] compares its captured epoch before caching.
  SourceFontGeneration generation(String sourceRef) =>
      (clear: _clearEpoch, source: _generations[sourceRef] ?? 0);

  /// Resolves a cached URL key to its content hash for [sourceRef], touching
  /// LRU state on hit and pruning stale aliases on miss.
  String? contentHashForUrl(String sourceRef, String urlKey) {
    final bucket = _buckets[sourceRef];
    if (bucket == null) return null;
    final hash = bucket.urlAliases.remove(urlKey);
    if (hash == null) return null;
    if (!bucket.entries.containsKey(hash)) return null;
    bucket.urlAliases[urlKey] = hash;
    _touch(sourceRef, bucket, hash);
    return hash;
  }

  /// Retains and returns the cached handle for `(sourceRef, contentHash)`, or
  /// null if absent.
  SourceFontHandle? retainByHash(String sourceRef, String contentHash) {
    final bucket = _buckets[sourceRef];
    if (bucket == null) return null;
    final handle = bucket.entries[contentHash];
    if (handle == null) return null;
    _touch(sourceRef, bucket, contentHash);
    return handle.retain();
  }

  /// Publishes [parsed] under [sourceRef] when [generation] is still current
  /// and the font fits within the cache budgets.
  ///
  /// Ownership contract: the caller passes in a live reference to [parsed] and
  /// receives back the live reference it should hold (either [parsed] itself or
  /// a retained canonical handle already cached under the same content hash, in
  /// which case [parsed] is released).
  SourceFontHandle put(
    String sourceRef,
    SourceFontHandle parsed, {
    required SourceFontGeneration generation,
    String? urlKey,
  }) {
    if (generation != this.generation(sourceRef)) {
      return parsed;
    }
    final hash = parsed.contentHash;
    final existingBucket = _buckets[sourceRef];
    final existing = existingBucket?.entries[hash];
    if (existing != null) {
      _touch(sourceRef, existingBucket!, hash);
      if (urlKey != null) {
        _recordUrlAlias(existingBucket, urlKey, hash);
      }
      final canonical = existing.retain();
      parsed.release();
      return canonical;
    }
    if (parsed.estimatedBytes > maxBytesPerSource ||
        parsed.estimatedBytes > maxTotalBytes ||
        maxFontsPerSource <= 0 ||
        maxTotalFonts <= 0) {
      return parsed;
    }
    final bucket = _buckets.putIfAbsent(sourceRef, _SourceFontBucket.new);
    while (bucket.entries.length >= maxFontsPerSource ||
        bucket.totalBytes + parsed.estimatedBytes > maxBytesPerSource) {
      if (bucket.entries.isEmpty) break;
      _evict(sourceRef, bucket.entries.keys.first);
    }
    while (_globalOrder.length >= maxTotalFonts ||
        _totalBytes + parsed.estimatedBytes > maxTotalBytes) {
      if (_globalOrder.isEmpty) break;
      final (evictSource, evictHash) = _globalOrder.keys.first;
      _evict(evictSource, evictHash);
    }
    final activeBucket = _buckets.putIfAbsent(sourceRef, _SourceFontBucket.new);
    final cached = parsed.retain();
    activeBucket.entries[hash] = cached;
    activeBucket.totalBytes += cached.estimatedBytes;
    _globalOrder[(sourceRef, hash)] = cached;
    _totalBytes += cached.estimatedBytes;
    if (urlKey != null) {
      _recordUrlAlias(activeBucket, urlKey, hash);
    }
    _registerActive();
    return parsed;
  }

  /// Evicts all cached handles and URL aliases belonging to [sourceRef] and
  /// advances its invalidation generation.
  void deleteSource(String sourceRef) {
    _generations[sourceRef] = (_generations[sourceRef] ?? 0) + 1;
    final bucket = _buckets.remove(sourceRef);
    if (bucket == null) return;
    for (final entry in bucket.entries.entries) {
      _globalOrder.remove((sourceRef, entry.key));
      _totalBytes -= entry.value.estimatedBytes;
      entry.value.release();
    }
    bucket.entries.clear();
    bucket.urlAliases.clear();
    bucket.totalBytes = 0;
    if (_globalOrder.isEmpty) {
      _unregisterActive();
    }
  }

  /// Releases every cached handle in this cache and invalidates all active
  /// generations (including sources never cached before).
  void clear() {
    _clearEpoch++;
    for (final bucket in _buckets.values) {
      for (final handle in bucket.entries.values) {
        handle.release();
      }
      bucket.entries.clear();
      bucket.urlAliases.clear();
      bucket.totalBytes = 0;
    }
    _buckets.clear();
    _globalOrder.clear();
    _totalBytes = 0;
    _unregisterActive();
  }

  void _registerActive() {
    if (_registered) return;
    _activeCaches.removeWhere((ref) => ref.target == null);
    _activeCaches.add(WeakReference<SourceFontCache>(this));
    _registered = true;
  }

  void _unregisterActive() {
    if (!_registered) return;
    _activeCaches.removeWhere(
      (ref) => ref.target == null || identical(ref.target, this),
    );
    _registered = false;
  }

  void _touch(String sourceRef, _SourceFontBucket bucket, String hash) {
    final handle = bucket.entries.remove(hash);
    if (handle == null) return;
    bucket.entries[hash] = handle;
    final globalKey = (sourceRef, hash);
    final globalHandle = _globalOrder.remove(globalKey);
    if (globalHandle != null) {
      _globalOrder[globalKey] = globalHandle;
    }
  }

  void _recordUrlAlias(
    _SourceFontBucket bucket,
    String urlKey,
    String contentHash,
  ) {
    if (maxUrlAliasesPerSource <= 0) return;
    bucket.urlAliases.remove(urlKey);
    while (bucket.urlAliases.length >= maxUrlAliasesPerSource) {
      bucket.urlAliases.remove(bucket.urlAliases.keys.first);
    }
    bucket.urlAliases[urlKey] = contentHash;
  }

  void _evict(String sourceRef, String hash) {
    final bucket = _buckets[sourceRef];
    if (bucket == null) return;
    final removed = bucket.entries.remove(hash);
    if (removed == null) return;
    bucket.totalBytes -= removed.estimatedBytes;
    bucket.urlAliases.removeWhere((_, target) => target == hash);
    _globalOrder.remove((sourceRef, hash));
    _totalBytes -= removed.estimatedBytes;
    removed.release();
    if (bucket.entries.isEmpty) {
      _buckets.remove(sourceRef);
    }
    if (_globalOrder.isEmpty) {
      _unregisterActive();
    }
  }
}

class _SourceFontBucket {
  final LinkedHashMap<String, SourceFontHandle> entries =
      LinkedHashMap<String, SourceFontHandle>();
  final LinkedHashMap<String, String> urlAliases =
      LinkedHashMap<String, String>();
  int totalBytes = 0;
}
