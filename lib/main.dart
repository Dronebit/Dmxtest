import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:usb_serial_next/usb_serial_next.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const DmxTestApp());
}

class DmxTestApp extends StatelessWidget {
  const DmxTestApp({super.key});
  @override
  Widget build(BuildContext context) =>
      MaterialApp(title: 'DMX Test', home: const DmxHomePage());
}

enum TestMode {
  off('Off'),
  syncFade('Sync fade'),
  phase('Phase 120°'),
  chase('Chase'),
  rgb('RGB cycle'),
  random('Random'),
  step('Step');

  final String label;
  const TestMode(this.label);
}

// ================================================================
// Абстракция порта: реальный USB + демо
// ================================================================

abstract class DmxPort {
  Future<void> setBreak(bool on);
  Future<void> write(Uint8List data);
  Future<void> close();
}

class _RealPort implements DmxPort {
  final UsbSerialPort _p;
  _RealPort(this._p);
  @override
  Future<void> setBreak(bool on) => _p.setBreak(on);
  @override
  Future<void> write(Uint8List d) => _p.write(d);
  @override
  Future<void> close() => _p.close();
}

class _DemoPort implements DmxPort {
  int frames = 0;
  int bytes = 0;
  Uint8List? lastFrame;

  @override
  Future<void> setBreak(bool on) async {}

  @override
  Future<void> write(Uint8List d) async {
    // Имитация времени отправки, чтобы FPS/скипы вели себя правдоподобно
    await Future<void>.delayed(const Duration(microseconds: 500));
    frames++;
    bytes += d.length;
    lastFrame = d;
  }

  @override
  Future<void> close() async {}
}

// ================================================================
// Элемент списка устройств: демо или реальный
// ================================================================

class DeviceItem {
  final String label;
  final UsbDevice? device; // null => демо
  const DeviceItem(this.label, this.device);
}

// ================================================================

class DmxHomePage extends StatefulWidget {
  const DmxHomePage({super.key});
  @override
  State<DmxHomePage> createState() => _DmxHomePageState();
}

class _DmxHomePageState extends State<DmxHomePage> {
  static const int _channelCount = 512;
  static const int _columns = 32;
  static const int _sendHz = 35;

  // ---------- USB ----------
  final UsbSerial _usb = UsbSerial.instance;
  List<DeviceItem> _devices = const [DeviceItem('🔌 Demo adapter', null)];
  DeviceItem? _selected;
  DmxPort? _port;
  bool _connected = false;
  bool _running = false;
  Timer? _timer;
  bool _sending = false;
  int _skipped = 0;
  final List<String> _log = [];

  // ---------- базовый слой ----------
  final List<bool> _channels = List<bool>.filled(_channelCount, false);
  int _level = 128;

  // ---------- тест ----------
  TestMode _testMode = TestMode.off;
  double _testSpeed = 0.5;
  int _testMin = 0;
  int _testMax = 255;
  DateTime _testStart = DateTime.now();

  final ValueNotifier<(int, int, int)> _liveValues = ValueNotifier((0, 0, 0));

  int _fps = 0;
  int _fpsWindowFrames = 0;
  DateTime _fpsWindowStart = DateTime.now();

  @override
  void initState() {
    super.initState();
    _selected = _devices.first; // демо по умолчанию
    _refreshDevices();
  }

  // ================== USB ==================

  Future<void> _refreshDevices() async {
    List<DeviceItem> items = const [DeviceItem('🔌 Demo adapter', null)];
    try {
      final real = await _usb.listDevices();
      items = [
        const DeviceItem('🔌 Demo adapter', null),
        ...real.map((d) => DeviceItem(
              'VID:${d.vendorId} PID:${d.productId}',
              d,
            )),
      ];
      _addLog('Devices: ${real.length} (+ demo)');
    } catch (e) {
      _addLog('listDevices: $e (demo only)');
    }
    if (!mounted) return;
    setState(() {
      _devices = items;
      final prev = _selected;
      _selected = items.firstWhere(
        (it) {
          if (prev == null) return it.device == null;
          if (prev.device == null) return it.device == null;
          return it.device?.vendorId == prev.device?.vendorId &&
              it.device?.productId == prev.device?.productId;
        },
        orElse: () => items.first,
      );
    });
  }

