import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:record/record.dart';
import 'app_controller.dart';
import 'models.dart';
import 'remote_gateway.dart';

Uint8List encodeVoiceWave(Uint8List pcm) {
  final size = pcm.length & ~1;
  final bytes = Uint8List(size + 44);
  final header = ByteData.sublistView(bytes);
  void tag(int i, String text) => bytes.setAll(i, ascii.encode(text));
  void short(int i, int n) => header.setUint16(i, n, Endian.little);
  void word(int i, int n) => header.setUint32(i, n, Endian.little);
  tag(0, 'RIFF');
  word(4, size + 36);
  tag(8, 'WAVEfmt ');
  word(16, 16);
  short(20, 1);
  short(22, 1);
  word(24, 16000);
  word(28, 32000);
  short(32, 2);
  short(34, 16);
  tag(36, 'data');
  word(40, size);
  bytes.setRange(44, bytes.length, pcm);
  return bytes;
}

TextEditingValue insertTranscript(TextEditingValue value, String text) {
  final range = value.selection;
  final start = range.isValid ? range.start : value.text.length;
  final end = range.isValid ? range.end : start;
  return TextEditingValue(
    text: value.text.replaceRange(start, end, text),
    selection: TextSelection.collapsed(offset: start + text.length),
  );
}

class VoiceComposer extends StatefulWidget {
  const VoiceComposer({
    super.key,
    required this.controller,
    required this.input,
    required this.builder,
  });
  final AppController controller;
  final TextEditingController input;
  final Widget Function(Widget mic) builder;
  @override
  State<VoiceComposer> createState() => _VoiceComposerState();
}

