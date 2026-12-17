import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';
import 'dart:math';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:file_selector/file_selector.dart';
import 'package:web/web.dart' as web;

const int _chunkSize = 16384;

Future<void> _signalPost(String path, String body) async {
  final c = Completer<void>();
  final xhr = web.XMLHttpRequest();
  xhr.open('POST', '${Uri.base.origin}$path');
  xhr.timeout = 5000;
  xhr.addEventListener(
    'load',
    ((web.Event _) {
      if (xhr.status >= 200 &&
          xhr.status < 300 &&
          xhr.responseText.trim() == 'ok') {
        if (!c.isCompleted) c.complete();
      } else if (!c.isCompleted) {
        c.completeError(Exception('Signal error ${xhr.status}'));
      }
    }).toJS,
  );
  xhr.addEventListener(
    'error',
    ((web.Event _) {
      if (!c.isCompleted) c.completeError(Exception('Signal network error'));
    }).toJS,
  );
  xhr.send(body.toJS);
  return c.future;
}

Future<String?> _signalGet(String path) async {
  final c = Completer<String?>();
  final xhr = web.XMLHttpRequest();
  xhr.open('GET', '${Uri.base.origin}$path');
  xhr.timeout = 5000;
  xhr.addEventListener(
    'load',
    ((web.Event _) {
      if (!c.isCompleted) {
        final text = xhr.responseText;
        c.complete(
          xhr.status == 200 && !text.trimLeft().startsWith('<') ? text : null,
        );
      }
    }).toJS,
  );
  xhr.addEventListener(
    'error',
    ((web.Event _) {
      if (!c.isCompleted) c.complete(null);
    }).toJS,
  );
  xhr.send();
  return c.future;
}

String _pipeTopic(String kind, String pin) {
  final day = DateTime.now().toUtc().toIso8601String().substring(0, 10);
  final digest = sha256.convert(utf8.encode('airly:$kind:$pin:$day')).toString();
  return 'airly_${kind}_${digest.substring(0, 18)}';
}

String _randomId(String prefix) {
  final rng = Random.secure();
  const chars = 'abcdefghijklmnopqrstuvwxyz0123456789';
  return '$prefix${List.generate(10, (_) => chars[rng.nextInt(chars.length)]).join()}';
}

Future<String?> _pipeGet(
  String topic, {
  int timeoutMs = 120000,
  void Function(web.XMLHttpRequest)? onXhr,
}) {
  final c = Completer<String?>();
  final xhr = web.XMLHttpRequest();
  onXhr?.call(xhr);
  xhr.open('GET', 'https://ppng.io/$topic');
  xhr.timeout = timeoutMs;
  xhr.addEventListener(
    'load',
    ((web.Event _) {
      if (!c.isCompleted) {
        c.complete(xhr.status == 200 ? xhr.responseText : null);
      }
    }).toJS,
  );
  xhr.addEventListener(
    'error',
    ((web.Event _) {
      if (!c.isCompleted) c.complete(null);
    }).toJS,
  );
  xhr.addEventListener(
    'abort',
    ((web.Event _) {
      if (!c.isCompleted) c.complete(null);
    }).toJS,
  );
  xhr.addEventListener(
    'timeout',
    ((web.Event _) {
      if (!c.isCompleted) c.complete(null);
    }).toJS,
  );
  xhr.send();
  return c.future;
}

Future<void> _pipePost(String topic, String body, {int timeoutMs = 15000}) {
  final c = Completer<void>();
  final xhr = web.XMLHttpRequest();
  xhr.open('POST', 'https://ppng.io/$topic');
  xhr.timeout = timeoutMs;
  xhr.addEventListener(
    'load',
    ((web.Event _) {
      if (xhr.status >= 200 && xhr.status < 300) {
        if (!c.isCompleted) c.complete();
      } else if (!c.isCompleted) {
        c.completeError(Exception('Relay error ${xhr.status}'));
      }
    }).toJS,
  );
  xhr.addEventListener(
    'error',
    ((web.Event _) {
      if (!c.isCompleted) c.completeError(Exception('Relay network error'));
    }).toJS,
  );
  xhr.addEventListener(
    'timeout',
    ((web.Event _) {
      if (!c.isCompleted) c.completeError(TimeoutException('Relay timeout'));
    }).toJS,
  );
  xhr.send(body.toJS);
  return c.future;
}

