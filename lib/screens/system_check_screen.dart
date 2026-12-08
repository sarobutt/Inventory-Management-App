import 'package:flutter/material.dart';

import '../system_check.dart';
import '../widgets.dart';

/// Admin: runs the end-to-end System check and shows each result as it happens.
class SystemCheckScreen extends StatefulWidget {
  const SystemCheckScreen({super.key});

  @override
  State<SystemCheckScreen> createState() => _SystemCheckScreenState();
}

class _SystemCheckScreenState extends State<SystemCheckScreen> {
  final _results = <CheckResult>[];
  bool _running = false;
  bool _done = false;

  Future<void> _run() async {
    setState(() {
      _results.clear();
      _running = true;
      _done = false;
    });
    final check = SystemCheck((r) {
      if (mounted) setState(() => _results.add(r));
    });
    try {
      await check.run();
    } catch (e) {
      if (mounted) showError(context, e);
    }
    if (mounted) {
      setState(() {
        _running = false;
        _done = true;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final failed = _results.where((r) => !r.ok).length;
    return Scaffold(
      appBar: AppBar(title: const Text('System check')),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 32),
        children: [
          Text(
            'Runs real till sales (cash, card, split, credit, reserved, discounts, delivery charge, price change), '
            'refunds and orders on a temporary test product called "System check item", and checks every stock and '
            'money figure in the database. All test data is deleted at the end; the stock audit keeps its lines '
            '(it can never be edited). Takes about a minute and uses a few hundred database reads.',
            style: TextStyle(color: scheme.onSurfaceVariant),
          ),
          const SizedBox(height: 16),
          FilledButton.icon(
            onPressed: _running ? null : _run,
            style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(52)),
            icon: _running
                ? const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2))
                : const Icon(Icons.fact_check_outlined),
            label: Text(_running ? 'Checking…' : (_done ? 'Run again' : 'Run system check')),
          ),
          if (_done)
            Card(
              margin: const EdgeInsets.only(top: 16),
              color: failed == 0 ? Colors.green.withValues(alpha: 0.15) : scheme.errorContainer,
              child: ListTile(
                leading: Icon(failed == 0 ? Icons.check_circle : Icons.error_outline,
                    color: failed == 0 ? Colors.green.shade700 : scheme.error, size: 32),
                title: Text(failed == 0 ? 'Everything works' : '$failed check${failed == 1 ? '' : 's'} failed',
                    style: const TextStyle(fontWeight: FontWeight.w700)),
                subtitle: Text(failed == 0
                    ? 'Stock goes down and up correctly and the money adds up.'
                    : 'Send a screenshot of this page so it can be fixed.'),
              ),
            ),
          const SizedBox(height: 8),
          for (final r in _results)
            Card(
              margin: const EdgeInsets.only(top: 6),
              child: ListTile(
                dense: true,
                leading: Icon(r.ok ? Icons.check_circle_outline : Icons.cancel_outlined,
                    color: r.ok ? Colors.green.shade700 : scheme.error),
                title: Text(r.name, style: const TextStyle(fontWeight: FontWeight.w600)),
                subtitle: Text(r.detail, style: TextStyle(color: r.ok ? null : scheme.error)),
              ),
            ),
        ],
      ),
    );
  }
}
