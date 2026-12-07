import 'dart:async';
import 'dart:io';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_storage/firebase_storage.dart';
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

/// Metadata for a cached UI icon.
class IconCacheEntry {
  final String filename;
  final String url;
  final String storagePath;
  final String bundledAsset;
  final int sizeBytes;

  const IconCacheEntry({
    required this.filename,
    required this.url,
    this.storagePath = '',
    this.bundledAsset = '',
    this.sizeBytes = 0,
  });

  IconCacheEntry copyWith({
    String? filename,
    String? url,
    String? storagePath,
    String? bundledAsset,
    int? sizeBytes,
  }) {
    return IconCacheEntry(
      filename: filename ?? this.filename,
      url: url ?? this.url,
      storagePath: storagePath ?? this.storagePath,
      bundledAsset: bundledAsset ?? this.bundledAsset,
      sizeBytes: sizeBytes ?? this.sizeBytes,
    );
  }
}

/// Service that manages fetching, live Firestore syncing, local filesystem
/// caching, and runtime resolution of custom UI icons (service cards, vehicle
/// categories, delivery boxes, etc.).
///
/// Features:
/// - Instant local filesystem lookup from the app documents directory.
/// - Polished high-resolution bundled fallback assets (`assets/icons/services/`
///   and `assets/icons/vehicles/` in `sese_core`) so the very first frame on a
///   fresh install or offline device always looks crisp.
/// - Live Firestore snapshot listener on `system_configs/ui_icons` (publicly
///   readable pre-login) with `gs://` and `storagePath` resolution via
///   [FirebaseStorage].
/// - Automatic exponential-backoff retry on transient failures and explicit
///   diagnostic logging (never silently swallows errors).
/// - [ChangeNotifier] updates so every mounted icon widget seamlessly swaps to
///   the downloaded database icon as soon as it arrives.
class IconCacheService extends ChangeNotifier {
  IconCacheService._();

  /// Global singleton instance.
  static final IconCacheService instance = IconCacheService._();

  static const int _maxRetryAttempts = 4;
  static const List<int> _retryDelaysSeconds = [2, 4, 8, 16];

  Directory? _cacheDir;
  bool _initialized = false;
  final Map<String, IconCacheEntry> _manifest = Map<String, IconCacheEntry>.from(
    defaultManifest,
  );
  final Map<String, File> _activeLocalFiles = {};
  final Set<String> _downloadingFilenames = {};
  final Map<String, Timer> _retryTimers = {};
  StreamSubscription<DocumentSnapshot<Map<String, dynamic>>>? _manifestSub;
  Timer? _firestoreRetryTimer;
  int _firestoreRetryAttempt = 0;

  /// Whether the cache service has been initialized at least once.
  bool get isInitialized => _initialized;

  /// Current active manifest (default manifest merged with live Firestore config).
  Map<String, IconCacheEntry> get activeManifest => Map.unmodifiable(_manifest);

