import 'package:desktop_drop/desktop_drop.dart';
import 'package:file_picker/file_picker.dart' show FilePicker;
import 'nearby.dart';
import 'security.dart';
import 'folders.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:file_selector/file_selector.dart';
import 'package:path_provider/path_provider.dart';
import 'package:qr_flutter/qr_flutter.dart';

import 'transfer.dart';

const ink = Color(0xff24232c),
    accent = Color(0xff5943bb),
    tint = Color(0xffe8e3ff);
final theme = ValueNotifier(ThemeMode.system);
void main() => runApp(
  ValueListenableBuilder<ThemeMode>(
    valueListenable: theme,
    builder: (_, mode, child) => MaterialApp(
      themeMode: mode,
      darkTheme: ThemeData(
        brightness: Brightness.dark,
        scaffoldBackgroundColor: const Color(0xff19181d),
        colorScheme: ColorScheme.fromSeed(
          seedColor: accent,
          brightness: Brightness.dark,
        ),
        filledButtonTheme: FilledButtonThemeData(
          style: FilledButton.styleFrom(minimumSize: const Size(48, 52)),
        ),
        inputDecorationTheme: InputDecorationTheme(
          border: OutlineInputBorder(borderRadius: BorderRadius.circular(16)),
        ),
      ),
      debugShowCheckedModeBanner: false,
      title: 'Airly',
      theme: ThemeData(
        scaffoldBackgroundColor: const Color(0xfffaf8f2),
        colorScheme: ColorScheme.fromSeed(seedColor: accent),
        filledButtonTheme: FilledButtonThemeData(
          style: FilledButton.styleFrom(
            backgroundColor: ink,
            minimumSize: const Size(48, 52),
          ),
        ),
        inputDecorationTheme: InputDecorationTheme(
          border: OutlineInputBorder(borderRadius: BorderRadius.circular(16)),
        ),
      ),
      home: const Home(),
    ),
  ),
);

class Home extends StatefulWidget {
  const Home({super.key});
  @override
  State<Home> createState() => _Home();
}

class _Home extends State<Home> {
  Airly? service;
  final address = TextEditingController();
  late final nearby = Nearby(update);
  FlowControl? flow;
  bool dragging = false;
  var client = HttpClient()..connectionTimeout = const Duration(seconds: 8);
  List<String> ips = [];
  String? ip;
  bool host = true, busy = false, allowed = false;
  List remote = [];
  Uri? peer;
  String? error;
  String task = '';
  String filter = '';
  bool inbox = false;
  String speed = '';
  Future<void> loadInbox() async {
    final s = service!;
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
    update();
  }

  void add(File file) {
    final files = service!.files;
    if (!files.values.any((f) => f.path == file.path)) files[nonce()] = file;
  }

  double? progress;
  void update() {
    if (mounted) setState(() {});
  }

  @override
  void initState() {
    super.initState();
    init();
  }

  Future<void> init() async {
    try {
      final root = Platform.isAndroid || Platform.isIOS
          ? await getApplicationDocumentsDirectory()
          : await getDownloadsDirectory() ??
                await getApplicationDocumentsDirectory();
      final dir = await Directory('${root.path}/Airly').create(recursive: true);
      final image = await rootBundle.load('assets/branding/airly.png');
      service = Airly(dir, update)
        ..icon = image.buffer.asUint8List(
          image.offsetInBytes,
          image.lengthInBytes,
        );
      await networks();
      await loadInbox();
    } catch (e) {
      error = e.toString();
      update();
    }
  }

  Future<void> networks() async {
    ips = [
      for (final n in await NetworkInterface.list(
        type: InternetAddressType.IPv4,
      ))
        for (final a in n.addresses) a.address,
    ];
    ip = ips.firstOrNull;
    update();
  }

  @override
  void dispose() {
    watcher?.cancel();
    nearby.close();
    flow?.cancel();
    service?.stop();
    client.close(force: true);
    address.dispose();
    super.dispose();
  }

  Future<void> run(String title, Future<void> Function() action) async {
    if (busy) return;
    busy = true;
    task = title;
    error = null;
    update();
    try {
      await action();
    } catch (e) {
      error = e.toString();
    } finally {
      flow = null;
      busy = false;
      progress = null;
      speed = '';
      update();
    }
  }

