import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
import 'package:web/web.dart' as web;

import 'security.dart';

const bool isWeb = true;
bool get isAndroid => false;
bool get isIOS => false;

String size(int n) {
  var i = 0;
  double v = n.toDouble();
  while (v >= 1024 && i < 4) {
    v /= 1024;
    i++;
  }
  return '${v.toStringAsFixed(i == 0 ? 0 : 1)} ${['B', 'KB', 'MB', 'GB', 'TB'][i]}';
}

class LocalItem {
  final String name;
  final int size;
  const LocalItem({required this.name, required this.size});
}

LocalItem webLocalItem(String name, int size) =>
    LocalItem(name: name, size: size);

Widget? buildLocalImage(
  LocalItem item, {
  int? cacheWidth,
  BoxFit? fit,
  Widget Function(BuildContext, Object, StackTrace?)? errorBuilder,
}) => null;

void openInNewTab(String url) {
  web.window.open(url, '_blank');
}

class HostSession {
  final List<String> _events = [];
  bool get supported => false;
  bool get isReady => true;
  String? get link => null;
  int? get port => null;
  String get pin => '';
  String get fingerprint => '';
  String get folderPath => '';
  bool get uploads => false;
  set uploads(bool v) {}

  List<String> get events => _events;
  void clearEvents() => _events.clear();
  void log(String s) => _events.insert(0, s);

  Map<String, Completer<bool>> get pending => const {};
  Map<String, String> get guests => const {};
  void revokeGuest(String token) {}

  List<({String id, String title, double? ratio, String speed, FlowControl control})>
  get activeTransfers => const [];

  List<LocalItem> get sharedFiles => const [];
  List<LocalItem> get receivedFiles => const [];

  Future<void> init(void Function() onChanged) async {}
  Future<List<String>> listIps() async => const [];
  Future<void> start(String ip) async =>
      throw UnsupportedError('Hosting is not supported in browsers.');
  Future<void> stop() async {}
  Future<void> loadInbox() async {}
  void addXFile(XFile xfile) {}
  void addLocalItem(LocalItem item) {}
  void removeSharedItem(LocalItem item) {}
  void clearSharedFiles() {}
  Future<void> exportAndroidCopy(LocalItem item) async {}
  Future<List<XFile>> pickFolders(void Function(String) onStatus) async =>
      throw UnsupportedError('Folder ZIP is not supported in browsers.');
  Future<List<XFile>> prepareXFiles(
    Iterable<XFile> input,
    void Function(String) onStatus,
  ) async => input.toList();
}

class PeerSession {
  Future<Uri> join(
    Uri uri,
    Future<String?> Function(String? fingerprint) promptPin,
    void Function(String task) onStatus,
  ) async {
    final code = await promptPin(null);
    if (code == null) throw const _CancelledJoin();
    if (code.length != 6) throw const FormatException('Enter six digits.');
    onStatus('Waiting for approval on the host…');
    final responseText = await _xhrText(
      'POST',
      '${uri.origin}/pair',
      body: code,
      timeoutMs: 65000,
    ).catchError((Object e) {
      throw Exception(
        'Could not reach host (${uri.origin}). If using a self-signed certificate, open the host link in a new tab to accept it first, then try again.',
      );
    });
    if (!RegExp(r'^[A-Za-z0-9_-]{24}$').hasMatch(responseText)) {
      throw const FormatException('Invalid session');
    }
    return Uri.parse('${uri.origin}/$responseText/');
  }

  Future<Map<String, dynamic>> readList(Uri peer) async {
    final text = await _xhrText(
      'GET',
      peer.resolve('list').toString(),
      timeoutMs: 8000,
    );
    return Map<String, dynamic>.from(jsonDecode(text) as Map);
  }

  Future<void> saveFile(
    Uri peer,
    Map f,
    HostSession hostSession,
    void Function(double? progress, String speed) onProgress,
    FlowControl flow,
    Set<String> handled,
  ) async {
    final name = f['name'] as String;
    final id = f['id'] as String;
    final a = web.document.createElement('a') as web.HTMLAnchorElement;
    a.href = peer.resolve(Uri.encodeComponent(id)).toString();
    a.download = name;
    a.style.display = 'none';
    web.document.body?.append(a);
    a.click();
    a.remove();
    handled.add(id);
    hostSession.log('Saved · $name');
  }

  Future<void> uploadXFile(
    Uri peer,
    XFile xfile,
    HostSession hostSession,
    void Function(double? progress, String speed) onProgress,
    FlowControl flow,
  ) async {
    final bytes = await xfile.readAsBytes();
    final filename = xfile.name;
    final url = peer
        .resolve('upload?name=${Uri.encodeQueryComponent(filename)}')
        .toString();
    final completer = Completer<void>();
    final xhr = web.XMLHttpRequest();
    flow.onCancel = () => xhr.abort();
    final elapsed = Stopwatch()..start();
    xhr.open('PUT', url);
    xhr.upload.addEventListener(
      'progress',
      ((web.ProgressEvent e) {
        if (e.lengthComputable && e.total > 0) {
          final ms = elapsed.elapsedMilliseconds + 1;
          onProgress(
            e.loaded / e.total,
            '${size(e.loaded)} of ${size(e.total)} · ${size(e.loaded * 1000 ~/ ms)}/s',
          );
        }
      }).toJS,
    );
    xhr.addEventListener(
      'load',
      ((web.Event _) {
        if (xhr.status == 200) {
          if (!completer.isCompleted) completer.complete();
        } else {
          if (!completer.isCompleted) {
            completer.completeError(
              Exception('Check the session link and upload permissions.'),
            );
          }
        }
      }).toJS,
    );
    xhr.addEventListener(
      'error',
      ((web.Event _) {
        if (!completer.isCompleted) {
          completer.completeError(Exception('Upload failed.'));
        }
      }).toJS,
    );
    xhr.addEventListener(
      'abort',
      ((web.Event _) {
        if (!completer.isCompleted) {
          completer.completeError(Exception('Transfer cancelled'));
        }
      }).toJS,
    );
    xhr.send(bytes.toJS);
    await completer.future;
    hostSession.log('Sent · $filename');
  }

  Future<String> _xhrText(
    String method,
    String url, {
    String? body,
    int timeoutMs = 8000,
  }) {
    final completer = Completer<String>();
    final xhr = web.XMLHttpRequest();
    xhr.open(method, url);
    xhr.timeout = timeoutMs;
    xhr.addEventListener(
      'load',
      ((web.Event _) {
        if (xhr.status == 200) {
          if (!completer.isCompleted) completer.complete(xhr.responseText);
        } else {
          if (!completer.isCompleted) {
            completer.completeError(Exception('HTTP ${xhr.status}'));
          }
        }
      }).toJS,
    );
    xhr.addEventListener(
      'error',
      ((web.Event _) {
        if (!completer.isCompleted) {
          completer.completeError(Exception('Network error'));
        }
      }).toJS,
    );
    xhr.addEventListener(
      'timeout',
      ((web.Event _) {
        if (!completer.isCompleted) {
          completer.completeError(TimeoutException('Request timed out'));
        }
      }).toJS,
    );
    if (body != null) {
      xhr.send(body.toJS);
    } else {
      xhr.send();
    }
    return completer.future;
  }

  void close() {}
}

class _CancelledJoin implements Exception {
  const _CancelledJoin();
}

bool isCancelledJoin(Object e) => e is _CancelledJoin;
