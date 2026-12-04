import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../data.dart';
import '../widgets.dart';

/// Admin: shop-wide settings. Reorder level for all products in one place.
class SettingsScreen extends StatefulWidget {
  const SettingsScreen({super.key});

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  final _level = TextEditingController();
  bool _forAll = false;
  bool _loaded = false;
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    Db.watchSettings().first.then((_) {
      if (!mounted) return;
      setState(() {
        _level.text = '${AppSettings.reorderLevel}';
        _forAll = AppSettings.reorderForAll;
        _loaded = true;
      });
    });
  }

  @override
  void dispose() {
    _level.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    final level = int.tryParse(_level.text.trim());
    if (level == null || level < 0) {
      showMessage(context, 'Enter a reorder level of 0 or more.');
      return;
    }
    setState(() => _saving = true);
    try {
      await Db.saveSettings(reorderLevel: level, reorderForAll: _forAll);
      if (mounted) {
        showMessage(context, 'Settings saved');
        Navigator.pop(context);
      }
    } catch (e) {
      if (mounted) showError(context, e);
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(title: const Text('Shop settings')),
      body: !_loaded
          ? const Loading()
          : ListView(
              padding: const EdgeInsets.all(16),
              children: [
                const SectionTitle('Reorder alerts'),
                Text(
                  'Products with this many units or fewer are flagged "Needs ordering" '
                  '(banners, stock overview, reports).',
                  style: TextStyle(color: scheme.onSurfaceVariant),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: _level,
                  keyboardType: TextInputType.number,
                  inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                  decoration: const InputDecoration(
                    labelText: 'Reorder level for all products',
                    prefixIcon: Icon(Icons.notifications_active_outlined),
                    suffixText: 'units',
                  ),
                ),
                const SizedBox(height: 8),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Use this for every product'),
                  subtitle: Text(_forAll
                      ? 'Each product\'s own reorder level is ignored.'
                      : 'Used for products without their own reorder level; products that have one keep it.'),
                  value: _forAll,
                  onChanged: (v) => setState(() => _forAll = v),
                ),
                const SizedBox(height: 20),
                FilledButton.icon(
                  onPressed: _saving ? null : _save,
                  style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(52)),
                  icon: const Icon(Icons.save_outlined),
                  label: Text(_saving ? 'Saving…' : 'Save'),
                ),
              ],
            ),
    );
  }
}
