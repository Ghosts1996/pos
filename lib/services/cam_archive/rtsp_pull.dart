import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../cam_relay.dart' show rtspAuthorization;
import '../camera_onvif.dart' show withoutUserInfo;

/// Один кадр видео камеры: части кадра без служебных наборов (SPS/PPS).
class CamFrame {
  final List<Uint8List> nals;
  final int rtp; // время камеры, 90 кГц
  final bool key;
  CamFrame(this.nals, this.rtp, this.key);
}

/// Собирает кадры H.264/H.265 из пакетов RTP (RFC 6184, 7798).
class RtpVideo {
  final bool hevc;
  RtpVideo({required this.hevc});

  /// Последние служебные наборы: H.264 — [SPS, PPS], H.265 — [VPS, SPS, PPS].
  final Map<int, Uint8List> _sets = {};
  List<Uint8List>? get sets {
    final want = hevc ? const [32, 33, 34] : const [7, 8];
    return want.every(_sets.containsKey) ? [for (final t in want) _sets[t]!] : null;
  }

  int _type(int first) => hevc ? (first >> 1) & 0x3f : first & 0x1f;

  final _nals = <Uint8List>[];
  BytesBuilder? _part;
  int _seq = -1, _ts = -1;
  bool _broken = false, _key = false;

  void addSet(Uint8List nal) {
    if (nal.isNotEmpty) _sets[_type(nal[0])] = nal;
  }

  void _add(Uint8List nal) {
    if (nal.isEmpty) return;
    final t = _type(nal[0]);
    if (hevc ? (t >= 32 && t <= 34) : (t == 7 || t == 8)) {
      _sets[t] = Uint8List.fromList(nal);
      return;
    }
    // Разделители кадров и подсказки плееру не нужны.
    if (hevc ? t >= 35 : (t == 9 || t == 6)) return;
    if (hevc ? (t >= 16 && t <= 21) : t == 5) _key = true;
    _nals.add(nal);
  }

  CamFrame? _flush() {
    final f = _nals.isEmpty || _broken ? null : CamFrame(List.of(_nals), _ts, _key);
    _nals.clear();
    _part = null;
    _broken = false;
    _key = false;
    return f;
  }

  /// Пакет RTP → готовые кадры (обычно ноль или один).
  List<CamFrame> feed(Uint8List p) {
    final out = <CamFrame>[];
    if (p.length < 13 || p[0] >> 6 != 2) return out;
    var o = 12 + (p[0] & 0x0f) * 4;
    if ((p[0] & 0x10) != 0) {
      if (o + 4 > p.length) return out;
      o += 4 + ((p[o + 2] << 8) | p[o + 3]) * 4;
    }
    var end = p.length;
    if ((p[0] & 0x20) != 0) end -= p[p.length - 1];
    if (o >= end) return out;
    final marker = (p[1] & 0x80) != 0;
    final seq = (p[2] << 8) | p[3];
    final ts = ByteData.sublistView(p).getUint32(4);
    final lost = _seq >= 0 && seq != ((_seq + 1) & 0xffff);
    _seq = seq;
    if (ts != _ts && _ts >= 0 && (_nals.isNotEmpty || _part != null)) {
      final f = _flush();
      if (f != null) out.add(f);
    }
    _ts = ts;
    if (lost) {
      _part = null;
      _broken = true;
    }
    final b = Uint8List.sublistView(p, o, end);
    hevc ? _h265(b) : _h264(b);
    if (marker) {
      final f = _flush();
      if (f != null) out.add(f);
    }
    return out;
  }

  void _many(Uint8List b, int from) {
    for (var i = from; i + 2 <= b.length;) {
      final n = (b[i] << 8) | b[i + 1];
      if (n == 0 || i + 2 + n > b.length) {
        _broken = true;
        return;
      }
      _add(Uint8List.fromList(Uint8List.sublistView(b, i + 2, i + 2 + n)));
      i += 2 + n;
    }
  }

  void _piece(bool start, bool stop, List<int> head, Uint8List body) {
    if (start) _part = BytesBuilder(copy: false)..add(head);
    final p = _part;
    if (p == null) {
      _broken = true;
      return;
    }
    p.add(Uint8List.fromList(body));
    if (stop) {
      _part = null;
      _add(p.takeBytes());
    }
  }

  void _h264(Uint8List b) {
    final t = b[0] & 0x1f;
    if (t >= 1 && t <= 23) {
      _add(Uint8List.fromList(b));
    } else if (t == 24) {
      _many(b, 1);
    } else if (t == 28 && b.length > 2) {
      _piece((b[1] & 0x80) != 0, (b[1] & 0x40) != 0, [(b[0] & 0xe0) | (b[1] & 0x1f)], Uint8List.sublistView(b, 2));
    }
  }

