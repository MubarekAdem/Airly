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

String _peerHostId(String pin) {
  final day = DateTime.now().toUtc().toIso8601String().substring(0, 10);
  final digest = sha256.convert(utf8.encode('airly:$pin:$day')).toString();
  return 'airly_${digest.substring(0, 20)}';
}

String _randomId(String prefix) {
  final rng = Random.secure();
  const chars = 'abcdefghijklmnopqrstuvwxyz0123456789';
  return '$prefix${List.generate(12, (_) => chars[rng.nextInt(chars.length)]).join()}';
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

void _triggerBlobDownload(String name, List<int> bytes) {
  final blob = web.Blob([Uint8List.fromList(bytes).toJS].toJS);
  final url = web.URL.createObjectURL(blob);
  final a = web.document.createElement('a') as web.HTMLAnchorElement;
  a.href = url;
  a.download = name;
  a.style.display = 'none';
  web.document.body?.append(a);
  a.click();
  a.remove();
  web.URL.revokeObjectURL(url);
}

Future<void> _sendBytes(web.RTCDataChannel ch, Uint8List bytes) async {
  var offset = 0;
  while (offset < bytes.length) {
    if (ch.readyState != 'open') {
      throw Exception('Connection closed.');
    }
    while (ch.bufferedAmount > 262144) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
      if (ch.readyState != 'open') {
        throw Exception('Connection closed.');
      }
    }
    final end = (offset + _chunkSize < bytes.length)
        ? offset + _chunkSize
        : bytes.length;
    ch.send(bytes.sublist(offset, end).toJS);
    offset = end;
  }
}

class WebRtcHost {
  final void Function() _onChanged;
  WebRtcHost(this._onChanged);

  web.RTCPeerConnection? _pc;
  web.RTCDataChannel? _ch;
  String? _offerCode;
  String? _roomId;
  Timer? _answerPoll;
  Timer? _wsHeartbeat;
  web.WebSocket? _relayWs;
  bool _connected = false;
  bool _uploads = false;

  final List<XFile> _files = [];
  final Map<String, XFile> _byId = {};
  final List<({String name, int size, List<int> bytes})> _received = [];
  final List<String> _events = [];
  int _nextId = 1;