  /// Pre-configured manifest mapping of icon keys to filenames, Firebase Storage
  /// paths/URLs, and bundled fallback assets.
  static const Map<String, IconCacheEntry> defaultManifest = {
    'vehicle_bicycle': IconCacheEntry(
      filename: 'sese_bicycle.png',
      storagePath: 'ui_assets/icons/sese_bicycle.png',
      bundledAsset: 'assets/icons/vehicles/bicycle.png',
      url:
          'https://firebasestorage.googleapis.com/v0/b/sese-ride.firebasestorage.app/o/ui_assets%2Ficons%2Fsese_bicycle.png?alt=media&token=1cd2863f-2ccd-44e3-8001-0eead153bac8',
      sizeBytes: 324900,
    ),
    'vehicle_motorcycle': IconCacheEntry(
      filename: 'sese_motorcycle.png',
      storagePath: 'ui_assets/icons/sese_motorcycle.png',
      bundledAsset: 'assets/icons/vehicles/motorcycle.png',
      url:
          'https://firebasestorage.googleapis.com/v0/b/sese-ride.firebasestorage.app/o/ui_assets%2Ficons%2Fsese_motorcycle.png?alt=media&token=efde6f41-15c5-48b9-a451-3366bc6bcc65',
      sizeBytes: 374347,
    ),
    'vehicle_keke': IconCacheEntry(
      filename: 'sese_tricycle.png',
      storagePath: 'ui_assets/icons/sese_tricycle.png',
      bundledAsset: 'assets/icons/vehicles/tricycle.png',
      url:
          'https://firebasestorage.googleapis.com/v0/b/sese-ride.firebasestorage.app/o/ui_assets%2Ficons%2Fsese_tricycle.png?alt=media&token=c26a7413-5dd7-4cad-9fb9-71a4aefc68c8',
      sizeBytes: 503399,
    ),
    'vehicle_tricycle': IconCacheEntry(
      filename: 'sese_tricycle.png',
      storagePath: 'ui_assets/icons/sese_tricycle.png',
      bundledAsset: 'assets/icons/vehicles/tricycle.png',
      url:
          'https://firebasestorage.googleapis.com/v0/b/sese-ride.firebasestorage.app/o/ui_assets%2Ficons%2Fsese_tricycle.png?alt=media&token=c26a7413-5dd7-4cad-9fb9-71a4aefc68c8',
      sizeBytes: 503399,
    ),
    'vehicle_sedan': IconCacheEntry(
      filename: 'sese_car_sedan.png',
      storagePath: 'ui_assets/icons/sese_car_sedan.png',
      bundledAsset: 'assets/icons/vehicles/car_sedan.png',
      url:
          'https://firebasestorage.googleapis.com/v0/b/sese-ride.firebasestorage.app/o/ui_assets%2Ficons%2Fsese_car_sedan.png?alt=media&token=453f6ae3-d66b-49af-99cb-ca9b8b40bce6',
      sizeBytes: 190980,
    ),
    'vehicle_car': IconCacheEntry(
      filename: 'sese_car_sedan.png',
      storagePath: 'ui_assets/icons/sese_car_sedan.png',
      bundledAsset: 'assets/icons/vehicles/car_sedan.png',
      url:
          'https://firebasestorage.googleapis.com/v0/b/sese-ride.firebasestorage.app/o/ui_assets%2Ficons%2Fsese_car_sedan.png?alt=media&token=453f6ae3-d66b-49af-99cb-ca9b8b40bce6',
      sizeBytes: 190980,
    ),
    'service_book_ride': IconCacheEntry(
      filename: 'sese_car_sedan.png',
      storagePath: 'ui_assets/icons/sese_car_sedan.png',
      bundledAsset: 'assets/icons/services/book_ride.png',
      url:
          'https://firebasestorage.googleapis.com/v0/b/sese-ride.firebasestorage.app/o/ui_assets%2Ficons%2Fsese_car_sedan.png?alt=media&token=453f6ae3-d66b-49af-99cb-ca9b8b40bce6',
      sizeBytes: 190980,
    ),
    'vehicle_comfort': IconCacheEntry(
      filename: 'sese_standard_comfort.png',
      storagePath: 'ui_assets/icons/sese_standard_comfort.png',
      bundledAsset: 'assets/icons/vehicles/standard_comfort.png',
      url:
          'https://firebasestorage.googleapis.com/v0/b/sese-ride.firebasestorage.app/o/ui_assets%2Ficons%2Fsese_standard_comfort.png?alt=media&token=7e36a6f1-8b46-4b69-8130-1c24866c2516',
      sizeBytes: 189738,
    ),
    'vehicle_premium': IconCacheEntry(
      filename: 'sese_executive_premium.png',
      storagePath: 'ui_assets/icons/sese_executive_premium.png',
      bundledAsset: 'assets/icons/vehicles/executive_premium.png',
      url:
          'https://firebasestorage.googleapis.com/v0/b/sese-ride.firebasestorage.app/o/ui_assets%2Ficons%2Fsese_executive_premium.png?alt=media&token=4d7136c6-23f4-4fd4-81f9-f4cf1fac4924',
      sizeBytes: 200738,
    ),
    'vehicle_luxe': IconCacheEntry(
      filename: 'sese_luxe_super.png',
      storagePath: 'ui_assets/icons/sese_luxe_super.png',
      bundledAsset: 'assets/icons/vehicles/luxe_super.png',
      url:
          'https://firebasestorage.googleapis.com/v0/b/sese-ride.firebasestorage.app/o/ui_assets%2Ficons%2Fsese_luxe_super.png?alt=media&token=4f454652-53e2-4b5d-b12b-5fb2670a7750',
      sizeBytes: 171744,
    ),
    'vehicle_van': IconCacheEntry(
      filename: 'sese_van.png',
      storagePath: 'ui_assets/icons/sese_van.png',
      bundledAsset: 'assets/icons/vehicles/van.png',
      url:
          'https://firebasestorage.googleapis.com/v0/b/sese-ride.firebasestorage.app/o/ui_assets%2Ficons%2Fsese_van.png?alt=media&token=ff2f61d2-eccb-402c-9b8b-0cbbcbcf11d9',
      sizeBytes: 145209,
    ),
    'vehicle_truck': IconCacheEntry(
      filename: 'sese_truck.png',
      storagePath: 'ui_assets/icons/sese_truck.png',
      bundledAsset: 'assets/icons/vehicles/truck.png',
      url:
          'https://firebasestorage.googleapis.com/v0/b/sese-ride.firebasestorage.app/o/ui_assets%2Ficons%2Fsese_truck.png?alt=media&token=8aedfcd1-b763-48df-8e50-1eccc483bd60',
      sizeBytes: 221853,
    ),
    'sender_box': IconCacheEntry(
      filename: 'sese_send_box.png',
      storagePath: 'ui_assets/icons/sese_send_box.png',
      bundledAsset: 'assets/icons/services/send_item.png',
      url:
          'https://firebasestorage.googleapis.com/v0/b/sese-ride.firebasestorage.app/o/ui_assets%2Ficons%2Fsese_send_box.png?alt=media&token=d8e57c3c-ef67-4a0c-ad84-a7e1aecc9622',
      sizeBytes: 379788,
    ),
    'package_send': IconCacheEntry(
      filename: 'sese_send_box.png',
      storagePath: 'ui_assets/icons/sese_send_box.png',
      bundledAsset: 'assets/icons/services/send_item.png',
      url:
          'https://firebasestorage.googleapis.com/v0/b/sese-ride.firebasestorage.app/o/ui_assets%2Ficons%2Fsese_send_box.png?alt=media&token=d8e57c3c-ef67-4a0c-ad84-a7e1aecc9622',
      sizeBytes: 379788,
    ),
    'receiver_box': IconCacheEntry(
      filename: 'sese_receiver_box.png',
      storagePath: 'ui_assets/icons/sese_receiver_box.png',
      bundledAsset: 'assets/icons/services/receive_item.png',
      url:
          'https://firebasestorage.googleapis.com/v0/b/sese-ride.firebasestorage.app/o/ui_assets%2Ficons%2Fsese_receiver_box.png?alt=media&token=01fbe71d-10d5-4b40-938b-37f953ce42ca',
      sizeBytes: 318972,
    ),
    'package_receive': IconCacheEntry(
      filename: 'sese_receiver_box.png',
      storagePath: 'ui_assets/icons/sese_receiver_box.png',
      bundledAsset: 'assets/icons/services/receive_item.png',
      url:
          'https://firebasestorage.googleapis.com/v0/b/sese-ride.firebasestorage.app/o/ui_assets%2Ficons%2Fsese_receiver_box.png?alt=media&token=01fbe71d-10d5-4b40-938b-37f953ce42ca',
      sizeBytes: 318972,
    ),
  };

