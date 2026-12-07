import 'dart:async';

import 'package:material_ui/material_ui.dart';

import 'auth.dart';
import 'config.dart';

// The sign-in screen. People sign in with Google (or Apple) through the server's Keycloak; there are no Placeframe
// passwords. Task #301: the screen always tells what happens. While the provider's page is open: "Finish the sign-in
// in the browser"; when the app is in front again: "Signing in…" with a progress bar; on a failure, or when no answer
// comes in 30 s, the error and a "Try again" button.
class LoginScreen extends StatefulWidget {
  const LoginScreen({super.key, required this.config, required this.auth, required this.onLoggedIn});
  final Config config;
  final Auth auth;
  final VoidCallback onLoggedIn;

  @override
  State<LoginScreen> createState() => _LoginScreenState();
}

class _LoginScreenState extends State<LoginScreen> {
  late final _server = TextEditingController(text: widget.config.serverUrl);
  final _resumed = StreamController<void>.broadcast();
  late final _lifecycle = AppLifecycleListener(onResume: () => _resumed.add(null));
  String? _error;
  String? _lastIdp;
  SignInStep? _step; // null: no sign-in now

  @override
  void initState() {
    super.initState();
    _lifecycle; // start listening
  }

  @override
  void dispose() {
    _lifecycle.dispose();
    _resumed.close();
    _server.dispose();
    super.dispose();
  }

  Future<void> _login(String idp) async {
    setState(() {
      _lastIdp = idp;
      _step = SignInStep.browser;
      _error = null;
    });
    widget.config.serverUrl = _server.text;
    try {
      await widget.auth.signIn(idp, resumed: _resumed.stream, onStep: (s) {
        if (mounted) setState(() => _step = s);
      });
      if (mounted) setState(() => _step = null);
      widget.onLoggedIn();
    } catch (e) {
      if (mounted) {
        setState(() {
          _step = null;
          _error = '$e';
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final busy = _step != null;
    final theme = Theme.of(context);
    return Scaffold(
      appBar: AppBar(title: const Text('Placeframe')),
      body: ListView(padding: const EdgeInsets.all(20), children: [
        TextField(
            controller: _server,
            enabled: !busy,
            keyboardType: TextInputType.url,
            decoration: const InputDecoration(labelText: 'Server URL', hintText: 'https://your-placeframe-host')),
        const SizedBox(height: 20),
        if (busy) ...[
          Text(
              _step == SignInStep.browser ? 'Finish the sign-in in the browser. Then the app opens again.' : 'Signing in…',
              key: const Key('signInStatus'),
              style: theme.textTheme.titleMedium),
          const SizedBox(height: 12),
          const LinearProgressIndicator(),
          const SizedBox(height: 20),
        ],
        FilledButton.icon(
            icon: const Icon(Icons.login),
            onPressed: busy ? null : () => _login('google'),
            label: const Text('Sign in with Google')),
        const SizedBox(height: 8),
        // The server has no Apple provider: the button stays visible but cannot be used (as on the web home page).
        OutlinedButton.icon(
            key: const Key('appleSignIn'),
            icon: const Icon(Icons.apple),
            onPressed: null,
            label: const Text('Sign in with Apple')),
        const SizedBox(height: 8),
        Text('Sign in with Apple is not available yet.', style: theme.textTheme.bodySmall),
        if (_error != null) ...[
          Padding(
              padding: const EdgeInsets.only(top: 12),
              child: Text(_error!, key: const Key('signInError'), style: const TextStyle(color: Colors.redAccent))),
          const SizedBox(height: 8),
          FilledButton.tonalIcon(
              icon: const Icon(Icons.refresh),
              onPressed: () => _login(_lastIdp ?? 'google'),
              label: const Text('Try again')),
        ],
      ]),
    );
  }
}