  Future<void> _connect() async {
    final item = _selected;
    if (item == null) return;
    try {
      if (item.device == null) {
        // Демо-адаптер
        final demo = _DemoPort();
        setState(() {
          _port = demo;
          _connected = true;
        });
        _addLog('Demo adapter connected (virtual)');
      } else {
        final real = await _usb.open(
          item.device!,
          config: const SerialConfig(
            baudRate: 250000,
            dataBits: 8,
            stopBits: StopBits.two,
            parity: Parity.none,
          ),
        );
        setState(() {
          _port = _RealPort(real);
          _connected = true;
        });
        _addLog('OK: ${item.device!.vendorId}:${item.device!.productId}');
      }
      _startLoop();
    } catch (e) {
      _addLog('connect: $e');
    }
  }

  Future<void> _disconnect() async {
    _stopLoop();
    try {
      setState(() {
        for (int i = 0; i < _channelCount; i++) _channels[i] = false;
        _testMode = TestMode.off;
      });
      await _sendFrame();
    } catch (_) {}
    try {
      await _port?.close();
    } catch (_) {}
    if (!mounted) return;
    setState(() {
      _port = null;
      _connected = false;
    });
    _addLog('Disconnected');
  }

  // ================== Сборка кадра ==================

  Uint8List _buildFrame(int va, int vb, int vc) {
    final f = Uint8List(_channelCount);
    final base = _level.clamp(0, 255);

    for (int i = 0; i < _channelCount; i++) {
      f[i] = _channels[i] ? base : 0;
    }

    if (_testMode == TestMode.off) return f;

    // RGB RGB RGB … по всем 512 каналам
    final vals = [va, vb, vc];
    for (int i = 0; i < _channelCount; i++) {
      f[i] = vals[i % 3];
    }
    return f;
  }

  (int, int, int) _computeTest(double t) {
    final lo = _testMin.clamp(0, 255);
    final hi = _testMax.clamp(0, 255);
    final range = hi - lo;
    final speed = _testSpeed <= 0 ? 0.01 : _testSpeed;

    int fromUnit(double u) =>
        (lo + u.clamp(0.0, 1.0) * range).round().clamp(0, 255);

    switch (_testMode) {
      case TestMode.off:
        return (0, 0, 0);
      case TestMode.syncFade:
        final p = (t * speed) % 2.0;
        final u = p <= 1 ? p : 2 - p;
        final v = fromUnit(u);
        return (v, v, v);
      case TestMode.phase:
        final p = 2 * math.pi * t * speed;
        return (
          fromUnit((math.sin(p) + 1) / 2),
          fromUnit((math.sin(p - 2 * math.pi / 3) + 1) / 2),
          fromUnit((math.sin(p + 2 * math.pi / 3) + 1) / 2),
        );
      case TestMode.chase:
        double pulse(double x) {
          x = x % 3.0;
          if (x < 0) x += 3;
          if (x <= 1) return x;
          if (x <= 2) return 2 - x;
          return 0;
        }

        final p = (t * speed) % 3.0;
        return (fromUnit(pulse(p + 1)), fromUnit(pulse(p)), fromUnit(pulse(p - 1)));
      case TestMode.rgb:
        final hue = (t * speed) % 1.0;
        final (r, g, b) = _hsvToRgb(hue, 1, 1);
        return (fromUnit(r), fromUnit(g), fromUnit(b));
      case TestMode.random:
        final tick = (t * speed * 4).floor();
        return (
          lo + (_hash(tick * 3 + 1) * range).round(),
          lo + (_hash(tick * 3 + 2) * range).round(),
          lo + (_hash(tick * 3 + 3) * range).round(),
        );
      case TestMode.step:
        const steps = [0.0, 0.25, 0.5, 0.75, 1.0];
        final tick = (t * speed * 2).floor();
        final v = fromUnit(steps[tick % steps.length]);
        return (v, v, v);
    }
  }