String _encodeSignal(String prefix, String sdp) {
  final compressed = ZLibEncoder().encode(utf8.encode(sdp));
  return '$prefix:${base64Url.encode(compressed)}';
}

String _decodeSignal(String prefix, String raw) {
  var trimmed = raw.trim();
  if (trimmed.startsWith('http://') || trimmed.startsWith('https://')) {
    final uri = Uri.tryParse(trimmed);
    final key = prefix == 'airly-offer' ? 'offer' : 'answer';
    String? extracted;
    if (uri != null) {
      if (uri.fragment.startsWith('$key=')) {
        extracted = Uri.decodeComponent(uri.fragment.substring(key.length + 1));
      } else if (uri.queryParameters.containsKey(key)) {
        extracted = uri.queryParameters[key];
      }
    }
    if (extracted != null && extracted.isNotEmpty) {
      trimmed = extracted.startsWith('$prefix:') ? extracted : '$prefix:$extracted';
    }
  }
  if (!trimmed.startsWith('$prefix:')) {
    throw FormatException('Expected $prefix: code.');
  }
  final payload = trimmed.substring(prefix.length + 1);
  final bytes = ZLibDecoder().decodeBytes(base64Url.decode(payload));
  return utf8.decode(bytes);
}

Future<void> _waitIce(web.RTCPeerConnection pc) async {
  if (pc.iceGatheringState == 'complete') return;
  final c = Completer<void>();
  void check() {
    if (pc.iceGatheringState == 'complete' && !c.isCompleted) c.complete();
  }

  pc.addEventListener(
    'icegatheringstatechange',
    ((web.Event _) => check()).toJS,
  );
  pc.addEventListener(
    'icecandidate',
    ((web.RTCPeerConnectionIceEvent e) {
      if (e.candidate == null && !c.isCompleted) c.complete();
    }).toJS,
  );
  await c.future.timeout(const Duration(seconds: 3), onTimeout: () {});
}

void _triggerBlobDownload(String name, List<JSUint8Array> parts) {
  final blob = web.Blob(parts.toJS);
  final url = web.URL.createObjectURL(blob);
  final a = web.document.createElement('a') as web.HTMLAnchorElement;
  a.href = url;
  a.download = name;
  a.style.display = 'none';
  web.document.body?.append(a);
  a.click();
  a.remove();
  Future<void>.delayed(
    const Duration(seconds: 10),
    () => web.URL.revokeObjectURL(url),
  );
}

String _fmtSize(int n) {
  var i = 0;
  var v = n.toDouble();
  while (v >= 1024 && i < 4) {
    v /= 1024;
    i++;
  }
  return '${v.toStringAsFixed(i == 0 ? 0 : 1)} ${['B', 'KB', 'MB', 'GB', 'TB'][i]}';
}

