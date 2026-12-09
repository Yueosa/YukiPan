import 'dart:async';

import 'package:flutter/material.dart';

import '../services/format.dart';

/// 实时 1 秒倒计时（与 Web 端 Countdown.vue 一致）。
class CountdownText extends StatefulWidget {
  final DateTime expiresAt;
  final TextStyle? style;

  const CountdownText({
    super.key,
    required this.expiresAt,
    this.style,
  });

  @override
  State<CountdownText> createState() => _CountdownTextState();
}

class _CountdownTextState extends State<CountdownText> {
  Timer? _timer;
  late Duration _remaining;

  @override
  void initState() {
    super.initState();
    _remaining = widget.expiresAt.difference(DateTime.now());
    _timer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted) return;
      setState(() {
        _remaining = widget.expiresAt.difference(DateTime.now());
      });
    });
  }

  @override
  void didUpdateWidget(covariant CountdownText oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.expiresAt != widget.expiresAt) {
      _remaining = widget.expiresAt.difference(DateTime.now());
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final text = _remaining.isNegative || _remaining.inSeconds <= 0
        ? '已过期'
        : fmtCountdown(_remaining);
    return Text(
      text,
      style: widget.style ??
          const TextStyle(
            fontFamily: 'monospace',
            fontSize: 12,
            fontWeight: FontWeight.w600,
          ),
    );
  }
}