  /// Initializes the local icon cache on app startup (before and after login).
  ///
  /// 1. Prepares `<appDocuments>/sese_icons/`.
  /// 2. Hydrates any already-cached disk files immediately.
  /// 3. Subscribes to Firestore `system_configs/ui_icons` for live over-the-air
  ///    URL/path updates.
  /// 4. Downloads all missing (or refreshed) icons in the background with
  ///    exponential backoff retry on transient failures.
  Future<void> initialize({
    bool forceRefresh = false,
    FirebaseFirestore? firestore,
  }) async {
    try {
      final docDir = await getApplicationDocumentsDirectory();
      final cacheDir = Directory(p.join(docDir.path, 'sese_icons'));
      if (!cacheDir.existsSync()) {
        await cacheDir.create(recursive: true);
      }
      _cacheDir = cacheDir;
      _initialized = true;

      // Start live Firestore listener so remote URL/path updates arrive immediately.
      _startFirestoreManifestListener(firestore: firestore);

      // Hydrate cached files and kick off background downloads for missing ones.
      _syncManifestFiles(forceRefresh: forceRefresh);
    } catch (e, stack) {
      debugPrint(
        '[IconCacheService] initialize failed: $e\n$stack',
      );
    }
  }

  /// Subscribes to `system_configs/ui_icons` in Firestore.
  void _startFirestoreManifestListener({FirebaseFirestore? firestore}) {
    final db = firestore ?? _resolveFirestore();
    if (db == null) return;

    _manifestSub?.cancel();
    _firestoreRetryTimer?.cancel();

    final docRef = db.collection('system_configs').doc('ui_icons');

    // Immediate one-shot read to warm manifest as fast as possible on cold start.
    unawaited(
      docRef.get().then((snap) {
        if (snap.exists && snap.data() != null) {
          _applyRemoteManifest(snap.data()!);
        }
      }).catchError((Object e) {
        debugPrint(
          '[IconCacheService] Initial Firestore read of system_configs/ui_icons failed: $e',
        );
      }),
    );

    _manifestSub = docRef.snapshots().listen(
      (snap) {
        _firestoreRetryAttempt = 0;
        if (snap.exists && snap.data() != null) {
          _applyRemoteManifest(snap.data()!);
        } else {
          debugPrint(
            '[IconCacheService] Firestore system_configs/ui_icons does not exist; using defaultManifest.',
          );
        }
      },
      onError: (Object e) {
        debugPrint(
          '[IconCacheService] Firestore system_configs/ui_icons snapshot error: $e',
        );
        if (_firestoreRetryAttempt < _maxRetryAttempts) {
          final delaySecs = _retryDelaysSeconds[
              _firestoreRetryAttempt.clamp(0, _retryDelaysSeconds.length - 1)];
          _firestoreRetryAttempt++;
          _firestoreRetryTimer?.cancel();
          _firestoreRetryTimer = Timer(Duration(seconds: delaySecs), () {
            _startFirestoreManifestListener(firestore: firestore);
          });
        }
      },
    );
  }

