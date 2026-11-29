// 扫描页:发现 eSCL 扫描仪 → 读取能力 → 设置参数 → 扫描 → 预览 / 保存 / 送去打印
// 使用标准 eSCL(AirScan / Mopria)协议,不依赖任何厂商 SDK
import 'dart:async';
import 'dart:math';

import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../ipp/ipp_client.dart';
import '../print/print_service.dart';
import '../scan/escl_client.dart';
import '../scan/escl_discovery.dart';
import '../scan/jpeg_to_pdf.dart';
import '../scan/scan_files.dart';
import 'print_settings_page.dart';

// 扫描设置记忆:下次进入扫描页自动恢复上次选择
const String _kPrefResolution = 'scan_resolution';
const String _kPrefColorMode = 'scan_color_mode';
const String _kPrefFormat = 'scan_document_format';
const String _kPrefIntent = 'scan_intent';
const String _kPrefCompression = 'scan_compression';

class ScanPage extends StatefulWidget {
  final IppPrinter? printer;
  final PrintOptions defaults;
  final void Function(PrintOptions options) onSaveDefault;

  const ScanPage({
    super.key,
    this.printer,
    required this.defaults,
    required this.onSaveDefault,
  });

  @override
  State<ScanPage> createState() => _ScanPageState();
}

class _ScanPageState extends State<ScanPage> {
  final _discovery = EsclDiscovery();
  final _client = EsclClient();
  final List<EsclDevice> _devices = [];
  EsclDevice? _selected;
  EsclCapabilities? _caps;
  final _params = ScanParams();
  ScanResult? _result;
  String? _savedPath;

  final ValueNotifier<List<String>> _log = ValueNotifier<List<String>>([]);
  final TextEditingController _ipController = TextEditingController();
  bool _busy = false;
  bool _scanning = false;
  late final Future<void> _prefsReady;

  // ---- 扫描进度(eSCL 不给总大小,下面是纯展示用的估算) ----
  double _scanProgress = 0;
  int _recvBytes = 0;
  int _estBytes = 0;
  DateTime? _scanStartedAt;
  Timer? _progressTicker;

  @override
  void initState() {
    super.initState();
    _prefsReady = _loadPrefs();
    _discovery.stream.listen((d) {
      if (!mounted) return;
      setState(() {
        if (!_devices.any((x) => x.host == d.host && x.port == d.port)) {
          _devices.add(d);
        }
      });
      if (_selected == null) _select(d);
    });
    _startDiscovery();
  }

  /// 启动时恢复上次保存的扫描设置。直接改 _params 即可,
  /// 后续 _select() 会用设备能力校验合法性(_syncParams)后再刷新界面。
  Future<void> _loadPrefs() async {
    try {
      final p = await SharedPreferences.getInstance();
      // 旧版本可能存过 100 / 1200 dpi,现在界面只开放 200/300/600,直接忽略
      final savedRes = p.getInt(_kPrefResolution);
      if (savedRes != null &&
          EsclCapabilities.preferredResolutions.contains(savedRes)) {
        _params.resolution = savedRes;
      }
      _params.colorMode = p.getString(_kPrefColorMode) ?? _params.colorMode;
      _params.documentFormat =
          p.getString(_kPrefFormat) ?? _params.documentFormat;
      _params.intent = p.getString(_kPrefIntent) ?? _params.intent;
      _params.compressionFactor =
          p.getInt(_kPrefCompression) ?? _params.compressionFactor;
    } catch (_) {}
  }

  Future<void> _savePrefs() async {
    try {
      final p = await SharedPreferences.getInstance();
      await p.setInt(_kPrefResolution, _params.resolution);
      await p.setString(_kPrefColorMode, _params.colorMode);
      await p.setString(_kPrefFormat, _params.documentFormat);
      await p.setString(_kPrefIntent, _params.intent);
      await p.setInt(_kPrefCompression, _params.compressionFactor);
    } catch (_) {}
  }

  Future<void> _resetSettings() async {
    setState(() {
      _params.resolution = 300;
      _params.colorMode = 'RGB24';
      _params.documentFormat = 'image/jpeg';
      _params.intent = 'TextAndGraphic';
      _params.compressionFactor = 2;
      final c = _caps;
      if (c != null) _syncParams(c);
    });
    await _savePrefs();
    _addLog('已恢复默认扫描设置');
  }

  void _cancelScan() {
    _client.cancel();
    _addLog('正在取消扫描…');
  }

