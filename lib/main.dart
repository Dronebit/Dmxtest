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

enum TestTarget {
  zones('3 zones'),
  fixture('1 fixture');
  final String label;
  const TestTarget(this.label);
}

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
  List<UsbDevice> _devices = [];
  UsbDevice? _selected;
  UsbSerialPort? _port;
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
  TestTarget _testTarget = TestTarget.zones;

  // Зоны (значения 1-based включительно)
  int _zoneSplit1 = 171; // A: 1..split1
  int _zoneSplit2 = 342; // B: split1+1..split2; C: split2+1..512

  // Один прибор
  int _fixtureStart = 1;      // адрес 1..512
  int _fixtureChannels = 3;   // 1..32

  double _testSpeed = 0.5;
  int _testMin = 0;
  int _testMax = 255;
  DateTime _testStart = DateTime.now();

  late final TextEditingController _ctrlStart =
      TextEditingController(text: '$_fixtureStart');
  late final TextEditingController _ctrlCount =
      TextEditingController(text: '$_fixtureChannels');

  // Живые значения (обновляются из потока отправки)
  final ValueNotifier<(int, int, int)> _liveValues = ValueNotifier((0, 0, 0));

  int _fps = 0;
  int _fpsWindowFrames = 0;
  DateTime _fpsWindowStart = DateTime.now();

  @override
  void initState() {
    super.initState();
    _refreshDevices();
  }

  // ================== USB ==================

  Future<void> _refreshDevices() async {
    try {
      final list = await _usb.listDevices();
      if (!mounted) return;
      setState(() {
        _devices = list;
        if (_selected != null && !list.contains(_selected)) _selected = null;
        _selected ??= list.isNotEmpty ? list.first : null;
      });
      _addLog('Devices: ${list.length}');
    } catch (e) {
      _addLog('listDevices: $e');
    }
  }

  Future<void> _connect() async {
    final dev = _selected;
    if (dev == null) return;
    try {
      final port = await _usb.open(
        dev,
        config: const SerialConfig(
          baudRate: 250000,
          dataBits: 8,
          stopBits: StopBits.two,
          parity: Parity.none,
        ),
      );
      setState(() {
        _port = port;
        _connected = true;
      });
      _addLog('OK: ${dev.vendorId}:${dev.productId}');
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

    if (_testTarget == TestTarget.zones) {
      final s1 = _zoneSplit1.clamp(0, _channelCount);
      final s2 = _zoneSplit2.clamp(0, _channelCount);
      for (int i = 0; i < s1; i++) f[i] = va;
      for (int i = s1; i < s2; i++) f[i] = vb;
      for (int i = s2; i < _channelCount; i++) f[i] = vc;
    } else {
      final start = (_fixtureStart - 1).clamp(0, _channelCount);
      final count = _fixtureChannels.clamp(1, _channelCount);
      final vals = [va, vb, vc];
      for (int i = 0; i < count; i++) {
        final idx = start + i;
        if (idx >= _channelCount) break;
        f[idx] = vals[i % 3];
      }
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

  void _setZoneSplit(int which, int value) {
    setState(() {
      if (which == 1) {
        _zoneSplit1 = value.clamp(1, _zoneSplit2 - 1);
      } else {
        _zoneSplit2 = value.clamp(_zoneSplit1 + 1, _channelCount - 1);
      }
    });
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
    _ctrlStart.dispose();
    _ctrlCount.dispose();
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
        child: DropdownButton<UsbDevice>(
          value: _selected,
          isExpanded: true,
          hint: const Text('USB device'),
          items: _devices
              .map((d) => DropdownMenuItem(
                    value: d,
                    child: Text('VID:${d.vendorId} PID:${d.productId}',
                        overflow: TextOverflow.ellipsis),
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

  // ================== Тест ==================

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
              const SizedBox(height: 6),
              Row(children: [
                const Text('Target:',
                    style: TextStyle(fontSize: 11)),
                const SizedBox(width: 8),
                Expanded(
                  child: ToggleButtons(
                    isSelected: [
                      _testTarget == TestTarget.zones,
                      _testTarget == TestTarget.fixture,
                    ],
                    onPressed: (i) {
                      setState(() => _testTarget = TestTarget.values[i]);
                    },
                    constraints:
                        const BoxConstraints(minWidth: 90, minHeight: 28),
                    children: const [
                      Padding(
                        padding: EdgeInsets.symmetric(horizontal: 6),
                        child: Text('3 zones', style: TextStyle(fontSize: 11)),
                      ),
                      Padding(
                        padding: EdgeInsets.symmetric(horizontal: 6),
                        child: Text('1 fixture', style: TextStyle(fontSize: 11)),
                      ),
                    ],
                  ),
                ),
              ]),
              const SizedBox(height: 6),
              if (_testTarget == TestTarget.zones)
                _buildZonesControls()
              else
                _buildFixtureControls(),
              const SizedBox(height: 4),
              _buildSpeedRow(),
              _buildMinMaxRow(),
              const SizedBox(height: 4),
              _buildLivePreview(),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildZonesControls() {
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      const Text(
        'Границы зон (A / B / C):',
        style: TextStyle(fontSize: 11),
      ),
      Row(children: [
        const SizedBox(width: 6),
        const Text('A end', style: TextStyle(fontSize: 10)),
        Expanded(
          child: Slider(
            value: _zoneSplit1.toDouble(),
            min: 1,
            max: _channelCount - 2,
            divisions: _channelCount - 3,
            onChanged: (v) => _setZoneSplit(1, v.round()),
          ),
        ),
        Text('$_zoneSplit1', style: const TextStyle(fontSize: 10)),
      ]),
      Row(children: [
        const SizedBox(width: 6),
        const Text('B end', style: TextStyle(fontSize: 10)),
        Expanded(
          child: Slider(
            value: _zoneSplit2.toDouble(),
            min: 2,
            max: _channelCount - 1,
            divisions: _channelCount - 3,
            onChanged: (v) => _setZoneSplit(2, v.round()),
          ),
        ),
        Text('$_zoneSplit2', style: const TextStyle(fontSize: 10)),
      ]),
      Text(
        'A: 1–$_zoneSplit1  (${_zoneSplit1} ch)   '
        'B: ${_zoneSplit1 + 1}–$_zoneSplit2  (${_zoneSplit2 - _zoneSplit1} ch)   '
        'C: ${_zoneSplit2 + 1}–$_channelCount  (${_channelCount - _zoneSplit2} ch)',
        style: const TextStyle(fontSize: 10, fontFamily: 'monospace'),
      ),
    ]);
  }

  Widget _buildFixtureControls() {
    return Row(children: [
      const SizedBox(width: 6),
      const Text('Start ch', style: TextStyle(fontSize: 11)),
      const SizedBox(width: 4),
      SizedBox(
        width: 56,
        child: TextField(
          controller: _ctrlStart,
          keyboardType: TextInputType.number,
          style: const TextStyle(fontSize: 12),
          decoration: const InputDecoration(
            isDense: true,
            contentPadding: EdgeInsets.symmetric(horizontal: 4, vertical: 6),
            border: OutlineInputBorder(),
          ),
          onChanged: (s) {
            final v = int.tryParse(s);
            if (v != null && v >= 1 && v <= _channelCount) {
              setState(() => _fixtureStart = v);
            }
          },
          onSubmitted: (s) {
            final v = (int.tryParse(s) ?? 1).clamp(1, _channelCount);
            _ctrlStart.text = '$v';
            setState(() => _fixtureStart = v);
          },
        ),
      ),
      const SizedBox(width: 12),
      const Text('Count', style: TextStyle(fontSize: 11)),
      const SizedBox(width: 4),
      SizedBox(
        width: 48,
        child: TextField(
          controller: _ctrlCount,
          keyboardType: TextInputType.number,
          style: const TextStyle(fontSize: 12),
          decoration: const InputDecoration(
            isDense: true,
            contentPadding: EdgeInsets.symmetric(horizontal: 4, vertical: 6),
            border: OutlineInputBorder(),
          ),
          onChanged: (s) {
            final v = int.tryParse(s);
            if (v != null && v >= 1 && v <= 32) {
              setState(() => _fixtureChannels = v);
            }
          },
          onSubmitted: (s) {
            final v = (int.tryParse(s) ?? 3).clamp(1, 32);
            _ctrlCount.text = '$v';
            setState(() => _fixtureChannels = v);
          },
        ),
      ),
      const SizedBox(width: 8),
      const Expanded(
        child: Text(
          '3 → RGB, 4 → RGBW',
          style: TextStyle(fontSize: 10, color: Colors.grey),
        ),
      ),
    ]);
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

  // ============ Живое превью ============

  Widget _buildLivePreview() {
    return ValueListenableBuilder<(int, int, int)>(
      valueListenable: _liveValues,
      builder: (_, v, __) {
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (_testTarget == TestTarget.zones)
              SizedBox(
                height: 20,
                child: CustomPaint(
                  painter: _ZoneBarPainter(
                    total: _channelCount,
                    split1: _zoneSplit1,
                    split2: _zoneSplit2,
                    va: v.$1,
                    vb: v.$2,
                    vc: v.$3,
                  ),
                ),
              )
            else
              _FixturePreview(
                start: _fixtureStart,
                count: _fixtureChannels,
                va: v.$1,
                vb: v.$2,
                vc: v.$3,
              ),
            const SizedBox(height: 2),
            Text(
              'A=${v.$1}  B=${v.$2}  C=${v.$3}',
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
// Превью зон: полоса 512 каналов, три отрезка, яркость = значение
// ================================================================

class _ZoneBarPainter extends CustomPainter {
  final int total;
  final int split1;
  final int split2;
  final int va;
  final int vb;
  final int vc;

  const _ZoneBarPainter({
    required this.total,
    required this.split1,
    required this.split2,
    required this.va,
    required this.vb,
    required this.vc,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width;
    final h = size.height;
    final wA = w * split1 / total;
    final wB = w * (split2 - split1) / total;
    final wC = w - wA - wB;
    canvas.clipRect(Rect.fromLTWH(0, 0, w, h));
    final p = Paint();
    p.color = _scale(Colors.red, va);
    canvas.drawRect(Rect.fromLTWH(0, 0, wA, h), p);
    p.color = _scale(Colors.green, vb);
    canvas.drawRect(Rect.fromLTWH(wA, 0, wB, h), p);
    p.color = _scale(Colors.blue, vc);
    canvas.drawRect(Rect.fromLTWH(wA + wB, 0, wC, h), p);
  }

  Color _scale(Color base, int v) {
    final t = (v / 255).clamp(0.0, 1.0);
    return Color.lerp(const Color(0xFF101010), base, t)!;
  }

  @override
  bool shouldRepaint(covariant _ZoneBarPainter old) =>
      old.total != total ||
      old.split1 != split1 ||
      old.split2 != split2 ||
      old.va != va ||
      old.vb != vb ||
      old.vc != vc;
}

// ================================================================
// Превью прибора: квадраты по каналам с номерами и цветом по значению
// ================================================================

class _FixturePreview extends StatelessWidget {
  final int start;
  final int count;
  final int va;
  final int vb;
  final int vc;

  const _FixturePreview({
    required this.start,
    required this.count,
    required this.va,
    required this.vb,
    required this.vc,
  });

  @override
  Widget build(BuildContext context) {
    final n = count.clamp(1, 16);
    return SizedBox(
      height: 22,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        itemCount: n,
        separatorBuilder: (_, __) => const SizedBox(width: 2),
        itemBuilder: (_, i) {
          final v = switch (i % 3) { 0 => va, 1 => vb, _ => vc };
          final t = (v / 255).clamp(0.0, 1.0);
          final color = Color.lerp(Colors.black26, Colors.white, t)!;
          return Container(
            width: 34,
            alignment: Alignment.center,
            color: color,
            child: Text(
              '${start + i}',
              style: TextStyle(
                fontSize: 9,
                color: t > 0.5 ? Colors.black : Colors.white,
                fontFamily: 'monospace',
              ),
            ),
          );
        },
      ),
    );
  }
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