  Future<HttpClientResponse> request(String path, [File? file]) async {
    final req = await client.openUrl(
      file == null ? 'GET' : 'PUT',
      peer!.resolve(path),
    );
    req.followRedirects = false;
    if (file != null) {
      req.contentLength = await file.length();
      await req.addStream(track(file.openRead(), req.contentLength));
    }
    final response = await req.close();
    if (response.statusCode != 200) {
      await response.drain<void>();
      throw Exception('Check the session link and upload permissions.');
    }
    return response;
  }

  Stream<List<int>> track(Stream<List<int>> data, int total) async* {
    final control = flow = FlowControl();
    int bytes = 0;
    update();
    final elapsed = Stopwatch()..start();
    final watch = Stopwatch()..start();
    await for (final chunk in data) {
      await control.check();
      bytes += chunk.length;
      if (total > 0 && (watch.elapsedMilliseconds > 100 || bytes == total)) {
        progress = bytes / total;
        speed =
            '${size(bytes)} of ${size(total)} · ${size(bytes * 1000 ~/ (elapsed.elapsedMilliseconds + 1))}/s';
        update();
        watch.reset();
      }
      yield chunk;
    }
  }

  Timer? watcher;
  bool autoReceive = false, polling = false, reconnecting = false;
  final handled = <String>{};
  Future<void> syncFiles() async {
    final source = peer;
    if (source == null || busy || host || polling || !mounted) return;
    polling = true;
    try {
      final data = await readList().timeout(const Duration(seconds: 8));
      if (!mounted || source != peer || busy || host) return;
      if (reconnecting ||
          allowed != (data['uploads'] == true) ||
          jsonEncode(remote) != jsonEncode(data['files'])) {
        reconnecting = false;
        remote = data['files'];
        allowed = data['uploads'] == true;
        if (remote.isEmpty) filter = '';
        update();
      }
      if (autoReceive) {
        for (final f in remote) {
          if (!autoReceive || source != peer || host || !mounted) break;
          if (handled.contains(f['id'])) continue;
          await run('Receiving ${f["name"]}', () async {
            try {
              await save(f);
            } catch (_) {
              autoReceive = false;
              rethrow;
            }
          });
        }
      }
    } catch (_) {
      if (source == peer) {
        reconnecting = true;
        update();
      }
    } finally {
      polling = false;
    }
  }

  Future<Map> readList() async =>
      jsonDecode(await utf8.decoder.bind(await request('list')).join());
  Future<void> join() async {
    final raw = address.text.trim();
    final uri = Uri.parse(raw.endsWith('/') ? raw : '$raw/');
    if (uri.scheme != 'https' ||
        InternetAddress.tryParse(uri.host) == null ||
        !uri.hasPort ||
        uri.userInfo.isNotEmpty) {
      throw const FormatException('Use the HTTPS address shown on the host.');
    }
    final socket = await SecureSocket.connect(
      uri.host,
      uri.port,
      context: SecurityContext(withTrustedRoots: false),
      onBadCertificate: (_) => true,
      timeout: const Duration(seconds: 8),
    );
    final hash = digest(socket.peerCertificate!.der);
    socket.destroy();
    if (!mounted) return;
    String code = '';
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Verify host'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                'Check that this code matches the host before entering its PIN.',
              ),
              SelectableText(
                shortCode(hash),
                style: const TextStyle(fontWeight: FontWeight.bold),
              ),
              const SizedBox(height: 18),
              TextField(
                autofocus: true,
                keyboardType: TextInputType.number,
                inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                obscureText: true,
                maxLength: 6,
                decoration: const InputDecoration(labelText: 'Session PIN'),
                onChanged: (v) => code = v,
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Pair'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    if (code.length != 6) throw const FormatException('Enter six digits.');
    client.close(force: true);
    client = pinned(hash);
    task = 'Waiting for approval on the host…';
    update();
    final req = await client.postUrl(Uri.parse('${uri.origin}/pair'));
    req.followRedirects = false;
    req.contentLength = 6;
    req.write(code);
    final res = await req.close().timeout(const Duration(seconds: 65));
    if (res.statusCode != 200) {
      await res.drain<void>();
      throw Exception('Pairing failed. Check PIN and host approval.');
    }
    final token = await utf8.decoder.bind(res).join();
    if (!RegExp(r'^[A-Za-z0-9_-]{24}$').hasMatch(token))
      throw const FormatException('Invalid session');
    peer = Uri.parse('${uri.origin}/$token/');
    filter = '';
    handled.clear();
    autoReceive = false;
    reconnecting = false;
    try {
      final data = await readList().timeout(const Duration(seconds: 8));
      remote = data['files'];
      allowed = data['uploads'] == true;
      watcher?.cancel();
      watcher = Timer.periodic(const Duration(seconds: 2), (_) => syncFiles());
    } catch (_) {
      peer = null;
      rethrow;
    }
  }

