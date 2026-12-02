import 'dart:async';

import 'package:flutter/material.dart';
import 'package:sese_core/sese_core.dart';
import 'package:webview_flutter/webview_flutter.dart';

import 'sese_service.dart';

/// Embedded Paystack checkout: card, transfer, and USSD all run inside an
/// in-app WebView — the system browser is never opened unless explicitly requested.
///
/// Flow: loads the server-issued [auth] authorization URL, watches
/// navigations for Paystack's `reference`/`trxref` callback params, then
/// verifies server-side and pops `true` (credited) or `false`.
/// Equipped with [SeseWebErrorDetector] to catch 404, 503, or default Firebase
/// Hosting placeholder pages ("Site Not Found") and display [SeseWebErrorWidget].
class PaystackCheckoutScreen extends StatefulWidget {
  final PaymentService service;
  final PaymentAuthorization auth;

  const PaystackCheckoutScreen({
    super.key,
    required this.service,
    required this.auth,
  });

  @override
  State<PaystackCheckoutScreen> createState() => _PaystackCheckoutScreenState();
}

class _PaystackCheckoutScreenState extends State<PaystackCheckoutScreen> {
  late final WebViewController _controller;
  bool _loadingPage = true;
  bool _verifying = false;
  bool _webViewFailed = false;
  bool _settled = false;
  String? _error;
  String? _webViewErrorDetails;
  Timer? _loadTimeoutTimer;
  StreamSubscription<String?>? _intentSub;

  @override
  void initState() {
    super.initState();
    _startLoadTimeout();
    _intentSub = widget.service
        .streamPaymentIntentStatus(widget.auth.reference)
        .listen((status) {
      if (!mounted || _settled) return;
      final normalized = (status ?? '').toUpperCase();
      if (normalized == 'SETTLED' || normalized == 'CREDITED') {
        _settled = true;
        Navigator.of(context).pop(true);
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Payment confirmed — credits updated.')),
        );
      }
    });

