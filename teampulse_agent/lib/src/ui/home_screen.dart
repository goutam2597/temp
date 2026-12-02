import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../agent_controller.dart';
import '../platform/platform_probe.dart' show agentVersion;
import 'theme.dart';

class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key, required this.controller});

  final AgentController controller;

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  Timer? _ticker;
  final String _version = agentVersion.split('+').first;

  @override
  void initState() {
    super.initState();
    _ticker = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted && widget.controller.sessionStartedAt != null) setState(() {});
    });
  }

  @override
  void dispose() {
    _ticker?.cancel();
    super.dispose();
  }

  AgentController get c => widget.controller;

  String _elapsed() {
    final start = c.sessionStartedAt;
    if (start == null) return '00:00:00';
    final d = c.clock.now().difference(start);
    final s = d.isNegative ? 0 : d.inSeconds;
    String two(int n) => n.toString().padLeft(2, '0');
    return '${two(s ~/ 3600)}:${two((s % 3600) ~/ 60)}:${two(s % 60)}';
  }

  Future<bool> _confirm(String title, String body, String action) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(title),
        content: Text(body),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: Text(action)),
        ],
      ),
    );
    return ok == true;
  }

  Future<void> _clockOut() async {
    if (await _confirm('Clock out?', 'This ends your current work session.', 'Clock out')) {
      await c.clockOut();
    }
  }

  Future<void> _signOut() async {
    if (await _confirm('Sign out?', 'Tracking stops and this computer is signed out.', 'Sign out')) {
      await c.signOut();
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: SafeArea(
        child: Column(
          children: [
            Expanded(
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(16, 16, 16, 16),
                child: Center(
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 460),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        _Header(
                          name: c.displayName,
                          code: c.employeeCode,
                          email: c.lastEmail,
                          onSync: c.syncNow,
                          onRefreshTasks: c.refreshTasks,
                          onSignOut: _signOut,
                        ),
                        const SizedBox(height: 16),
                        _SessionCard(
                          controller: c,
                          elapsed: _elapsed(),
                          onClockOut: _clockOut,
                        ),
                        if (c.error != null) ...[
                          const SizedBox(height: 12),
                          _Banner(text: c.error!, color: PulseColors.of(context).danger),
                        ],
                        if (c.notice != null) ...[
                          const SizedBox(height: 12),
                          _Banner(text: c.notice!, color: PulseColors.of(context).warning),
                        ],
                        const SizedBox(height: 12),
                        _TransparencyCard(controller: c),
                      ],
                    ),
                  ),
                ),
              ),
            ),
            _Footer(controller: c, version: _version),
          ],
        ),
      ),
    );
  }
}

// ---- header -----------------------------------------------------------------

class _Header extends StatelessWidget {
  const _Header({
    required this.name,
    required this.code,
    required this.email,
    required this.onSync,
    required this.onRefreshTasks,
    required this.onSignOut,
  });

  final String? name;
  final String? code;
  final String? email;
  final VoidCallback onSync;
  final VoidCallback onRefreshTasks;
  final VoidCallback onSignOut;

