import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:flutter/material.dart';

/// Displays an official sequential member/staff ID (`SC0001`, `SD0001`, `SH0001`)
/// for a Firestore document ID without ever exposing a raw Auth UID in the UI.
///
/// If [knownSequentialId] already matches `SC/SD/SH/SA\d+`, renders it
/// immediately; otherwise resolves `sequentialId` once from Firestore (with
/// in-memory caching) and renders `'Pending ID'` until assigned.
class HubSequentialIdText extends StatefulWidget {
  final String collection;
  final String docId;
  final String? knownSequentialId;
  final String prefix;
  final String suffix;
  final String pendingLabel;
  final TextStyle? style;
  final FirebaseFirestore? firestore;

  const HubSequentialIdText({
    super.key,
    required this.collection,
    required this.docId,
    this.knownSequentialId,
    this.prefix = '',
    this.suffix = '',
    this.pendingLabel = 'Pending ID',
    this.style,
    this.firestore,
  });

  static final RegExp _seqPattern = RegExp(r'^(SC|SD|SH|SA)\d{4,}$');
  static final Map<String, String> _resolvedCache = <String, String>{};
  static final Map<String, Future<String>> _inFlight = <String, Future<String>>{};

  /// Synchronous formatting helper when a raw doc map is already loaded.
  static String formatFromData(
    Map<String, dynamic>? data, {
    String pendingLabel = 'Pending ID',
  }) {
    final raw = (data?['sequentialId'] ?? '').toString().trim().toUpperCase();
    if (_seqPattern.hasMatch(raw)) {
      return raw;
    }
    return pendingLabel;
  }

  /// Resolves a sequential ID asynchronously with per-session caching.
  static Future<String> resolve(
    String collection,
    String docId, {
    String? knownSequentialId,
    String pendingLabel = 'Pending ID',
    FirebaseFirestore? firestore,
  }) async {
    final direct = (knownSequentialId ?? '').trim().toUpperCase();
    final key = '$collection/$docId';
    if (_seqPattern.hasMatch(direct)) {
      _resolvedCache[key] = direct;
      return direct;
    }
    if (docId.trim().isEmpty) return pendingLabel;

    final cached = _resolvedCache[key];
    if (cached != null) return cached;

    if (firestore == null && Firebase.apps.isEmpty) {
      return pendingLabel;
    }

    return _inFlight.putIfAbsent(key, () async {
      try {
        final db = firestore ?? FirebaseFirestore.instance;
        final snap = await db.collection(collection).doc(docId.trim()).get();
        final resolved = formatFromData(snap.data(), pendingLabel: '');
        if (resolved.isNotEmpty) {
          _resolvedCache[key] = resolved;
          return resolved;
        }
        return pendingLabel;
      } catch (_) {
        return pendingLabel;
      } finally {
        _inFlight.remove(key);
      }
    });
  }

  @override
  State<HubSequentialIdText> createState() => _HubSequentialIdTextState();
}

class _HubSequentialIdTextState extends State<HubSequentialIdText> {
  String? _resolved;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(covariant HubSequentialIdText oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.collection != widget.collection ||
        oldWidget.docId != widget.docId ||
        oldWidget.knownSequentialId != widget.knownSequentialId) {
      _load();
    }
  }

  void _load() {
    final direct = (widget.knownSequentialId ?? '').trim().toUpperCase();
    if (HubSequentialIdText._seqPattern.hasMatch(direct)) {
      _resolved = direct;
      HubSequentialIdText._resolvedCache['${widget.collection}/${widget.docId}'] =
          direct;
      return;
    }
    final cached =
        HubSequentialIdText._resolvedCache['${widget.collection}/${widget.docId}'];
    if (cached != null) {
      _resolved = cached;
      return;
    }
    HubSequentialIdText.resolve(
      widget.collection,
      widget.docId,
      knownSequentialId: widget.knownSequentialId,
      pendingLabel: widget.pendingLabel,
      firestore: widget.firestore,
    ).then((value) {
      if (!mounted) return;
      if (_resolved != value) {
        setState(() => _resolved = value);
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final display = _resolved ?? widget.pendingLabel;
    return Text(
      '${widget.prefix}$display${widget.suffix}',
      style: widget.style,
    );
  }
}