Future<void> _sendXFile(
  web.RTCDataChannel ch,
  XFile file,
  int total,
  void Function(int sent, int total, int ms)? onProgress,
) async {
  const int sliceSize = 1024 * 1024; // 1 MB slice via Blob.slice
  var offset = 0;
  var maxSent = 0;
  var chunks = 0;
  var lastUi = -200;
  final watch = Stopwatch()..start();

  while (offset < total) {
    final sliceEnd = (offset + sliceSize < total) ? offset + sliceSize : total;
    final builder = BytesBuilder(copy: false);
    await for (final part in file.openRead(offset, sliceEnd)) {
      builder.add(part);
    }
    final slice = builder.takeBytes();
    var pos = 0;
    while (pos < slice.length) {
      if (ch.readyState != 'open') {
        throw Exception('Connection closed.');
      }
      while (ch.bufferedAmount > 262144) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
        if (ch.readyState != 'open') {
          throw Exception('Connection closed.');
        }
        final acked = (offset + pos - ch.bufferedAmount).clamp(0, total);
        if (acked > maxSent) maxSent = acked;
        final ms = watch.elapsedMilliseconds;
        if (ms - lastUi >= 150) {
          lastUi = ms;
          onProgress?.call(maxSent, total, ms);
        }
      }
      final end = (pos + _chunkSize < slice.length)
          ? pos + _chunkSize
          : slice.length;
      ch.send(slice.sublist(pos, end).toJS);
      pos = end;
      chunks++;
      final acked = (offset + pos - ch.bufferedAmount).clamp(0, total);
      if (acked > maxSent) maxSent = acked;
      final ms = watch.elapsedMilliseconds;
      if (ms - lastUi >= 150) {
        lastUi = ms;
        onProgress?.call(maxSent, total, ms);
        await Future<void>.delayed(Duration.zero);
      } else if (chunks % 16 == 0) {
        await Future<void>.delayed(Duration.zero);
      }
    }
    offset = sliceEnd;
  }

  while (ch.bufferedAmount > 0 && ch.readyState == 'open') {
    await Future<void>.delayed(const Duration(milliseconds: 15));
    final acked = (total - ch.bufferedAmount).clamp(0, total);
    if (acked > maxSent) maxSent = acked;
    final ms = watch.elapsedMilliseconds;
    if (ms - lastUi >= 150) {
      lastUi = ms;
      onProgress?.call(maxSent, total, ms);
    }
  }
  onProgress?.call(total, total, watch.elapsedMilliseconds);
}

class WebRtcHost {
  final void Function() _onChanged;
  WebRtcHost(this._onChanged);

  web.RTCPeerConnection? _pc;
  web.RTCDataChannel? _ch;
  String? _offerCode;
  String? _roomId;
  Timer? _answerPoll;
  web.XMLHttpRequest? _pipeXhr;
  bool _connected = false;
  bool _uploads = false;
  bool _sending = false;
  final List<String> _sendQueue = [];

  final List<XFile> _files = [];
  final Map<String, XFile> _byId = {};
  final List<({String name, int size, List<int> bytes})> _received = [];
  final List<String> _events = [];
  int _nextId = 1;

  String? _incomingName;
  int _incomingTotal = 0;
  int _incomingGot = 0;
  int _incomingLastUi = -200;
  final Stopwatch _incomingWatch = Stopwatch();
  final BytesBuilder _incomingBuf = BytesBuilder(copy: false);
  ({String title, double? ratio, String speed})? _transfer;

  bool get active => _pc != null;
  bool get connected => _connected;
  bool get uploads => _uploads;
  set uploads(bool v) {
    _uploads = v;
    _sendList();
    _onChanged();
  }

  String? get offerCode => _offerCode;
  String? get roomId => _roomId;
  ({String title, double? ratio, String speed})? get transfer => _transfer;
  List<XFile> get files => List.unmodifiable(_files);
  List<({String name, int size, List<int> bytes})> get received =>
      List.unmodifiable(_received);
  List<String> get events => List.unmodifiable(_events);
  void clearEvents() {
    _events.clear();
    _onChanged();
  }

  void _log(String msg) {
    _events.insert(0, msg);
    _onChanged();
  }