  void _h265(Uint8List b) {
    if (b.length < 3) return;
    final t = (b[0] >> 1) & 0x3f;
    if (t == 48) {
      _many(b, 2);
    } else if (t == 49) {
      if (b.length < 4) return;
      _piece((b[2] & 0x80) != 0, (b[2] & 0x40) != 0, [(b[0] & 0x81) | ((b[2] & 0x3f) << 1), b[1]], Uint8List.sublistView(b, 3));
    } else if (t < 48) {
      _add(Uint8List.fromList(b));
    }
  }
}

/// Видео камеры по RTSP одним соединением TCP — для записи. Живёт, пока
/// камера отдаёт кадры; оборвалось — [run] кончается ошибкой с причиной.
class RtspPull {
  final String url, user, password;
  RtspPull(this.url, this.user, this.password);

  Socket? _s;
  Uint8List _buf = Uint8List(0);
  int _from = 0;
  final _more = StreamController<void>.broadcast();
  bool _done = false;
  int _cseq = 0, _nc = 0;
  String _challenge = '';
  String _session = '';

  void close() {
    _done = true;
    _s?.destroy();
    if (!_more.isClosed) _more.add(null);
  }

  void _push(Uint8List d) {
    final left = _buf.length - _from;
    final b = Uint8List(left + d.length);
    b.setRange(0, left, _buf, _from);
    b.setRange(left, b.length, d);
    _buf = b;
    _from = 0;
    if (b.length > 8 << 20) return close(); // не RTSP: копить без конца нельзя
    if (!_more.isClosed) _more.add(null);
  }

  Future<void> _wait(Duration limit) async {
    if (_done) throw 'камера закрыла соединение';
    await _more.stream.first.timeout(limit, onTimeout: () => throw 'камера молчит');
    if (_done && _buf.length - _from == 0) throw 'камера закрыла соединение';
  }

  /// Следующая часть потока: пакет видео или ответ камеры.
  ({int channel, Uint8List data})? _packet() {
    if (_buf.length - _from < 4 || _buf[_from] != 0x24) return null;
    final n = (_buf[_from + 2] << 8) | _buf[_from + 3];
    if (_buf.length - _from < 4 + n) return null;
    final r = (channel: _buf[_from + 1], data: Uint8List.sublistView(_buf, _from + 4, _from + 4 + n));
    _from += 4 + n;
    return r;
  }

  ({int code, Map<String, String> head, String body})? _reply() {
    final end = RtspHead.end(_buf, _from);
    if (end < 0) return null;
    final lines = latin1.decode(Uint8List.sublistView(_buf, _from, end)).split('\r\n');
    final head = <String, String>{};
    for (final l in lines.skip(1)) {
      final i = l.indexOf(':');
      if (i <= 0) continue;
      final k = l.substring(0, i).trim().toLowerCase(), v = l.substring(i + 1).trim();
      // Камера предлагает и Digest, и Basic: Basic шлёт пароль открыто.
      if (k == 'www-authenticate' && (head[k] ?? '').toLowerCase().startsWith('digest')) continue;
      head[k] = v;
    }
    final n = int.tryParse(head['content-length'] ?? '') ?? 0;
    if (_buf.length - end < n) return null;
    final body = utf8.decode(Uint8List.sublistView(_buf, end, end + n), allowMalformed: true);
    _from = end + n;
    return (code: int.tryParse(lines.first.split(' ').elementAtOrNull(1) ?? '') ?? 0, head: head, body: body);
  }

  void _send(String method, String uri, [Map<String, String> more = const {}]) {
    final auth = _challenge.isEmpty || user.isEmpty ? null : rtspAuthorization(_challenge, method, uri, user, password, ++_nc);
    _s!.add(latin1.encode('$method $uri RTSP/1.0\r\nCSeq: ${++_cseq}\r\nUser-Agent: ZalPOS\r\n'
        '${_session.isEmpty ? '' : 'Session: $_session\r\n'}${auth == null ? '' : 'Authorization: $auth\r\n'}'
        '${more.entries.map((e) => '${e.key}: ${e.value}\r\n').join()}\r\n'));
  }

  Future<({int code, Map<String, String> head, String body})> _ask(String method, String uri, [Map<String, String> more = const {}]) async {
    for (var attempt = 0;; attempt++) {
      _send(method, uri, more);
      while (true) {
        while (_packet() != null) {}
        final r = _buf.length > _from && _buf[_from] != 0x24 ? _reply() : null;
        if (r == null) {
          await _wait(const Duration(seconds: 8));
          continue;
        }
        if (r.code == 401 && attempt == 0 && (r.head['www-authenticate'] ?? '').isNotEmpty && user.isNotEmpty) {
          _challenge = r.head['www-authenticate']!;
          break;
        }
        if (r.code == 401 || r.code == 403) throw 'камера не приняла логин или пароль';
        if (r.code != 200) throw 'камера ответила ${r.code}';
        return r;
      }
    }
  }