  String? _incomingName;
  final BytesBuilder _incomingBuf = BytesBuilder(copy: false);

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
      try {
        final hostId = _peerHostId(id);
        final tok = _randomId('t');
        final ws = _relayWs = web.WebSocket(
          'wss://0.peerjs.com/peerjs?key=peerjs&id=$hostId&token=$tok',
        );
        final opened = Completer<void>();
        ws.addEventListener(
          'open',
          ((web.Event _) {
            _wsHeartbeat = Timer.periodic(const Duration(seconds: 20), (_) {
              if (ws.readyState == 1) {
                ws.send(jsonEncode({'type': 'HEARTBEAT'}).toJS);
              }
            });
          }).toJS,
        );
        ws.addEventListener(
          'error',
          ((web.Event _) {
            if (!opened.isCompleted) {
              opened.completeError(Exception('Signaling unavailable'));
            }
          }).toJS,
        );
        ws.addEventListener(
          'message',
          ((web.MessageEvent e) async {
            try {
              final msg = jsonDecode((e.data as JSString).toDart) as Map;
              final type = msg['type'];
              if (type == 'OPEN') {
                if (!opened.isCompleted) opened.complete();
                return;
              }
              final src = msg['src'] as String?;
              final payload = msg['payload'];
              if (src == null || payload is! Map) return;
              if (payload['airly'] == 'hello' && ws.readyState == 1) {
                ws.send(
                  jsonEncode({
                    'type': 'OFFER',
                    'dst': src,
                    'payload': {'airlyOffer': _offerCode},
                  }).toJS,
                );
              } else if (payload['airlyAnswer'] is String &&
                  !_connected &&
                  _pc == pc) {
                final answer = payload['airlyAnswer'] as String;
                _wsHeartbeat?.cancel();
                ws.close();
                await acceptAnswer(answer);
              }
            } catch (_) {}
          }).toJS,
        );
        await opened.future.timeout(const Duration(seconds: 6));
        _roomId = id;
      } catch (_) {
        _wsHeartbeat?.cancel();
        _relayWs?.close();
        _relayWs = null;
        _roomId = null;
      }
    }
    _log('Session ready');
    _onChanged();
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
            _incomingBuf.add((data as JSArrayBuffer).toDart.asUint8List());
          }
        }
      }).toJS,
    );
  }

  Future<void> _onControl(Map msg) async {
    final type = msg['type'];
    if (type == 'get') {
      final id = msg['id'] as String?;
      final file = id == null ? null : _byId[id];
      final ch = _ch;
      if (file == null || ch == null || ch.readyState != 'open') return;
      final bytes = await file.readAsBytes();
      ch.send(
        jsonEncode({
          'type': 'file-start',
          'id': id,
          'name': file.name,
          'size': bytes.length,
        }).toJS,
      );
      await _sendBytes(ch, bytes);
      if (ch.readyState == 'open') {
        ch.send(jsonEncode({'type': 'file-end', 'id': id}).toJS);
        _log('Sent · ${file.name}');
      }
    } else if (type == 'put-start' && _uploads) {
      _incomingName = (msg['name'] as String?) ?? 'upload';
      _incomingBuf.clear();
    } else if (type == 'put-end' && _uploads && _incomingName != null) {
      final name = _incomingName!;
      final bytes = _incomingBuf.takeBytes();
      _incomingName = null;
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
    _triggerBlobDownload(item.name, item.bytes);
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
    _wsHeartbeat?.cancel();
    _wsHeartbeat = null;
    _relayWs?.close();
    _relayWs = null;
    _ch?.close();
    _pc?.close();
    _ch = null;
    _pc = null;
    _offerCode = null;
    _roomId = null;
    _connected = false;
    _uploads = false;
    _incomingName = null;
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
  final BytesBuilder _dlBuf = BytesBuilder(copy: false);

  bool get connected => _connected;
  bool get uploads => _uploads;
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
                _dlBuf.add((data as JSArrayBuffer).toDart.asUint8List());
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

    final hostId = _peerHostId(roomId);
    final guestId = _randomId('airly_g_');
    final tok = _randomId('t');
    final ws = web.WebSocket(
      'wss://0.peerjs.com/peerjs?key=peerjs&id=$guestId&token=$tok',
    );
    final done = Completer<void>();
    ws.addEventListener(
      'error',
      ((web.Event _) {
        if (!done.isCompleted) {
          done.completeError(
            Exception('Session not found. Check the PIN or scan again.'),
          );
        }
      }).toJS,
    );
    ws.addEventListener(
      'message',
      ((web.MessageEvent e) async {
        try {
          final msg = jsonDecode((e.data as JSString).toDart) as Map;
          final type = msg['type'];
          if (type == 'OPEN') {
            ws.send(
              jsonEncode({
                'type': 'OFFER',
                'dst': hostId,
                'payload': {'airly': 'hello'},
              }).toJS,
            );
            return;
          }
          if (type == 'ERROR') {
            if (!done.isCompleted) {
              done.completeError(
                Exception('Session not found. Check the PIN or scan again.'),
              );
            }
            return;
          }
          final payload = msg['payload'];
          if (payload is Map && payload['airlyOffer'] is String) {
            await joinOffer(payload['airlyOffer'] as String);
            if (_answerCode != null && ws.readyState == 1) {
              ws.send(
                jsonEncode({
                  'type': 'ANSWER',
                  'dst': hostId,
                  'payload': {'airlyAnswer': _answerCode},
                }).toJS,
              );
            }
            if (!done.isCompleted) done.complete();
          }
        } catch (err) {
          if (!done.isCompleted) done.completeError(err);
        }
      }).toJS,
    );
    try {
      await done.future.timeout(
        const Duration(seconds: 10),
        onTimeout: () => throw Exception(
          'Session not found. Check the PIN or scan the QR code again.',
        ),
      );
    } finally {
      await Future<void>.delayed(const Duration(milliseconds: 200));
      ws.close();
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
      _dlBuf.clear();
    } else if (type == 'file-end' && _dlName != null) {
      final name = _dlName!;
      final bytes = _dlBuf.takeBytes();
      _dlName = null;
      _triggerBlobDownload(name, bytes);
    }
  }

  void requestFile(String id) {
    final ch = _ch;
    if (ch == null || ch.readyState != 'open') return;
    ch.send(jsonEncode({'type': 'get', 'id': id}).toJS);
  }

  Future<void> sendFile(XFile file) async {
    final ch = _ch;
    if (ch == null || ch.readyState != 'open') {
      throw Exception('Not connected to host.');
    }
    final bytes = await file.readAsBytes();
    ch.send(
      jsonEncode({
        'type': 'put-start',
        'name': file.name,
        'size': bytes.length,
      }).toJS,
    );
    await _sendBytes(ch, bytes);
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
    _dlBuf.clear();
    _onChanged();
  }
}
