import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart' show FilePicker;
import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

import 'folders.dart';
import 'security.dart';
import 'transfer.dart';

export 'transfer.dart' show size;

const bool isWeb = false;
bool get isAndroid => Platform.isAndroid;
bool get isIOS => Platform.isIOS;

class LocalItem {
  final String name;
  final int size;
  final File file;
  LocalItem(this.file) : name = nameOf(file), size = file.statSync().size;
}

LocalItem webLocalItem(String name, int size) =>
    throw UnsupportedError('webLocalItem is only used on web');

Widget? buildLocalImage(
  LocalItem item, {
  int? cacheWidth,
  BoxFit? fit,
  Widget Function(BuildContext, Object, StackTrace?)? errorBuilder,
}) => Image.file(
  item.file,
  fit: fit,
  cacheWidth: cacheWidth,
  errorBuilder: errorBuilder,
);

void openInNewTab(String url) {}

class HostSession {
  Airly? _service;
  bool get supported => true;
  bool get isReady => _service != null;
  String? get link => _service?.link;
  int? get port => _service?.server?.port;
  String get pin => _service?.pin ?? '';
  String get fingerprint => _service?.fingerprint ?? '';
  String get folderPath => _service?.folder.path ?? '';
  bool get uploads => _service?.uploads ?? false;
  set uploads(bool v) {
    if (_service != null) _service!.uploads = v;
  }

  List<String> get events => _service?.events ?? const [];
  void clearEvents() => _service?.events.clear();
  void log(String s) => _service?.log(s);

  Map<String, Completer<bool>> get pending => _service?.pending ?? const {};
  Map<String, String> get guests => _service?.guests ?? const {};
  void revokeGuest(String token) => _service?.guests.remove(token);

  List<({String id, String title, double? ratio, String speed, FlowControl control})>
  get activeTransfers {
    final s = _service;
    if (s == null) return const [];
    return [
      for (final e in s.active.entries)
        (
          id: e.key,
          title: e.value.title,
          ratio: e.value.ratio,
          speed: e.value.speed,
          control: s.controls[e.key]!,
        ),
    ];
  }

  List<LocalItem> get sharedFiles =>
      _service?.files.values.map(LocalItem.new).toList() ?? const [];

  List<LocalItem> get receivedFiles =>
      _service?.received.map(LocalItem.new).toList() ?? const [];

  Future<void> init(void Function() onChanged) async {
    final root = Platform.isAndroid || Platform.isIOS
        ? await getApplicationDocumentsDirectory()
        : await getDownloadsDirectory() ??
              await getApplicationDocumentsDirectory();
    final dir = await Directory('${root.path}/Airly').create(recursive: true);
    final image = await rootBundle.load('assets/branding/airly.png');
    _service = Airly(dir, onChanged)
      ..icon = image.buffer.asUint8List(
        image.offsetInBytes,
        image.lengthInBytes,
      );
    await loadInbox();
  }

  Future<List<String>> listIps() async => [
    for (final n in await NetworkInterface.list(type: InternetAddressType.IPv4))
      for (final a in n.addresses) a.address,
  ];

  Future<void> start(String ip) => _service!.start(ip);
  Future<void> stop() async => _service?.stop();

  Future<void> loadInbox() async {
    final s = _service!;
    final listing = await s.folder
        .list(followLinks: false)
        .where((f) => f is File && !nameOf(f).startsWith('.'))
        .cast<File>()
        .toList();
    listing.sort(
      (a, b) => b.statSync().modified.compareTo(a.statSync().modified),
    );
    s.received
      ..clear()
      ..addAll(listing);
  }

  void addFile(File file) {
    final files = _service!.files;
    if (!files.values.any((f) => f.path == file.path)) files[nonce()] = file;
  }

  void addXFile(XFile xfile) => addFile(File(xfile.path));

  void addLocalItem(LocalItem item) => addFile(item.file);

  void removeSharedItem(LocalItem item) {
    _service!.files.removeWhere((_, file) => file == item.file);
  }

  void clearSharedFiles() {
    _service?.files.clear();
  }

  Future<void> exportAndroidCopy(LocalItem item) async {
    await const MethodChannel(
      'airly/export',
    ).invokeMethod<bool>('save', item.file.path);
  }

  Future<List<XFile>> pickFolders(void Function(String) onStatus) async {
    final uri = await FilePicker.pickDirectory();
    if (uri == null) return const [];
    if (Platform.isAndroid && uri.scheme == 'content') {
      onStatus('Packing folder');
      final path = await const MethodChannel(
        'airly/folder',
      ).invokeMethod<String>('pack', uri.toString());
      return path == null ? const [] : [XFile(path)];
    }
    return [XFile(uri.toFilePath())];
  }

  Future<List<XFile>> prepareXFiles(
    Iterable<XFile> input,
    void Function(String) onStatus,
  ) async {
    final out = <XFile>[];
    for (final item in input) {
      if (await Directory(item.path).exists()) {
        onStatus('Packing folder · hidden files and links excluded');
        final zip = await pack(item.path, (await getTemporaryDirectory()).path);
        out.add(XFile(zip.path));
      } else {
        out.add(item);
      }
    }
    return out;
  }
}