  double _hash(int seed) {
    final x = math.sin(seed * 12.9898) * 43758.5453;
    return x - x.floorToDouble();
  }

  (double, double, double) _hsvToRgb(double h, double s, double v) {
    final i = (h * 6).floor();
    final f = h * 6 - i;
    final p = v * (1 - s);
    final q = v * (1 - f * s);
    final t = v * (1 - (1 - f) * s);
    switch (i % 6) {
      case 0: return (v, t, p);
      case 1: return (q, v, p);
      case 2: return (p, v, t);
      case 3: return (p, q, v);
      case 4: return (t, p, v);
      default: return (v, p, q);
    }
  }

  // ================== Отправка ==================

  Future<void> _sendFrame() async {
    final port = _port;
    if (port == null) return;

    final now = DateTime.now();
    final t = now.difference(_testStart).inMicroseconds / 1e6;
    final (va, vb, vc) =
        _testMode == TestMode.off ? (0, 0, 0) : _computeTest(t);
    _liveValues.value = (va, vb, vc);

    final frame = _buildFrame(va, vb, vc);
    final packet = Uint8List(frame.length + 1);
    packet[0] = 0x00;
    packet.setRange(1, packet.length, frame);

    try {
      await port.setBreak(true);
      await Future.delayed(const Duration(microseconds: 120));
      await port.setBreak(false);
      await Future.delayed(const Duration(microseconds: 12));
      await port.write(packet);
      _fpsWindowFrames++;
    } catch (e) {
      _addLog('send: $e');
    }
  }

  void _startLoop() {
    if (!_connected) return;
    _stopLoop();
    setState(() {
      _running = true;
      _testStart = DateTime.now();
      _fpsWindowStart = DateTime.now();
      _fpsWindowFrames = 0;
    });
    _tick();
    _timer = Timer.periodic(
      Duration(microseconds: (1e6 / _sendHz).round()),
      (_) => _tick(),
    );
  }

  void _stopLoop() {
    _timer?.cancel();
    _timer = null;
    if (mounted) setState(() => _running = false);
  }

  Future<void> _tick() async {
    if (_sending) {
      _skipped++;
      return;
    }
    _sending = true;
    try {
      await _sendFrame();
    } finally {
      _sending = false;
    }
    final now = DateTime.now();
    if (now.difference(_fpsWindowStart) >= const Duration(seconds: 1)) {
      _fps = _fpsWindowFrames;
      _fpsWindowFrames = 0;
      _fpsWindowStart = now;
      if (mounted) setState(() {});
    }
  }

  // ================== Правки ==================

  void _setChannel(int idx, bool v) {
    if (idx < 0 || idx >= _channelCount) return;
    if (_channels[idx] == v) return;
    setState(() => _channels[idx] = v);
  }

  void _setAll(bool v) {
    setState(() {
      for (int i = 0; i < _channelCount; i++) _channels[i] = v;
    });
  }

  void _blackout() {
    setState(() {
      for (int i = 0; i < _channelCount; i++) _channels[i] = false;
      _testMode = TestMode.off;
    });
  }

  void _setTestMode(TestMode m) {
    setState(() {
      _testMode = m;
      _testStart = DateTime.now();
    });
    if (m != TestMode.off && _connected && !_running) _startLoop();
  }

  void _addLog(String s) {
    if (!mounted) return;
    setState(() => _log.insert(0, s));
    if (_log.length > 50) _log.removeLast();
  }

  @override
  void dispose() {
    _stopLoop();
    _port?.close();
    _liveValues.dispose();
    super.dispose();
  }

  int get _activeCount => _channels.where((c) => c).length;

