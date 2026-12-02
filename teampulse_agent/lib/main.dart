import 'package:material_ui/material_ui.dart';

import 'src/agent_controller.dart';
import 'src/ui/app.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  final controller = AgentController()..start();
  runApp(TeamPulseApp(controller: controller));
}
