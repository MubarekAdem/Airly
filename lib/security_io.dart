import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'package:basic_utils/basic_utils.dart';
import 'package:crypto/crypto.dart';

String digest(List<int> der) => sha256.convert(der).toString();
String shortCode(String fingerprint) => [
  for (int i = 0; i < 16; i += 4) fingerprint.substring(i, i + 4).toUpperCase(),
].join(' ');

Future<(SecurityContext, String)> identity() async {
  final (cert, key) = await Isolate.run(() {
    final pair = CryptoUtils.generateEcKeyPair();
    final private = pair.privateKey as ECPrivateKey;
    final csr = X509Utils.generateEccCsrPem(
      {'CN': 'Airly'},
      private,
      pair.publicKey as ECPublicKey,
    );
    return (
      X509Utils.generateSelfSignedCertificate(private, csr, 1, cA: false),
      CryptoUtils.encodeEcPrivateKeyToPem(private),
    );
  });
  final ctx = SecurityContext();
  if (Platform.isIOS) {
    final rng = Random.secure();
    final password = base64Url.encode(
      List.generate(24, (_) => rng.nextInt(256)),
    );
    final bundle = await Isolate.run(
      () => Pkcs12Utils.generatePkcs12(
        key,
        [cert],
        password: password,
        certPbe: 'PBE-SHA1-3DES',
      ),
    );
    ctx.usePrivateKeyBytes(bundle, password: password);
  } else {
    ctx
      ..useCertificateChainBytes(utf8.encode(cert))
      ..usePrivateKeyBytes(utf8.encode(key));
  }
  return (
    ctx,
    digest(base64Decode(cert.split('-----')[2].replaceAll(RegExp(r'\s'), ''))),
  );
}

HttpClient pinned(String fingerprint) =>
    HttpClient(context: SecurityContext(withTrustedRoots: false))
      ..findProxy = ((_) => 'DIRECT')
      ..connectionTimeout = const Duration(seconds: 8)
      ..badCertificateCallback = (cert, host, port) =>
          digest(cert.der) == fingerprint;

class FlowControl {
  Completer<void>? gate;
  bool cancelled = false;
  void Function()? onCancel;
  bool get paused => gate != null;
  void toggle() {
    if (paused) {
      gate!.complete();
      gate = null;
    } else {
      gate = Completer<void>();
    }
  }

  void cancel() {
    cancelled = true;
    onCancel?.call();
    if (paused) toggle();
  }

  Future<void> check() async {
    while (paused) {
      await gate!.future;
    }
    if (cancelled) throw const HttpException('Transfer cancelled');
  }
}

const pairingPage =
    r'''<!doctype html><meta charset=utf-8><meta name=viewport content="width=device-width,initial-scale=1"><link rel="icon" href="/airly.png"><title>Pair with Airly</title>
<style>body{background:#faf8f2;color:#25232c;max-width:420px;margin:10vh auto;padding:22px;font:17px/1.5 system-ui}b{color:#5943bb}h1{letter-spacing:-1.5px}input,button{box-sizing:border-box;font:inherit;width:100%;border:0;border-radius:20px;padding:16px}input{letter-spacing:8px;font-size:26px;background:#ebe6ff;color:#262135;text-align:center}button{margin-top:16px;background:#25232c;color:white;cursor:pointer}@media(prefers-color-scheme:dark){body{background:#19181d;color:#faf8f2}b{color:#c3baff}button{background:#755bd4}}</style>
<img alt="" src="/airly.png" width="44" style="border-radius:12px;vertical-align:middle"> <b>Airly</b><h1>Pair with host</h1><p>Enter the six digits shown on the host, then approve this device there.</p><form><input aria-label="Session PIN" required type=password inputmode=numeric pattern="[0-9]{6}" maxlength=6 autocomplete=off><button>Request access</button></form><p role=status></p>
<script>document.querySelector('form').onsubmit=async e=>{e.preventDefault();const b=document.querySelector('button'),p=document.querySelector('[role=status]');b.disabled=true;p.textContent='Waiting for host approval…';try{let r=await fetch('/pair',{method:'POST',body:document.querySelector('input').value});if(!r.ok)throw Error();location.replace('/'+await r.text()+'/')}catch{p.textContent='Pairing failed. Check the PIN and host approval.';b.disabled=false}}</script>''';