  // ================== UI ==================

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('DMX Test'),
        actions: [
          Padding(
            padding: const EdgeInsets.only(right: 12),
            child: Center(
              child: Text(
                '${_fps}fps  $_activeCount/$_channelCount',
                style: const TextStyle(fontSize: 12),
              ),
            ),
          ),
        ],
      ),
      body: Padding(
        padding: const EdgeInsets.all(8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _buildUsbRow(),
            const SizedBox(height: 6),
            _buildButtons(),
            const SizedBox(height: 4),
            _buildLevelRow(),
            const SizedBox(height: 4),
            _buildTestPanel(),
            const SizedBox(height: 6),
            Expanded(
              child: DmxChannelGrid(
                channels: _channels,
                crossAxisCount: _columns,
                activeColor: Colors.greenAccent.shade400,
                inactiveColor: const Color(0xFF2B2B2B),
                onPaint: _setChannel,
              ),
            ),
            const SizedBox(height: 6),
            _buildLog(),
          ],
        ),
      ),
    );
  }

  Widget _buildUsbRow() {
    return Row(children: [
      Expanded(
        child: DropdownButton<DeviceItem>(
          value: _selected,
          isExpanded: true,
          hint: const Text('USB device'),
          items: _devices
              .map((d) => DropdownMenuItem(
                    value: d,
                    child: Text(d.label, overflow: TextOverflow.ellipsis),
                  ))
              .toList(),
          onChanged: (d) => setState(() => _selected = d),
        ),
      ),
      IconButton(onPressed: _refreshDevices, icon: const Icon(Icons.refresh)),
    ]);
  }

  Widget _buildButtons() {
    return Wrap(spacing: 8, runSpacing: 8, children: [
      ElevatedButton(
        onPressed: _connected ? _disconnect : _connect,
        child: Text(_connected ? 'Disconnect' : 'Connect'),
      ),
      ElevatedButton(
        onPressed: _connected ? (_running ? _stopLoop : _startLoop) : null,
        child: Text(_running ? 'Stop' : 'Start $_sendHz Hz'),
      ),
      ElevatedButton(
        onPressed: _connected ? _sendFrame : null,
        child: const Text('Send once'),
      ),
      ElevatedButton(onPressed: () => _setAll(true), child: const Text('All ON')),
      ElevatedButton(onPressed: () => _setAll(false), child: const Text('All OFF')),
      ElevatedButton(onPressed: _connected ? _blackout : null, child: const Text('Blackout')),
    ]);
  }

  Widget _buildLevelRow() {
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Text(
        'Level = $_level (${(_level / 255 * 100).round()}%)'
        '${_running ? "  •  ${_sendHz}Hz, skipped=$_skipped" : "  •  stream OFF"}',
        style: const TextStyle(fontSize: 12),
      ),
      Slider(
        value: _level.toDouble(),
        min: 0,
        max: 255,
        divisions: 255,
        label: _level.toString(),
        onChanged: (v) => setState(() => _level = v.round()),
        onChangeEnd: (v) {
          setState(() => _level = v.round());
          if (_connected && !_running) _sendFrame();
        },
      ),
    ]);
  }

  Widget _buildTestPanel() {
    return Card(
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(children: [
              const Text('Test:',
                  style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold)),
              const SizedBox(width: 8),
              Expanded(
                child: DropdownButton<TestMode>(
                  value: _testMode,
                  isDense: true,
                  isExpanded: true,
                  underline: const SizedBox.shrink(),
                  items: TestMode.values
                      .map((m) => DropdownMenuItem(
                            value: m,
                            child: Text(m.label,
                                style: const TextStyle(fontSize: 12)),
                          ))
                      .toList(),
                  onChanged: (m) => m == null ? null : _setTestMode(m),
                ),
              ),
            ]),
            if (_testMode != TestMode.off) ...[
              const SizedBox(height: 2),
              const Text(
                'RGB RGB RGB … по всем 512 каналам',
                style: TextStyle(fontSize: 10, color: Colors.grey),
              ),
              _buildSpeedRow(),
              _buildMinMaxRow(),
              const SizedBox(height: 2),
              _buildLivePreview(),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildSpeedRow() {
    return Row(children: [
      const SizedBox(width: 6),
      const Text('Speed', style: TextStyle(fontSize: 11)),
      Expanded(
        child: Slider(
          value: _testSpeed,
          min: 0.05,
          max: 5.0,
          onChanged: (v) => setState(() => _testSpeed = v),
        ),
      ),
      Text('${_testSpeed.toStringAsFixed(2)}Hz',
          style: const TextStyle(fontSize: 10)),
    ]);
  }

  Widget _buildMinMaxRow() {
    return Row(children: [
      const SizedBox(width: 6),
      const Text('min', style: TextStyle(fontSize: 11)),
      Expanded(
        child: Slider(
          value: _testMin.toDouble(),
          min: 0,
          max: 255,
          onChanged: (v) => setState(() => _testMin = v.round()),
        ),
      ),
      Text('$_testMin', style: const TextStyle(fontSize: 10)),
      const SizedBox(width: 6),
      const Text('max', style: TextStyle(fontSize: 11)),
      Expanded(
        child: Slider(
          value: _testMax.toDouble(),
          min: 0,
          max: 255,
          onChanged: (v) => setState(() => _testMax = v.round()),
        ),
      ),
      Text('$_testMax', style: const TextStyle(fontSize: 10)),
      const SizedBox(width: 6),
    ]);
  }

  Widget _buildLivePreview() {
    return ValueListenableBuilder<(int, int, int)>(
      valueListenable: _liveValues,
      builder: (_, v, __) {
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SizedBox(
              height: 18,
              child: CustomPaint(
                painter: _RgbPatternPainter(
                  total: _channelCount,
                  va: v.$1,
                  vb: v.$2,
                  vc: v.$3,
                ),
              ),
            ),
            const SizedBox(height: 2),
            Text(
              'A(R)=${v.$1}  B(G)=${v.$2}  C(B)=${v.$3}',
              style: const TextStyle(fontSize: 11, fontFamily: 'monospace'),
            ),
          ],
        );
      },
    );
  }

  Widget _buildLog() {
    return SizedBox(
      height: 60,
      child: Container(
        decoration: BoxDecoration(
          color: Colors.black12,
          borderRadius: BorderRadius.circular(4),
        ),
        padding: const EdgeInsets.all(4),
        child: ListView.builder(
          itemCount: _log.length,
          itemBuilder: (_, i) => Text(
            _log[i],
            style: const TextStyle(fontFamily: 'monospace', fontSize: 10),
          ),
        ),
      ),
    );
  }
}