    _controller = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setNavigationDelegate(
        NavigationDelegate(
          onPageStarted: (_) {
            if (mounted) {
              setState(() {
                _loadingPage = true;
                _webViewFailed = false;
                _webViewErrorDetails = null;
              });
            }
          },
          onPageFinished: (url) async {
            _loadTimeoutTimer?.cancel();
            if (!mounted) return;
            setState(() => _loadingPage = false);

            // Evaluate title and body to catch raw Firebase Hosting "Site Not Found" pages
            try {
              final title = await _controller.getTitle();
              final bodyText = await _controller.runJavaScriptReturningResult(
                "document.body ? document.body.innerText : ''",
              );

              if (SeseWebErrorDetector.isFirebaseHostingPlaceholder(
                bodyText.toString(),
                title,
              )) {
                debugPrint('PaystackCheckout: Intercepted Firebase Hosting placeholder ($url)');
                if (mounted && !_verifying) {
                  setState(() {
                    _webViewFailed = true;
                    _webViewErrorDetails = SeseWebErrorDetector.getCleanUserErrorMessage(
                      isFirebasePlaceholder: true,
                    );
                  });
                }
              }
            } catch (e) {
              debugPrint('PaystackCheckout: JS evaluation note: $e');
            }
          },
          onHttpError: (HttpResponseError err) {
            final statusCode = err.response?.statusCode;
            final reqUri = err.request?.uri;
            final authBase = Uri.tryParse(widget.auth.authorizationUrl)?.toString().split('?').first;
            final isMainDocument = reqUri != null &&
                authBase != null &&
                reqUri.toString().split('?').first == authBase;
            debugPrint(
              'PaystackCheckout: HTTP status error: $statusCode, uri=$reqUri, isMain=$isMainDocument',
            );
            if (isMainDocument &&
                mounted &&
                !_verifying &&
                statusCode != null &&
                SeseWebErrorDetector.isErrorStatusCode(statusCode)) {
              setState(() {
                _webViewFailed = true;
                _webViewErrorDetails =
                    SeseWebErrorDetector.getCleanUserErrorMessage(
                  statusCode: statusCode,
                );
              });
            }
          },
          onWebResourceError: (err) {
            debugPrint(
              'PaystackCheckout: web resource error '
              'code=${err.errorCode} type=${err.errorType} '
              'url=${err.url} desc=${err.description}',
            );
            // Chromium error -3 is ERR_ABORTED: fires on normal redirects or cancelled subresources
            if (err.errorCode == -3 || err.description.contains('ERR_ABORTED')) {
              return;
            }
            if (mounted && !_verifying && err.isForMainFrame == true) {
              setState(() {
                _webViewFailed = true;
                _webViewErrorDetails =
                    SeseWebErrorDetector.getCleanUserErrorMessage(
                  originalError:
                      err.description.isNotEmpty ? err.description : null,
                );
              });
            }
          },
          onNavigationRequest: (request) {
            final uri = Uri.tryParse(request.url);
            if (uri != null) {
              final host = uri.host.toLowerCase();
              final path = uri.path.toLowerCase();
              final isCallbackHostOrPath = host.contains('sesetech.com') ||
                  path.contains('payment/callback') ||
                  path.contains('/callback') ||
                  path.contains('paystack/callback') ||
                  path.contains('opay/callback') ||
                  uri.scheme == 'seseride';

              if (isCallbackHostOrPath) {
                final ref = _callbackReference(request.url);
                if (ref != null && !_verifying) {
                  _verifyAndClose(ref);
                  return NavigationDecision.prevent;
                }

                final isCancelled = request.url.contains('cancel') ||
                    uri.queryParameters['status'] == 'cancelled' ||
                    uri.queryParameters['cancelled'] == 'true';
                if (isCancelled) {
                  if (mounted && !_verifying) {
                    Navigator.of(context).pop(null);
                  }
                  return NavigationDecision.prevent;
                }

                // If user reached callback without error, verify the initialized reference
                if (mounted && !_verifying) {
                  _verifyAndClose(widget.auth.reference);
                }
                return NavigationDecision.prevent;
              }

              // Intercept Paystack inline cancel/close hooks
              if (path.endsWith('/close') ||
                  uri.fragment == 'cancel' ||
                  request.url.contains('cancel_action')) {
                if (mounted && !_verifying) {
                  Navigator.of(context).pop(null);
                }
                return NavigationDecision.prevent;
              }
            }

            final scheme = uri?.scheme.toLowerCase() ?? '';
            const safeExternalSchemes = {
              'opay',
              'intent',
              'tel',
              'mailto',
              'seseride',
              'paystack',
              'sms',
            };
            if (uri != null &&
                scheme.isNotEmpty &&
                scheme != 'http' &&
                scheme != 'https' &&
                scheme != 'about') {
              // Allow only vetted payment/contact deep-link schemes (never file://, content://, javascript:, data:).
              if (safeExternalSchemes.contains(scheme)) {
                widget.service.launchCheckout(request.url);
              }
              return NavigationDecision.prevent;
            }

            final ref = _callbackReference(request.url);
            if (ref != null && !_verifying) {
              _verifyAndClose(ref);
              return NavigationDecision.prevent;
            }
            return NavigationDecision.navigate;
          },
        ),
      )
      ..loadRequest(Uri.parse(widget.auth.authorizationUrl));
  }

  void _startLoadTimeout() {
    _loadTimeoutTimer?.cancel();
    _loadTimeoutTimer = Timer(const Duration(seconds: 15), () {
      if (!mounted || !_loadingPage || _webViewFailed || _verifying) return;
      setState(() {
        _loadingPage = false;
        _webViewFailed = true;
        _webViewErrorDetails =
            'Checkout is taking longer than expected to load in the embedded view. '
            'Tap Open in Browser to complete payment seamlessly.';
      });
    });
  }

  @override
  void dispose() {
    _loadTimeoutTimer?.cancel();
    _intentSub?.cancel();
    super.dispose();
  }

  /// Paystack & OPay redirect to callback URLs with the transaction reference
  /// (`reference`, `trxref`, `orderNo`) once payment completes.
  String? _callbackReference(String url) {
    final uri = Uri.tryParse(url);
    if (uri == null) return null;
    final ref = uri.queryParameters['reference'] ??
        uri.queryParameters['trxref'] ??
        uri.queryParameters['Reference'] ??
        uri.queryParameters['trx_ref'] ??
        uri.queryParameters['orderNo'] ??
        uri.queryParameters['order_no'];
    if (ref == null || ref.isEmpty) return null;
    if (ref == widget.auth.reference) return ref;
    if (widget.auth.reference.isNotEmpty &&
        (ref.contains(widget.auth.reference) ||
            widget.auth.reference.contains(ref))) {
      return widget.auth.reference;
    }
    return ref;
  }

  Future<void> _verifyAndClose(String reference) async {
    if (_verifying) return;
    setState(() {
      _verifying = true;
      _error = null;
    });
    try {
      await widget.service.verifyTopUp(reference);
      if (!mounted) return;
      Navigator.of(context).pop(true);
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Payment verified — credits updated.')),
      );
    } on PaymentException catch (e) {
      if (!mounted) return;
      setState(() {
        _verifying = false;
        _error = e.userMessage;
      });
    }
  }

  /// WebView unusable: pop `false` so the caller runs the single
  /// browser-fallback launch + manual verification path.
  Future<void> _openInBrowser() async {
    if (!mounted) return;
    Navigator.of(context).pop(false);
  }

  Future<void> _retry() async {
    if (!mounted) return;
    _startLoadTimeout();
    setState(() {
      _webViewFailed = false;
      _webViewErrorDetails = null;
      _loadingPage = true;
    });
    try {
      await _controller.loadRequest(Uri.parse(widget.auth.authorizationUrl));
    } catch (e) {
      debugPrint('PaystackCheckout: reload failed: $e');
      if (mounted) {
        setState(() {
          _webViewFailed = true;
          _webViewErrorDetails = 'Could not load the checkout page.';
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('Secure Checkout'),
        actions: [
          TextButton(
            onPressed: _verifying ? null : _openInBrowser,
            child: const Text('Browser'),
          ),
        ],
      ),
      body: Stack(
        children: [
          if (!_webViewFailed)
            WebViewWidget(key: const Key('paystack_webview'), controller: _controller),
          if (_loadingPage && !_webViewFailed)
            const Center(child: CircularProgressIndicator()),
          if (_verifying)
            Container(
              color: Colors.black54,
              child: const Center(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    CircularProgressIndicator(color: Colors.white),
                    SizedBox(height: 12),
                    Text('Verifying payment…', style: TextStyle(color: Colors.white)),
                  ],
                ),
              ),
            ),
          if (_webViewFailed && !_verifying)
            SeseWebErrorWidget(
              isEmbedded: true,
              title: 'Checkout Unavailable',
              errorMessage: _webViewErrorDetails ??
                  'The secure checkout page could not be loaded right now.',
              onRetry: _retry,
              onGoBack: () => Navigator.of(context).pop(false),
              onOpenInBrowser: _openInBrowser,
            ),
          if (_error != null && !_verifying && !_webViewFailed)
            Positioned(
              left: 16,
              right: 16,
              bottom: 24,
              child: Material(
                color: Colors.red.shade700,
                borderRadius: BorderRadius.circular(12),
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(
                          _error!,
                          style: const TextStyle(color: Colors.white, fontSize: 13),
                        ),
                      ),
                      const SizedBox(width: 8),
                      ElevatedButton(
                        onPressed: () => _verifyAndClose(widget.auth.reference),
                        style: ElevatedButton.styleFrom(
                          backgroundColor: Colors.white,
                          foregroundColor: Colors.red.shade900,
                          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                          textStyle: const TextStyle(fontWeight: FontWeight.bold, fontSize: 13),
                        ),
                        child: const Text('Verify'),
                      ),
                    ],
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}
