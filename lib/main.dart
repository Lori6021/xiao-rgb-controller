import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';

void main() => runApp(const XiaoRgbApp());

const String deviceName = 'XIAO_C6_BLE';
final Guid serviceUuid = Guid('12345678-1234-1234-1234-123456789000');
final Guid characteristicUuid = Guid('12345678-1234-1234-1234-123456789001');

class XiaoRgbApp extends StatelessWidget {
  const XiaoRgbApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'XIAO RGB Controller',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(seedColor: const Color(0xFF536DFE)),
        useMaterial3: true,
        scaffoldBackgroundColor: const Color(0xFFF4F6FA),
      ),
      home: const ControllerPage(),
    );
  }
}

class ControllerPage extends StatefulWidget {
  const ControllerPage({super.key});

  @override
  State<ControllerPage> createState() => _ControllerPageState();
}

class _ControllerPageState extends State<ControllerPage> {
  BluetoothDevice? _device;
  BluetoothCharacteristic? _characteristic;
  StreamSubscription<List<ScanResult>>? _scanSub;
  StreamSubscription<BluetoothConnectionState>? _connectionSub;
  StreamSubscription<List<int>>? _notifySub;
  StreamSubscription<BluetoothAdapterState>? _adapterSub;

  bool _scanning = false;
  bool _connecting = false;
  bool _connected = false;
  bool _busy = false;
  bool _isIns = false;
  String _action = 'OFF';
  String _message = '請先連接 XIAO_C6_BLE';
  String _deviceLabel = '尚未連線';

  @override
  void initState() {
    super.initState();
    _adapterSub = FlutterBluePlus.adapterState.listen((state) {
      if (state == BluetoothAdapterState.off && mounted) {
        setState(() {
          _message = '請開啟 iPhone 藍牙';
        });
      }
    });
  }

  @override
  void dispose() {
    _scanSub?.cancel();
    _connectionSub?.cancel();
    _notifySub?.cancel();
    _adapterSub?.cancel();
    super.dispose();
  }

  Future<void> _scanAndConnect() async {
    if (_scanning || _connecting) return;
    try {
      final adapter = await FlutterBluePlus.adapterState.first;
      if (adapter != BluetoothAdapterState.on) {
        setState(() => _message = '請先開啟 iPhone 藍牙');
        return;
      }
      setState(() {
        _scanning = true;
        _message = '正在搜尋 $deviceName ...';
      });

      await FlutterBluePlus.stopScan();
      await _scanSub?.cancel();

      final completer = Completer<BluetoothDevice>();
      _scanSub = FlutterBluePlus.scanResults.listen((results) {
        for (final result in results) {
          final name = result.device.platformName.isNotEmpty
              ? result.device.platformName
              : result.advertisementData.advName;
          if (name == deviceName && !completer.isCompleted) {
            completer.complete(result.device);
            break;
          }
        }
      });

      await FlutterBluePlus.startScan(timeout: const Duration(seconds: 12));
      BluetoothDevice? found;
      try {
        found = await completer.future.timeout(const Duration(seconds: 13));
      } on TimeoutException {
        found = null;
      }
      await FlutterBluePlus.stopScan();
      await _scanSub?.cancel();

      if (found == null) {
        if (mounted) {
          setState(() {
            _scanning = false;
            _message = '找不到 $deviceName。請確認 ESP32 已上電並正在廣播。';
          });
        }
        return;
      }

      if (!mounted) return;
      setState(() {
        _scanning = false;
        _connecting = true;
        _message = '找到裝置，正在連線...';
        _deviceLabel = deviceName;
      });

      _device = found;
      await found.connect(license: License.nonprofit, timeout: const Duration(seconds: 15), autoConnect: false);
      _connectionSub?.cancel();
      _connectionSub = found.connectionState.listen((state) {
        if (!mounted) return;
        final isConnected = state == BluetoothConnectionState.connected;
        setState(() {
          _connected = isConnected;
          if (!isConnected) {
            _characteristic = null;
            _action = 'OFF';
            _message = '已斷線。請重新連接。';
          }
        });
      });

      final services = await found.discoverServices();
      BluetoothCharacteristic? target;
      for (final service in services) {
        if (service.uuid == serviceUuid) {
          for (final c in service.characteristics) {
            if (c.uuid == characteristicUuid) {
              target = c;
              break;
            }
          }
        }
      }
      if (target == null) {
        throw Exception('找不到指定的 BLE Service / Characteristic UUID');
      }
      _characteristic = target;

      await target.setNotifyValue(true);
      await _notifySub?.cancel();
      _notifySub = target.onValueReceived.listen(_parseStatus);

      // 先讀取裝置真實狀態，不只依賴 App 預設值。
      final initialValue = await target.read();
      _parseStatus(initialValue);

      if (mounted) {
        setState(() {
          _connecting = false;
          _connected = true;
          _message = '已連線，可以開始控制';
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _scanning = false;
          _connecting = false;
          _connected = false;
          _message = '連線失敗：$e';
        });
      }
      try {
        await _device?.disconnect();
      } catch (_) {}
    }
  }