class _VoiceComposerState extends State<VoiceComposer>
    with WidgetsBindingObserver {
  AudioRecorder? _recorder;
  StreamSubscription<Uint8List>? _stream;
  Timer? _timer;
  final _samples = BytesBuilder(copy: true);
  final _levels = <double>[];
  Map<String, dynamic> _catalog = {};
  int _epoch = 0;
  String _phase = '';
  int _seconds = 0;
  late final String _device;
  late final String? _session;
  bool _valid(int token) =>
      mounted &&
      token == _epoch &&
      widget.controller.deviceId == _device &&
      widget.controller.current?.id == _session &&
      widget.controller.connected &&
      widget.controller.sessionReady &&
      !widget.controller.sessionReadOnly;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    // Snapshot identities before the first asynchronous permission request.
    _device = widget.controller.deviceId;
    _session = widget.controller.current?.id;
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!TickerMode.valuesOf(context).enabled) _cancel(refresh: false);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden ||
        state == AppLifecycleState.detached) {
      _cancel();
    }
  }

  @override
  void didUpdateWidget(VoiceComposer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (_phase.isNotEmpty && !_valid(_epoch)) _cancel(refresh: false);
  }

  void _cancel({bool refresh = true}) {
    if (_phase.isEmpty) return;
    ++_epoch;
    if (_phase == '转写中' &&
        _device == widget.controller.deviceId &&
        widget.controller.connected) {
      unawaited(
        widget.controller.gateway
            .command('speech.cancel')
            .catchError((_) => null),
      );
    }
    _timer?.cancel();
    unawaited(_stream?.cancel());
    _stream = null;
    final recorder = _recorder;
    _recorder = null;
    if (recorder != null) unawaited(recorder.dispose().catchError((_) {}));
    _samples.clear();
    _levels.clear();
    _phase = '';
    if (refresh && mounted) setState(() {});
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _cancel(refresh: false);
    super.dispose();
  }

  void _fail(int token, Object error) {
    if (!mounted || token != _epoch) return;
    _cancel();
    final message = error is GatewayError
        ? error.message
        : error is StateError
        ? error.message
        : '无法使用麦克风，请检查系统权限和录音设备';
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _start() async {
    if (_phase.isNotEmpty) return;
    final token = ++_epoch;
    setState(() => _phase = '检查语音服务');
    try {
      final catalog = asMap(
        await widget.controller.gateway.command('speech.catalog'),
      );
      if (!mounted || !_valid(token)) return;
      final limit = (catalog['seconds'] as num?)?.toInt() ?? 0;
      if (limit < 1 || catalog['providerId'] == null) {
        throw StateError('请在电脑端启用 DSH 语音输入，并更新 Bridge');
      }
      _catalog = catalog;
      if (catalog['location'] != 'host-local') {
        final ok = await showDialog<bool>(
          context: context,
          builder: (ctx) => AlertDialog(
            title: const Text('使用云端语音识别？'),
            content: Text('停止录音后，配对电脑将把音频交给 ${catalog['name']} 转写。文字只会填入草稿。'),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: const Text('取消'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(ctx, true),
                child: const Text('开始录音'),
              ),
            ],
          ),
        );
        if (!_valid(token)) return;
        if (ok != true) {
          _cancel();
          return;
        }
      }
      final recorder = _recorder = AudioRecorder();
      if (!await recorder.hasPermission()) throw StateError('请在系统设置中允许麦克风访问');
      if (!_valid(token)) return;
      final audio = await recorder.startStream(
        const RecordConfig(
          encoder: AudioEncoder.pcm16bits,
          sampleRate: 16000,
          numChannels: 1,
        ),
      );
      if (!_valid(token)) return;
      _seconds = 0;
      final maxBytes = limit.clamp(1, 120) * 32000;
      setState(() => _phase = '录音中');
      _stream = audio.listen(
        (data) {
          if (!_valid(token) || _phase != '录音中') return;
          final room = maxBytes - _samples.length;
          _samples.add(data.length <= room ? data : data.sublist(0, room));
          var peak = 0;
          final view = ByteData.sublistView(data);
          for (var i = 0; i + 1 < data.length; i += 8) {
            final amplitude = view.getInt16(i, Endian.little).abs();
            if (amplitude > peak) peak = amplitude;
          }
          _levels.add((peak / 10000).clamp(0.0, 1.0));
          if (_levels.length > 48) _levels.removeAt(0);
          if (_samples.length >= maxBytes) unawaited(_finish());
        },
        onError: (Object error) => _fail(token, error),
        onDone: () {
          if (_valid(token) && _phase == '录音中') {
            _fail(token, StateError('录音中断，请重试'));
          }
        },
      );
      final clock = Stopwatch()..start();
      _timer = Timer.periodic(const Duration(milliseconds: 100), (_) {
        if (!_valid(token)) {
          _cancel();
          return;
        }
        setState(() => _seconds = clock.elapsed.inSeconds);
        if (_seconds >= limit) unawaited(_finish());
      });
    } catch (error) {
      _fail(token, error);
    }
  }

  Future<void> _finish() async {
    if (_phase != '录音中') return;
    final token = _epoch;
    _timer?.cancel();
    setState(() => _phase = '停止录音');
    try {
      await _recorder?.stop();
      if (!_valid(token)) return;
      if (_samples.length < 3200) throw StateError('录音太短，请重试');
      final wave = encodeVoiceWave(_samples.takeBytes());
      setState(() => _phase = '转写中');
      final result = asMap(
        await widget.controller.gateway.command('speech.transcribe', {
          'audioBase64': base64Encode(wave),
          'providerId': _catalog['providerId'],
          'location': _catalog['location'],
        }, const Duration(seconds: 125)),
      );
      if (!_valid(token)) return;
      final text = '${result['text'] ?? ''}'.trim();
      if (text.isEmpty) throw StateError('未识别到文字，请重试');
      widget.input.value = insertTranscript(widget.input.value, text);
      _phase = '完成';
      _cancel();
    } catch (error) {
      _fail(token, error);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_phase.isEmpty) {
      return widget.builder(
        IconButton(
          tooltip: '语音输入',
          onPressed:
              widget.controller.connected && widget.controller.sessionReady
              ? _start
              : null,
          icon: const Icon(Icons.mic_none_outlined, size: 21),
        ),
      );
    }
    return Row(
      children: [
        IconButton(
          tooltip: '取消语音输入',
          onPressed: _cancel,
          icon: const Icon(Icons.close),
        ),
        if (_phase == '录音中') ...[
          Expanded(
            child: LayoutBuilder(
              builder: (context, c) {
                final count = (c.maxWidth / 4).floor().clamp(0, 48);
                return Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: List.generate(count, (i) {
                    final index = _levels.length - count + i;
                    return Container(
                      width: 2,
                      height: 2 + (index < 0 ? 0 : _levels[index] * 20),
                      margin: const EdgeInsets.symmetric(horizontal: 1),
                      color: Theme.of(context).colorScheme.primary,
                    );
                  }),
                );
              },
            ),
          ),
          Text(
            '${(_seconds ~/ 60).toString().padLeft(2, '0')}:${(_seconds % 60).toString().padLeft(2, '0')}',
          ),
          IconButton(
            tooltip: '停止并转写',
            onPressed: _finish,
            icon: const Icon(Icons.stop_circle_outlined),
          ),
        ] else
          Expanded(child: Text(_phase)),
      ],
    );
  }
}