  String get _name {
    if (name != null && name!.trim().isNotEmpty) return name!.trim();
    final local = (email ?? '').split('@').first.replaceAll(RegExp(r'[._-]+'), ' ').trim();
    if (local.isEmpty) return 'TeamPulse';
    return local.split(' ').map((w) => w.isEmpty ? w : w[0].toUpperCase() + w.substring(1)).join(' ');
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final pulse = PulseColors.of(context);
    return Row(
      children: [
        CircleAvatar(
          radius: 20,
          backgroundColor: scheme.primary.withValues(alpha: 0.16),
          child: Text(
            _name.characters.first.toUpperCase(),
            style: TextStyle(color: scheme.primary, fontWeight: FontWeight.w700, fontSize: 16),
          ),
        ),
        const SizedBox(width: 12),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(_name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600)),
              if (code != null || email != null)
                Text(code ?? email!,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 12, color: pulse.muted)),
            ],
          ),
        ),
        PopupMenuButton<String>(
          tooltip: 'More',
          icon: Icon(Icons.more_horiz, color: pulse.muted),
          position: PopupMenuPosition.under,
          onSelected: (v) => switch (v) {
            'sync' => onSync(),
            'tasks' => onRefreshTasks(),
            _ => onSignOut(),
          },
          itemBuilder: (_) => [
            const PopupMenuItem(
              value: 'sync',
              height: 40,
              child: Row(children: [Icon(Icons.sync, size: 18), SizedBox(width: 10), Text('Sync now')]),
            ),
            const PopupMenuItem(
              value: 'tasks',
              height: 40,
              child: Row(children: [
                Icon(Icons.checklist_rounded, size: 18),
                SizedBox(width: 10),
                Text('Refresh tasks'),
              ]),
            ),
            const PopupMenuDivider(),
            PopupMenuItem(
              value: 'signout',
              height: 40,
              child: Row(children: [
                Icon(Icons.logout, size: 18, color: pulse.danger),
                const SizedBox(width: 10),
                Text('Sign out of this computer', style: TextStyle(color: pulse.danger)),
              ]),
            ),
          ],
        ),
      ],
    );
  }
}

// ---- session ----------------------------------------------------------------

class _SessionCard extends StatelessWidget {
  const _SessionCard({required this.controller, required this.elapsed, required this.onClockOut});

  final AgentController controller;
  final String elapsed;
  final VoidCallback onClockOut;

  @override
  Widget build(BuildContext context) {
    final c = controller;
    final pulse = PulseColors.of(context);
    final scheme = Theme.of(context).colorScheme;
    final working = c.phase == AgentPhase.working;
    final onBreak = c.phase == AgentPhase.onBreak;
    final active = working || onBreak;

    final (label, color) = working
        ? ('Working', pulse.success)
        : onBreak
            ? (c.paused ? 'Paused' : (c.breakType?.label ?? 'On break'), pulse.warning)
            : ('Not clocked in', pulse.muted);

    final started = c.sessionStartedAt?.toLocal();

    return _Card(
      padding: const EdgeInsets.fromLTRB(20, 18, 20, 20),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(children: [
            _StatusPill(label: label, color: color, pulsing: working),
            const Spacer(),
            if (active && started != null)
              Text('Since ${_time(context, started)}', style: TextStyle(fontSize: 12, color: pulse.muted)),
          ]),
          const SizedBox(height: 18),
          Text(
            active ? elapsed : '00:00:00',
            textAlign: TextAlign.center,
            style: TextStyle(
              fontSize: 46,
              fontWeight: FontWeight.w300,
              letterSpacing: 1,
              height: 1.1,
              color: active ? scheme.onSurface : pulse.muted.withValues(alpha: 0.6),
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
          const SizedBox(height: 4),
          Text(
            onBreak
                ? '${c.paused ? 'Paused' : 'On break'} for ${_short(c.clock.now().difference(c.breakStartedAt ?? c.clock.now()))}'
                : active
                    ? 'Time this session'
                    : 'Clock in to start tracking',
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 12, color: pulse.muted),
          ),
          const SizedBox(height: 18),
          _TaskPicker(controller: c),
          const SizedBox(height: 12),
          if (!active)
            FilledButton.icon(
              onPressed: c.busy ? null : c.clockIn,
              icon: const Icon(Icons.play_arrow_rounded, size: 20),
              label: const Text('Clock in'),
            )
          else
            Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              if (onBreak)
                FilledButton.icon(
                  onPressed: c.busy ? null : c.endBreak,
                  icon: const Icon(Icons.play_arrow_rounded, size: 18),
                  label: const Text('Resume'),
                )
              else
                Row(children: [
                  Expanded(child: _BreakButton(enabled: !c.busy, onPick: c.startBreak)),
                  const SizedBox(width: 10),
                  Expanded(
                    child: OutlinedButton.icon(
                      onPressed: c.busy ? null : c.pause,
                      icon: const Icon(Icons.pause_rounded, size: 18),
                      label: const Text('Pause'),
                    ),
                  ),
                ]),
              const SizedBox(height: 10),
              OutlinedButton.icon(
                onPressed: c.busy ? null : onClockOut,
                style: OutlinedButton.styleFrom(
                  foregroundColor: pulse.danger,
                  side: BorderSide(color: pulse.danger.withValues(alpha: 0.45)),
                ),
                icon: const Icon(Icons.logout_rounded, size: 18),
                label: const Text('Clock out'),
              ),
            ]),
        ],
      ),
    );
  }
}