  Future<void> start() async {
    await stop();
    final pc = _pc = web.RTCPeerConnection(
      web.RTCConfiguration(iceServers: <web.RTCIceServer>[].toJS),
    );
    final ch = _ch = pc.createDataChannel(
      'airly',
      web.RTCDataChannelInit(ordered: true),
    );
    ch.binaryType = 'arraybuffer';
    _wireChannel(ch);

    final offer = await pc.createOffer().toDart;
    await pc
        .setLocalDescription(
          web.RTCLocalSessionDescriptionInit(
            type: offer!.type,
            sdp: offer.sdp,
          ),
        )
        .toDart;
    await _waitIce(pc);
    final sdp = pc.localDescription?.sdp;
    if (sdp == null || sdp.isEmpty) {
      throw Exception('Could not start session.');
    }
    _offerCode = _encodeSignal('airly-offer', sdp);
    final id = Random.secure().nextInt(1000000).toString().padLeft(6, '0');
    try {
      await _signalPost('/signal/$id/offer', _offerCode!);
      _roomId = id;
      _answerPoll = Timer.periodic(const Duration(milliseconds: 700), (_) async {
        if (_connected || _pc != pc) {
          _answerPoll?.cancel();
          return;
        }
        final answer = await _signalGet('/signal/$id/answer');
        if (answer != null &&
            answer.trim().startsWith('airly-answer:') &&
            _pc == pc &&
            !_connected) {
          _answerPoll?.cancel();
          await acceptAnswer(answer);
        }
      });
    } catch (_) {
      _roomId = id;
      _listenPipe(pc, id);
    }
    _log('Session ready');
    _onChanged();
  }

  Future<void> _listenPipe(web.RTCPeerConnection pc, String id) async {
    while (!_connected && _pc == pc) {
      final guestNonce = await _pipeGet(
        _pipeTopic('req', id),
        onXhr: (x) => _pipeXhr = x,
      );
      if (_connected || _pc != pc) return;
      if (guestNonce == null || guestNonce.trim().isEmpty) continue;
      final nonce = guestNonce.trim();
      final ansFuture = _pipeGet(
        '${_pipeTopic('ans', id)}_$nonce',
        timeoutMs: 20000,
        onXhr: (x) => _pipeXhr = x,
      );
      try {
        await _pipePost('${_pipeTopic('offer', id)}_$nonce', _offerCode!);
        final answer = await ansFuture;
        if (answer != null &&
            answer.trim().startsWith('airly-answer:') &&
            !_connected &&
            _pc == pc) {
          await acceptAnswer(answer);
          return;
        }
      } catch (_) {}
    }
  }

  void _wireChannel(web.RTCDataChannel ch) {
    ch.addEventListener(
      'open',
      ((web.Event _) {
        _connected = true;
        _log('Device connected');
        _sendList();
        _onChanged();
      }).toJS,
    );
    ch.addEventListener(
      'close',
      ((web.Event _) {
        _connected = false;
        _log('Device disconnected');
        _onChanged();
      }).toJS,
    );
    ch.addEventListener(
      'message',
      ((web.MessageEvent e) {
        final data = e.data;
        if (data.isA<JSString>()) {
          final msg = jsonDecode((data as JSString).toDart) as Map;
          _onControl(msg);
        } else if (data.isA<JSArrayBuffer>()) {
          if (_incomingName != null) {
            final chunk = (data as JSArrayBuffer).toDart.asUint8List();
            _incomingBuf.add(chunk);
            _incomingGot += chunk.length;
            final ms = _incomingWatch.elapsedMilliseconds;
            if (ms - _incomingLastUi >= 120 ||
                (_incomingTotal > 0 && _incomingGot >= _incomingTotal)) {
              _incomingLastUi = ms;
              _transfer = (
                title: 'Receiving $_incomingName',
                ratio: _incomingTotal > 0
                    ? (_incomingGot / _incomingTotal).clamp(0.0, 1.0)
                    : null,
                speed:
                    '${_fmtSize(_incomingGot)} of ${_fmtSize(_incomingTotal)} · ${_fmtSize(_incomingGot * 1000 ~/ (ms + 1))}/s',
              );
              _onChanged();
            }
          }
        }
      }).toJS,
    );
  }

