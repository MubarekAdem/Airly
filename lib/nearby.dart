import 'dart:io';
import 'dart:convert';
import 'package:nsd/nsd.dart';

class Nearby {
  final void Function() changed;
  Nearby(this.changed);
  static const type = '_airlyfile._tcp';
  Registration? ad;
  Discovery? scan;
  Process? publisher, browser;
  final hosts = <String, String>{};
  String? issue;
  Future<void> advertise(int port) async {
    final name = 'Airly • ${Platform.operatingSystem} $port';
    try {
      if (Platform.isLinux) {
        final proc = publisher = await Process.start('avahi-publish-service', [
          name,
          type,
          '$port',
        ]);
        proc.exitCode.then((_) {
          if (publisher == proc) failed();
        });
      } else {
        ad = await register(Service(name: name, type: type, port: port));
      }
    } catch (_) {
      failed();
    }
  }

  void failed() {
    issue = 'Discovery unavailable. Use the session link.';
    changed();
  }

  Future<void> browse() async {
    issue = null;
    try {
      if (Platform.isLinux) {
        final proc = browser = await Process.start('avahi-browse', [
          '-rpk',
          type,
        ]);
        proc.exitCode.then((_) {
          if (browser == proc) failed();
        });
        proc.stdout
            .transform(utf8.decoder)
            .transform(const LineSplitter())
            .listen((line) {
              if (browser != proc) return;
              final p = line.split(';');
              if (p.length < 6 || p[2] != 'IPv4') return;
              if (p[0] == '=' &&
                  p.length > 8 &&
                  InternetAddress.tryParse(p[7]) != null &&
                  int.tryParse(p[8]) != null) {
                hosts[p[3]] = 'https://${p[7]}:${p[8]}/';
              } else if (p.first == '-') {
                hosts.remove(p[3]);
              }
              changed();
            });
      } else {
        final d = scan = await startDiscovery(
          type,
          ipLookupType: IpLookupType.v4,
        );
        void refresh() {
          if (scan != d) return;
          hosts.clear();
          for (final s in d.services) {
            final ip = s.addresses?.firstOrNull;
            if (ip != null && s.port != null)
              hosts[s.name ?? ip.address] = 'https://${ip.address}:${s.port}/';
          }
          changed();
        }

        d.addListener(refresh);
        refresh();
      }
    } catch (_) {
      failed();
    }
  }

  Future<void> close() async {
    final a = ad, d = scan;
    ad = null;
    scan = null;
    publisher?.kill();
    browser?.kill();
    publisher = null;
    browser = null;
    hosts.clear();
    issue = null;
    try {
      if (a != null) await unregister(a);
      if (d != null) await stopDiscovery(d);
    } catch (_) {}
  }
}
