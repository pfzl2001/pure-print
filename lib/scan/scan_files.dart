// 扫描结果的本地落盘与系统分享
// Android:通过 pure_print/scan 原生通道取 App 私有缓存目录 + FileProvider 分享
// Windows:降级到系统临时目录(分享按钮不显示)
import 'dart:io';

import 'package:flutter/services.dart';

import 'escl_client.dart';

class ScanFiles {
  static const MethodChannel _channel = MethodChannel('pure_print/scan');

  static bool get canShare => Platform.isAndroid;

  static Future<Directory> _dir() async {
    if (Platform.isAndroid) {
      try {
        final p = await _channel.invokeMethod<String>('getScanDir');
        if (p != null && p.isNotEmpty) {
          final d = Directory(p);
          await d.create(recursive: true);
          return d;
        }
      } catch (_) {
        // 原生通道不可用时退回临时目录
      }
    }
    final d = Directory(
        '${Directory.systemTemp.path}${Platform.pathSeparator}pure_print_scans');
    await d.create(recursive: true);
    return d;
  }

  /// 保存扫描结果到私有缓存,返回绝对路径(可直接送去打印)
  static Future<String> save(ScanResult r) async {
    final d = await _dir();
    final ts = DateTime.now()
        .toIso8601String()
        .replaceAll(RegExp(r'[:.]'), '-')
        .replaceAll('T', '_');
    final f = File('${d.path}${Platform.pathSeparator}scan_$ts.${r.extension}');
    await f.writeAsBytes(r.bytes, flush: true);
    return f.absolute.path;
  }

  /// 调起系统分享面板(仅 Android)
  static Future<bool> share(String path, String mime) async {
    if (!Platform.isAndroid) return false;
    try {
      final ok = await _channel.invokeMethod<bool>('shareFile', <String, String>{
        'path': path,
        'mime': mime,
      });
      return ok ?? false;
    } catch (_) {
      return false;
    }
  }

  /// 扫描期间保持屏幕常亮(仅 Android,其它平台空实现)。
  ///
  /// 一页 200dpi 彩色在实测机型上要几十秒到几分钟,期间数据是「挤」出来的。
  /// 若中途息屏,Android 会进入 Doze / App Standby,WiFi 射频降功率、TCP 长连接
  /// 被回收,表现就是「扫描仪停止发送数据」。顶住屏幕常亮能避免这一类掉线。
  /// 用的是窗口级 FLAG_KEEP_SCREEN_ON,不申请任何权限、也不改系统亮度设置。
  static Future<void> keepScreenOn(bool on) async {
    if (!Platform.isAndroid) return;
    try {
      await _channel.invokeMethod<bool>(on ? 'keepScreenOn' : 'allowScreenOff');
    } catch (_) {
      // 老版本原生层没有这两个方法时忽略,不影响扫描本身
    }
  }
}