  Future<void> _onControl(Map msg) async {
    final type = msg['type'];
    if (type == 'get') {
      final id = msg['id'] as String?;
      if (id == null || !_byId.containsKey(id)) return;
      if (_sendQueue.contains(id)) return;
      _sendQueue.add(id);
      if (_sending) return;
      _sending = true;
      try {
        while (_sendQueue.isNotEmpty) {
          final nextId = _sendQueue.first;
          final file = _byId[nextId];
          final ch = _ch;
          if (file == null || ch == null || ch.readyState != 'open') {
            _sendQueue.removeAt(0);
            continue;
          }
          final total = await file.length();
          ch.send(
            jsonEncode({
              'type': 'file-start',
              'id': nextId,
              'name': file.name,
              'size': total,
            }).toJS,
          );
          try {
            await _sendXFile(ch, file, total, (sent, total, ms) {
              _transfer = (
                title: 'Sending ${file.name}',
                ratio: total > 0 ? sent / total : null,
                speed:
                    '${_fmtSize(sent)} of ${_fmtSize(total)} · ${_fmtSize(sent * 1000 ~/ (ms + 1))}/s',
              );
              _onChanged();
            });
          } finally {
            _transfer = null;
            _onChanged();
          }
          if (ch.readyState == 'open') {
            ch.send(jsonEncode({'type': 'file-end', 'id': nextId}).toJS);
            _log('Sent · ${file.name}');
          }
          _sendQueue.removeAt(0);
        }
      } finally {
        _sending = false;
        _sendQueue.clear();
      }
    } else if (type == 'put-start' && _uploads) {
      _incomingName = (msg['name'] as String?) ?? 'upload';
      _incomingTotal = (msg['size'] as num?)?.toInt() ?? 0;
      _incomingGot = 0;
      _incomingLastUi = -200;
      _incomingWatch
        ..reset()
        ..start();
      _incomingBuf.clear();
      _transfer = (
        title: 'Receiving $_incomingName',
        ratio: _incomingTotal > 0 ? 0.0 : null,
        speed: '0 B of ${_fmtSize(_incomingTotal)}',
      );
      _onChanged();
    } else if (type == 'put-end' && _uploads && _incomingName != null) {
      final name = _incomingName!;
      final bytes = _incomingBuf.takeBytes();
      _incomingName = null;
      _incomingWatch.stop();
      _transfer = null;
      _received.insert(0, (name: name, size: bytes.length, bytes: bytes));
      _log('Received · $name');
    }
  }

  Future<void> acceptAnswer(String code) async {
    final pc = _pc;
    if (pc == null) throw StateError('No active session.');
    final sdp = _decodeSignal('airly-answer', code);
    await pc
        .setRemoteDescription(
          web.RTCSessionDescriptionInit(type: 'answer', sdp: sdp),
        )
        .toDart;
  }

  void addFiles(Iterable<XFile> items) {
    for (final item in items) {
      if (_files.any((f) => f.name == item.name)) continue;
      final id = 'f${_nextId++}';
      _files.add(item);
      _byId[id] = item;
    }
    _sendList();
    _onChanged();
  }

  void removeFile(XFile item) {
    _files.remove(item);
    _byId.removeWhere((_, v) => v == item);
    _sendList();
    _onChanged();
  }

  void clearFiles() {
    _files.clear();
    _byId.clear();
    _sendList();
    _onChanged();
  }

  void downloadReceived(({String name, int size, List<int> bytes}) item) {
    _triggerBlobDownload(item.name, [Uint8List.fromList(item.bytes).toJS]);
  }

  Future<void> _sendList() async {
    final ch = _ch;
    if (ch == null || ch.readyState != 'open') return;
    final list = <Map<String, dynamic>>[];
    for (final entry in _byId.entries) {
      list.add({
        'id': entry.key,
        'name': entry.value.name,
        'size': await entry.value.length(),
      });
    }
    if (ch.readyState == 'open') {
      ch.send(
        jsonEncode({'type': 'list', 'uploads': _uploads, 'files': list}).toJS,
      );
    }
  }

