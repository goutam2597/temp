import 'package:material_ui/material_ui.dart';

import '../agent_controller.dart';

class SignInScreen extends StatefulWidget {
  const SignInScreen({super.key, required this.controller});

  final AgentController controller;

  @override
  State<SignInScreen> createState() => _SignInScreenState();
}

class _SignInScreenState extends State<SignInScreen> {
  late final _server = TextEditingController(text: widget.controller.serverUrl);
  late final _email = TextEditingController(text: widget.controller.lastEmail ?? '');
  final _password = TextEditingController();
  final _mfa = TextEditingController();
  bool _showServer = false;
  bool _obscurePassword = true;

  @override
  void dispose() {
    _server.dispose();
    _email.dispose();
    _password.dispose();
    _mfa.dispose();
    super.dispose();
  }

  void _submit() {
    final c = widget.controller;
    if (c.phase == AgentPhase.mfaRequired) {
      c.submitMfa(_mfa.text.trim());
    } else {
      c.signIn(server: _server.text, email: _email.text.trim(), password: _password.text);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = widget.controller;
    final mfa = c.phase == AgentPhase.mfaRequired;
    final scheme = Theme.of(context).colorScheme;

    return Scaffold(
      body: Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(24),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 400),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Image.asset('assets/brand/logo-mark.png', height: 44),
                    const SizedBox(width: 12),
                    Text(
                      'TeamPulse',
                      style: Theme.of(context).textTheme.headlineMedium?.copyWith(
                            fontWeight: FontWeight.w800,
                          ),
                    ),
                  ],
                ),
                const SizedBox(height: 16),
                Text(
                  mfa
                      ? 'Enter the authentication code from your device.'
                      : 'Sign in with your work account to start your day.',
                  textAlign: TextAlign.center,
                  style: Theme.of(context).textTheme.bodyLarge?.copyWith(
                        color: scheme.onSurfaceVariant,
                      ),
                ),
                const SizedBox(height: 24),
                if (c.error != null) ...[
                  Container(
                    padding: const EdgeInsets.all(14),
                    decoration: BoxDecoration(
                      color: scheme.errorContainer,
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Icon(Icons.error_outline, color: scheme.onErrorContainer),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Text(
                            c.error!,
                            style: TextStyle(color: scheme.onErrorContainer),
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 16),
                ],
                if (!mfa) ...[
                  TextField(
                    controller: _email,
                    enabled: !c.busy,
                    keyboardType: TextInputType.emailAddress,
                    decoration: const InputDecoration(
                      labelText: 'Work email',
                      hintText: 'Enter your work email',
                      prefixIcon: Icon(Icons.mail_outline),
                      border: OutlineInputBorder(),
                    ),
                  ),
                  const SizedBox(height: 14),
                  TextField(
                    controller: _password,
                    enabled: !c.busy,
                    obscureText: _obscurePassword,
                    onSubmitted: (_) => _submit(),
                    decoration: InputDecoration(
                      labelText: 'Password',
                      hintText: 'Enter your password',
                      prefixIcon: const Icon(Icons.lock_outline),
                      suffixIcon: IconButton(
                        icon: Icon(_obscurePassword ? Icons.visibility_outlined : Icons.visibility_off_outlined),
                        onPressed: () => setState(() => _obscurePassword = !_obscurePassword),
                      ),
                      border: const OutlineInputBorder(),
                    ),
                  ),
                  if (_showServer) ...[
                    const SizedBox(height: 14),
                    TextField(
                      controller: _server,
                      enabled: !c.busy,
                      decoration: const InputDecoration(
                        labelText: 'Server address',
                        hintText: 'Enter the server address',
                        prefixIcon: Icon(Icons.dns_outlined),
                        border: OutlineInputBorder(),
                      ),
                    ),
                  ],
                ] else
                  TextField(
                    controller: _mfa,
                    enabled: !c.busy,
                    autofocus: true,
                    keyboardType: TextInputType.number,
                    onSubmitted: (_) => _submit(),
                    decoration: const InputDecoration(
                      labelText: 'Authentication code',
                      prefixIcon: Icon(Icons.pin_outlined),
                      border: OutlineInputBorder(),
                    ),
                  ),
                const SizedBox(height: 20),
                FilledButton.tonal(
                  onPressed: c.busy ? null : _submit,
                  style: FilledButton.styleFrom(
                    padding: const EdgeInsets.symmetric(vertical: 14),
                    shape: const StadiumBorder(),
                  ),
                  child: c.busy
                      ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                      : Text(mfa ? 'Verify and sign in' : 'Sign in'),
                ),
                if (mfa)
                  TextButton(onPressed: c.busy ? null : c.cancelMfa, child: const Text('Back'))
                else
                  TextButton(
                    onPressed: () => setState(() => _showServer = !_showServer),
                    child: Text(_showServer ? 'Hide server settings' : 'Server settings'),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
