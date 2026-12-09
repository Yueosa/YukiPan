import 'package:flutter/material.dart';

import 'screens/home_shell.dart';
import 'services/app_state.dart';
import 'theme.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  final appState = AppState();
  appState.init();
  runApp(YukiPanApp(appState: appState));
}

class YukiPanApp extends StatelessWidget {
  final AppState appState;

  const YukiPanApp({super.key, required this.appState});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'YukiPan',
      debugShowCheckedModeBanner: false,
      theme: buildYukiTheme(),
      home: HomeShell(appState: appState),
    );
  }
}