  Future<void> stop() async {
    _answerPoll?.cancel();
    _answerPoll = null;
    _pipeXhr?.abort();
    _pipeXhr = null;
    _ch?.close();
    _pc?.close();
    _ch = null;
    _pc = null;
    _offerCode = null;
    _roomId = null;
    _connected = false;
    _uploads = false;
    _sending = false;
    _sendQueue.clear();
    _incomingName = null;
    _incomingTotal = 0;
    _incomingGot = 0;
    _transfer = null;
    _incomingWatch.stop();
    _incomingBuf.clear();
    _onChanged();
  }
}

class WebRtcGuest {
  final void Function() _onChanged;
  WebRtcGuest(this._onChanged);

  web.RTCPeerConnection? _pc;
  web.RTCDataChannel? _ch;
  String? _answerCode;
  bool _connected = false;
  bool _uploads = false;
  List<Map<String, dynamic>> _files = const [];

  String? _dlName;
  int _dlTotal = 0;
  int _dlGot = 0;
  int _dlLastUi = -200;
  final Stopwatch _dlWatch = Stopwatch();
  final List<JSUint8Array> _dlParts = [];
  ({String title, double? ratio, String speed})? _transfer;

  bool get connected => _connected;
  bool get uploads => _uploads;
  ({String title, double? ratio, String speed})? get transfer => _transfer;
  String? get answerCode => _answerCode;
  List<Map<String, dynamic>> get files => _files;

  Future<void> joinOffer(String code) async {
    await close();
    final sdp = _decodeSignal('airly-offer', code);
    final pc = _pc = web.RTCPeerConnection(
      web.RTCConfiguration(iceServers: <web.RTCIceServer>[].toJS),
    );
    pc.addEventListener(
      'datachannel',
      ((web.RTCDataChannelEvent e) {
        final ch = _ch = e.channel;
        ch.binaryType = 'arraybuffer';
        ch.addEventListener(
          'open',
          ((web.Event _) {
            _connected = true;
            _onChanged();
          }).toJS,
        );
        ch.addEventListener(
          'close',
          ((web.Event _) {
            _connected = false;
            _onChanged();
          }).toJS,
        );
        ch.addEventListener(
          'message',
          ((web.MessageEvent ev) {
            final data = ev.data;
            if (data.isA<JSString>()) {
              final msg = jsonDecode((data as JSString).toDart) as Map;
              _onControl(msg);
            } else if (data.isA<JSArrayBuffer>()) {
              if (_dlName != null) {
                final view = Uint8List.view((data as JSArrayBuffer).toDart);
                _dlParts.add(view.toJS);
                _dlGot += view.length;
                final ms = _dlWatch.elapsedMilliseconds;
                if (ms - _dlLastUi >= 150 ||
                    (_dlTotal > 0 && _dlGot >= _dlTotal)) {
                  _dlLastUi = ms;
                  final shown = _dlTotal > 0 ? _dlGot.clamp(0, _dlTotal) : _dlGot;
                  _transfer = (
                    title: 'Saving $_dlName',
                    ratio: _dlTotal > 0
                        ? (shown / _dlTotal).clamp(0.0, 1.0)
                        : null,
                    speed:
                        '${_fmtSize(shown)} of ${_fmtSize(_dlTotal)} · ${_fmtSize(shown * 1000 ~/ (ms + 1))}/s',
                  );
                  _onChanged();
                }
              }
            }
          }).toJS,
        );
      }).toJS,
    );

    await pc
        .setRemoteDescription(
          web.RTCSessionDescriptionInit(type: 'offer', sdp: sdp),
        )
        .toDart;
    final answer = await pc.createAnswer().toDart;
    await pc
        .setLocalDescription(
          web.RTCLocalSessionDescriptionInit(
            type: answer!.type,
            sdp: answer.sdp,
          ),
        )
        .toDart;
    await _waitIce(pc);
    final answerSdp = pc.localDescription?.sdp;
    if (answerSdp == null || answerSdp.isEmpty) {
      throw Exception('Could not connect to session.');
    }
    _answerCode = _encodeSignal('airly-answer', answerSdp);
    _onChanged();
  }

