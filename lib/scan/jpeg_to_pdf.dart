// JPEG → PDF 本地封装。
//
// 背景:实测 EPSON L3350 在请求 application/pdf 时,NextDocument 的 chunked
// 流会在约 128 KB 处停止推送(Python/Dart 均复现,最终超时并残留 job),
// 而 image/jpeg 流稳定。因此扫描器对「PDF 文档」选项实际请求 JPEG,
// 取回图像后由本模块在 App 本地封装成单页 PDF。
//
// 该模块独立成文件是为了隔离 package:pdf/widgets.dart 对 dart:ui 的依赖:
// tool/escl_probe.dart 是纯 Dart VM 脚本,不能直接引入 Flutter 端代码。
import 'dart:typed_data';

import 'package:pdf/pdf.dart' as pdfcore;
import 'package:pdf/widgets.dart' as pw;

class JpegToPdf {
  /// 把一页 JPEG 扫描图封装成单页 A4 PDF,返回 PDF 字节。
  ///
  /// [width]/[height] 为扫描像素尺寸,仅用于判定横竖方向;
  /// 图像按 contain 方式放入页面,不拉伸变形。
  static Future<Uint8List> convert(
    Uint8List jpeg, {
    int width = 0,
    int height = 0,
  }) async {
    final doc = pw.Document();
    final image = pw.MemoryImage(jpeg);
    final landscape = width > height;
    final pageFormat = landscape
        ? const pdfcore.PdfPageFormat(842, 595) // A4 横向(点)
        : pdfcore.PdfPageFormat.a4; // A4 纵向(595×842 点)
    doc.addPage(
      pw.Page(
        pageFormat: pageFormat,
        margin: const pw.EdgeInsets.all(8),
        build: (_) => pw.Center(
          child: pw.Image(image, fit: pw.BoxFit.contain),
        ),
      ),
    );
    return doc.save();
  }
}
