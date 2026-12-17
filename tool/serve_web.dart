import 'dart:convert';
import 'dart:io';

final _rooms = <String, ({String? offer, String? answer, DateTime updated})>{};

ContentType _mime(String path) {
  final ext = path.split('.').last.toLowerCase();
  return switch (ext) {
    'html' => ContentType.html,
    'js' || 'mjs' => ContentType('application', 'javascript', charset: 'utf-8'),
    'css' => ContentType('text', 'css', charset: 'utf-8'),
    'json' => ContentType.json,
    'png' => ContentType('image', 'png'),
    'svg' => ContentType('image', 'svg+xml'),
    'ico' => ContentType('image', 'x-icon'),
    'wasm' => ContentType('application', 'wasm'),
    'otf' => ContentType('font', 'otf'),
    'ttf' => ContentType('font', 'ttf'),
    'woff2' => ContentType('font', 'woff2'),
    _ => ContentType.binary,
  };
}

Future<void> main(List<String> args) async {
  final port = args.isNotEmpty ? int.tryParse(args.first) ?? 8080 : 8080;
  final root = Directory('build/web').absolute;
  if (!root.existsSync()) {
    stderr.writeln('build/web not found. Run: flutter build web');
    exit(1);
  }
  final server = await HttpServer.bind(InternetAddress.anyIPv4, port);
  stdout.writeln('Serving ${root.path} on http://0.0.0.0:$port/');

  await for (final req in server) {
    final out = req.response;
    out.headers.set('Access-Control-Allow-Origin', '*');
    out.headers.set('Access-Control-Allow-Methods', 'GET, POST, OPTIONS');
    out.headers.set('Access-Control-Allow-Headers', 'Content-Type');
    if (req.method == 'OPTIONS') {
      out.statusCode = 204;
      await out.close();
      continue;
    }

    try {
      final segs = req.uri.pathSegments;
      if (segs.length == 3 && segs[0] == 'signal') {
        final room = segs[1];
        final kind = segs[2];
        // Clean stale rooms older than 15 minutes.
        final now = DateTime.now();
        _rooms.removeWhere((_, v) => now.difference(v.updated).inMinutes > 15);

        if (req.method == 'POST' && (kind == 'offer' || kind == 'answer')) {
          final body = await utf8.decoder.bind(req).join();
          final prev = _rooms[room];
          _rooms[room] = (
            offer: kind == 'offer' ? body : prev?.offer,
            answer: kind == 'answer' ? body : prev?.answer,
            updated: now,
          );
          out.statusCode = 200;
          out.write('ok');
          await out.close();
          continue;
        }
        if (req.method == 'GET' && (kind == 'offer' || kind == 'answer')) {
          final entry = _rooms[room];
          final value = kind == 'offer' ? entry?.offer : entry?.answer;
          if (value == null) {
            out.statusCode = 404;
          } else {
            out.headers.contentType = ContentType.text;
            out.write(value);
          }
          await out.close();
          continue;
        }
      }

      var rel = req.uri.path == '/' ? '/index.html' : req.uri.path;
      if (rel.contains('..')) {
        out.statusCode = 403;
        await out.close();
        continue;
      }
      var file = File('${root.path}$rel');
      if (!file.existsSync()) {
        file = File('${root.path}/index.html');
      }
      out.headers.contentType = _mime(file.path);
      await out.addStream(file.openRead());
      await out.close();
    } catch (_) {
      try {
        out.statusCode = 500;
        await out.close();
      } catch (_) {}
    }
  }
}
