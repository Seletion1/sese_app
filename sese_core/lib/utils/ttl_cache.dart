import 'dart:async';

class _CacheEntry<V> {
  final V value;
  final DateTime expiresAt;
  const _CacheEntry(this.value, this.expiresAt);
  bool get isValid => DateTime.now().isBefore(expiresAt);
}

/// Lightweight in-memory TTL cache with **in-flight request coalescing**.
///
/// Concurrent callers requesting the same [key] share a single in-flight
/// [Future], preventing duplicate Firestore reads or Cloud Function calls
/// during rapid widget rebuilds or tab switches.
class SeseTtlCache<K, V> {
  final Duration defaultTtl;
  final Map<K, _CacheEntry<V>> _entries = {};
  final Map<K, Future<V>> _inFlight = {};

  SeseTtlCache({this.defaultTtl = const Duration(minutes: 10)});

  V? getCached(K key) {
    final entry = _entries[key];
    if (entry == null) return null;
    if (!entry.isValid) {
      _entries.remove(key);
      return null;
    }
    return entry.value;
  }

  Future<V> getOrFetch(
    K key,
    Future<V> Function() fetcher, {
    Duration? ttl,
    bool forceRefresh = false,
  }) {
    if (!forceRefresh) {
      final cached = getCached(key);
      if (cached != null) return Future<V>.value(cached);
      final pending = _inFlight[key];
      if (pending != null) return pending;
    }

    final future = fetcher().then((value) {
      _entries[key] = _CacheEntry<V>(
        value,
        DateTime.now().add(ttl ?? defaultTtl),
      );
      return value;
    }).whenComplete(() {
      _inFlight.remove(key);
    });

    _inFlight[key] = future;
    return future;
  }

  void set(K key, V value, {Duration? ttl}) {
    _entries[key] = _CacheEntry<V>(
      value,
      DateTime.now().add(ttl ?? defaultTtl),
    );
  }

  void invalidate(K key) {
    _entries.remove(key);
    _inFlight.remove(key);
  }

  void clear() {
    _entries.clear();
    _inFlight.clear();
  }
}