  /// 预期耗时(秒),只用来驱动进度条的渐近曲线。
  /// 本机型实测波动极大(同一页 12s~270s),所以这里不追求准,只求「一直在动」。
  double get _expectedSeconds {
    final r = _params.resolution;
    return r >= 600 ? 120 : (r >= 300 ? 60 : 40);
  }

  void _startProgressTicker() {
    _progressTicker?.cancel();
    _progressTicker = Timer.periodic(const Duration(milliseconds: 400), (_) {
      if (!mounted || !_scanning) return;
      final startedAt = _scanStartedAt;
      if (startedAt == null) return;
      final sec = DateTime.now().difference(startedAt).inMilliseconds / 1000.0;
      // 字节维度:已收 / 估算总量
      final byBytes = _estBytes > 0 ? _recvBytes / _estBytes : 0.0;
      // 时间维度:按预期耗时做渐近曲线——数据停了进度条也会继续缓慢爬升,
      // 不会让用户以为界面卡死(真卡住由客户端的停滞检测在 120 秒时报错)。
      final byTime = 0.9 * (1 - exp(-sec / _expectedSeconds));
      final next = (byBytes > byTime ? byBytes : byTime).clamp(0.02, 0.95).toDouble();
      setState(() => _scanProgress = next);
    });
  }

  void _stopProgressTicker() {
    _progressTicker?.cancel();
    _progressTicker = null;
  }

  @override
  void dispose() {
    _stopProgressTicker();
    // 页面在扫描途中被销毁时也要放开常亮标志,否则会一直亮着
    unawaited(ScanFiles.keepScreenOn(false));
    _discovery.dispose();
    _log.dispose();
    _ipController.dispose();
    super.dispose();
  }

  void _addLog(String msg) {
    if (!mounted) return;
    final next = [..._log.value, '[${TimeOfDay.now().format(context)}] $msg'];
    _log.value = next.length > 120 ? next.sublist(next.length - 120) : next;
  }

  Future<void> _startDiscovery() async {
    _addLog('正在搜索局域网扫描仪 (_uscan / _uscans)...');
    await _discovery.start();
  }

  void _syncParams(EsclCapabilities c) {
    // 只认界面开放的档位(200/300/600),旧版本存过 100 或 1200 的会被纠正
    final allowed = c.availableResolutions;
    if (!allowed.contains(_params.resolution)) {
      _params.resolution = allowed.contains(300) ? 300 : allowed.first;
    }
    if (!c.colorModes.contains(_params.colorMode)) {
      _params.colorMode = c.colorModes.first;
    }
    if (!c.documentFormats.contains(_params.documentFormat)) {
      _params.documentFormat = c.documentFormats.first;
    }
    if (!c.intents.contains(_params.intent)) {
      _params.intent = c.intents.first;
    }
  }

  /// 分辨率档位的显示文案,对齐官方 App 的「标准 (300dpi)」写法
  static String _resolutionLabel(int dpi) => switch (dpi) {
        200 => '快速 (200 dpi)',
        300 => '标准 (300 dpi)',
        600 => '高清 (600 dpi)',
        _ => '$dpi dpi',
      };

