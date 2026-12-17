import 'dart:async';
import 'security.dart';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

String nonce() =>
    base64Url.encode(List.generate(18, (_) => Random.secure().nextInt(256)));
String nameOf(File f) => f.uri.pathSegments.last;
String size(int n) {
  var i = 0;
  double v = n.toDouble();
  while (v >= 1024 && i < 4) {
    v /= 1024;
    i++;
  }
  return '${v.toStringAsFixed(i == 0 ? 0 : 1)} ${['B', 'KB', 'MB', 'GB', 'TB'][i]}';
}

class Airly {
  List<int> icon = const [];
  final Directory folder;
  final void Function() changed;
  Airly(this.folder, this.changed);
  final files = <String, File>{};
  final received = <File>[];
  final events = <String>[];
  final controls = <String, FlowControl>{};
  final pending = <String, Completer<bool>>{};
  final guests = <String, String>{};
  final attempts = <String, List<DateTime>>{};
  String pin = '', fingerprint = '';
  Future<void> pair(HttpRequest req) async {
    final out = req.response;
    final address = req.connectionInfo!.remoteAddress.address;
    final times = attempts.putIfAbsent(address, () => []);
    times.removeWhere((t) => DateTime.now().difference(t).inSeconds >= 60);
    if (times.length >= 6 || pending.containsKey(address)) {
      out.statusCode = 429;
      return;
    }
    times.add(DateTime.now());
    if (req.contentLength != 6 ||
        await utf8.decoder
                .bind(req)
                .join()
                .timeout(const Duration(seconds: 8)) !=
            pin) {
      out.statusCode = 403;
      return;
    }
    final decision = Completer<bool>();
    pending[address] = decision;
    changed();
    final accepted = await decision.future.timeout(
      const Duration(seconds: 60),
      onTimeout: () => false,
    );
    pending.remove(address);
    changed();
    if (!accepted || server == null) {
      out.statusCode = 403;
      return;
    }
    final token = nonce();
    guests[token] = address;
    changed();
    out.write(token);
  }

  final active = <String, ({String title, double? ratio, String speed})>{};
  Stream<List<int>> monitor(
    Stream<List<int>> source,
    String title,
    int total,
  ) async* {
    final id = nonce();
    final control = controls[id] = FlowControl();
    final elapsed = Stopwatch()..start();
    var count = 0, last = -200;
    try {
      await for (final chunk in source) {
        await control.check();
        count += chunk.length;
        final ms = elapsed.elapsedMilliseconds;
        if (ms - last >= 150) {
          last = ms;
          active[id] = (
            title: title,
            ratio: total > 0 ? count / total : null,
            speed: ms < 150
                ? size(count)
                : '${size(count)} · ${size(count * 1000 ~/ ms)}/s',
          );
          changed();
        }
        yield chunk;
      }
    } finally {
      controls.remove(id);
      active.remove(id);
      changed();
    }
  }

  HttpServer? server;
  bool uploads = false;

  String? get link => server == null
      ? null
      : 'https://${server!.address.address}:${server!.port}/';
  void log(String s) {
    events.insert(0, s);
    changed();
  }

  Future<void> start(String address) async {
    final (ctx, hash) = await identity();
    fingerprint = hash;
    pin = Random.secure().nextInt(1000000).toString().padLeft(6, '0');
    final s = await HttpServer.bindSecure(address, 0, ctx);
    server = s;

    s.listen(handle);
    changed();
  }

  Future<void> stop() async {
    final s = server;
    server = null;
    for (final c in controls.values) {
      c.cancel();
    }
    for (final d in pending.values) {
      if (!d.isCompleted) d.complete(false);
    }
    guests.clear();
    attempts.clear();
    uploads = false;
    changed();
    await s?.close(force: true);
  }