// ================================================================
// Превью: 512 полосок, каждая = один канал RGB-паттерна
// ================================================================

class _RgbPatternPainter extends CustomPainter {
  final int total;
  final int va;
  final int vb;
  final int vc;

  const _RgbPatternPainter({
    required this.total,
    required this.va,
    required this.vb,
    required this.vc,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width / total;
    final h = size.height;
    final paint = Paint();
    for (int i = 0; i < total; i++) {
      final v = switch (i % 3) { 0 => va, 1 => vb, _ => vc };
      final t = (v / 255).clamp(0.0, 1.0);
      final base = switch (i % 3) {
        0 => Colors.red,
        1 => Colors.green,
        _ => Colors.blue,
      };
      paint.color = Color.lerp(const Color(0xFF101010), base, t)!;
      canvas.drawRect(Rect.fromLTWH(i * w, 0, w + 0.5, h), paint);
    }
  }

  @override
  bool shouldRepaint(covariant _RgbPatternPainter old) =>
      old.total != total || old.va != va || old.vb != vb || old.vc != vc;
}

// ================================================================
// Сетка 512 каналов (без изменений)
// ================================================================

class DmxChannelGrid extends StatelessWidget {
  final List<bool> channels;
  final int crossAxisCount;
  final Color activeColor;
  final Color inactiveColor;
  final void Function(int index, bool value) onPaint;

  const DmxChannelGrid({
    super.key,
    required this.channels,
    required this.crossAxisCount,
    required this.activeColor,
    required this.inactiveColor,
    required this.onPaint,
  });

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(builder: (context, constraints) {
      final size = Size(constraints.maxWidth, constraints.maxHeight);
      final painter = _GridPainter(
        channels: channels,
        crossAxisCount: crossAxisCount,
        activeColor: activeColor,
        inactiveColor: inactiveColor,
      );
      return _PaintableGrid(
        size: size,
        crossAxisCount: crossAxisCount,
        channelCount: channels.length,
        channels: channels,
        onPaint: onPaint,
        painter: painter,
      );
    });
  }
}

