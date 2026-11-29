// eSCL 失败判定回归测试:用一个假的扫描仪服务端复刻 L3350 的异常行为,
// 不依赖任何真机,专门验证「扫描怎么算失败」这块逻辑。
//
// 用法(项目根目录):
//   dart --packages=.dart_tool/package_config.json tool/test_escl_failure.dart [ok|truncate|stall]
//
//   ok        —— 正常发完整 JPEG,应以成功结束,并触发进度回调
//   truncate  —— chunked 发一半就断连接:必须报「数据不完整」并丢弃
//                (旧版会把这半张图当成功存下来,这是本次修的隐患)
//   stall     —— 发一半后既不关连接也不再发:应在停滞阈值(默认 120s)时报错
//                (旧版要干等 300s 兜底超时才失败)
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:pure_print/scan/escl_client.dart';

/// 服务端监听端口,由 main 写入,路由里用来拼绝对 Location
late int _port;

const _capsXml = '''<?xml version="1.0" encoding="UTF-8"?><scan:ScannerCapabilities xmlns:scan="http://schemas.hp.com/imaging/escl/2011/05/03"
 xmlns:pwg="http://www.pwg.org/schemas/2010/12/sm">
<pwg:Version>2.9</pwg:Version>
<pwg:MakeAndModel>Mock eSCL Scanner</pwg:MakeAndModel>
<pwg:SerialNumber>MOCK0001</pwg:SerialNumber>
<scan:Manufacturer>PurePrint</scan:Manufacturer>
<scan:Platen><scan:PlatenInputCaps>
<scan:MinWidth>96</scan:MinWidth><scan:MaxWidth>2550</scan:MaxWidth>
<scan:MinHeight>96</scan:MinHeight><scan:MaxHeight>3510</scan:MaxHeight>
<scan:SettingProfiles><scan:SettingProfile>
<scan:ColorModes><scan:ColorMode>RGB24</scan:ColorMode>
<scan:ColorMode>Grayscale8</scan:ColorMode></scan:ColorModes>
<scan:DocumentFormats>
<pwg:DocumentFormat>image/jpeg</pwg:DocumentFormat>
<pwg:DocumentFormat>application/pdf</pwg:DocumentFormat>
</scan:DocumentFormats>
<scan:SupportedResolutions><scan:DiscreteResolutions>
<scan:DiscreteResolution><scan:XResolution>100</scan:XResolution>
<scan:YResolution>100</scan:YResolution></scan:DiscreteResolution>
<scan:DiscreteResolution><scan:XResolution>200</scan:XResolution>
<scan:YResolution>200</scan:YResolution></scan:DiscreteResolution>
</scan:DiscreteResolutions></scan:SupportedResolutions>
</scan:SettingProfile></scan:SettingProfiles>
</scan:PlatenInputCaps></scan:Platen>
<scan:SupportedIntents><scan:Intent>Document</scan:Intent></scan:SupportedIntents>
</scan:ScannerCapabilities>''';

const _statusXml = '''<?xml version="1.0" encoding="UTF-8"?>
<scan:ScannerStatus xmlns:scan="http://schemas.hp.com/imaging/escl/2011/05/03"
 xmlns:pwg="http://www.pwg.org/schemas/2010/12/sm">
<pwg:Version>2.9</pwg:Version><pwg:State>Idle</pwg:State>
</scan:ScannerStatus>''';

/// 造一段「头部像样、但没有结束标记」的 JPEG:
/// FF D8 FF E0 开头,填充若干字节,默认故意不带 FF D9。
Uint8List _partialJpeg(int size, {bool eoi = false}) {
  final b = Uint8List(size);
  b[0] = 0xFF;
  b[1] = 0xD8;
  b[2] = 0xFF;
  b[3] = 0xE0;
  for (var i = 4; i < size; i++) {
    // 避开 0xFF,保证填充里不会意外凑出 FFD9
    b[i] = 0x20 + (i % 0x5F);
  }
  if (eoi && size >= 2) {
    b[size - 2] = 0xFF;
    b[size - 1] = 0xD9;
  }
  return b;
}