  void _parseStatus(List<int> bytes) {
    final text = utf8.decode(bytes, allowMalformed: true).trim();
    final modeMatch = RegExp(r'MODE=(NOR|INS)').firstMatch(text);
    final actionMatch = RegExp(r'ACTION=(PLU|PLD|OFF)').firstMatch(text);
    if (!mounted) return;
    setState(() {
      if (modeMatch != null) _isIns = modeMatch.group(1) == 'INS';
      if (actionMatch != null) _action = actionMatch.group(1)!;
      if (text.startsWith('ERROR:')) _message = text;
      if (modeMatch != null) _message = '裝置回報：$text';
    });
  }

  Future<void> _send(String command) async {
    final c = _characteristic;
    if (!_connected || c == null) return;
    try {
      // 以有回應寫入，讓按下/放開指令依序送達。
      await c.write(utf8.encode(command), withoutResponse: false);
    } catch (e) {
      if (mounted) setState(() => _message = '傳送 $command 失敗：$e');
    }
  }

  Future<void> _toggleMode() async {
    if (!_connected || _busy) return;
    setState(() => _busy = true);
    final next = _isIns ? 'NOR' : 'INS';
    await _send(next);
    // 裝置的 Notify 會更新真實狀態；不在這裡自行猜測狀態。
    if (mounted) setState(() => _busy = false);
  }

  Future<void> _disconnect() async {
    // 嘗試先關閉第二組燈；真正的斷線安全仍建議由 ESP32 韌體處理。
    await _send('OFF');
    try {
      await _device?.disconnect();
    } catch (_) {}
    if (mounted) {
      setState(() {
        _connected = false;
        _characteristic = null;
        _action = 'OFF';
        _message = '已中斷連線';
        _deviceLabel = '尚未連線';
      });
    }
  }