IconData _breakIcon(BreakType t) => switch (t) {
      BreakType.lunch => Icons.restaurant_outlined,
      BreakType.short => Icons.coffee_outlined,
      BreakType.prayer => Icons.self_improvement_outlined,
      BreakType.personal => Icons.person_outline,
    };

String _short(Duration d) {
  final m = d.inMinutes;
  if (m < 1) return '${d.inSeconds.clamp(0, 59)}s';
  if (m < 60) return '${m}m';
  return '${m ~/ 60}h ${m % 60}m';
}

MenuStyle _menuStyle(BuildContext context, {Size? max}) {
  final pulse = PulseColors.of(context);
  return MenuStyle(
    backgroundColor: WidgetStatePropertyAll(pulse.card),
    surfaceTintColor: const WidgetStatePropertyAll(Colors.transparent),
    shape: WidgetStatePropertyAll(RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(10),
      side: BorderSide(color: pulse.border),
    )),
    padding: const WidgetStatePropertyAll(EdgeInsets.symmetric(vertical: 6)),
    maximumSize: max == null ? null : WidgetStatePropertyAll(max),
  );
}

class _BreakButton extends StatelessWidget {
  const _BreakButton({required this.enabled, required this.onPick});

  final bool enabled;
  final ValueChanged<BreakType> onPick;

  @override
  Widget build(BuildContext context) {
    return MenuAnchor(
      alignmentOffset: const Offset(0, 6),
      style: _menuStyle(context),
      menuChildren: [
        for (final t in BreakType.values)
          MenuItemButton(
            leadingIcon: Icon(_breakIcon(t), size: 18),
            style: const ButtonStyle(
              minimumSize: WidgetStatePropertyAll(Size(170, 40)),
              padding: WidgetStatePropertyAll(EdgeInsets.symmetric(horizontal: 14)),
            ),
            onPressed: () => onPick(t),
            child: Text(t.label),
          ),
      ],
      builder: (context, menu, _) => OutlinedButton.icon(
        onPressed: enabled ? () => menu.isOpen ? menu.close() : menu.open() : null,
        icon: const Icon(Icons.coffee_outlined, size: 18),
        label: const Row(mainAxisSize: MainAxisSize.min, children: [
          Text('Break'),
          SizedBox(width: 2),
          Icon(Icons.expand_more_rounded, size: 18),
        ]),
      ),
    );
  }
}

class _TaskPicker extends StatelessWidget {
  const _TaskPicker({required this.controller});

  final AgentController controller;

