import 'dart:async';

import 'package:flutter/material.dart';

import '../services/plan_command_listener.dart';
import '../services/voice_endpointing.dart';
import '../services/voice_playback_service.dart';

/// Explicit final command only. A generic “yes” cannot apply a schedule.
class ProposalVoiceDialog extends StatefulWidget {
  const ProposalVoiceDialog({this.createListener, super.key});

  final PlanCommandListener Function()? createListener;

  static bool isApproval(String text) {
    final normalized =
        text.toLowerCase().trim().replaceAll(RegExp(r'\s+'), ' ');
    return RegExp(r'^xác nhận áp dụng lịch mới[.!]?$').hasMatch(normalized);
  }

  @override
  State<ProposalVoiceDialog> createState() => _ProposalVoiceDialogState();
}

class _ProposalVoiceDialogState extends State<ProposalVoiceDialog>
    with WidgetsBindingObserver {
  late final _listener =
      (widget.createListener ?? PlanCommandListener.createDefault)();
  bool _active = true;
  String _status = 'Đang mở mic…';
  Timer? _timeout;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _active) unawaited(_listen());
    });
  }

  void _fail(String message) {
    if (!_active || !mounted) return;
    _active = false;
    _timeout?.cancel();
    unawaited(_listener.cancel().catchError((_) {}));
    setState(() => _status = message);
  }

  Future<void> _listen() async {
    try {
      await VoicePlaybackService.stopAny().timeout(const Duration(seconds: 2));
      if (!mounted || !_active) return;
      final started = await _listener
          .start(
            onWords: (words, isFinal) {
              if (!mounted || !_active || !isFinal) return;
              if (ModalRoute.of(context)?.isCurrent != true ||
                  !ProposalVoiceDialog.isApproval(words)) {
                _fail('Chưa xác nhận. Lịch của bạn vẫn giữ nguyên.');
                return;
              }
              _active = false;
              _timeout?.cancel();
              Navigator.pop(context, true);
            },
            onDone: () => _fail('Chưa nghe rõ. Lịch vẫn giữ nguyên.'),
            onError: _fail,
          )
          .timeout(kVoicePermissionPromptTimeout);
      if (!_active || !mounted) return;
      if (!started) {
        _fail('Chưa mở được mic. Bạn có thể dùng nút trên màn hình.');
        return;
      }
      setState(() => _status = 'Đang nghe…');
      _timeout = Timer(const Duration(seconds: 50),
          () => _fail('Đã dừng nghe. Lịch vẫn giữ nguyên.'));
    } catch (_) {
      _fail('Không thể nghe lúc này. Lịch vẫn giữ nguyên.');
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden ||
        state == AppLifecycleState.detached) {
      _fail('Đã dừng nghe khi rời ứng dụng.');
    }
  }

  @override
  void dispose() {
    _active = false;
    _timeout?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    unawaited(_listener.dispose().catchError((_) {}));
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
        scrollable: true,
        icon: const Icon(Icons.mic_rounded),
        title: const Text('Duyệt bằng giọng nói'),
        content: Column(mainAxisSize: MainAxisSize.min, children: [
          if (_active)
            const Text('Nói “Xác nhận áp dụng lịch mới” để đổi lịch.'),
          const SizedBox(height: 12),
          Semantics(liveRegion: true, child: Text(_status)),
        ]),
        actions: [
          TextButton(
            onPressed: () {
              _active = false;
              Navigator.pop(context, false);
            },
            child: Text(_active ? 'Hủy' : 'Đóng'),
          ),
        ],
      );
}