  Widget _holdButton({
    required String label,
    required String command,
    required Color color,
    required IconData icon,
    required bool enabled,
  }) {
    return Expanded(
      child: GestureDetector(
        onTapDown: enabled ? (_) => _send(command) : null,
        onTapUp: enabled ? (_) => _send('OFF') : null,
        onTapCancel: enabled ? () => _send('OFF') : null,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 120),
          height: 132,
          decoration: BoxDecoration(
            color: enabled ? color : Colors.grey.shade300,
            borderRadius: BorderRadius.circular(22),
            boxShadow: enabled
                ? [BoxShadow(color: color.withOpacity(.22), blurRadius: 14, offset: const Offset(0, 6))]
                : [],
          ),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(icon, size: 38, color: enabled ? Colors.white : Colors.grey.shade500),
              const SizedBox(height: 8),
              Text(label, style: TextStyle(fontSize: 22, fontWeight: FontWeight.bold,
                  color: enabled ? Colors.white : Colors.grey.shade600)),
              Text('按住啟動・放開停止',
                  style: TextStyle(fontSize: 12, color: enabled ? Colors.white70 : Colors.grey.shade500)),
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final canControl = _connected && _isIns;
    return Scaffold(
      appBar: AppBar(
        title: const Text('XIAO RGB Controller', style: TextStyle(fontWeight: FontWeight.bold)),
        centerTitle: true,
      ),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.all(20),
          children: [
            Container(
              padding: const EdgeInsets.all(18),
              decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(20)),
              child: Row(
                children: [
                  Icon(Icons.bluetooth, size: 32,
                      color: _connected ? Colors.blue : Colors.grey),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                      Text(_connected ? '已連線' : (_connecting ? '連線中' : '未連線'),
                          style: const TextStyle(fontSize: 18, fontWeight: FontWeight.bold)),
                      Text(_deviceLabel, style: TextStyle(color: Colors.grey.shade600)),
                    ]),
                  ),
                  if (_connected)
                    OutlinedButton(onPressed: _disconnect, child: const Text('中斷'))
                  else
                    FilledButton(
                      onPressed: (_scanning || _connecting) ? null : _scanAndConnect,
                      child: Text(_scanning ? '搜尋中...' : '搜尋並連線'),
                    ),
                ],
              ),
            ),
            const SizedBox(height: 18),
            _sectionTitle('SYSTEM MODE'),
            Container(
              padding: const EdgeInsets.all(20),
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  colors: _isIns
                      ? [const Color(0xFF263D91), const Color(0xFF536DFE)]
                      : [const Color(0xFF087F5B), const Color(0xFF20A879)],
                ),
                borderRadius: BorderRadius.circular(24),
              ),
              child: Column(children: [
                Text(_isIns ? 'INS MODE' : 'NOR MODE',
                    style: const TextStyle(color: Colors.white, fontSize: 30, fontWeight: FontWeight.w800)),
                const SizedBox(height: 6),
                Text(_isIns ? '目前：INS' : '目前：NOR',
                    style: const TextStyle(color: Colors.white70, fontSize: 15)),
                const SizedBox(height: 18),
                SizedBox(
                  width: double.infinity,
                  height: 56,
                  child: FilledButton.tonal(
                    onPressed: _connected && !_busy ? _toggleMode : null,
                    style: FilledButton.styleFrom(
                      backgroundColor: Colors.white,
                      foregroundColor: const Color(0xFF202B50),
                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
                    ),
                    child: Text(_isIns ? '切換至 NOR' : '切換至 INS',
                        style: const TextStyle(fontSize: 18, fontWeight: FontWeight.bold)),
                  ),
                ),
              ]),
            ),
            const SizedBox(height: 24),
            _sectionTitle('PLU / PLD CONTROL'),
            Row(children: [
              _holdButton(label: 'PLU', command: 'PLU', color: const Color(0xFF159B62),
                  icon: Icons.arrow_upward_rounded, enabled: canControl),
              const SizedBox(width: 14),
              _holdButton(label: 'PLD', command: 'PLD', color: const Color(0xFFE05252),
                  icon: Icons.arrow_downward_rounded, enabled: canControl),
            ]),
            const SizedBox(height: 12),
            Text(
              _connected && !_isIns ? '目前是 NOR 模式，PLU / PLD 暫停使用。' : '按住 PLU 或 PLD 才會閃爍，放開立即送出 OFF。',
              textAlign: TextAlign.center,
              style: TextStyle(color: Colors.grey.shade700),
            ),
            const SizedBox(height: 24),
            _sectionTitle('DEVICE STATUS'),
            Container(
              padding: const EdgeInsets.all(18),
              decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(18)),
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                _statusRow('MODE', _isIns ? 'INS' : 'NOR'),
                const Divider(height: 22),
                _statusRow('ACTION', _action),
                const Divider(height: 22),
                Text(_message, style: TextStyle(color: Colors.grey.shade700)),
              ]),
            ),
            const SizedBox(height: 16),
            Text('BLE 裝置名稱：$deviceName',
                textAlign: TextAlign.center, style: TextStyle(color: Colors.grey.shade500, fontSize: 12)),
          ],
        ),
      ),
    );
  }

  Widget _sectionTitle(String text) => Padding(
    padding: const EdgeInsets.only(bottom: 10),
    child: Text(text, style: TextStyle(fontSize: 12, letterSpacing: 1.4,
        fontWeight: FontWeight.bold, color: Colors.grey.shade600)),
  );

  Widget _statusRow(String title, String value) => Row(
    mainAxisAlignment: MainAxisAlignment.spaceBetween,
    children: [
      Text(title, style: TextStyle(color: Colors.grey.shade600, fontWeight: FontWeight.w600)),
      Text(value, style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 16)),
    ],
  );
}