  Future<void> pick() async {
    final result = await openFiles();
    await acceptPaths(result.map((e) => e.path));
  }

  Future<void> folder() async {
    final uri = await FilePicker.pickDirectory();
    if (uri == null) return;
    if (Platform.isAndroid && uri.scheme == 'content') {
      task = 'Packing folder';
      update();
      final path = await const MethodChannel(
        'airly/folder',
      ).invokeMethod<String>('pack', uri.toString());
      if (path != null) await acceptPaths([path]);
    } else {
      await acceptPaths([uri.toFilePath()]);
    }
  }

  Future<void> acceptPaths(Iterable<String> paths) async {
    for (final path in paths) {
      File f = File(path);
      if (await Directory(path).exists()) {
        task = 'Packing folder · hidden files and links excluded';
        update();
        f = await pack(path, (await getTemporaryDirectory()).path);
      }
      if (!await f.exists())
        throw const FileSystemException('This file is unavailable');
      final filename = nameOf(f);
      if (host) {
        add(f);
      } else {
        task = 'Sending ${filename}';
        progress = 0;
        update();
        final response = await request(
          'upload?name=${Uri.encodeQueryComponent(filename)}',
          f,
        );
        await response.drain<void>();
        service!.log('Sent · ${filename}');
      }
    }
  }

  Future<void> save(Map f) async {
    final name = f['name'] as String;
    if (name.startsWith('.') ||
        name.isEmpty ||
        RegExp(r'[\\/:*?"<>|\x00-\x1f]').hasMatch(name))
      throw const FormatException('Invalid file name');
    final dir = service!.folder.path;
    final tmp = File('$dir/.${nonce()}.part');
    try {
      final res = await request(Uri.encodeComponent(f['id']));
      await track(res, res.contentLength).pipe(tmp.openWrite());
      var dest = File('$dir/$name');
      if (await dest.exists()) dest = File('$dir/${nonce()}-$name');
      await tmp.rename(dest.path);
      handled.add(f['id']);
      service!.received.insert(0, dest);
      service!.log('Saved · ${nameOf(dest)}');
    } finally {
      if (await tmp.exists()) await tmp.delete();
    }
  }

