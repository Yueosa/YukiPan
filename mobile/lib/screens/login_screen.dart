import 'package:flutter/material.dart';

import '../services/api_client.dart';
import '../services/app_state.dart';
import '../theme.dart';

class LoginScreen extends StatefulWidget {
  final AppState appState;

  const LoginScreen({super.key, required this.appState});

  @override
  State<LoginScreen> createState() => _LoginScreenState();
}

class _LoginScreenState extends State<LoginScreen> {
  late final TextEditingController _serverCtrl;
  final _userCtrl = TextEditingController();
  final _passCtrl = TextEditingController();
  bool _busy = false;
  bool _checking = false;
  bool _obscurePass = true;
  String? _statusMsg;
  bool _statusError = false;

  @override
  void initState() {
    super.initState();
    _serverCtrl = TextEditingController(text: widget.appState.api.baseUrl);
  }

  @override
  void dispose() {
    _serverCtrl.dispose();
    _userCtrl.dispose();
    _passCtrl.dispose();
    super.dispose();
  }

  Future<void> _testServer() async {
    if (_serverCtrl.text.trim().isEmpty) {
      setState(() {
        _statusError = true;
        _statusMsg = '请先输入服务器地址';
      });
      return;
    }
    setState(() {
      _checking = true;
      _statusMsg = null;
    });
    try {
      final probe = YukiApiClient(baseUrl: _serverCtrl.text);
      final ok = await probe.health();
      if (!mounted) return;
      setState(() {
        _statusError = !ok;
        _statusMsg = ok ? '服务器连接正常' : '服务器未返回正常健康状态';
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _statusError = true;
        _statusMsg = e.toString();
      });
    } finally {
      if (mounted) setState(() => _checking = false);
    }
  }

  Future<void> _submit() async {
    final server = _serverCtrl.text.trim();
    final user = _userCtrl.text.trim();
    final pass = _passCtrl.text;
    if (server.isEmpty) {
      setState(() {
        _statusError = true;
        _statusMsg = '请输入服务器地址';
      });
      return;
    }
    if (user.isEmpty || pass.isEmpty) {
      setState(() {
        _statusError = true;
        _statusMsg = '请输入用户名和密码';
      });
      return;
    }
    setState(() {
      _busy = true;
      _statusMsg = null;
    });
    try {
      await widget.appState.login(_serverCtrl.text, user, pass);
      if (mounted) Navigator.of(context).pop(true);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _statusError = true;
        _statusMsg = e.toString();
      });
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('登录 YukiPan')),
      body: Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(20),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 420),
            child: Card(
              child: Padding(
                padding: const EdgeInsets.all(22),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Row(
                      children: [
                        Container(
                          width: 44,
                          height: 44,
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            border: Border.all(color: YukiColors.soft),
                          ),
                          child: ClipOval(
                            child: Image.asset(
                              'assets/favicon.jpg',
                              fit: BoxFit.cover,
                            ),
                          ),
                        ),
                        const SizedBox(width: 12),
                        const Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                'YukiPan',
                                style: TextStyle(
                                  fontSize: 22,
                                  fontWeight: FontWeight.w900,
                                  letterSpacing: -0.5,
                                ),
                              ),
                              Text(
                                '私有文件 · 公开图床 · 访客空间',
                                style: TextStyle(
                                    fontSize: 12.5, color: YukiColors.muted),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 22),
                    Row(
                      children: [
                        Expanded(
                          child: TextField(
                            controller: _serverCtrl,
                            keyboardType: TextInputType.url,
                            decoration: const InputDecoration(
                              labelText: '服务器地址',
                              hintText: 'https://pan.example.com',
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        OutlinedButton(
                          onPressed: _checking ? null : _testServer,
                          child: Text(_checking ? '检测中' : '测试'),
                        ),
                      ],
                    ),
                    const SizedBox(height: 14),
                    TextField(
                      controller: _userCtrl,
                      textInputAction: TextInputAction.next,
                      decoration: const InputDecoration(labelText: '用户名'),
                    ),
                    const SizedBox(height: 14),
                    TextField(
                      controller: _passCtrl,
                      obscureText: _obscurePass,
                      textInputAction: TextInputAction.done,
                      onSubmitted: (_) => _submit(),
                      decoration: InputDecoration(
                        labelText: '密码',
                        suffixIcon: IconButton(
                          tooltip: _obscurePass ? '显示密码' : '隐藏密码',
                          icon: Icon(
                            _obscurePass
                                ? Icons.visibility_outlined
                                : Icons.visibility_off_outlined,
                            size: 20,
                          ),
                          onPressed: () =>
                              setState(() => _obscurePass = !_obscurePass),
                        ),
                      ),
                    ),
                    if (_statusMsg != null) ...[
                      const SizedBox(height: 12),
                      Text(
                        _statusMsg!,
                        style: TextStyle(
                          fontSize: 13,
                          color: _statusError
                              ? YukiColors.red
                              : Colors.green.shade700,
                        ),
                      ),
                    ],
                    const SizedBox(height: 18),
                    FilledButton(
                      onPressed: _busy ? null : _submit,
                      child: Text(_busy ? '登录中…' : '登录'),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