  Future<void> handle(HttpRequest r) async {
    final out = r.response;
    out.headers.set('Cache-Control', 'no-store');
    out.headers.set('Referrer-Policy', 'no-referrer');
    out.headers.set('X-Content-Type-Options', 'nosniff');
    out.headers.set('Access-Control-Allow-Origin', '*');
    out.headers.set('Access-Control-Allow-Methods', 'GET, POST, PUT, OPTIONS');
    out.headers.set('Access-Control-Allow-Headers', 'Content-Type');
    try {
      if (r.method == 'OPTIONS') {
        out.statusCode = 204;
        return;
      }
      if (r.method == 'GET' && r.uri.path == '/airly.png') {
        out.headers.contentType = ContentType('image', 'png');
        out.add(icon);
        return;
      }
      final path = r.uri.pathSegments;
      if (r.uri.path == '/' && r.method == 'GET') {
        out.headers.contentType = ContentType.html;
        out.write(pairingPage);
        return;
      }
      if (r.uri.path == '/pair' && r.method == 'POST') {
        await pair(r);
        return;
      }
      if (server == null ||
          path.length != 2 ||
          guests[path.first] != r.connectionInfo!.remoteAddress.address) {
        out.statusCode = 404;
        return;
      }
      final id = path.last;
      if (r.method == 'GET') {
        if (id.isEmpty) {
          out.headers.contentType = ContentType.html;
          out.write(page);
          return;
        }
        if (id == 'list') {
          out.headers.contentType = ContentType.json;
          out.write(
            jsonEncode({
              'uploads': uploads,
              'files': [
                for (final e in files.entries)
                  if (e.value.existsSync())
                    {
                      'id': e.key,
                      'name': nameOf(e.value),
                      'size': e.value.lengthSync(),
                    },
              ],
            }),
          );
          return;
        }
        final file = files[id];
        if (file == null) {
          out.statusCode = 404;
          return;
        }
        if (r.uri.queryParameters['preview'] == '1') {
          final type = switch (nameOf(file).split('.').last.toLowerCase()) {
            'jpg' || 'jpeg' => 'jpeg',
            'png' => 'png',
            'webp' => 'webp',
            _ => null,
          };
          if (type == null || await file.length() > 5000000) {
            out.statusCode = 404;
            return;
          }
          out.headers.contentType = ContentType('image', type);
          await out.addStream(file.openRead());
          return;
        }
        out.headers.contentType = ContentType.binary;
        out.headers.set(
          'Content-Disposition',
          "attachment; filename*=UTF-8''${Uri.encodeComponent(nameOf(file))}",
        );
        out.contentLength = await file.length();
        await out.addStream(
          monitor(
            file.openRead(),
            'Sending ${nameOf(file)}',
            out.contentLength,
          ),
        );
        await out.close();
        log('Sent · ${nameOf(file)}');
        return;
      }
      if (r.method == 'PUT' && id == 'upload' && uploads) {
        final name = r.uri.queryParameters['name'] ?? '';
        if (name.trim().isEmpty ||
            name.startsWith('.') ||
            RegExp(r'[\x00-\x1f/\\:*?"<>|]').hasMatch(name)) {
          out.statusCode = 400;
          return;
        }
        final tmp = File('${folder.path}/.${nonce()}.part');
        try {
          await monitor(
            r,
            'Receiving $name',
            r.contentLength,
          ).pipe(tmp.openWrite());
          var target = File('${folder.path}/$name');
          while (target.existsSync()) {
            target = File('${folder.path}/${nonce().substring(0, 6)}-$name');
          }
          tmp.renameSync(target.path);
          received.insert(0, target);
          log('Received · ${nameOf(target)}');
          out.write(nameOf(target));
        } finally {
          if (await tmp.exists()) await tmp.delete();
        }
        return;
      }
      out.statusCode = 403;
    } catch (_) {
      try {
        out.statusCode = 500;
      } catch (_) {}
      log('Transfer interrupted');
    } finally {
      try {
        await out.close();
      } catch (_) {}
    }
  }
}