  Future<void> joinRoom(String roomId) async {
    final localOffer = await _signalGet('/signal/$roomId/offer');
    if (localOffer != null && localOffer.trim().startsWith('airly-offer:')) {
      await joinOffer(localOffer);
      if (_answerCode != null) {
        await _signalPost('/signal/$roomId/answer', _answerCode!);
      }
      return;
    }

    final guestNonce = _randomId('g');
    final offerFuture = _pipeGet(
      '${_pipeTopic('offer', roomId)}_$guestNonce',
      timeoutMs: 12000,
    );
    await _pipePost(_pipeTopic('req', roomId), guestNonce, timeoutMs: 8000);
    final offer = await offerFuture;
    if (offer == null || !offer.trim().startsWith('airly-offer:')) {
      throw Exception(
        'Session not found. Check the PIN or scan the QR code again.',
      );
    }
    await joinOffer(offer);
    if (_answerCode != null) {
      await _pipePost(
        '${_pipeTopic('ans', roomId)}_$guestNonce',
        _answerCode!,
        timeoutMs: 10000,
      );
    }
  }

  void _onControl(Map msg) {
    final type = msg['type'];
    if (type == 'list') {
      _uploads = msg['uploads'] == true;
      _files = (msg['files'] as List)
          .map((e) => Map<String, dynamic>.from(e as Map))
          .toList();
      _onChanged();
    } else if (type == 'file-start') {
      _dlName = msg['name'] as String?;
      _dlTotal = (msg['size'] as num?)?.toInt() ?? 0;
      _dlGot = 0;
      _dlLastUi = -200;
      _dlWatch
        ..reset()
        ..start();
      _dlParts.clear();
      _transfer = (
        title: 'Saving $_dlName',
        ratio: _dlTotal > 0 ? 0.0 : null,
        speed: '0 B of ${_fmtSize(_dlTotal)}',
      );
      _onChanged();
    } else if (type == 'file-end' && _dlName != null) {
      final name = _dlName!;
      final parts = List<JSUint8Array>.of(_dlParts);
      _dlParts.clear();
      _dlName = null;
      _dlWatch.stop();
      _transfer = null;
      _triggerBlobDownload(name, parts);
      _onChanged();
    }
  }

  void requestFile(String id) {
    final ch = _ch;
    if (ch == null || ch.readyState != 'open') return;
    if (_dlName != null) return;
    ch.send(jsonEncode({'type': 'get', 'id': id}).toJS);
  }

  Future<void> sendFile(XFile file) async {
    final ch = _ch;
    if (ch == null || ch.readyState != 'open') {
      throw Exception('Not connected to host.');
    }
    final total = await file.length();
    ch.send(
      jsonEncode({
        'type': 'put-start',
        'name': file.name,
        'size': total,
      }).toJS,
    );
    try {
      await _sendXFile(ch, file, total, (sent, total, ms) {
        _transfer = (
          title: 'Sending ${file.name}',
          ratio: total > 0 ? sent / total : null,
          speed:
              '${_fmtSize(sent)} of ${_fmtSize(total)} · ${_fmtSize(sent * 1000 ~/ (ms + 1))}/s',
        );
        _onChanged();
      });
    } finally {
      _transfer = null;
      _onChanged();
    }
    if (ch.readyState == 'open') {
      ch.send(jsonEncode({'type': 'put-end'}).toJS);
    }
  }

  Future<void> close() async {
    _ch?.close();
    _pc?.close();
    _ch = null;
    _pc = null;
    _answerCode = null;
    _connected = false;
    _uploads = false;
    _files = const [];
    _dlName = null;
    _dlTotal = 0;
    _dlGot = 0;
    _transfer = null;
    _dlWatch.stop();
    _dlParts.clear();
    _onChanged();
  }
}
