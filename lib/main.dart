import 'dart:async';
import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:flutter_libserialport/flutter_libserialport.dart';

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

class DmxHomePage extends StatefulWidget {
  const DmxHomePage({super.key});
  @override
  State<DmxHomePage> createState() => _DmxHomePageState();
}

class _DmxHomePageState extends State<DmxHomePage> {
  static const int _channelCount = 512;
  static const int _columns = 32; // 32 x 16 = 512

  // ---------- Serial ----------
  List<String> _ports = [];
  String? _selectedPort;
  SerialPort? _port;
  bool _connected = false;
  bool _running = false;
  Timer? _timer;
  final List<String> _log = [];

  // ---------- DMX ----------
  final List<bool> _channels = List<bool>.filled(_channelCount, false);
  int _level = 128; // 50% по умолчанию

  @override
  void initState() {
    super.initState();
    _refreshPorts();
  }

  void _refreshPorts() {
    try {
      final ports = SerialPort.availablePorts;
      if (!mounted) return;
      setState(() {
        _ports = ports;
        if (_selectedPort != null && !ports.contains(_selectedPort)) {
          _selectedPort = null;
        }
        _selectedPort ??= ports.isNotEmpty ? ports.first : null;
      });
      _addLog('Ports: ${ports.length}');
    } catch (e) {
      _addLog('listPorts: $e');
    }
  }

  Future<void> _connect() async {
    final name = _selectedPort;
    if (name == null) return;
    try {
      final port = SerialPort(name);
      if (!port.openReadWrite()) {
        _addLog('openReadWrite failed: ${SerialPort.lastError}');
        port.dispose();
        return;
      }

      // DMX: 250000 baud, 8 data bits, 2 stop bits, no parity, no flow control
      final config = SerialPortConfig()
        ..baudRate = 250000
        ..bits = 8
        ..stopBits = 2
        ..parity = SerialPortParity.none
        ..setFlowControl(SerialPortFlowControl.none);
      port.config = config;

      setState(() {
        _port = port;
        _connected = true;
      });
      _addLog('OK: $name');
    } catch (e) {
      _addLog('connect: $e');
    }
  }

  void _disconnect() {
    _stopLoop();
    try {
      _port?.close();
      _port?.dispose();
    } catch (_) {}
    if (!mounted) return;
    setState(() {
      _port = null;
      _connected = false;
    });
    _addLog('Disconnected');
  }

  Uint8List _buildFrame() {
    final f = Uint8List(_channelCount + 1);
    f[0] = 0x00; // DMX start code
    final v = _level.clamp(0, 255);
    for (int i = 0; i < _channelCount; i++) {
      f[i + 1] = _channels[i] ? v : 0;
    }
    return f;
  }

  Future<void> _sendFrame() async {
    final port = _port;
    if (port == null) return;
    try {
      // Примечание: libserialport не умеет явный setBreak.
      // Большинство FTDI-адаптеров (Enttec Open DMX, DMXKing) вставляют
      // break/MAB на уровне драйвера при 250000 8N2 — этого достаточно.
      final frame = _buildFrame();
      port.write(frame, timeout: 1000);
    } catch (e) {
      _addLog('send: $e');
    }
  }

  void _startLoop() {
    if (!_connected) return;
    _stopLoop();
    setState(() => _running = true);
    _sendFrame();
    _timer = Timer.periodic(
        const Duration(milliseconds: 33), (_) => _sendFrame());
  }

  void _stopLoop() {
    _timer?.cancel();
    _timer = null;
    if (mounted) setState(() => _running = false);
  }

  void _setChannel(int idx, bool v) {
    if (idx < 0 || idx >= _channelCount) return;
    if (_channels[idx] == v) return;
    setState(() => _channels[idx] = v);
  }

  void _setAll(bool v) {
    setState(() {
      for (int i = 0; i < _channelCount; i++) {
        _channels[i] = v;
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
    try {
      _port?.close();
      _port?.dispose();
    } catch (_) {}
    super.dispose();
  }

  int get _activeCount => _channels.where((c) => c).length;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('DMX Test'),
        actions: [
          Padding(
            padding: const EdgeInsets.only(right: 12),
            child: Center(
              child: Text('$_activeCount / $_channelCount',
                  style: const TextStyle(fontSize: 14)),
            ),
          ),
        ],
      ),
      body: Padding(
        padding: const EdgeInsets.all(8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // -------- Port select --------
            Row(children: [
              Expanded(
                child: DropdownButton<String>(
                  value: _selectedPort,
                  isExpanded: true,
                  hint: const Text('Serial port'),
                  items: _ports
                      .map((p) => DropdownMenuItem(
                            value: p,
                            child: Text(p, overflow: TextOverflow.ellipsis),
                          ))
                      .toList(),
                  onChanged: (p) => setState(() => _selectedPort = p),
                ),
              ),
              IconButton(
                onPressed: _refreshPorts,
                icon: const Icon(Icons.refresh),
              ),
            ]),

            // -------- Controls --------
            Wrap(spacing: 8, runSpacing: 8, children: [
              ElevatedButton(
                onPressed: _connected ? _disconnect : _connect,
                child: Text(_connected ? 'Disconnect' : 'Connect'),
              ),
              ElevatedButton(
                onPressed:
                    _connected ? (_running ? _stopLoop : _startLoop) : null,
                child: Text(_running ? 'Stop' : 'Start 30Hz'),
              ),
              ElevatedButton(
                onPressed: _connected ? _sendFrame : null,
                child: const Text('Send once'),
              ),
              ElevatedButton(
                onPressed: () => _setAll(true),
                child: const Text('All ON'),
              ),
              ElevatedButton(
                onPressed: () => _setAll(false),
                child: const Text('All OFF'),
              ),
            ]),

            // -------- Level slider --------
            const SizedBox(height: 6),
            Text('Level = $_level (${(_level / 255 * 100).round()}%)',
                style: const TextStyle(fontSize: 13)),
            Slider(
              value: _level.toDouble(),
              min: 0,
              max: 255,
              divisions: 255,
              label: _level.toString(),
              onChanged: (v) => setState(() => _level = v.round()),
            ),

            // -------- Hint --------
            Text(
              'Зажми палец и веди по сетке — каналы будут включаться/выключаться',
              style: TextStyle(fontSize: 11, color: Colors.grey[600]),
            ),
            const SizedBox(height: 6),

            // -------- 512-channel grid --------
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

            // -------- Log --------
            SizedBox(
              height: 70,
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
                    style: const TextStyle(
                        fontFamily: 'monospace', fontSize: 10),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

// ================================================================
// Grid widget: рисует кнопки и ловит «рисование пальцем»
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
  bool? _paintValue; // true = включаем, false = выключаем, null = не рисуем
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
        child: CustomPaint(
          painter: widget.painter,
          size: Size.infinite,
        ),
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