  /// Адрес дорожки из SDP: полный, от корня или хвостом к адресу потока.
  static String trackUrl(String base, String control) {
    if (control.isEmpty || control == '*') return base;
    if (control.toLowerCase().startsWith('rtsp')) return control;
    return '${base.endsWith('/') ? base : '$base/'}$control';
  }

  static ({bool hevc, String control, List<Uint8List> sets})? parseSdp(String sdp) {
    final at = RegExp(r'^m=video', multiLine: true).firstMatch(sdp);
    if (at == null) return null;
    var part = sdp.substring(at.start);
    final next = RegExp(r'^m=', multiLine: true).allMatches(part).skip(1).firstOrNull;
    if (next != null) part = part.substring(0, next.start);
    final codec = RegExp(r'^a=rtpmap:\d+\s+([A-Za-z0-9.]+)/', multiLine: true).firstMatch(part)?.group(1)?.toUpperCase() ?? '';
    if (codec != 'H264' && codec != 'H265' && codec != 'HEVC') return null;
    final sets = <Uint8List>[];
    for (final m in RegExp(r'sprop-(?:parameter-sets|vps|sps|pps)=([^;\r\n]+)').allMatches(part)) {
      for (final s in m[1]!.split(',')) {
        try {
          sets.add(base64.decode(base64.normalize(s.trim())));
        } catch (_) {}
      }
    }
    return (
      hevc: codec != 'H264',
      control: RegExp(r'^a=control:(\S+)', multiLine: true).firstMatch(part)?.group(1) ?? '',
      sets: sets,
    );
  }

  Future<void> run(void Function(CamFrame f, RtpVideo video) onFrame) async {
    final u = Uri.parse(withoutUserInfo(url));
    final host = u.host, port = u.hasPort ? u.port : 554;
    try {
      final s = _s = await Socket.connect(host, port, timeout: const Duration(seconds: 6));
      s.setOption(SocketOption.tcpNoDelay, true);
      s.listen(_push, onError: (Object _) => close(), onDone: close, cancelOnError: true);
      final d = await _ask('DESCRIBE', '$u', {'Accept': 'application/sdp'});
      final v = parseSdp(d.body);
      if (v == null) throw 'камера отдаёт видео, которое касса писать не умеет';
      var base = d.head['content-base'] ?? d.head['content-location'] ?? '$u';
      // Адрес внутри ответа бывает чужим (камера за роутером) — берём свой.
      base = base.replaceFirst(RegExp(r'^rtsp://[^/]+', caseSensitive: false), 'rtsp://$host:$port');
      final track = trackUrl(base, v.control).replaceFirst(RegExp(r'^rtsp://[^/]+', caseSensitive: false), 'rtsp://$host:$port');
      final st = await _ask('SETUP', track, {'Transport': 'RTP/AVP/TCP;unicast;interleaved=0-1'});
      final sess = (st.head['session'] ?? '').split(';');
      _session = sess.first.trim();
      final timeout = int.tryParse(RegExp(r'timeout=(\d+)').firstMatch(st.head['session'] ?? '')?.group(1) ?? '') ?? 60;
      final ch = int.tryParse(RegExp(r'interleaved=(\d+)').firstMatch(st.head['transport'] ?? '')?.group(1) ?? '') ?? 0;
      await _ask('PLAY', base, {'Range': 'npt=0.000-'});
      final video = RtpVideo(hevc: v.hevc);
      v.sets.forEach(video.addSet);
      var alive = DateTime.now(), frame = DateTime.now();
      while (!_done) {
        var any = false;
        while (_buf.length > _from) {
          if (_buf[_from] == 0x24) {
            final p = _packet();
            if (p == null) break;
            any = true;
            if (p.channel != ch) continue;
            for (final f in video.feed(p.data)) {
              frame = DateTime.now();
              onFrame(f, video);
            }
          } else {
            if (_buf.length - _from >= 5 && latin1.decode(Uint8List.sublistView(_buf, _from, _from + 5)) != 'RTSP/') {
              _from++; // сбились — ищем начало следующего пакета
              continue;
            }
            if (_reply() == null) break;
            any = true;
          }
        }
        final now = DateTime.now();
        if (now.difference(alive).inSeconds >= (timeout ~/ 3).clamp(10, 25)) {
          alive = now;
          _send('GET_PARAMETER', base);
        }
        if (now.difference(frame).inSeconds > 20) throw 'камера перестала присылать видео';
        if (!any || _buf.length - _from == 0) await _wait(const Duration(seconds: 12));
      }
      throw 'камера закрыла соединение';
    } on SocketException {
      throw 'камера не отвечает';
    } finally {
      close();
      await _more.close();
    }
  }
}

/// Конец заголовка RTSP (после пустой строки) или -1.
class RtspHead {
  static int end(Uint8List b, int from) {
    for (var k = from; k + 3 < b.length; k++) {
      if (b[k] == 13 && b[k + 1] == 10 && b[k + 2] == 13 && b[k + 3] == 10) return k + 4;
    }
    return -1;
  }
}
