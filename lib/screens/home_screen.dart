import 'package:flutter/material.dart';

import '../auth.dart';
import '../brand.dart';
import '../pos.dart';
import '../widgets.dart';
import 'companies_screen.dart';
import 'end_of_day_screen.dart';
import 'find_document.dart';
import 'pos_screen.dart';
import 'profile_screen.dart';

/// Start screen after signing in: two big choices, Point of sale and Inventory.
class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key});

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  late final Stream<List<Sale>> _today = () {
    final now = DateTime.now();
    final start = DateTime(now.year, now.month, now.day);
    return Pos.watch(from: start, to: start.add(const Duration(days: 1)), limit: 500);
  }();

  String _greeting() {
    final h = DateTime.now().hour;
    if (h < 12) return 'Good morning';
    if (h < 17) return 'Good afternoon';
    return 'Good evening';
  }

  @override
  Widget build(BuildContext context) {
    final me = Session.of(context);
    final isAdmin = me?.isAdmin ?? false; // Inventory is for admins only; POS for everyone
    final scheme = Theme.of(context).colorScheme;
    final name = me == null ? '' : (me.displayName.isEmpty ? me.username : me.displayName.split(' ').first);

    final pos = _ChoiceCard(
      icon: Icons.point_of_sale,
      title: 'POS',
      subtitle: 'Sell items, take payment, print receipts and refunds',
      colors: const [Color(0xFF7A2E6A), BrandColors.plumDark],
      foreground: Colors.white,
      onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const PosScreen())),
    );
    final inventory = _ChoiceCard(
      icon: Icons.inventory_2_outlined,
      title: 'Inventory',
      subtitle: 'Companies, storage units, products, stock, orders, import & export',
      colors: const [BrandColors.cream, Color(0xFFF6E3B8)],
      foreground: BrandColors.plumDark,
      onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const CompaniesScreen())),
    );

    return Scaffold(
      body: SafeArea(
        child: LayoutBuilder(
          builder: (context, box) {
            final wide = box.maxWidth >= 700;
            return ListView(
              padding: const EdgeInsets.fromLTRB(20, 12, 20, 32),
              children: [
                Row(children: [
                  const BrandBadge(size: 44),
                  const SizedBox(width: 12),
                  const Expanded(child: BrandWordmark(fontSize: 24)),
                  IconButton(
                    tooltip: 'Scan a receipt or invoice',
                    icon: const Icon(Icons.qr_code_scanner),
                    onPressed: () => scanAndOpenDocument(context),
                  ),
                  IconButton(
                    tooltip: 'My profile',
                    icon: CircleAvatar(radius: 18, child: Text(me?.initials ?? '?')),
                    onPressed: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const ProfileScreen())),
                  ),
                ]),
                const SizedBox(height: 28),
                Text('${_greeting()}${name.isEmpty ? '' : ', $name'}',
                    style: Theme.of(context).textTheme.headlineSmall?.copyWith(fontWeight: FontWeight.w700)),
                const SizedBox(height: 4),
                Text('What would you like to do?', style: TextStyle(color: scheme.onSurfaceVariant, fontSize: 16)),
                const SizedBox(height: 20),
                if (!isAdmin)
                  pos
                else if (wide)
                  IntrinsicHeight(
                    child: Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                      Expanded(child: pos),
                      const SizedBox(width: 16),
                      Expanded(child: inventory),
                    ]),
                  )
                else ...[
                  pos,
                  const SizedBox(height: 16),
                  inventory,
                ],
                const SizedBox(height: 24),
                StreamBuilder<List<Sale>>(
                  stream: _today,
                  builder: (context, snap) {
                    final sales = snap.data;
                    if (sales == null) return const SizedBox.shrink();
                    final total = sales.fold<double>(0, (a, s) => a + s.takings);
                    final items = sales.fold<int>(0, (a, s) => a + s.units);
                    return Card(
                      elevation: 0,
                      clipBehavior: Clip.antiAlias,
                      color: scheme.surfaceContainerHighest,
                      child: InkWell(
                        onTap: () =>
                            Navigator.push(context, MaterialPageRoute(builder: (_) => const EndOfDayScreen())),
                        child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
                        child: Row(children: [
                          Icon(Icons.today_outlined, color: scheme.onSurfaceVariant),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Text('Today · end of day report',
                                style: TextStyle(color: scheme.onSurfaceVariant, fontWeight: FontWeight.w600)),
                          ),
                          Flexible(
                            child: Text(
                              '${sales.length} ${sales.length == 1 ? 'sale' : 'sales'} · $items items · ${money(total)}',
                              textAlign: TextAlign.right,
                              style: const TextStyle(fontWeight: FontWeight.w700),
                            ),
                          ),
                          const SizedBox(width: 6),
                          Icon(Icons.chevron_right, color: scheme.onSurfaceVariant),
                        ]),
                      ),
                      ),
                    );
                  },
                ),
              ],
            );
          },
        ),
      ),
    );
  }
}

class _ChoiceCard extends StatelessWidget {
  final IconData icon;
  final String title;
  final String subtitle;
  final List<Color> colors;
  final Color foreground;
  final VoidCallback onTap;

  const _ChoiceCard({
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.colors,
    required this.foreground,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final radius = BorderRadius.circular(24);
    return Material(
      borderRadius: radius,
      elevation: 3,
      shadowColor: BrandColors.plum.withValues(alpha: 0.35),
      child: Ink(
        decoration: BoxDecoration(
          borderRadius: radius,
          gradient: LinearGradient(begin: Alignment.topLeft, end: Alignment.bottomRight, colors: colors),
        ),
        child: InkWell(
          borderRadius: radius,
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(24, 26, 20, 26),
            child: Row(children: [
              Container(
                width: 64,
                height: 64,
                decoration: BoxDecoration(
                  color: foreground.withValues(alpha: 0.12),
                  borderRadius: BorderRadius.circular(18),
                ),
                child: Icon(icon, size: 34, color: foreground),
              ),
              const SizedBox(width: 18),
              Expanded(
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
                  Text(title, style: TextStyle(color: foreground, fontSize: 26, fontWeight: FontWeight.w800)),
                  const SizedBox(height: 4),
                  Text(subtitle, style: TextStyle(color: foreground.withValues(alpha: 0.85), fontSize: 14, height: 1.3)),
                ]),
              ),
              Icon(Icons.arrow_forward_ios, size: 18, color: foreground.withValues(alpha: 0.7)),
            ]),
          ),
        ),
      ),
    );
  }
}