void main(List<String> args) async {
  final mode = args.isEmpty ? 'truncate' : args.first;
  final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  final port = server.port;
  _port = port;
  stdout.writeln('模拟扫描仪已启动: http://127.0.0.1:$port/eSCL  (模式: $mode)');

  server.listen((sock) {
    final buf = BytesBuilder();
    var handled = false;
    sock.listen((d) {
      if (handled) return;
      buf.add(d);
      final s = latin1.decode(buf.toBytes(), allowInvalid: true);
      final headEnd = s.indexOf('\r\n\r\n');
      if (headEnd < 0) return;
      handled = true;
      final requestLine = s.substring(0, s.indexOf('\r\n'));
      final parts = requestLine.split(' ');
      final method = parts[0];
      final path = parts.length > 1 ? parts[1] : '/';
      _route(method, path, sock, mode);
    }, onError: (_) {}, cancelOnError: true);
  });

  final client = EsclClient();
  final dev = EsclDevice(
    host: '127.0.0.1',
    port: port,
    rs: 'eSCL',
    tls: false,
    name: 'Mock',
  );
  final params = ScanParams()
    ..resolution = 100
    ..colorMode = 'Grayscale8'
    ..documentFormat = 'image/jpeg';

  final sw = Stopwatch()..start();
  var lastBytes = 0;
  try {
    final r = await client.scan(
      dev,
      params,
      onProgress: (m) => stdout.writeln('  [${sw.elapsed.inSeconds}s] $m'),
      onBytes: (received, estimated) {
        if (received != lastBytes) {
          lastBytes = received;
          stdout.writeln('  进度回调: $received / $estimated B '
              '(${(received / estimated * 100).toStringAsFixed(0)}%)');
        }
      },
    );
    stdout.writeln('\n结果: 成功  ${r.bytes.length} B  '
        '${r.mimeType}  ${sw.elapsed.inMilliseconds} ms');
    stdout.writeln(mode == 'ok' ? 'PASS' : 'FAIL(本应报错却成功了)');
  } catch (e) {
    stdout.writeln('\n结果: 失败  ${sw.elapsed.inMilliseconds} ms');
    stdout.writeln('  错误: $e');
    stdout.writeln(mode == 'ok' ? 'FAIL(本应成功)' : 'PASS(按预期报错)');
  } finally {
    await server.close();
    exit(0);
  }
}

void _route(String method, String path, Socket sock, String mode) {
  void plain(int status, String body, {Map<String, String>? extra}) {
    final bytes = utf8.encode(body);
    final sb = StringBuffer('HTTP/1.1 $status OK\r\n');
    sb.write('Content-Length: ${bytes.length}\r\n');
    sb.write('Content-Type: text/xml\r\n');
    sb.write('Connection: close\r\n');
    extra?.forEach((k, v) => sb.write('$k: $v\r\n'));
    sb.write('\r\n');
    sock.add(latin1.encode(sb.toString()));
    sock.add(bytes);
    sock.flush().then((_) => sock.destroy());
  }

  if (method == 'GET' && path.endsWith('ScannerCapabilities')) {
    plain(200, _capsXml);
  } else if (method == 'GET' && path.endsWith('ScannerStatus')) {
    plain(200, _statusXml);
  } else if (method == 'POST' && path.endsWith('ScanJobs')) {
    plain(201, '', extra: {
      'Location': 'http://127.0.0.1:$_port/eSCL/ScanJobs/mock-job',
    });
  } else if (method == 'DELETE') {
    plain(200, '');
  } else if (method == 'GET' && path.endsWith('NextDocument')) {
    _streamDocument(sock, mode);
  } else {
    plain(404, '');
  }
}

/// 复刻 L3350 的 chunked 输出:先发 200 + 头,再分批吐数据,
/// 但**始终不发 chunked 终止块**(真机就是这样,所以不能等连接结束)。
void _streamDocument(Socket sock, String mode) {
  const total = 64 * 1024;
  final body = _partialJpeg(total, eoi: true);

  sock.add(latin1.encode('HTTP/1.1 200 OK\r\n'
      'Content-Type: image/jpeg\r\n'
      'Transfer-Encoding: chunked\r\n'
      'Connection: close\r\n'
      '\r\n'));

  // 分两批发,模拟真机挤数据。注意每个 chunk 的长度必须和数据严格一致,
  // 否则客户端会把尾部字节当成下一个 chunk 头,解出非法长度。
  final half = total ~/ 2;
  sock.add(latin1.encode('${half.toRadixString(16)}\r\n'));
  sock.add(body.sublist(0, half));
  sock.add(latin1.encode('\r\n'));
  sock.flush();

  if (mode == 'truncate') {
    // 半张图就直接断开:客户端必须识别为「数据不完整」
    Timer(const Duration(milliseconds: 300), sock.destroy);
    return;
  }
  if (mode == 'stall') {
    // 半张图之后既不关连接、也不再发:客户端应由停滞检测报错
    return;
  }

  // ok:把剩下的字节(末尾带 FFD9)+ chunked 终止块补齐,一次发完
  Timer(const Duration(milliseconds: 300), () {
    final rest = body.sublist(half);
    sock.add(latin1.encode('${rest.length.toRadixString(16)}\r\n'));
    sock.add(rest);
    sock.add(latin1.encode('\r\n0\r\n\r\n'));
    sock.flush();
  });
}