  @override
  Widget build(BuildContext context) {
    final c = controller;
    final pulse = PulseColors.of(context);
    final scheme = Theme.of(context).colorScheme;
    final task = c.currentTask;

    return MenuAnchor(
      alignmentOffset: const Offset(0, 6),
      style: _menuStyle(context, max: const Size(360, 320)),
      menuChildren: [
        _taskItem(context, null, 'No specific task', null),
        if (c.tasks.isNotEmpty) const Divider(height: 9),
        for (final t in c.tasks) _taskItem(context, t.id, t.title, t.project),
        if (c.tasks.isEmpty)
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 8, 14, 8),
            child: Text('No tasks assigned yet', style: TextStyle(fontSize: 12, color: pulse.muted)),
          ),
      ],
      builder: (context, menu, _) => InkWell(
        borderRadius: BorderRadius.circular(10),
        onTap: () {
          if (menu.isOpen) {
            menu.close();
          } else {
            c.refreshTasks();
            menu.open();
          }
        },
        child: Container(
          padding: const EdgeInsets.fromLTRB(12, 8, 10, 8),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(10),
            border: Border.all(color: pulse.border),
          ),
          child: Row(children: [
            Icon(task == null ? Icons.radio_button_unchecked : Icons.task_alt_rounded,
                size: 18, color: task == null ? pulse.muted : scheme.primary),
            const SizedBox(width: 10),
            Expanded(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text('Working on', style: TextStyle(fontSize: 11, color: pulse.muted)),
                Text(
                  task?.title ?? 'No specific task',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 13.5,
                    fontWeight: FontWeight.w500,
                    color: task == null ? pulse.muted : scheme.onSurface,
                  ),
                ),
              ]),
            ),
            Icon(Icons.unfold_more_rounded, size: 18, color: pulse.muted),
          ]),
        ),
      ),
    );
  }

  Widget _taskItem(BuildContext context, int? id, String title, String? project) {
    final selected = controller.currentTaskId == id;
    final pulse = PulseColors.of(context);
    return MenuItemButton(
      style: const ButtonStyle(
        minimumSize: WidgetStatePropertyAll(Size(300, 44)),
        padding: WidgetStatePropertyAll(EdgeInsets.symmetric(horizontal: 14)),
      ),
      trailingIcon: selected
          ? Icon(Icons.check_rounded, size: 18, color: Theme.of(context).colorScheme.primary)
          : null,
      onPressed: () => controller.selectTask(id),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(title, style: const TextStyle(fontSize: 13.5)),
          if (project != null) Text(project, style: TextStyle(fontSize: 11, color: pulse.muted)),
        ],
      ),
    );
  }
}

class _StatusPill extends StatefulWidget {
  const _StatusPill({required this.label, required this.color, required this.pulsing});

  final String label;
  final Color color;
  final bool pulsing;

  @override
  State<_StatusPill> createState() => _StatusPillState();
}

class _StatusPillState extends State<_StatusPill> with SingleTickerProviderStateMixin {
  late final AnimationController _anim =
      AnimationController(vsync: this, duration: const Duration(milliseconds: 1400));

  @override
  void initState() {
    super.initState();
    if (widget.pulsing) _anim.repeat(reverse: true);
  }

  @override
  void didUpdateWidget(covariant _StatusPill old) {
    super.didUpdateWidget(old);
    if (widget.pulsing && !_anim.isAnimating) {
      _anim.repeat(reverse: true);
    } else if (!widget.pulsing && _anim.isAnimating) {
      _anim
        ..stop()
        ..value = 1;
    }
  }

  @override
  void dispose() {
    _anim.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
      decoration: BoxDecoration(
        color: widget.color.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(999),
      ),
      child: Row(mainAxisSize: MainAxisSize.min, children: [
        FadeTransition(
          opacity: Tween(begin: 0.35, end: 1.0).animate(_anim),
          child: Container(
            width: 7,
            height: 7,
            decoration: BoxDecoration(color: widget.color, shape: BoxShape.circle),
          ),
        ),
        const SizedBox(width: 7),
        Text(widget.label,
            style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: widget.color)),
      ]),
    );
  }
}

// ---- transparency -----------------------------------------------------------

class _TransparencyCard extends StatelessWidget {
  const _TransparencyCard({required this.controller});

  final AgentController controller;