  FirebaseFirestore? _resolveFirestore() {
    try {
      if (Firebase.apps.isEmpty) return null;
      return FirebaseFirestore.instance;
    } catch (e) {
      debugPrint('[IconCacheService] FirebaseFirestore unavailable: $e');
      return null;
    }
  }

  /// Merges remote Firestore `system_configs/ui_icons` data into [_manifest]
  /// and downloads any new or updated icons.
  void _applyRemoteManifest(Map<String, dynamic> data) {
    final rawIcons = data['icons'] is Map
        ? Map<String, dynamic>.from(data['icons'] as Map)
        : data;

    final updatedKeys = <String>[];
    for (final mapEntry in rawIcons.entries) {
      final key = mapEntry.key;
      final value = mapEntry.value;
      if (value is! Map) continue;
      final item = Map<String, dynamic>.from(value);

      final remoteUrl = (item['url'] ??
              item['iconUrl'] ??
              item['imageUrl'] ??
              item['assetUrl'] ??
              '')
          .toString()
          .trim();
      final remoteStoragePath =
          (item['storagePath'] ?? item['path'] ?? '').toString().trim();
      if (remoteUrl.isEmpty && remoteStoragePath.isEmpty) continue;

      final existing = _manifest[key] ?? defaultManifest[key];
      final filename = (item['filename'] ?? existing?.filename ?? '$key.png')
          .toString()
          .trim();
      final sizeBytes = (item['sizeBytes'] is num)
          ? (item['sizeBytes'] as num).toInt()
          : (existing?.sizeBytes ?? 0);

      final nextEntry = IconCacheEntry(
        filename: filename,
        url: remoteUrl.isNotEmpty ? remoteUrl : (existing?.url ?? ''),
        storagePath: remoteStoragePath.isNotEmpty
            ? remoteStoragePath
            : (existing?.storagePath ?? 'ui_assets/icons/$filename'),
        bundledAsset: existing?.bundledAsset ?? '',
        sizeBytes: sizeBytes,
      );

      final urlChanged = existing == null ||
          existing.url != nextEntry.url ||
          existing.storagePath != nextEntry.storagePath ||
          (sizeBytes > 0 && existing.sizeBytes != sizeBytes);

      _manifest[key] = nextEntry;
      if (urlChanged) {
        updatedKeys.add(key);
      }
    }

    if (updatedKeys.isNotEmpty) {
      _syncManifestFiles(forceRefreshKeys: updatedKeys.toSet());
    } else {
      _syncManifestFiles();
    }
  }

