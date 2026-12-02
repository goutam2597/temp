import 'package:material_ui/material_ui.dart';

import '../agent_controller.dart';

class PolicyScreen extends StatefulWidget {
  const PolicyScreen({super.key, required this.controller});

  final AgentController controller;

  @override
  State<PolicyScreen> createState() => _PolicyScreenState();
}

class _PolicyScreenState extends State<PolicyScreen> {
  bool _agreed = false;

  @override
  Widget build(BuildContext context) {
    final c = widget.controller;
    final scheme = Theme.of(context).colorScheme;
    final text = c.policyText.isEmpty
        ? 'TeamPulse records work time only while you are clocked in. '
            'It never records what you type, your passwords, clipboard or messages.'
        : c.policyText;

    return Scaffold(
      appBar: AppBar(title: const Text('Monitoring policy'), automaticallyImplyLeading: false),
      body: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 640),
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Expanded(
                  child: Card(
                    child: Scrollbar(
                      child: SingleChildScrollView(
                        padding: const EdgeInsets.all(20),
                        child: SelectableText(text),
                      ),
                    ),
                  ),
                ),
                if (c.error != null) ...[
                  const SizedBox(height: 8),
                  Text(c.error!, style: TextStyle(color: scheme.error)),
                ],
                CheckboxListTile(
                  value: _agreed,
                  onChanged: c.busy ? null : (v) => setState(() => _agreed = v ?? false),
                  controlAffinity: ListTileControlAffinity.leading,
                  title: const Text('I have read and understand this policy'),
                ),
                const SizedBox(height: 8),
                Row(
                  children: [
                    TextButton(onPressed: c.busy ? null : c.signOut, child: const Text('Sign out')),
                    const Spacer(),
                    FilledButton(
                      onPressed: (!_agreed || c.busy) ? null : c.acknowledgePolicy,
                      child: const Text('Accept and continue'),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