  @override
  Widget build(BuildContext context) {
    final c = controller;
    final pulse = PulseColors.of(context);
    final working = c.phase == AgentPhase.working;
    final onBreak = c.phase == AgentPhase.onBreak;
    final sample = c.lastSample;
    final perHour = c.tracker.config.screenshotsPerHour;

    String inputState() {
      if (onBreak) return 'Paused';
      if (!working) return '—';
      final idle = sample?.idleSeconds ?? 0;
      if (idle < 60) return 'Active';
      return 'Idle ${idle ~/ 60}m';
    }

    String screenshots() {
      if (perHour <= 0) return 'Off';
      if (!working) return onBreak ? 'Paused during break' : 'Only while clocked in';
      return '~$perHour per hour';
    }

    String? screenshotDetail() {
      final at = c.lastScreenshotAt;
      if (perHour <= 0 || at == null) return null;
      final when = 'Last ${_time(context, at.toLocal())}';
      final apps = [for (final a in c.lastScreenshotApps) if (a != null && a.isNotEmpty) a];
      final n = c.lastScreenshotScreens;
      final line = apps.isNotEmpty ? '$when · ${apps.join(', ')}' : '$when${n > 1 ? ' · $n screens' : ''}';
      final err = c.screenshotUploadError;
      return err == null ? line : '$line\nNot uploaded: $err';
    }

    return _Card(
      padding: const EdgeInsets.fromLTRB(18, 16, 18, 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(children: [
            Icon(Icons.visibility_outlined, size: 16, color: pulse.muted),
            const SizedBox(width: 8),
            const Text('What TeamPulse sees', style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600)),
          ]),
          const SizedBox(height: 12),
          _Row('Active app', working ? (sample?.activeAppName ?? '—') : '—'),
          _Row('Keyboard & mouse', inputState()),
          _Row('Screenshots', screenshots(), detail: screenshotDetail()),
          const SizedBox(height: 12),
          const Divider(),
          const SizedBox(height: 10),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: const EdgeInsets.only(top: 1),
                child: Icon(Icons.lock_outline, size: 14, color: pulse.muted),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  'Never collected: typed text, passwords, clipboard, messages, microphone or webcam.',
                  style: TextStyle(fontSize: 11.5, height: 1.4, color: pulse.muted),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _Row extends StatelessWidget {
  const _Row(this.label, this.value, {this.detail});

  final String label;
  final String value;
  final String? detail;

  @override
  Widget build(BuildContext context) {
    final pulse = PulseColors.of(context);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 5),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 130,
            child: Text(label, style: TextStyle(fontSize: 13, color: pulse.muted)),
          ),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                Text(value,
                    textAlign: TextAlign.right,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w500)),
                if (detail != null)
                  Text(detail!, style: TextStyle(fontSize: 11.5, color: pulse.muted)),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

// ---- footer -----------------------------------------------------------------

class _Footer extends StatelessWidget {
  const _Footer({required this.controller, required this.version});

  final AgentController controller;
  final String? version;

  @override
  Widget build(BuildContext context) {
    final c = controller;
    final pulse = PulseColors.of(context);
    final waiting = c.queueDepth + c.pendingScreenshots;
    final parts = <String>[
      if (waiting > 0) '$waiting waiting',
      if (c.lastSyncedAt != null) 'Synced ${_time(context, c.lastSyncedAt!.toLocal())}',
      if (version != null) 'v$version',
    ];
    final color = c.online ? pulse.success : pulse.danger;
    final style = TextStyle(fontSize: 11.5, color: pulse.muted);

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 9),
      decoration: BoxDecoration(border: Border(top: BorderSide(color: pulse.border))),
      child: Row(children: [
        Container(width: 6, height: 6, decoration: BoxDecoration(color: color, shape: BoxShape.circle)),
        const SizedBox(width: 7),
        Text(c.online ? 'Online' : 'Offline', style: style),
        const SizedBox(width: 12),
        Expanded(
          child: Text(parts.join('  ·  '),
              style: style, maxLines: 1, overflow: TextOverflow.ellipsis, textAlign: TextAlign.right),
        ),
      ]),
    );
  }
}

// ---- shared -----------------------------------------------------------------

class _Card extends StatelessWidget {
  const _Card({required this.child, required this.padding});

  final Widget child;
  final EdgeInsets padding;

  @override
  Widget build(BuildContext context) {
    final pulse = PulseColors.of(context);
    return Container(
      padding: padding,
      decoration: BoxDecoration(
        color: pulse.card,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: pulse.border),
      ),
      child: child,
    );
  }
}

class _Banner extends StatelessWidget {
  const _Banner({required this.text, required this.color});

  final String text;
  final Color color;

  @override
  Widget build(BuildContext context) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        decoration: BoxDecoration(
          color: color.withValues(alpha: 0.10),
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: color.withValues(alpha: 0.30)),
        ),
        child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Icon(Icons.info_outline, size: 16, color: color),
          const SizedBox(width: 8),
          Expanded(child: Text(text, style: TextStyle(fontSize: 12.5, color: color, height: 1.35))),
        ]),
      );
}

String _time(BuildContext context, DateTime t) =>
    TimeOfDay.fromDateTime(t).format(context);