  void _syncManifestFiles({
    bool forceRefresh = false,
    Set<String> forceRefreshKeys = const {},
  }) {
    final cacheDir = _cacheDir;
    if (cacheDir == null) return;

    bool hydratedAny = false;
    final scheduledFiles = <String>{};

    for (final entry in _manifest.entries) {
      final key = entry.key;
      final info = entry.value;
      final targetFile = File(p.join(cacheDir.path, info.filename));
      final shouldRefresh = forceRefresh || forceRefreshKeys.contains(key);

      if (targetFile.existsSync() &&
          targetFile.lengthSync() > 0 &&
          !shouldRefresh) {
        if (_activeLocalFiles[key]?.path != targetFile.path) {
          _activeLocalFiles[key] = targetFile;
          hydratedAny = true;
        }
      } else if (scheduledFiles.add(info.filename)) {
        unawaited(_downloadAndCache(key, info, targetFile));
      }
    }

    if (hydratedAny) {
      notifyListeners();
    }
  }

  /// Resolves a download URL from HTTPS, `gs://`, or a Firebase Storage path.
  Future<String?> _resolveDownloadUrl(
    IconCacheEntry entry, {
    bool preferStorageSdk = false,
  }) async {
    final rawUrl = entry.url.trim();
    if (!preferStorageSdk &&
        (rawUrl.startsWith('https://') || rawUrl.startsWith('http://'))) {
      return rawUrl;
    }

    try {
      if (Firebase.apps.isEmpty) return rawUrl.isNotEmpty ? rawUrl : null;
      if (rawUrl.startsWith('gs://')) {
        return await FirebaseStorage.instance.refFromURL(rawUrl).getDownloadURL();
      }
      if (entry.storagePath.isNotEmpty) {
        return await FirebaseStorage.instance
            .ref(entry.storagePath)
            .getDownloadURL();
      }
    } catch (e) {
      debugPrint(
        '[IconCacheService] Storage SDK URL resolution failed for ${entry.filename} '
        '(url=$rawUrl, path=${entry.storagePath}): $e',
      );
    }
    return rawUrl.isNotEmpty ? rawUrl : null;
  }

  /// Downloads an icon from Firebase Storage and persists it atomically to disk.
  /// Retries with exponential backoff on transient failures.
  Future<File?> _downloadAndCache(
    String key,
    IconCacheEntry entry,
    File destination, {
    int attempt = 0,
  }) async {
    if (_downloadingFilenames.contains(entry.filename)) return null;
    _downloadingFilenames.add(entry.filename);

    String? resolvedUrl;
    try {
      resolvedUrl = await _resolveDownloadUrl(
        entry,
        preferStorageSdk: attempt > 0,
      );
      if (resolvedUrl == null || resolvedUrl.isEmpty) {
        debugPrint(
          '[IconCacheService] No resolvable URL for $key (${entry.filename}).',
        );
        return null;
      }

      final uri = Uri.parse(resolvedUrl);
      final client = http.Client();
      try {
        final response =
            await client.get(uri).timeout(const Duration(seconds: 15));
        if (response.statusCode == 200 && response.bodyBytes.isNotEmpty) {
          final tempFile = File(
            '${destination.path}.${DateTime.now().microsecondsSinceEpoch}.tmp',
          );
          await tempFile.writeAsBytes(response.bodyBytes, flush: true);
          if (destination.existsSync()) {
            await destination.delete();
          }
          await tempFile.rename(destination.path);

          // Register cached file for all keys sharing this filename.
          for (final mapEntry in _manifest.entries) {
            if (mapEntry.value.filename == entry.filename) {
              _activeLocalFiles[mapEntry.key] = destination;
            }
          }
          _retryTimers.remove(entry.filename)?.cancel();
          notifyListeners();
          debugPrint(
            '[IconCacheService] Cached $key (${entry.filename}, ${response.bodyBytes.length} bytes)',
          );
          return destination;
        }

        // If the static tokenized URL returned 403/404, try resolving fresh URL via Storage SDK once.
        debugPrint(
          '[IconCacheService] HTTP ${response.statusCode} downloading $key '
          '(${entry.filename}) from $resolvedUrl [attempt ${attempt + 1}/$_maxRetryAttempts]',
        );
        _scheduleRetry(key, entry, destination, attempt);
      } finally {
        client.close();
      }
    } catch (e) {
      debugPrint(
        '[IconCacheService] Download error for $key (${entry.filename}) '
        'from ${resolvedUrl ?? entry.url} [attempt ${attempt + 1}/$_maxRetryAttempts]: $e',
      );
      _scheduleRetry(key, entry, destination, attempt);
    } finally {
      _downloadingFilenames.remove(entry.filename);
    }
    return null;
  }