  Future<void> _select(EsclDevice d) async {
    if (_busy || _scanning) return;
    await _prefsReady;
    setState(() {
      _selected = d;
      _caps = null;
      _result = null;
      _savedPath = null;
      _busy = true;
    });
    _addLog('正在连接 ${d.label} ...');
    try {
      final (caps, used) = await _client.probe(d);
      if (!mounted) return;
      setState(() {
        _caps = caps;
        _selected = used;
      });
      _syncParams(caps);
      await _savePrefs();
      _addLog('✅ ${caps.summary}');
      _addLog('扫描设置: ${_params.resolution} dpi · '
          '${EsclCapabilities.colorLabel(_params.colorMode)} · '
          '${_params.documentFormat}');
      _addLog('端点: ${used.uri("ScannerCapabilities")}');
      final state = await _client.status(used);
      _addLog('设备状态: $state');
    } catch (e) {
      _addLog('❌ 连接失败: $e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _addManual() async {
    final ip = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('手动添加扫描仪'),
        content: TextField(
          controller: _ipController,
          keyboardType: TextInputType.number,
          decoration: const InputDecoration(
            labelText: '扫描仪 IP 地址',
            hintText: '例如 192.168.1.7',
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('取消')),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, _ipController.text.trim()),
            child: const Text('添加'),
          ),
        ],
      ),
    );
    if (ip == null || ip.isEmpty) return;
    _addLog('已手动添加 $ip');
    await _select(_discovery.addManual(ip));
  }

  Future<void> _startScan() async {
    final dev = _selected;
    if (dev == null) {
      _showTip('请先选择或添加扫描仪');
      return;
    }
    if (_scanning || _busy) return;
    setState(() {
      _scanning = true;
      _result = null;
      _savedPath = null;
      _scanProgress = 0;
      _recvBytes = 0;
      _estBytes = 0;
      _scanStartedAt = DateTime.now();
    });
    _startProgressTicker();
    // 高分辨率一页要几十秒到几分钟,息屏会让 WiFi 进省电、长连接被回收,
    // 表现为「扫描仪停止发送数据」。扫描全程顶住屏幕常亮。
    await ScanFiles.keepScreenOn(true);
    _log.value = <String>[];
    _addLog('扫描仪: ${dev.label}');
    _addLog('已开启屏幕常亮,防止息屏断网');
    try {
      var r = await _client.scan(
        dev,
        _params,
        caps: _caps,
        onProgress: _addLog,
        onBytes: (received, estimated) {
          _recvBytes = received;
          if (estimated > 0) _estBytes = estimated;
        },
      );
      if (!mounted) return;
      // 用户选了 PDF 但扫描仪返回 JPEG(该机型 PDF 流卡死,已改走 JPEG):
      // 在 App 本地封装成单页 PDF,结果仍是用户要的 PDF 文件。
      if (_params.documentFormat == 'application/pdf' && r.isJpeg) {
        _recvBytes = _estBytes; // 图像已收齐,让进度条推到接近满格
        _addLog('正在本地封装 PDF...');
        r = ScanResult(
          bytes: await JpegToPdf.convert(r.bytes, width: r.width, height: r.height),
          mimeType: 'application/pdf',
          width: r.width,
          height: r.height,
        );
      }
      final path = await ScanFiles.save(r);
      if (!mounted) return;
      setState(() {
        _result = r;
        _savedPath = path;
      });
      _addLog('✅ 扫描完成: ${r.sizeText} · ${r.width}×${r.height}');
      _addLog('已保存到: $path');
    } catch (e) {
      final msg = e.toString();
      _addLog(msg.contains('扫描已取消') ? '已取消扫描' : '❌ 扫描失败: $e');
    } finally {
      _stopProgressTicker();
      // 无论成功、失败还是取消,都要放开常亮
      await ScanFiles.keepScreenOn(false);
      if (mounted) {
        setState(() {
          _scanning = false;
          _scanProgress = 0;
        });
      }
    }
  }

  Future<void> _sendToPrint() async {
    final path = _savedPath;
    if (path == null) return;
    final printer = widget.printer;
    if (printer == null) {
      _showTip('请先在首页选择打印机');
      return;
    }
    await Navigator.push<bool>(
      context,
      MaterialPageRoute(
        builder: (_) => PrintSettingsPage(
          filePaths: [path],
          printer: printer,
          defaults: widget.defaults.copy(),
          onSaveDefault: widget.onSaveDefault,
        ),
      ),
    );
  }

  Future<void> _share() async {
    final path = _savedPath;
    final r = _result;
    if (path == null || r == null) return;
    final ok = await ScanFiles.share(path, r.mimeType);
    if (!ok) _addLog('分享未完成或已取消');
  }

  void _showTip(String msg) =>
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));

  Widget _buildDevices() => Card(
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  const Icon(Icons.scanner, size: 20),
                  const SizedBox(width: 8),
                  const Text('扫描仪', style: TextStyle(fontWeight: FontWeight.bold)),
                  const Spacer(),
                  if (_busy)
                    const SizedBox(
                      width: 14,
                      height: 14,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    ),
                  TextButton.icon(
                    onPressed: _addManual,
                    icon: const Icon(Icons.add, size: 18),
                    label: const Text('手动添加'),
                  ),
                  TextButton.icon(
                    onPressed: _startDiscovery,
                    icon: const Icon(Icons.refresh, size: 18),
                    label: const Text('重新扫描'),
                  ),
                ],
              ),
              if (_devices.isEmpty)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 14),
                  child: Text(
                    '正在搜索…若长时间未发现,请确认与打印机在同一 WiFi,或手动添加 IP',
                    style: TextStyle(fontSize: 12, color: Colors.grey[600]),
                  ),
                )
              else
                ...List.generate(_devices.length, (i) {
                  final d = _devices[i];
                  final selected = _selected?.host == d.host;
                  return ListTile(
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    leading: Icon(
                      selected ? Icons.radio_button_checked : Icons.radio_button_off,
                      size: 18,
                      color: selected ? Theme.of(context).colorScheme.primary : null,
                    ),
                    title: Text(d.label, style: const TextStyle(fontSize: 13)),
                    subtitle: Text(
                      '${d.host}:${d.port} · ${d.tls ? "HTTPS" : "HTTP"} · rs=${d.rs}',
                      style: const TextStyle(fontSize: 11),
                    ),
                    onTap: () => _select(d),
                  );
                }),
              if (_caps != null)
                Padding(
                  padding: const EdgeInsets.only(top: 6),
                  child: Text(
                    '✅ ${_caps!.summary}',
                    style: TextStyle(fontSize: 12, color: Colors.green[800]),
                  ),
                ),
            ],
          ),
        ),
      );

  Widget _dropdown<T>({
    required String label,
    required T value,
    required List<T> items,
    required String Function(T) text,
    required void Function(T?) onChanged,
  }) =>
      Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
        child: Row(
          children: [
            SizedBox(width: 90, child: Text(label, style: const TextStyle(fontSize: 13))),
            Expanded(
              child: DropdownButton<T>(
                value: items.contains(value) ? value : null,
                isExpanded: true,
                underline: const SizedBox.shrink(),
                items: [
                  for (final v in items)
                    DropdownMenuItem<T>(value: v, child: Text(text(v))),
                ],
                onChanged: _scanning || _busy ? null : onChanged,
              ),
            ),
          ],
        ),
      );

  Widget _buildSettings() {
    final c = _caps;
    final resolutions =
        c?.availableResolutions ?? EsclCapabilities.preferredResolutions;
    final modes = c?.colorModes ?? const ['RGB24', 'Grayscale8', 'BlackAndWhite1'];
    final formats = c?.documentFormats ?? const ['image/jpeg', 'application/pdf'];
    final intents = c?.intents ??
        const ['Document', 'TextAndGraphic', 'Photo', 'Preview'];
    return Card(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 10, 12, 2),
            child: Row(
              children: [
                const Text('扫描设置',
                    style: TextStyle(fontWeight: FontWeight.bold)),
                const Spacer(),
                TextButton.icon(
                  onPressed: _scanning || _busy ? null : _resetSettings,
                  icon: const Icon(Icons.restore, size: 16),
                  label: const Text('恢复默认', style: TextStyle(fontSize: 12)),
                ),
              ],
            ),
          ),
          _dropdown<int>(
            label: '分辨率',
            value: _params.resolution,
            items: resolutions,
            text: _resolutionLabel,
            onChanged: (v) {
              setState(() => _params.resolution = v ?? 300);
              _savePrefs();
            },
          ),
          _dropdown<String>(
            label: '色彩模式',
            value: _params.colorMode,
            items: modes,
            text: EsclCapabilities.colorLabel,
            onChanged: (v) {
              setState(() => _params.colorMode = v ?? 'RGB24');
              _savePrefs();
            },
          ),
          _dropdown<String>(
            label: '输出格式',
            value: _params.documentFormat,
            items: formats,
            text: (v) => v == 'application/pdf' ? 'PDF 文档' : 'JPEG 图片',
            onChanged: (v) {
              setState(() => _params.documentFormat = v ?? 'image/jpeg');
              _savePrefs();
            },
          ),
          _dropdown<String>(
            label: '内容类型',
            value: _params.intent,
            items: intents,
            text: (v) => switch (v) {
                  'Document' => '文档',
                  'TextAndGraphic' => '文字与图形',
                  'Photo' => '照片',
                  'Preview' => '预览',
                  _ => v,
                },
            onChanged: (v) {
              setState(() => _params.intent = v ?? 'TextAndGraphic');
              _savePrefs();
            },
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 2, 12, 10),
            child: Text(
              '平板扫描(Platen) · A4 全幅 · 请把原件放在扫描仪玻璃板上',
              style: TextStyle(fontSize: 11, color: Colors.grey[600]),
            ),
          ),
        ],
      ),
    );
  }

  /// 扫描进度卡片。eSCL 的 NextDocument 不返回总大小,所以进度条是估算的:
  /// 已收字节 / 按像素数估算的总量,再与按耗时的渐近曲线取大值,
  /// 让进度条既有「实际在收数据」的反馈,又不会长时间一动不动。
  Widget _buildScanProgress() {
    if (!_scanning) return const SizedBox.shrink();
    final sec = _scanStartedAt == null
        ? 0
        : DateTime.now().difference(_scanStartedAt!).inSeconds;
    final recv = _recvBytes >= 1024
        ? '${(_recvBytes / 1024).toStringAsFixed(0)} KB'
        : '$_recvBytes B';
    final est = _estBytes > 0
        ? ' / 预计 ~${(_estBytes / 1024).toStringAsFixed(0)} KB'
        : '';
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const SizedBox(
                  width: 14,
                  height: 14,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
                const SizedBox(width: 8),
                const Text(
                  '正在接收图像',
                  style: TextStyle(fontSize: 13, fontWeight: FontWeight.bold),
                ),
                const Spacer(),
                Text(
                  '${(_scanProgress * 100).toStringAsFixed(0)}%',
                  style: const TextStyle(
                      fontSize: 13, fontWeight: FontWeight.bold),
                ),
              ],
            ),
            const SizedBox(height: 8),
            ClipRRect(
              borderRadius: BorderRadius.circular(4),
              child: LinearProgressIndicator(
                value: _scanProgress,
                minHeight: 6,
                backgroundColor: Colors.grey[300],
              ),
            ),
            const SizedBox(height: 6),
            Text(
              '已接收 $recv$est · 已用 $sec 秒',
              style: TextStyle(fontSize: 11, color: Colors.grey[700]),
            ),
            const SizedBox(height: 2),
            Text(
              '扫描期间保持屏幕常亮,避免息屏导致断网;超过 2 分钟无新数据会自动报错',
              style: TextStyle(fontSize: 11, color: Colors.grey[600]),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildResult() {
    final r = _result;
    if (r == null) return const SizedBox.shrink();
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '扫描结果 · ${r.sizeText} · ${r.width}×${r.height}',
              style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 13),
            ),
            const SizedBox(height: 8),
            if (r.isJpeg)
              ClipRRect(
                borderRadius: BorderRadius.circular(6),
                child: Image.memory(
                  r.bytes,
                  height: 240,
                  width: double.infinity,
                  fit: BoxFit.contain,
                ),
              )
            else
              Container(
                height: 100,
                width: double.infinity,
                decoration: BoxDecoration(
                  color: Colors.grey[200],
                  borderRadius: BorderRadius.circular(6),
                ),
                child: const Center(
                  child: Icon(Icons.picture_as_pdf, size: 40, color: Colors.red),
                ),
              ),
            const SizedBox(height: 8),
            Row(
              children: [
                Expanded(
                  child: FilledButton.icon(
                    onPressed: _sendToPrint,
                    icon: const Icon(Icons.print, size: 18),
                    label: const Text('送去打印'),
                  ),
                ),
                if (ScanFiles.canShare) ...[
                  const SizedBox(width: 8),
                  Expanded(
                    child: OutlinedButton.icon(
                      onPressed: _share,
                      icon: const Icon(Icons.share, size: 18),
                      label: const Text('分享/保存'),
                    ),
                  ),
                ],
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildLog() => ValueListenableBuilder<List<String>>(
        valueListenable: _log,
        builder: (_, lines, _) {
          if (lines.isEmpty) return const SizedBox.shrink();
          return Padding(
            padding: const EdgeInsets.only(top: 10),
            child: Container(
              width: double.infinity,
              height: 160,
              padding: const EdgeInsets.all(10),
              color: Colors.grey[100],
              child: ListView.builder(
                itemCount: lines.length,
                itemBuilder: (_, i) => Padding(
                  padding: const EdgeInsets.only(bottom: 3),
                  child: Text(
                    lines[i],
                    style: const TextStyle(fontFamily: 'monospace', fontSize: 11),
                  ),
                ),
              ),
            ),
          );
        },
      );

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('扫描')),
      body: SingleChildScrollView(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _buildDevices(),
            const SizedBox(height: 8),
            _buildSettings(),
            const SizedBox(height: 10),
            SizedBox(
              width: double.infinity,
              child: FilledButton.icon(
                onPressed: _scanning ? _cancelScan : (_busy ? null : _startScan),
                icon: Icon(_scanning ? Icons.close : Icons.document_scanner),
                label: Text(_scanning ? '取消扫描' : '开始扫描'),
              ),
            ),
            _buildScanProgress(),
            _buildResult(),
            _buildLog(),
          ],
        ),
      ),
    );
  }
}