const page = r'''<!doctype html>
<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<link rel="icon" href="/airly.png"><title>Airly • Receive files</title>
<style>
*{box-sizing:border-box}body{--paper:#faf8f2;--ink:#25232c;--card:#fffefa;--line:#dedbd4;--muted:#635f6a;--accent:#5943bb;--wash:#e9e4ff;--green:#21624a;margin:auto;max-width:850px;padding:24px clamp(16px,5vw,44px) 56px;background:var(--paper);color:var(--ink);font:16px/1.45 system-ui,sans-serif}
@media(prefers-color-scheme:dark){body{--paper:#19181d;--ink:#faf8f2;--card:#25242b;--line:#403e48;--muted:#c2bfcb;--accent:#c3baff;--wash:#383152;--green:#90dbaf}}
header,.row,article,nav{display:flex;align-items:center;gap:12px}header strong{font-size:28px;letter-spacing:-1.4px}header svg{color:var(--accent)}
#state{margin-left:auto;font-size:14px;color:var(--green);font-weight:600}#state.off{color:var(--muted)}
h1{font-size:clamp(35px,6vw,52px);letter-spacing:-.055em;line-height:1.1;margin:36px 0 6px}
p,small,footer{color:var(--muted);margin:0}small{display:block;font-size:14px}footer{margin-top:30px;font-size:13px}
section{margin:22px 0;border-radius:24px;background:var(--wash);padding:22px}
section p{font-size:14px;margin:6px 0 16px}h2{font-size:20px;letter-spacing:-.6px;margin:0}
button,a,input{font:inherit;color:inherit}button,a{cursor:pointer;display:inline-flex;align-items:center;justify-content:center;gap:8px;min-height:46px;border:none;background:var(--ink);color:var(--paper);border-radius:30px;text-decoration:none;padding:10px 18px;font-weight:600}
button:disabled{opacity:.45;cursor:default}a,.soft{background:var(--wash);color:var(--accent);padding:10px 14px}button:hover,a:hover{filter:brightness(.93)}
nav{flex-wrap:wrap;justify-content:space-between;margin:26px 0 12px}
input{min-width:0;width:100%;padding:13px 16px;border:1px solid var(--line);border-radius:16px;background:var(--card)}
article{padding:16px 0;border-bottom:1px solid var(--line)}
.info{min-width:0;flex:1;overflow-wrap:anywhere}.info b{font-weight:600}.tile,img{height:50px;width:50px;object-fit:cover;border-radius:14px}.tile{display:grid;place-items:center;background:var(--wash);color:var(--accent);font-size:12px;font-weight:750}
progress{width:100%;accent-color:var(--accent)}#empty{text-align:center;padding:32px 8px}#drop{margin-top:26px;border:2px dashed var(--line);border-radius:22px;padding:24px;text-align:center}#drop p{font-size:14px;margin:6px 0 14px}#drop.over{background:var(--wash);border-color:var(--accent)}
[hidden]{display:none!important}svg{width:23px;height:23px;stroke:currentColor;stroke-width:2;fill:none;stroke-linecap:round;stroke-linejoin:round}
@media(max-width:480px){article{gap:9px}section{padding:18px}section button{width:100%}.tile,img{width:42px;height:46px}a{padding:10px 12px}}
</style></head><body>
<header><img alt="" src="/airly.png" style="width:36px;height:36px;border-radius:10px"><strong>Airly</strong><span role="status" id="state">Connecting…</span></header>
<h1>Receive files</h1><p id="total"></p>
<section><h2 id="mode">Auto-receive</h2><p id="hint">Download all current and new files from this host. Only enable this if you trust the sender.</p>
<button id="auto" disabled>Start auto-receive</button></section>
<nav><h2>Shared files</h2><button class="soft" id="send" hidden>↑ Send files</button></nav>
<input id="search" type="search" placeholder="Search files" aria-label="Search files" hidden>
<main></main><p id="empty">Waiting for the host…</p>
<div id="drop" hidden><h2>Send to host</h2><p>Drop files here or choose them from your device.</p><input id="pick" type="file" multiple hidden><button id="choose">＋ Choose files</button></div>
<div id="queue" aria-live="polite"></div>
<footer>Keep this tab open. Transfers use local TLS.</footer>
<script>
const $=id=>document.getElementById(id),list=document.querySelector('main'),seen=new Set(),jobs=[];
let files=[],online=false,auto=false,last='',timer,sending=false;
const size=n=>{let i=0;while(n>=1024&&i<4){i++;n/=1024}return n.toFixed(i?1:0)+' '+['B','KB','MB','GB','TB'][i]};
function node(tag,parent,text,cls){let e=document.createElement(tag);if(text)e.textContent=text;if(cls)e.className=cls;parent.append(e);return e}
function render(){
 list.replaceChildren();
 const visible=files.filter(f=>f.name.toLowerCase().includes($('search').value.toLowerCase()));
 $('empty').hidden=visible.length>0;
 $('empty').textContent=files.length?'No matching files':'New files will appear here automatically.';
 for(const f of visible){
 const row=node('article',list),tile=node('div',row,'','tile');
 tile.textContent=f.name.includes('.')?f.name.split('.').pop().slice(0,4).toUpperCase():'FILE';
 if(/\.(jpg|jpeg|png|webp)$/i.test(f.name)&&f.size<=5000000){
 const img=document.createElement('img');img.loading='lazy';img.alt='';img.src=f.id+'?preview=1';img.onerror=()=>img.remove();tile.replaceChildren(img)}
 const info=node('div',row,'','info');node('b',info,f.name);node('small',info,size(f.size));
 const a=node('a',row,'Save');a.href=f.id;a.download=f.name;a.setAttribute('aria-label','Save '+f.name);a.onclick=()=>seen.add(f.id)
 }}
function next(){
 clearTimeout(timer);
 if(!auto||!online)return;
 const f=files.find(f=>!seen.has(f.id));if(!f)return;
 seen.add(f.id);
 const a=node('a',document.body);a.hidden=true;a.download=f.name;a.href=f.id;a.click();a.remove();
 timer=setTimeout(next,1000);
}
$('auto').onclick=()=>{
 auto=!auto;
 $('mode').textContent=auto?'Auto-receive is on':'Auto-receive';
 $('auto').textContent=auto?'Stop auto-receive':'Start auto-receive';
 $('hint').textContent=auto?'Allow multiple downloads if prompted. Check Downloads and use Save for any blocked files.':'Download remaining and new files from this host. Only enable this if you trust the sender.';
 next()
};
$('search').oninput=render;
async function sync(){
 const controller=new AbortController(),timeout=setTimeout(()=>controller.abort(),7000);
 try{
 const res=await fetch('list',{signal:controller.signal,cache:'no-store'});
 if(!res.ok)throw Error();
 const data=await res.json(),key=JSON.stringify(data.files);
 const resume=!online;online=true;$('state').className='';$('state').textContent='● Connected';
 $('auto').disabled=false;$('drop').hidden=$('send').hidden=!data.uploads;
 if(last!==key){
 last=key;files=data.files;
 $('total').textContent=files.length+' file'+(files.length===1?'':'s')+' · '+size(files.reduce((n,f)=>n+f.size,0));
 $('search').hidden=files.length<2&&!$('search').value;render();
 }
 if(resume||auto)next()
 }catch{online=false;$('state').textContent='Reconnecting…';$('state').className='off';$('auto').disabled=!auto;$('drop').hidden=$('send').hidden=true}
 finally{clearTimeout(timeout);setTimeout(sync,online?1800:4000)}
}
function enqueue(items){
 for(const f of items){
 const row=node('article',$('queue')),info=node('div',row,'','info');node('b',info,f.name);
 const status=node('small',info,'Queued'),bar=node('progress',info),button=node('button',row,'Cancel','soft');
 const job={f,row,status,bar,button};button.onclick=()=>{job.skip=true;row.remove()};jobs.push(job);
 }pump()
}
function pump(){
 if(sending)return;
 const j=jobs.shift();if(!j)return;if(j.skip)return pump();
 sending=true;
 const x=new XMLHttpRequest();x.open('PUT','upload?name='+encodeURIComponent(j.f.name));
 j.status.textContent='Sending…';j.button.onclick=()=>x.abort();
 x.upload.onprogress=e=>{if(e.total){j.bar.value=e.loaded/e.total;j.status.textContent=size(e.loaded)+' / '+size(e.total)}};
 x.onloadend=()=>{sending=false;j.bar.hidden=true;
 if(x.status===200){j.status.textContent='Sent · '+size(j.f.size);j.button.remove()}
 else{j.status.textContent='Not sent';j.button.textContent='Retry';j.button.onclick=()=>{j.row.remove();enqueue([j.f])}}
 pump()};x.send(j.f)
}
$('send').onclick=$('choose').onclick=()=>$('pick').click();
$('pick').onchange=e=>{enqueue(e.target.files);e.target.value=''};
document.ondragover=e=>{e.preventDefault();$('drop').className='over'};
document.ondragleave=()=>$('drop').className='';
document.ondrop=e=>{e.preventDefault();$('drop').className='';if(!$('drop').hidden)enqueue(e.dataTransfer.files)};
sync();
</script></body></html>''';
