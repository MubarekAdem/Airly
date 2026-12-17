import 'dart:async';
import 'dart:convert';

import 'package:desktop_drop/desktop_drop.dart';
import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:qr_flutter/qr_flutter.dart';

import 'bridge.dart';
import 'nearby.dart';
import 'security.dart';
import 'webrtc.dart';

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
  final service = HostSession();
  final peerClient = PeerSession();
  final address = TextEditingController();
  final rtcAnswer = TextEditingController();
  late final nearby = Nearby(update);
  late final rtcHost = WebRtcHost(update);
  late final rtcGuest = WebRtcGuest(_onRtcGuestChanged);
  FlowControl? flow;
  bool dragging = false;
  final Map<XFile, int> _webSizes = {};
  List<String> ips = [];
  String? ip;
  bool host = !isWeb, busy = false, allowed = false;
  List remote = [];
  Uri? peer;
  String? error;
  String task = '';
  String filter = '';
  bool inbox = false;
  String speed = '';

  Future<void> loadInbox() async {
    await service.loadInbox();
    update();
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
    if (isWeb) {
      final frag = Uri.base.fragment;
      final qOffer = Uri.base.queryParameters['offer'];
      if (frag.startsWith('join=')) {
        host = false;
        address.text = '${Uri.base.origin}${Uri.base.path}#$frag';
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) run('Connecting…', join);
        });
        return;
      }
      final rawOffer = frag.startsWith('offer=')
          ? Uri.decodeComponent(frag.substring(6))
          : qOffer;
      if (rawOffer != null && rawOffer.isNotEmpty) {
        host = false;
        address.text = rawOffer.startsWith('airly-offer:')
            ? rawOffer
            : 'airly-offer:$rawOffer';
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) run('Connecting', join);
        });
      }
      return;
    }
    try {
      await service.init(update);
      await networks();
      update();
    } catch (e) {
      error = e.toString();
      update();
    }
  }

  Future<void> networks() async {
    ips = await service.listIps();
    ip = ips.firstOrNull;
    update();
  }

  void _onRtcGuestChanged() {
    if (rtcGuest.connected) {
      remote = rtcGuest.files;
      allowed = rtcGuest.uploads;
      if (autoReceive) {
        for (final f in remote) {
          final id = f['id'] as String;
          if (!handled.contains(id)) {
            handled.add(id);
            rtcGuest.requestFile(id);
          }
        }
      }
    }
    update();
  }

  @override
  void dispose() {
    watcher?.cancel();
    nearby.close();
    flow?.cancel();
    service.stop();
    rtcHost.stop();
    rtcGuest.close();
    peerClient.close();
    address.dispose();
    rtcAnswer.dispose();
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

  Timer? watcher;
  bool autoReceive = false, polling = false, reconnecting = false;
  final handled = <String>{};
  Future<void> syncFiles() async {
    final source = peer;
    if (source == null || busy || host || polling || !mounted) return;
    polling = true;
    try {
      final data = await peerClient
          .readList(source)
          .timeout(const Duration(seconds: 8));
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

  Future<void> join() async {
    final raw = address.text.trim();
    if (isWeb && RegExp(r'^\d{6}$').hasMatch(raw)) {
      task = 'Connecting to host…';
      update();
      handled.clear();
      autoReceive = false;
      filter = '';
      remote = [];
      allowed = false;
      await rtcGuest.joinRoom(raw);
      return;
    }
    if (isWeb && raw.contains('#join=')) {
      final idx = raw.indexOf('#join=');
      final roomId = raw.substring(idx + 6).trim();
      task = 'Connecting to host…';
      update();
      handled.clear();
      autoReceive = false;
      filter = '';
      remote = [];
      allowed = false;
      await rtcGuest.joinRoom(roomId);
      return;
    }
    if (isWeb &&
        (raw.startsWith('airly-offer:') ||
            raw.contains('#offer=') ||
            raw.contains('?offer='))) {
      task = 'Connecting…';
      update();
      handled.clear();
      autoReceive = false;
      filter = '';
      remote = [];
      allowed = false;
      await rtcGuest.joinOffer(raw);
      return;
    }
    final uri = Uri.parse(raw.endsWith('/') ? raw : '$raw/');
    if (uri.scheme != 'https' ||
        uri.host.isEmpty ||
        !uri.hasPort ||
        uri.userInfo.isNotEmpty) {
      throw const FormatException('Use the HTTPS address shown on the host.');
    }
    try {
      final nextPeer = await peerClient.join(
        uri,
        (hash) async {
          if (!mounted) return null;
          String code = '';
          final ok = await showDialog<bool>(
            context: context,
            builder: (ctx) => AlertDialog(
              title: Text(hash == null ? 'Pair with host' : 'Verify host'),
              content: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      hash == null
                          ? 'Enter the six digits shown on the host, then approve this device there.'
                          : 'Check that this code matches the host before entering its PIN.',
                    ),
                    if (hash != null)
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
                      decoration: const InputDecoration(
                        labelText: 'Session PIN',
                      ),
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
          if (ok != true) return null;
          return code;
        },
        (status) {
          task = status;
          update();
        },
      );
      peer = nextPeer;
      filter = '';
      handled.clear();
      autoReceive = false;
      reconnecting = false;
      try {
        final data = await peerClient
            .readList(nextPeer)
            .timeout(const Duration(seconds: 8));
        remote = data['files'];
        allowed = data['uploads'] == true;
        watcher?.cancel();
        watcher = Timer.periodic(
          const Duration(seconds: 2),
          (_) => syncFiles(),
        );
      } catch (_) {
        peer = null;
        rethrow;
      }
    } catch (e) {
      if (isCancelledJoin(e)) return;
      rethrow;
    }
  }

  Future<void> pick() async {
    final result = await openFiles();
    await acceptXFiles(result);
  }

  Future<void> folder() async {
    final result = await service.pickFolders((s) {
      task = s;
      update();
    });
    if (result.isNotEmpty) await acceptXFiles(result);
  }

  Future<void> acceptXFiles(Iterable<XFile> input) async {
    final prepared = await service.prepareXFiles(input, (s) {
      task = s;
      update();
    });
    if (isWeb && host) {
      for (final xfile in prepared) {
        _webSizes[xfile] = await xfile.length();
      }
      rtcHost.addFiles(prepared);
      return;
    }
    for (final xfile in prepared) {
      if (host) {
        service.addXFile(xfile);
      } else if (rtcGuest.connected) {
        task = 'Sending ${xfile.name}';
        update();
        await rtcGuest.sendFile(xfile);
      } else {
        task = 'Sending ${xfile.name}';
        progress = 0;
        update();
        final control = flow = FlowControl();
        await peerClient.uploadXFile(
          peer!,
          xfile,
          service,
          (p, s) {
            progress = p;
            speed = s;
            update();
          },
          control,
        );
      }
    }
  }

  Future<void> save(Map f) async {
    if (rtcGuest.connected) {
      handled.add(f['id'] as String);
      rtcGuest.requestFile(f['id'] as String);
      return;
    }
    final control = flow = FlowControl();
    await peerClient.saveFile(
      peer!,
      f,
      service,
      (p, s) {
        progress = p;
        speed = s;
        update();
      },
      control,
      handled,
    );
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
  Widget preview(String name, LocalItem? item) {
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
    final img = item != null && imageFile(name)
        ? buildLocalImage(
            item,
            fit: BoxFit.cover,
            cacheWidth: 128,
            errorBuilder: (_, __, ___) => fallback,
          )
        : null;
    return Container(
      width: 48,
      height: 48,
      clipBehavior: Clip.antiAlias,
      decoration: BoxDecoration(
        color: tint,
        borderRadius: BorderRadius.circular(13),
      ),
      child: img ?? fallback,
    );
  }

  Widget row(String name, int bytes, VoidCallback onTap, {LocalItem? item}) =>
      ListTile(
        contentPadding: EdgeInsets.zero,
        leading: preview(name, item),
        onTap: item != null && imageFile(name) && !isWeb
            ? () => showDialog<void>(
                context: context,
                builder: (ctx) => Dialog(
                  child: Stack(
                    children: [
                      InteractiveViewer(
                        child:
                            buildLocalImage(
                              item,
                              cacheWidth: 1600,
                              errorBuilder: (_, __, ___) => const Padding(
                                padding: EdgeInsets.all(40),
                                child: Text('Preview unavailable'),
                              ),
                            ) ??
                            const SizedBox.shrink(),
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
            if (inbox && isAndroid && item != null)
              IconButton(
                tooltip: 'Save a copy',
                icon: const Icon(Icons.save_alt),
                onPressed: busy
                    ? null
                    : () => run(
                        'Exporting',
                        () => service.exportAndroidCopy(item),
                      ),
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
        onPressed: busy || !service.isReady
            ? null
            : () => run('Choosing files', pick),
        icon: Icon(host ? Icons.add : Icons.upload),
        label: Text(host ? 'Add files' : 'Send to host'),
      ),
      if (!isWeb)
        OutlinedButton.icon(
          onPressed: busy || !service.isReady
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
    final link = service.link;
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
              if (!service.supported) ...[
                if (!rtcHost.active) ...[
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
                  const SizedBox(height: 16),
                  FilledButton.icon(
                    onPressed: busy
                        ? null
                        : () => run('Starting session…', rtcHost.start),
                    icon: const Icon(Icons.link),
                    label: const Text('Start secure session'),
                  ),
                ] else ...[
                  Text(
                    rtcHost.connected ? '●   Connected' : '●   Session active',
                    style: TextStyle(color: violet, fontWeight: FontWeight.bold),
                  ),
                  if (!rtcHost.connected && rtcHost.offerCode != null) ...[
                    Builder(
                      builder: (context) {
                        final base = Uri.base;
                        final qrUrl = rtcHost.roomId != null
                            ? '${base.origin}${base.path}#join=${rtcHost.roomId}'
                            : '${base.origin}${base.path}#offer=${rtcHost.offerCode!.substring('airly-offer:'.length)}';
                        final isLocalhost =
                            base.host == 'localhost' ||
                            base.host == '127.0.0.1';
                        return Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            if (rtcHost.roomId != null) ...[
                              const SizedBox(height: 10),
                              Text(
                                'PIN   ${rtcHost.roomId}',
                                style: const TextStyle(
                                  fontSize: 28,
                                  fontWeight: FontWeight.bold,
                                  letterSpacing: 2,
                                ),
                              ),
                            ],
                            Center(
                              child: Padding(
                                padding: const EdgeInsets.symmetric(
                                  vertical: 16,
                                ),
                                child: QrImageView(
                                  data: qrUrl,
                                  size: 196,
                                  backgroundColor: Colors.white,
                                ),
                              ),
                            ),
                            const Text(
                              'Scan with a camera or enter this PIN on the other device.',
                            ),
                            SelectableText(
                              qrUrl,
                              style: const TextStyle(
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                            TextButton.icon(
                              onPressed: () async {
                                await Clipboard.setData(
                                  ClipboardData(text: qrUrl),
                                );
                                if (context.mounted) {
                                  ScaffoldMessenger.of(context).showSnackBar(
                                    const SnackBar(
                                      content: Text('Link copied'),
                                    ),
                                  );
                                }
                              },
                              icon: const Icon(Icons.copy),
                              label: const Text('Copy link'),
                            ),
                            if (isLocalhost)
                              const Padding(
                                padding: EdgeInsets.only(top: 4),
                                child: Text(
                                  'Open Airly using your device IP instead of localhost so another device can connect.',
                                  style: TextStyle(fontSize: 12),
                                ),
                              ),
                          ],
                        );
                      },
                    ),
                    if (rtcHost.roomId == null) ...[
                      const SizedBox(height: 12),
                      TextField(
                        controller: rtcAnswer,
                        enabled: !busy,
                        onChanged: (_) => setState(() {}),
                        decoration: InputDecoration(
                          labelText: 'Guest confirmation code',
                          suffixIcon: IconButton(
                            tooltip: 'Paste code',
                            icon: const Icon(Icons.content_paste_rounded),
                            onPressed: () async {
                              final value = await Clipboard.getData(
                                'text/plain',
                              );
                              if (mounted && value?.text != null) {
                                setState(() => rtcAnswer.text = value!.text!);
                              }
                            },
                          ),
                        ),
                      ),
                      const SizedBox(height: 12),
                      FilledButton(
                        onPressed: busy || rtcAnswer.text.trim().isEmpty
                            ? null
                            : () => run(
                                'Connecting…',
                                () => rtcHost.acceptAnswer(rtcAnswer.text),
                              ),
                        child: const Text('Connect device'),
                      ),
                    ],
                  ],
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: const Text('Allow uploads'),
                    value: rtcHost.uploads,
                    onChanged: (v) => setState(() => rtcHost.uploads = v),
                  ),
                  if (rtcHost.received.isNotEmpty) ...[
                    const SizedBox(height: 8),
                    const Text(
                      'Received from guest',
                      style: TextStyle(fontWeight: FontWeight.bold),
                    ),
                    for (final item in rtcHost.received)
                      ListTile(
                        contentPadding: EdgeInsets.zero,
                        title: Text(item.name, overflow: TextOverflow.ellipsis),
                        subtitle: Text(size(item.size)),
                        trailing: IconButton(
                          tooltip: 'Save',
                          icon: const Icon(Icons.download_outlined),
                          onPressed: () => rtcHost.downloadReceived(item),
                        ),
                      ),
                  ],
                  const SizedBox(height: 8),
                  FilledButton(
                    onPressed: () async {
                      rtcAnswer.clear();
                      await rtcHost.stop();
                    },
                    child: const Text('End session'),
                  ),
                ],
              ] else if (link == null) ...[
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
                          await service.start(ip!);
                          await nearby.advertise(service.port!);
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
                  'PIN   ${service.pin}',
                  style: const TextStyle(
                    fontSize: 28,
                    fontWeight: FontWeight.bold,
                    letterSpacing: 2,
                  ),
                ),
                SelectableText('Verify  ${shortCode(service.fingerprint)}'),
                for (final entry in service.pending.entries) ...[
                  Text('Allow ${entry.key} to connect?'),
                  Wrap(
                    children: [
                      FilledButton(
                        onPressed: () {
                          if (!entry.value.isCompleted) {
                            entry.value.complete(true);
                          }
                        },
                        child: const Text('Allow'),
                      ),
                      TextButton(
                        onPressed: () {
                          if (!entry.value.isCompleted) {
                            entry.value.complete(false);
                          }
                        },
                        child: const Text('Deny'),
                      ),
                    ],
                  ),
                ],
                for (final g in service.guests.entries)
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    leading: const Icon(Icons.devices),
                    title: Text(g.value),
                    trailing: IconButton(
                      tooltip: 'Revoke access',
                      icon: const Icon(Icons.link_off),
                      onPressed: () =>
                          setState(() => service.revokeGuest(g.key)),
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
                    if (context.mounted) {
                      ScaffoldMessenger.of(context).showSnackBar(
                        const SnackBar(content: Text('Link copied')),
                      );
                    }
                  },
                  icon: const Icon(Icons.copy),
                  label: const Text('Copy link'),
                ),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Allow uploads'),
                  value: service.uploads,
                  onChanged: (v) => setState(() => service.uploads = v),
                ),
                FilledButton(
                  onPressed: () async {
                    await nearby.close();
                    await service.stop();
                  },
                  child: const Text('End session'),
                ),
              ],
            ] else ...[
              heading(
                peer == null && !rtcGuest.connected
                    ? (rtcGuest.answerCode != null
                          ? 'Finish connecting'
                          : 'Join a session')
                    : reconnecting
                    ? 'Reconnecting…'
                    : 'Connected',
              ),
              if (peer == null && !rtcGuest.connected) ...[
                if (rtcGuest.answerCode != null) ...[
                  Center(
                    child: Padding(
                      padding: const EdgeInsets.symmetric(vertical: 16),
                      child: QrImageView(
                        data: rtcGuest.answerCode!,
                        size: 196,
                        backgroundColor: Colors.white,
                      ),
                    ),
                  ),
                  const Text(
                    'Share this confirmation code with the host to finish connecting.',
                  ),
                  TextButton.icon(
                    onPressed: () async {
                      await Clipboard.setData(
                        ClipboardData(text: rtcGuest.answerCode!),
                      );
                      if (context.mounted) {
                        ScaffoldMessenger.of(context).showSnackBar(
                          const SnackBar(content: Text('Code copied')),
                        );
                      }
                    },
                    icon: const Icon(Icons.copy),
                    label: const Text('Copy code'),
                  ),
                  TextButton(
                    onPressed: () => rtcGuest.close(),
                    child: const Text('Cancel'),
                  ),
                ] else ...[
                if (!isWeb) ...[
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
                ],
                TextField(
                  controller: address,
                  enabled: !busy,
                  onChanged: isWeb ? (_) => setState(() {}) : null,
                  onSubmitted: (_) => run('Connecting', join),
                  decoration: InputDecoration(
                    labelText: isWeb
                        ? 'PIN or session link'
                        : 'Full Airly link',
                    suffixIcon: IconButton(
                      tooltip: 'Paste link',
                      icon: const Icon(Icons.content_paste_rounded),
                      onPressed: () async {
                        final value = await Clipboard.getData('text/plain');
                        if (mounted && value?.text != null) {
                          setState(() => address.text = value!.text!);
                        }
                      },
                    ),
                  ),
                  keyboardType: TextInputType.url,
                ),
                if (isWeb && address.text.trim().startsWith('https://'))
                  Align(
                    alignment: Alignment.centerLeft,
                    child: TextButton.icon(
                      onPressed: () => openInNewTab(address.text.trim()),
                      icon: const Icon(Icons.open_in_new, size: 18),
                      label: const Text('Allow local certificate in new tab'),
                    ),
                  ),
                const SizedBox(height: 16),
                FilledButton(
                  onPressed: busy ? null : () => run('Connecting', join),
                  child: const Text('Connect'),
                ),
                ],
              ] else ...[
                Text(
                  rtcGuest.connected ? 'Connected to host' : peer!.authority,
                ),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Auto-receive'),
                  subtitle: Text(
                    isWeb
                        ? 'Download current and new files in this browser while connected. Only enable for a trusted host.'
                        : 'Save current and new files to Inbox while in Join. Only enable for a trusted host.',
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
              if (peer != null || rtcGuest.connected)
                TextButton(
                  onPressed: busy
                      ? null
                      : () async {
                          await rtcGuest.close();
                          setState(() {
                            watcher?.cancel();
                            autoReceive = false;
                            peer = null;
                            remote = [];
                            filter = '';
                            allowed = false;
                            address.clear();
                          });
                        },
                  child: const Text('Disconnect'),
                ),
            ],
            const SizedBox(height: 16),
            if (nearby.issue != null) Text(nearby.issue!),
            if (!isWeb)
              const Text(
                'TLS with a local certificate. Compare the verification code in Airly. Browsers may show a certificate warning.',
                style: TextStyle(fontSize: 13),
              )
            else
              const Text(
                'Encrypted local transfer on your Wi-Fi or hotspot.',
                style: TextStyle(fontSize: 13),
              ),
          ],
        ),
      ),
    );
    final local = inbox
        ? service.receivedFiles
        : isWeb
        ? [
            for (final f in rtcHost.files)
              webLocalItem(f.name, _webSizes[f] ?? 0),
          ]
        : service.sharedFiles;
    final count = inbox || host ? local.length : remote.length;
    final total = inbox || host
        ? local.fold<int>(0, (sum, f) => sum + (f.size < 0 ? 0 : f.size))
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
        for (final t in service.activeTransfers) ...[
          Text(t.title),
          LinearProgressIndicator(value: t.ratio),
          Text(t.speed),
          controls(t.control),
        ],
        if (isWeb && (host ? rtcHost.transfer : rtcGuest.transfer) != null) ...[
          Text((host ? rtcHost.transfer! : rtcGuest.transfer!).title),
          LinearProgressIndicator(
            value: (host ? rtcHost.transfer! : rtcGuest.transfer!).ratio,
          ),
          Text((host ? rtcHost.transfer! : rtcGuest.transfer!).speed),
          const SizedBox(height: 12),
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
                        if (isWeb) {
                          rtcHost.clearFiles();
                        } else {
                          service.clearSharedFiles();
                        }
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
                      : peer == null && !rtcGuest.connected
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
                  Text(
                    isWeb
                        ? 'Drop files here, or choose below'
                        : 'Drop files and folders here, or choose below',
                    textAlign: TextAlign.center,
                  ),
                ],
                const SizedBox(height: 18),
                if (!inbox && (host || (!host && allowed)))
                  addButton(),
              ],
            ),
          ),
        if (count > 0) ...[
          if (!inbox)
            Wrap(
              spacing: 10,
              runSpacing: 8,
              children: [
                if (host || (!host && allowed))
                  addButton(),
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
              prefixIcon: const Icon(Icons.search),
              hintText: 'Search files',
              filled: true,
              fillColor: Theme.of(context).colorScheme.surface,
              border: const OutlineInputBorder(
                borderSide: BorderSide.none,
                borderRadius: BorderRadius.all(Radius.circular(16)),
              ),
            ),
            onChanged: (v) => setState(() => filter = v),
          ),
          if (host || inbox)
            for (final f in local.where((f) => matches(f.name)))
              row(f.name, f.size, () {
                if (inbox) {
                  setState(() {
                    service.addLocalItem(f);
                    inbox = false;
                    host = true;
                    filter = '';
                  });
                } else {
                  setState(() {
                    if (isWeb) {
                      rtcHost.removeFile(
                        rtcHost.files.firstWhere((x) => x.name == f.name),
                      );
                      if (rtcHost.files.isEmpty) filter = '';
                    } else {
                      service.removeSharedItem(f);
                      if (service.sharedFiles.isEmpty) filter = '';
                    }
                  });
                }
              }, item: f),
          if (!host && !inbox)
            for (final f in visible)
              row(
                f['name'],
                f['size'],
                () => run('Saving ${f["name"]}', () => save(f)),
              ),
          if ((host || inbox)
              ? !local.any((f) => matches(f.name))
              : visible.isEmpty)
            const Padding(
              padding: EdgeInsets.all(16),
              child: Text('No matching files'),
            ),
        ],
        const SizedBox(height: 20),
        if (inbox && !isWeb) SelectableText('Saved to ${service.folderPath}'),
        if ((isWeb && host ? rtcHost.events : service.events).isNotEmpty)
          Row(
            children: [
              Expanded(child: heading('Activity')),
              TextButton(
                onPressed: () => setState(
                  isWeb && host ? rtcHost.clearEvents : service.clearEvents,
                ),
                child: const Text('Clear history'),
              ),
            ],
          ),
        for (final event in (isWeb && host ? rtcHost.events : service.events))
          ListTile(contentPadding: EdgeInsets.zero, title: Text(event)),
      ],
    );
    return DropTarget(
      enable:
          !isIOS &&
          !busy &&
          !inbox &&
          (host || (!host && allowed)),
      onDragEntered: (_) => setState(() => dragging = true),
      onDragExited: (_) => setState(() => dragging = false),
      onDragDone: (d) {
        setState(() => dragging = false);
        run('Preparing files', () => acceptXFiles(d.files));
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
                        const SizedBox(width: 8),
                        const Text(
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
                        if (!isWeb)
                          OutlinedButton.icon(
                            onPressed: busy || !service.isReady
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
                      onSelectionChanged: busy || link != null || rtcHost.active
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