  void _scheduleRetry(
    String key,
    IconCacheEntry entry,
    File destination,
    int attempt,
  ) {
    final nextAttempt = attempt + 1;
    if (nextAttempt >= _maxRetryAttempts) {
      debugPrint(
        '[IconCacheService] Exhausted $_maxRetryAttempts retries for $key (${entry.filename}). '
        'Bundled fallback asset will remain active until next refresh.',
      );
      return;
    }
    final delaySecs = _retryDelaysSeconds[
        attempt.clamp(0, _retryDelaysSeconds.length - 1)];
    _retryTimers[entry.filename]?.cancel();
    _retryTimers[entry.filename] = Timer(Duration(seconds: delaySecs), () {
      unawaited(
        _downloadAndCache(key, entry, destination, attempt: nextAttempt),
      );
    });
  }

  /// Triggers an immediate retry for any icons not yet cached on disk (e.g.
  /// after network reconnect or user sign-in).
  void retryMissing() {
    _syncManifestFiles();
  }

  /// Precaches both locally cached server icons and bundled fallback assets
  /// into Flutter's [ImageCache] so Home and booking screens render instantly.
  Future<void> precacheAll(BuildContext context) async {
    final seenAssets = <String>{};
    final seenFiles = <String>{};
    final futures = <Future<void>>[];

    for (final entry in _manifest.entries) {
      final info = entry.value;
      final localFile = getLocalFile(entry.key);
      if (localFile != null && seenFiles.add(localFile.path)) {
        futures.add(
          precacheImage(FileImage(localFile), context).catchError((Object e) {
            debugPrint(
              '[IconCacheService] precacheImage(File) failed for ${info.filename}: $e',
            );
          }),
        );
      } else if (info.bundledAsset.isNotEmpty &&
          seenAssets.add(info.bundledAsset)) {
        futures.add(
          precacheImage(
            AssetImage(info.bundledAsset, package: 'sese_core'),
            context,
          ).catchError((Object e) {
            debugPrint(
              '[IconCacheService] precacheImage(Asset) failed for ${info.bundledAsset}: $e',
            );
          }),
        );
      }
    }

    await Future.wait(futures);
  }

  /// Returns the cached [File] for the given [key] if it exists on disk.
  ///
  /// If the file was unexpectedly removed or missing, triggers a background
  /// download to restore it.
  File? getLocalFile(String key) {
    final cached = _activeLocalFiles[key];
    if (cached != null && cached.existsSync() && cached.lengthSync() > 0) {
      return cached;
    }

    // Self-healing: if file is missing, re-verify cache directory
    final entry = _manifest[key] ?? defaultManifest[key];
    if (entry != null && _cacheDir != null) {
      final file = File(p.join(_cacheDir!.path, entry.filename));
      if (file.existsSync() && file.lengthSync() > 0) {
        _activeLocalFiles[key] = file;
        return file;
      }
      // Re-trigger background download
      unawaited(_downloadAndCache(key, entry, file));
    }
    return null;
  }

  /// Returns true if the icon is currently cached and ready to render from local storage.
  bool isCached(String key) {
    return getLocalFile(key) != null;
  }

