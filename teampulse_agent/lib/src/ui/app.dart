import 'package:material_ui/material_ui.dart';

import '../agent_controller.dart';
import 'home_screen.dart';
import 'policy_screen.dart';
import 'sign_in_screen.dart';
import 'theme.dart';

class TeamPulseApp extends StatelessWidget {
  const TeamPulseApp({super.key, required this.controller});

  final AgentController controller;

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'TeamPulse',
      debugShowCheckedModeBanner: false,
      theme: buildPulseTheme(Brightness.light),
      darkTheme: buildPulseTheme(Brightness.dark),
      home: ListenableBuilder(
        listenable: controller,
        builder: (context, _) => switch (controller.phase) {
          AgentPhase.starting => const _Splash(),
          AgentPhase.startupFailed => _StartupFailed(controller: controller),
          AgentPhase.signedOut || AgentPhase.mfaRequired => SignInScreen(controller: controller),
          AgentPhase.policyRequired => PolicyScreen(controller: controller),
          _ => HomeScreen(controller: controller),
        },
      ),
    );
  }
}

class _Splash extends StatelessWidget {
  const _Splash();

  @override
  Widget build(BuildContext context) => Scaffold(
        body: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Image.asset('assets/brand/logo-mark.png', width: 72, height: 72),
              const SizedBox(height: 24),
              const CircularProgressIndicator(),
            ],
          ),
        ),
      );
}

class _StartupFailed extends StatelessWidget {
  const _StartupFailed({required this.controller});

  final AgentController controller;

  @override
  Widget build(BuildContext context) => Scaffold(
        body: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 420),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Icon(Icons.cloud_off, size: 48),
                const SizedBox(height: 16),
                Text("Can't reach TeamPulse", style: Theme.of(context).textTheme.titleLarge),
                const SizedBox(height: 8),
                Text(controller.error ?? 'Something went wrong while starting.', textAlign: TextAlign.center),
                const SizedBox(height: 24),
                FilledButton(onPressed: controller.retryStartup, child: const Text('Try again')),
                TextButton(onPressed: controller.requestAuthentication, child: const Text('Change server')),
              ],
            ),
          ),
        ),
      );
}