class _PaintableGrid extends StatefulWidget {
  final Size size;
  final int crossAxisCount;
  final int channelCount;
  final List<bool> channels;
  final void Function(int index, bool value) onPaint;
  final CustomPainter painter;

  const _PaintableGrid({
    required this.size,
    required this.crossAxisCount,
    required this.channelCount,
    required this.channels,
    required this.onPaint,
    required this.painter,
  });

  @override
  State<_PaintableGrid> createState() => _PaintableGridState();
}

class _PaintableGridState extends State<_PaintableGrid> {
  bool? _paintValue;
  Offset? _lastPos;
  final Set<int> _paintedThisGesture = {};

  int get _cols => widget.crossAxisCount;
  int get _rows => (widget.channelCount / _cols).ceil();

  int? _cellAt(Offset p) {
    final cw = widget.size.width / _cols;
    final ch = widget.size.height / _rows;
    if (cw <= 0 || ch <= 0) return null;
    final col = (p.dx / cw).floor();
    final row = (p.dy / ch).floor();
    if (col < 0 || col >= _cols) return null;
    if (row < 0 || row >= _rows) return null;
    final idx = row * _cols + col;
    if (idx >= widget.channelCount) return null;
    return idx;
  }

  double get _step {
    final cw = widget.size.width / _cols;
    final ch = widget.size.height / _rows;
    return (cw < ch ? cw : ch) * 0.5;
  }

  void _apply(int? idx) {
    if (idx == null) return;
    if (!_paintedThisGesture.add(idx)) return;
    widget.onPaint(idx, _paintValue!);
  }

  void _begin(Offset pos) {
    final idx = _cellAt(pos);
    if (idx == null) {
      _paintValue = null;
      return;
    }
    _paintValue = !widget.channels[idx];
    _paintedThisGesture.clear();
    _apply(idx);
    _lastPos = pos;
  }

  void _update(Offset pos) {
    if (_paintValue == null) return;
    final prev = _lastPos;
    if (prev != null) {
      final delta = pos - prev;
      final dist = delta.distance;
      final step = _step;
      if (dist <= step || step <= 0) {
        _apply(_cellAt(pos));
      } else {
        final n = (dist / step).ceil();
        for (int i = 1; i <= n; i++) {
          _apply(_cellAt(prev + delta * (i / n)));
        }
      }
    }
    _lastPos = pos;
  }

  void _end() {
    _paintValue = null;
    _lastPos = null;
    _paintedThisGesture.clear();
  }

  @override
  Widget build(BuildContext context) {
    return Listener(
      behavior: HitTestBehavior.opaque,
      onPointerDown: (e) => _begin(e.localPosition),
      onPointerMove: (e) => _update(e.localPosition),
      onPointerUp: (_) => _end(),
      onPointerCancel: (_) => _end(),
      child: ClipRect(
        child: CustomPaint(painter: widget.painter, size: Size.infinite),
      ),
    );
  }
}

class _GridPainter extends CustomPainter {
  final List<bool> channels;
  final int crossAxisCount;
  final Color activeColor;
  final Color inactiveColor;

  _GridPainter({
    required this.channels,
    required this.crossAxisCount,
    required this.activeColor,
    required this.inactiveColor,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final cols = crossAxisCount;
    final rows = (channels.length / cols).ceil();
    final cw = size.width / cols;
    final ch = size.height / rows;
    final fill = Paint()..style = PaintingStyle.fill;
    final border = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 0.5
      ..color = const Color(0x88000000);
    for (int i = 0; i < channels.length; i++) {
      final col = i % cols;
      final row = i ~/ cols;
      final r = Rect.fromLTWH(col * cw, row * ch, cw, ch).deflate(0.5);
      fill.color = channels[i] ? activeColor : inactiveColor;
      canvas.drawRect(r, fill);
      canvas.drawRect(r, border);
    }
  }

  @override
  bool shouldRepaint(covariant _GridPainter old) => true;
}