  /// Returns the bundled `sese_core` asset path for the given icon key.
  String? getBundledAssetPath(String key) {
    final entry = _manifest[key] ?? defaultManifest[key];
    if (entry == null || entry.bundledAsset.isEmpty) return null;
    return entry.bundledAsset;
  }

  /// Builds a responsive, cached image widget for [key].
  ///
  /// Renders from:
  /// 1. Local disk-cached server icon (`Image.file`) when available.
  /// 2. High-resolution bundled package asset (`Image.asset` from `sese_core`)
  ///    while downloading on first launch or when offline, seamlessly swapping
  ///    to the server icon as soon as it finishes caching.
  /// 3. Optional [fallback] widget only if the bundled asset itself fails.
  Widget buildIcon(
    String key, {
    double? width,
    double? height,
    BoxFit fit = BoxFit.contain,
    Widget? fallback,
  }) {
    return _CachedIconWidget(
      iconKey: key,
      width: width,
      height: height,
      fit: fit,
      fallback: fallback,
    );
  }
}

/// Internal widget handling dynamic loading, live cache subscription, and
/// polished bundled-asset fallback for a cached icon.
class _CachedIconWidget extends StatefulWidget {
  final String iconKey;
  final double? width;
  final double? height;
  final BoxFit fit;
  final Widget? fallback;

  const _CachedIconWidget({
    required this.iconKey,
    this.width,
    this.height,
    this.fit = BoxFit.contain,
    this.fallback,
  });

  @override
  State<_CachedIconWidget> createState() => _CachedIconWidgetState();
}

class _CachedIconWidgetState extends State<_CachedIconWidget> {
  File? _file;

  @override
  void initState() {
    super.initState();
    IconCacheService.instance.addListener(_onCacheUpdated);
    _checkFile();
  }

  @override
  void dispose() {
    IconCacheService.instance.removeListener(_onCacheUpdated);
    super.dispose();
  }

  @override
  void didUpdateWidget(covariant _CachedIconWidget oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.iconKey != widget.iconKey) {
      _checkFile();
    }
  }

  void _onCacheUpdated() {
    final nextFile = IconCacheService.instance.getLocalFile(widget.iconKey);
    if (nextFile?.path != _file?.path && mounted) {
      setState(() {
        _file = nextFile;
      });
    }
  }

  void _checkFile() {
    _file = IconCacheService.instance.getLocalFile(widget.iconKey);
  }

  @override
  Widget build(BuildContext context) {
    final entry = IconCacheService.instance.activeManifest[widget.iconKey] ??
        IconCacheService.defaultManifest[widget.iconKey];
    if (entry == null) {
      return widget.fallback ?? const SizedBox.shrink();
    }

    final localFile =
        _file ?? IconCacheService.instance.getLocalFile(widget.iconKey);
    final cacheW = widget.width != null ? (widget.width! * 3).round() : null;
    final cacheH = widget.height != null ? (widget.height! * 3).round() : null;

    if (localFile != null && localFile.existsSync()) {
      return Image.file(
        localFile,
        width: widget.width,
        height: widget.height,
        cacheWidth: cacheW,
        cacheHeight: cacheH,
        fit: widget.fit,
        gaplessPlayback: true,
        errorBuilder: (ctx, err, stack) {
          debugPrint(
            '[IconCacheService] Image.file decode error for ${widget.iconKey} '
            '(${localFile.path}): $err',
          );
          return _buildBundledFallback(entry, cacheW, cacheH);
        },
      );
    }

    return _buildBundledFallback(entry, cacheW, cacheH);
  }

  Widget _buildBundledFallback(IconCacheEntry entry, int? cacheW, int? cacheH) {
    if (entry.bundledAsset.isNotEmpty) {
      return Image.asset(
        entry.bundledAsset,
        package: 'sese_core',
        width: widget.width,
        height: widget.height,
        cacheWidth: cacheW,
        cacheHeight: cacheH,
        fit: widget.fit,
        gaplessPlayback: true,
        errorBuilder: (ctx, err, stack) {
          debugPrint(
            '[IconCacheService] Bundled asset error for ${widget.iconKey} '
            '(${entry.bundledAsset}): $err',
          );
          return widget.fallback ?? const SizedBox.shrink();
        },
      );
    }
    return widget.fallback ?? const SizedBox.shrink();
  }
}