class PeerSession {
  HttpClient _client = HttpClient()
    ..connectionTimeout = const Duration(seconds: 8);

  Future<Uri> join(
    Uri uri,
    Future<String?> Function(String? fingerprint) promptPin,
    void Function(String task) onStatus,
  ) async {
    final socket = await SecureSocket.connect(
      uri.host,
      uri.port,
      context: SecurityContext(withTrustedRoots: false),
      onBadCertificate: (_) => true,
      timeout: const Duration(seconds: 8),
    );
    final hash = digest(socket.peerCertificate!.der);
    socket.destroy();
    final code = await promptPin(hash);
    if (code == null) throw const _CancelledJoin();
    if (code.length != 6) throw const FormatException('Enter six digits.');
    _client.close(force: true);
    _client = pinned(hash);
    onStatus('Waiting for approval on the host…');
    final req = await _client.postUrl(Uri.parse('${uri.origin}/pair'));
    req.followRedirects = false;
    req.contentLength = 6;
    req.write(code);
    final res = await req.close().timeout(const Duration(seconds: 65));
    if (res.statusCode != 200) {
      await res.drain<void>();
      throw Exception('Pairing failed. Check PIN and host approval.');
    }
    final token = await utf8.decoder.bind(res).join();
    if (!RegExp(r'^[A-Za-z0-9_-]{24}$').hasMatch(token)) {
      throw const FormatException('Invalid session');
    }
    return Uri.parse('${uri.origin}/$token/');
  }

  Future<HttpClientResponse> _request(
    Uri peer,
    String path, {
    File? file,
    void Function(double? progress, String speed)? onProgress,
    FlowControl? flow,
  }) async {
    final req = await _client.openUrl(
      file == null ? 'GET' : 'PUT',
      peer.resolve(path),
    );
    req.followRedirects = false;
    if (file != null) {
      req.contentLength = await file.length();
      await req.addStream(
        _track(file.openRead(), req.contentLength, onProgress!, flow!),
      );
    }
    final response = await req.close();
    if (response.statusCode != 200) {
      await response.drain<void>();
      throw Exception('Check the session link and upload permissions.');
    }
    return response;
  }

  Stream<List<int>> _track(
    Stream<List<int>> data,
    int total,
    void Function(double? progress, String speed) onProgress,
    FlowControl control,
  ) async* {
    int bytes = 0;
    final elapsed = Stopwatch()..start();
    final watch = Stopwatch()..start();
    await for (final chunk in data) {
      await control.check();
      bytes += chunk.length;
      if (total > 0 && (watch.elapsedMilliseconds > 100 || bytes == total)) {
        onProgress(
          bytes / total,
          '${size(bytes)} of ${size(total)} · ${size(bytes * 1000 ~/ (elapsed.elapsedMilliseconds + 1))}/s',
        );
        watch.reset();
      }
      yield chunk;
    }
  }

  Future<Map<String, dynamic>> readList(Uri peer) async {
    final res = await _request(peer, 'list');
    return Map<String, dynamic>.from(
      jsonDecode(await utf8.decoder.bind(res).join()) as Map,
    );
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
    if (name.startsWith('.') ||
        name.isEmpty ||
        RegExp(r'[\\/:*?"<>|\x00-\x1f]').hasMatch(name)) {
      throw const FormatException('Invalid file name');
    }
    final dir = hostSession._service!.folder.path;
    final tmp = File('$dir/.${nonce()}.part');
    try {
      final res = await _request(peer, Uri.encodeComponent(f['id']));
      await _track(res, res.contentLength, onProgress, flow).pipe(tmp.openWrite());
      var dest = File('$dir/$name');
      if (await dest.exists()) dest = File('$dir/${nonce()}-$name');
      await tmp.rename(dest.path);
      handled.add(f['id']);
      hostSession._service!.received.insert(0, dest);
      hostSession.log('Saved · ${nameOf(dest)}');
    } finally {
      if (await tmp.exists()) await tmp.delete();
    }
  }

  Future<void> uploadXFile(
    Uri peer,
    XFile xfile,
    HostSession hostSession,
    void Function(double? progress, String speed) onProgress,
    FlowControl flow,
  ) async {
    final file = File(xfile.path);
    if (!await file.exists()) {
      throw const FileSystemException('This file is unavailable');
    }
    final filename = nameOf(file);
    final response = await _request(
      peer,
      'upload?name=${Uri.encodeQueryComponent(filename)}',
      file: file,
      onProgress: onProgress,
      flow: flow,
    );
    await response.drain<void>();
    hostSession.log('Sent · $filename');
  }

  void close() => _client.close(force: true);
}

class _CancelledJoin implements Exception {
  const _CancelledJoin();
}

bool isCancelledJoin(Object e) => e is _CancelledJoin;