  Widget heading(String label) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 16),
    child: Text(
      label,
      style: const TextStyle(
        fontSize: 22,
        fontWeight: FontWeight.w700,
        letterSpacing: -.7,
      ),
    ),
  );
  bool imageFile(String n) =>
      RegExp(r'\.(png|jpe?g|webp|gif|bmp)$', caseSensitive: false).hasMatch(n);
  Widget preview(String name, File? file) {
    final ext = name.split('.').last.toLowerCase();
    final icon = imageFile(name)
        ? Icons.landscape_outlined
        : switch (ext) {
            'mp4' || 'mov' || 'mkv' => Icons.movie_outlined,
            'wav' || 'mp3' || 'flac' => Icons.music_note_rounded,
            'pdf' => Icons.picture_as_pdf_outlined,
            'zip' || 'rar' || 'gz' => Icons.folder_zip_outlined,
            _ => Icons.description_outlined,
          };
    final fallback = Icon(icon, color: accent);
    return Container(
      width: 48,
      height: 48,
      clipBehavior: Clip.antiAlias,
      decoration: BoxDecoration(
        color: tint,
        borderRadius: BorderRadius.circular(13),
      ),
      child: file != null && imageFile(name)
          ? Image.file(
              file,
              fit: BoxFit.cover,
              cacheWidth: 128,
              errorBuilder: (_, __, ___) => fallback,
            )
          : fallback,
    );
  }

  Widget row(String name, int bytes, VoidCallback onTap, {File? file}) =>
      ListTile(
        contentPadding: EdgeInsets.zero,
        leading: preview(name, file),
        onTap: file != null && imageFile(name)
            ? () => showDialog<void>(
                context: context,
                builder: (ctx) => Dialog(
                  child: Stack(
                    children: [
                      InteractiveViewer(
                        child: Image.file(
                          file,
                          cacheWidth: 1600,
                          errorBuilder: (_, __, ___) => const Padding(
                            padding: EdgeInsets.all(40),
                            child: Text('Preview unavailable'),
                          ),
                        ),
                      ),
                      Positioned(
                        right: 4,
                        top: 4,
                        child: IconButton.filled(
                          tooltip: 'Close',
                          onPressed: () => Navigator.pop(ctx),
                          icon: const Icon(Icons.close),
                        ),
                      ),
                    ],
                  ),
                ),
              )
            : null,
        title: Text(name, maxLines: 1, overflow: TextOverflow.ellipsis),
        subtitle: Text(bytes < 0 ? 'File unavailable' : size(bytes)),
        trailing: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (inbox && Platform.isAndroid && file != null)
              IconButton(
                tooltip: 'Save a copy',
                icon: const Icon(Icons.save_alt),
                onPressed: busy
                    ? null
                    : () => run('Exporting', () async {
                        await const MethodChannel(
                          'airly/export',
                        ).invokeMethod<bool>('save', file.path);
                      }),
              ),
            IconButton(
              tooltip: inbox
                  ? 'Add to shared files'
                  : host
                  ? 'Remove'
                  : 'Save',
              onPressed: busy || bytes < 0 && inbox ? null : onTap,
              icon: Icon(
                inbox
                    ? Icons.add_circle_outline
                    : host
                    ? Icons.close
                    : Icons.download_outlined,
              ),
            ),
          ],
        ),
      );
  Widget artwork() => SizedBox(
    height: 112,
    child: Center(
      child: Stack(
        alignment: Alignment.center,
        children: [
          for (final i in [-1, 1, 0])
            Transform.translate(
              offset: Offset(i * 52.0, i == 0 ? -6 : 6),
              child: Transform.rotate(
                angle: i * .22,
                child: Container(
                  width: 72,
                  height: 86,
                  decoration: BoxDecoration(
                    color: [
                      const Color(0xffffdda8),
                      ink,
                      const Color(0xffc9bcff),
                    ][i + 1],
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(color: Colors.white, width: 2),
                    boxShadow: const [
                      BoxShadow(
                        color: Color(0x18000000),
                        blurRadius: 8,
                        offset: Offset(0, 5),
                      ),
                    ],
                  ),
                  child: Icon(
                    [
                      Icons.music_note_rounded,
                      Icons.add_rounded,
                      Icons.image_outlined,
                    ][i + 1],
                    size: 34,
                    color: i == 0 ? Colors.white : ink,
                  ),
                ),
              ),
            ),
        ],
      ),
    ),
  );
  Widget controls(FlowControl c) => Wrap(
    children: [
      IconButton(
        tooltip: c.paused ? 'Resume' : 'Pause',
        icon: Icon(c.paused ? Icons.play_arrow_rounded : Icons.pause_rounded),
        onPressed: () => setState(c.toggle),
      ),
      IconButton(
        tooltip: 'Cancel transfer',
        icon: const Icon(Icons.stop_circle_outlined),
        onPressed: () => setState(c.cancel),
      ),
    ],
  );
  Widget addButton() => Wrap(
    spacing: 8,
    runSpacing: 8,
    alignment: WrapAlignment.center,
    children: [
      FilledButton.icon(
        onPressed: busy || service == null
            ? null
            : () => run('Choosing files', pick),
        icon: Icon(host ? Icons.add : Icons.upload),
        label: Text(host ? 'Add files' : 'Send to host'),
      ),
      OutlinedButton.icon(
        onPressed: busy || service == null
            ? null
            : () => run('Choosing folder', folder),
        icon: const Icon(Icons.create_new_folder_outlined),
        label: const Text('Folder ZIP'),
      ),
    ],
  );
  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    final violet = dark ? const Color(0xffc9bcff) : accent;
    final s = service;
    final link = s?.link;
    final wide = MediaQuery.sizeOf(context).width >= 820;
    final panel = Material(
      color: dark ? const Color(0xff332e49) : tint,
      borderRadius: BorderRadius.circular(30),
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (host) ...[
              if (link == null) ...[
                Align(
                  alignment: Alignment.centerLeft,
                  child: Icon(
                    Icons.wifi_tethering_rounded,
                    size: 60,
                    color: violet,
                  ),
                ),
                heading('Start a session'),
                const Text(
                  'Connect both devices to the same Wi-Fi or hotspot. Keep Airly open while sharing.',
                ),
                Row(
                  children: [
                    Expanded(
                      child: ip == null
                          ? const Text('No local IPv4 address')
                          : DropdownButton<String>(
                              value: ip,
                              isExpanded: true,
                              items: [
                                for (final a in ips)
                                  DropdownMenuItem(value: a, child: Text(a)),
                              ],
                              onChanged: (v) => setState(() => ip = v),
                            ),
                    ),
                    IconButton(
                      tooltip: 'Refresh networks',
                      onPressed: () => run('Checking network', networks),
                      icon: const Icon(Icons.refresh),
                    ),
                  ],
                ),
                const SizedBox(height: 16),
                FilledButton.icon(
                  onPressed: busy || ip == null
                      ? null
                      : () => run('Creating an encrypted session…', () async {
                          await s!.start(ip!);
                          await nearby.advertise(s.server!.port);
                        }),
                  icon: const Icon(Icons.link),
                  label: const Text('Start secure session'),
                ),
              ] else ...[
                Text(
                  '●   Encrypted session',
                  style: TextStyle(color: violet, fontWeight: FontWeight.bold),
                ),
                const SizedBox(height: 10),
                Text(
                  'PIN   ${s!.pin}',
                  style: const TextStyle(
                    fontSize: 28,
                    fontWeight: FontWeight.bold,
                    letterSpacing: 2,
                  ),
                ),
                SelectableText('Verify  ${shortCode(s.fingerprint)}'),
                for (final entry in s.pending.entries) ...[
                  Text('Allow ${entry.key} to connect?'),
                  Wrap(
                    children: [
                      FilledButton(
                        onPressed: () {
                          if (!entry.value.isCompleted)
                            entry.value.complete(true);
                        },
                        child: const Text('Allow'),
                      ),
                      TextButton(
                        onPressed: () {
                          if (!entry.value.isCompleted)
                            entry.value.complete(false);
                        },
                        child: const Text('Deny'),
                      ),
                    ],
                  ),
                ],
                for (final g in s.guests.entries)
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    leading: const Icon(Icons.devices),
                    title: Text(g.value),
                    trailing: IconButton(
                      tooltip: 'Revoke access',
                      icon: const Icon(Icons.link_off),
                      onPressed: () => setState(() => s.guests.remove(g.key)),
                    ),
                  ),
                Center(
                  child: Padding(
                    padding: const EdgeInsets.symmetric(vertical: 16),
                    child: QrImageView(
                      data: link,
                      size: 196,
                      backgroundColor: Colors.white,
                    ),
                  ),
                ),
                const Text('Scan with a camera or open in a browser.'),
                SelectableText(
                  link,
                  style: const TextStyle(fontWeight: FontWeight.bold),
                ),
                TextButton.icon(
                  onPressed: () async {
                    await Clipboard.setData(ClipboardData(text: link));
                    if (context.mounted)
                      ScaffoldMessenger.of(context).showSnackBar(
                        const SnackBar(content: Text('Link copied')),
                      );
                  },
                  icon: const Icon(Icons.copy),
                  label: const Text('Copy link'),
                ),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Allow uploads'),
                  value: s.uploads,
                  onChanged: (v) => setState(() => s.uploads = v),
                ),
                FilledButton(
                  onPressed: () async {
                    await nearby.close();
                    await s.stop();
                  },
                  child: const Text('End session'),
                ),
              ],
            ] else ...[
              heading(
                peer == null
                    ? 'Join a session'
                    : reconnecting
                    ? 'Reconnecting…'
                    : 'Connected',
              ),
              if (peer == null) ...[
                Row(
                  children: [
                    const Expanded(child: Text('Nearby hosts')),
                    IconButton(
                      tooltip: 'Search again',
                      icon: const Icon(Icons.refresh),
                      onPressed: () async {
                        await nearby.close();
                        await nearby.browse();
                      },
                    ),
                  ],
                ),
                if (nearby.hosts.isEmpty)
                  const Text('Looking for Airly on this network…'),
                for (final entry in nearby.hosts.entries)
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    leading: const Icon(Icons.devices_rounded),
                    title: Text(entry.value, overflow: TextOverflow.ellipsis),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: busy
                        ? null
                        : () {
                            address.text = entry.value;
                            run('Connecting', join);
                          },
                  ),
                const SizedBox(height: 16),
                TextField(
                  controller: address,
                  enabled: !busy,
                  onSubmitted: (_) => run('Connecting', join),
                  decoration: InputDecoration(
                    labelText: 'Full Airly link',
                    suffixIcon: IconButton(
                      tooltip: 'Paste link',
                      icon: const Icon(Icons.content_paste_rounded),
                      onPressed: () async {
                        final value = await Clipboard.getData('text/plain');
                        if (mounted && value?.text != null)
                          address.text = value!.text!;
                      },
                    ),
                  ),
                  keyboardType: TextInputType.url,
                ),
                const SizedBox(height: 16),
                FilledButton(
                  onPressed: busy ? null : () => run('Connecting', join),
                  child: const Text('Connect'),
                ),
              ] else ...[
                Text(peer!.authority),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Auto-receive'),
                  subtitle: const Text(
                    'Save current and new files to Inbox while in Join. Only enable for a trusted host.',
                  ),
                  value: autoReceive,
                  onChanged: (v) {
                    setState(() => autoReceive = v);
                    if (v) syncFiles();
                  },
                ),
                if (autoReceive)
                  const Text('Turn off to stop after the current file.'),
              ],
              if (peer != null)
                TextButton(
                  onPressed: busy
                      ? null
                      : () => setState(() {
                          watcher?.cancel();
                          autoReceive = false;
                          peer = null;
                          remote = [];
                          filter = '';
                          allowed = false;
                          address.clear();
                        }),
                  child: const Text('Disconnect'),
                ),
            ],
            const SizedBox(height: 16),
            if (nearby.issue != null) Text(nearby.issue!),
            const Text(
              'TLS with a local certificate. Compare the verification code in Airly. Browsers may show a certificate warning.',
              style: TextStyle(fontSize: 13),
            ),
          ],
        ),
      ),
    );
    final local = inbox
        ? s?.received.toList() ?? <File>[]
        : s?.files.values.toList() ?? <File>[];
    final count = inbox || host ? local.length : remote.length;
    final total = inbox || host
        ? local.fold<int>(
            0,
            (sum, f) =>
                sum + f.statSync().size.clamp(0, 0x7fffffffffffffff).toInt(),
          )
        : remote.fold<int>(0, (sum, f) => sum + (f['size'] as int));
    bool matches(String name) =>
        name.toLowerCase().contains(filter.toLowerCase());
    final visible = remote.where((f) => matches(f['name'])).toList();
    final content = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (busy) ...[
          Text(task),
          LinearProgressIndicator(value: progress),
          Text(speed),
          if (flow != null) controls(flow!),
        ],
        if (s != null)
          for (final t in s.active.entries) ...[
            Text(t.value.title),
            LinearProgressIndicator(value: t.value.ratio),
            Text(t.value.speed),
            controls(s.controls[t.key]!),
          ],
        if (error != null)
          SelectableText(error!, style: const TextStyle(color: Colors.red)),
        Row(
          children: [
            Expanded(
              child: Text(
                inbox
                    ? 'Inbox'
                    : host
                    ? 'Shared files'
                    : 'Available files',
                style: const TextStyle(
                  fontSize: 32,
                  fontWeight: FontWeight.w800,
                  letterSpacing: -1.2,
                ),
              ),
            ),
            if (inbox)
              IconButton(
                tooltip: 'Refresh inbox',
                onPressed: busy ? null : () => run('Refreshing', loadInbox),
                icon: const Icon(Icons.refresh),
              ),
            if (count > 0 && host && !inbox)
              TextButton(
                onPressed: busy
                    ? null
                    : () => setState(() {
                        s!.files.clear();
                        filter = '';
                      }),
                child: const Text('Unshare all'),
              ),
          ],
        ),
        const SizedBox(height: 6),
        Text(
          '$count ${count == 1 ? "file" : "files"}  ·  ${size(total)}',
          style: TextStyle(
            color: dark ? Colors.white70 : const Color(0xff605e69),
          ),
        ),
        const SizedBox(height: 20),
        if (count == 0)
          Container(
            padding: const EdgeInsets.all(22),
            decoration: BoxDecoration(
              color: Theme.of(context).colorScheme.surface,
              borderRadius: BorderRadius.circular(26),
            ),
            child: Column(
              children: [
                if (host && !inbox)
                  artwork()
                else
                  Icon(
                    inbox ? Icons.inbox_outlined : Icons.devices_rounded,
                    size: 52,
                    color: violet,
                  ),
                const SizedBox(height: 16),
                Text(
                  inbox
                      ? 'Received files will appear here.'
                      : host
                      ? 'Choose what to share'
                      : peer == null
                      ? 'Connect to see shared files.'
                      : 'Waiting for files',
                  style: const TextStyle(
                    fontSize: 20,
                    fontWeight: FontWeight.w700,
                  ),
                  textAlign: TextAlign.center,
                ),
                if (host && !inbox) ...[
                  const SizedBox(height: 6),
                  const Text(
                    'Drop files and folders here, or choose below',
                    textAlign: TextAlign.center,
                  ),
                ],
                const SizedBox(height: 18),
                if (!inbox && (host || allowed)) addButton(),
              ],
            ),
          ),
        if (count > 0) ...[
          if (!inbox)
            Wrap(
              spacing: 10,
              runSpacing: 8,
              children: [
                if (host || allowed) addButton(),
                if (!host)
                  OutlinedButton.icon(
                    onPressed: busy || visible.isEmpty
                        ? null
                        : () => run('Downloading', () async {
                            for (final f in visible) {
                              task = 'Saving ${f["name"]}';
                              progress = 0;
                              update();
                              await save(f);
                            }
                          }),
                    label: Text(filter.isEmpty ? 'Save all' : 'Save matches'),
                    icon: const Icon(Icons.download_rounded),
                  ),
              ],
            ),
          const SizedBox(height: 14),
          TextField(
            key: ValueKey((host, inbox)),
            decoration: InputDecoration(
              prefixIcon: Icon(Icons.search),
              hintText: 'Search files',
              filled: true,
              fillColor: Theme.of(context).colorScheme.surface,
              border: OutlineInputBorder(
                borderSide: BorderSide.none,
                borderRadius: BorderRadius.all(Radius.circular(16)),
              ),
            ),
            onChanged: (v) => setState(() => filter = v),
          ),
          if (host || inbox)
            for (final f in local.where((f) => matches(nameOf(f))))
              row(nameOf(f), f.statSync().size, () {
                if (inbox) {
                  setState(() {
                    add(f);
                    inbox = false;
                    host = true;
                    filter = '';
                  });
                } else {
                  setState(() {
                    s!.files.removeWhere((_, file) => file == f);
                    if (s.files.isEmpty) filter = '';
                  });
                }
              }, file: f),
          if (!host && !inbox)
            for (final f in visible)
              row(
                f['name'],
                f['size'],
                () => run('Saving ${f["name"]}', () => save(f)),
              ),
          if ((host || inbox)
              ? !local.any((f) => matches(nameOf(f)))
              : visible.isEmpty)
            const Padding(
              padding: EdgeInsets.all(16),
              child: Text('No matching files'),
            ),
        ],
        const SizedBox(height: 20),
        if (s != null) ...[
          if (inbox) SelectableText('Saved to ${s.folder.path}'),
          if (s.events.isNotEmpty)
            Row(
              children: [
                Expanded(child: heading('Activity')),
                TextButton(
                  onPressed: () => setState(s.events.clear),
                  child: const Text('Clear history'),
                ),
              ],
            ),
          for (final event in s.events)
            ListTile(contentPadding: EdgeInsets.zero, title: Text(event)),
        ],
      ],
    );
    return DropTarget(
      enable: !Platform.isIOS && !busy && !inbox && (host || allowed),
      onDragEntered: (_) => setState(() => dragging = true),
      onDragExited: (_) => setState(() => dragging = false),
      onDragDone: (d) {
        setState(() => dragging = false);
        run('Preparing files', () => acceptPaths(d.files.map((f) => f.path)));
      },
      child: Scaffold(
        backgroundColor: dragging
            ? (dark ? const Color(0xff332e49) : tint)
            : null,
        body: SafeArea(
          child: SingleChildScrollView(
            padding: EdgeInsets.all(wide ? 40 : 20),
            child: Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 1024),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        ClipRRect(
                          borderRadius: BorderRadius.circular(11),
                          child: Image.asset(
                            'assets/branding/airly.png',
                            width: 40,
                            height: 40,
                          ),
                        ),
                        SizedBox(width: 8),
                        Text(
                          'Airly',
                          style: TextStyle(
                            fontSize: 36,
                            fontWeight: FontWeight.w800,
                            letterSpacing: -1.6,
                          ),
                        ),
                        const Spacer(),
                        IconButton(
                          tooltip: dark ? 'Light mode' : 'Dark mode',
                          onPressed: () => theme.value = dark
                              ? ThemeMode.light
                              : ThemeMode.dark,
                          icon: Icon(
                            dark
                                ? Icons.light_mode_outlined
                                : Icons.dark_mode_outlined,
                          ),
                        ),
                        OutlinedButton.icon(
                          onPressed: busy || s == null
                              ? null
                              : () {
                                  setState(() {
                                    inbox = !inbox;
                                    filter = '';
                                  });
                                  if (inbox) run('Refreshing', loadInbox);
                                },
                          icon: Icon(
                            inbox ? Icons.arrow_back : Icons.inbox_outlined,
                          ),
                          label: Text(inbox ? 'Back' : 'Inbox'),
                        ),
                      ],
                    ),
                    const SizedBox(height: 24),
                    SegmentedButton<bool>(
                      style: ButtonStyle(
                        backgroundColor: WidgetStateProperty.resolveWith(
                          (states) => states.contains(WidgetState.selected)
                              ? ink
                              : Colors.transparent,
                        ),
                        foregroundColor: WidgetStateProperty.resolveWith(
                          (states) => states.contains(WidgetState.selected)
                              ? Colors.white
                              : dark
                              ? Colors.white
                              : ink,
                        ),
                      ),
                      segments: const [
                        ButtonSegment(value: true, label: Text('Host')),
                        ButtonSegment(value: false, label: Text('Join')),
                      ],
                      selected: {host},
                      onSelectionChanged: busy || link != null
                          ? null
                          : (v) => setState(() {
                              host = v.first;
                              if (host) {
                                nearby.close();
                                watcher?.cancel();
                                peer = null;
                                allowed = false;
                                remote = [];
                              } else {
                                nearby.browse();
                              }
                              if (host) autoReceive = false;
                              inbox = false;
                              filter = '';
                              error = null;
                            }),
                    ),
                    const SizedBox(height: 24),
                    if (wide)
                      Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Expanded(flex: 4, child: panel),
                          const SizedBox(width: 48),
                          Expanded(flex: 6, child: content),
                        ],
                      )
                    else ...[
                      if (!inbox) panel,
                      content,
                    ],
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
