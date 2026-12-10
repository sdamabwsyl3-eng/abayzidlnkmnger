import 'package:flutter/material.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import '../models/operator_profile_model.dart';
import '../services/router_card_sync.dart';
import '../services/router_os_service.dart';
import '../services/router_status.dart';
import '../services/supabase_data_service.dart';
import '../widgets/common_header.dart';
import '../widgets/bottom_nav_bar.dart';
import '../widgets/sparkline.dart';
import 'cards_page.dart';
import 'cards_list_page.dart';
import 'mikrotik_management_page.dart';
import 'store_page.dart';
import 'solutions_page.dart';
import 'account_page.dart';
import 'login_page.dart';
import 'credit_topup_page.dart';
import 'monitoring_page.dart';
import 'router_setup_wizard_page.dart';
import 'settings_page.dart';
import 'statistics_page.dart';

class HomePage extends StatefulWidget {
  final String? routerIp;
  const HomePage({super.key, this.routerIp});

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  int _currentIndex = 4; // الصفحة الرئيسية افتراضياً

  @override
  Widget build(BuildContext context) {
    final pages = [
      const AccountPage(),
      const SolutionsPage(),
      const StorePage(),
      const CardsPage(),
      HomeContent(routerIp: widget.routerIp),
    ];

    return Scaffold(
      backgroundColor: const Color(0xFF0F2B48),
      appBar: AppBar(
        automaticallyImplyLeading: false,
        backgroundColor: Colors.transparent,
        elevation: 0,
        title: CommonHeader(
          connectionName: 'لوحة التحكم',
          isOnline: true,
        ),
      ),
      body: pages[_currentIndex],
      bottomNavigationBar: BottomNavBar(
        currentIndex: _currentIndex,
        onTap: (index) {
          setState(() {
            _currentIndex = index;
          });
        },
      ),
    );
  }
}

// محتوى الصفحة الرئيسية
class HomeContent extends StatefulWidget {
  final String? routerIp;
  const HomeContent({super.key, this.routerIp});

  @override
  State<HomeContent> createState() => _HomeContentState();
}

class _HomeContentState extends State<HomeContent> {
  late Future<Map<String, dynamic>> _statsFuture;
  late Future<OperatorProfile?> _profileFuture;
  late Future<RouterStatus?> _routerFuture;
  bool _syncing = false;

  @override
  void initState() {
    super.initState();
    _statsFuture = SupabaseDataService.fetchDashboardStats();
    _profileFuture = SupabaseDataService.fetchMyProfile();
    _routerFuture = RouterStatusService.fetch();
  }

  Future<void> _refresh() async {
    setState(() {
      _statsFuture = SupabaseDataService.fetchDashboardStats();
      _profileFuture = SupabaseDataService.fetchMyProfile();
      _routerFuture = RouterStatusService.fetch();
    });
    await Future.wait([
      _statsFuture,
      _profileFuture,
      _routerFuture.catchError((_) => null),
    ]);
  }

  void _refreshRouter() {
    setState(() {
      _routerFuture = RouterStatusService.fetch();
    });
  }

  Future<void> _logout() async {
    await Supabase.instance.client.auth.signOut();
    if (!mounted) return;
    Navigator.of(context).pushAndRemoveUntil(
      MaterialPageRoute(builder: (_) => const LoginPage()),
      (route) => false,
    );
  }

  void _goToTab(int index) {
    final parent = context.findAncestorStateOfType<_HomePageState>();
    parent?.setState(() => parent._currentIndex = index);
  }

  void _open(Widget page, {bool refreshAfter = false}) {
    Navigator.of(context).push(MaterialPageRoute(builder: (_) => page)).then((_) {
      if (refreshAfter && mounted) {
        _refreshRouter();
        setState(() {
          _statsFuture = SupabaseDataService.fetchDashboardStats();
        });
      }
    });
  }

  Future<void> _syncCards() async {
    if (_syncing) return;
    if (!await RouterCardSync.hasSavedConnection()) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('اربط الراوتر أولاً من "تجهيز راوتر"')),
      );
      return;
    }
    setState(() => _syncing = true);
    try {
      final result = await RouterCardSync.syncAll();
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(result.summary)));
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('تعذّر النقل: ${e is RouterOsException ? e.message : e}')),
      );
    } finally {
      if (mounted) setState(() => _syncing = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return RefreshIndicator(
      onRefresh: _refresh,
      child: SingleChildScrollView(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.all(20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.end,
          children: [
            // الترحيب
            FutureBuilder<OperatorProfile?>(
              future: _profileFuture,
              builder: (context, snapshot) {
                final name = snapshot.data?.fullName;
                final greeting = (name == null || name.isEmpty) ? 'مرحباً بك 👋' : 'مرحباً، $name 👋';
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: [
                    Text(
                      greeting,
                      style: const TextStyle(color: Colors.white, fontSize: 22, fontWeight: FontWeight.bold),
                    ),
                    const SizedBox(height: 4),
                    const Text(
                      'نظرة عامة على شبكتك',
                      style: TextStyle(color: Colors.grey, fontSize: 14),
                    ),
                  ],
                );
              },
            ),
            const SizedBox(height: 18),

            // الكروت المتاحة + رصيد التوليد
            Row(
              textDirection: TextDirection.rtl,
              children: [
                Expanded(
                  child: FutureBuilder<Map<String, dynamic>>(
                    future: _statsFuture,
                    builder: (context, snapshot) {
                      final loading = snapshot.connectionState == ConnectionState.waiting;
                      final unused = loading ? '...' : '${snapshot.data?['unusedCards'] as int? ?? 0}';
                      return _balanceTile(
                        icon: Icons.credit_card,
                        label: 'كروت متاحة',
                        value: unused,
                        colors: const [Color(0xFF1E88E5), Color(0xFF0F2B48)],
                      );
                    },
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: FutureBuilder<OperatorProfile?>(
                    future: _profileFuture,
                    builder: (context, snapshot) {
                      final loading = snapshot.connectionState == ConnectionState.waiting;
                      final credit = loading ? '...' : '${snapshot.data?.cardCreditBalance ?? 0}';
                      return _balanceTile(
                        icon: Icons.account_balance_wallet_outlined,
                        label: 'رصيد التوليد',
                        value: credit,
                        colors: const [Color(0xFF16A34A), Color(0xFF0F2B1E)],
                      );
                    },
                  ),
                ),
              ],
            ),

            const SizedBox(height: 18),

            // حالة الراوتر الحقيقية
            _routerCard(),

            const SizedBox(height: 26),

            // الإجراءات السريعة
            const Text(
              'إجراءات سريعة',
              style: TextStyle(color: Colors.white, fontSize: 18, fontWeight: FontWeight.bold),
            ),
            const SizedBox(height: 12),
            GridView.count(
              crossAxisCount: 2,
              shrinkWrap: true,
              physics: const NeverScrollableScrollPhysics(),
              mainAxisSpacing: 12,
              crossAxisSpacing: 12,
              childAspectRatio: 2.1,
              children: [
                _actionTile('توليد كروت', Icons.add_card, const Color(0xFF3B82F6), () => _goToTab(3)),
                _actionTile('قائمة الكروت', Icons.list_alt, const Color(0xFF22C55E), () => _open(const CardsListPage())),
                _actionTile(
                  _syncing ? 'جاري النقل...' : 'نقل الكروت للراوتر',
                  Icons.sync,
                  const Color(0xFF22D3EE),
                  _syncCards,
                ),
                _actionTile('تجهيز راوتر', Icons.rocket_launch_outlined, const Color(0xFF14B8A6),
                    () => _open(const RouterSetupWizardPage(), refreshAfter: true)),
                _actionTile('المراقبة', Icons.monitor_heart_outlined, const Color(0xFFF59E0B), () => _open(const MonitoringPage())),
                _actionTile('التقارير', Icons.bar_chart, const Color(0xFFA855F7), () => _open(const StatisticsPage())),
                _actionTile('شحن الرصيد', Icons.account_balance_wallet_outlined, const Color(0xFF10B981),
                    () => _open(const CreditTopupPage(), refreshAfter: true)),
                _actionTile('الإعدادات', Icons.settings_outlined, const Color(0xFF94A3B8),
                    () => _open(const SettingsPage(), refreshAfter: true)),
              ],
            ),

            const SizedBox(height: 24),

            // إحصائيات الطباعة الحقيقية + رسم بياني
            FutureBuilder<Map<String, dynamic>>(
              future: _statsFuture,
              builder: (context, snapshot) {
                final loading = snapshot.connectionState == ConnectionState.waiting;
                final stats = snapshot.data;
                final today = loading ? '...' : '${stats?['printedToday'] ?? 0}';
                final month = loading ? '...' : '${stats?['printedThisMonth'] ?? 0}';
                final last7 = (stats?['last7Days'] as List<int>?) ?? const [0, 0, 0, 0, 0, 0, 0];

                return Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(16),
                  decoration: BoxDecoration(
                    color: const Color(0xFF1F2937),
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(color: Colors.white12),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.end,
                    children: [
                      const Text('إحصائيات طباعة الكروت', style: TextStyle(color: Colors.white, fontSize: 14, fontWeight: FontWeight.bold)),
                      const SizedBox(height: 14),
                      Row(
                        textDirection: TextDirection.rtl,
                        children: [
                          Expanded(child: _miniStat('اليوم', today, const Color(0xFF22D3EE))),
                          const SizedBox(width: 12),
                          Expanded(child: _miniStat('هذا الشهر', month, Colors.green)),
                        ],
                      ),
                      const SizedBox(height: 14),
                      Sparkline(
                        values: last7.map((e) => e.toDouble()).toList(),
                        color: const Color(0xFF22D3EE),
                        height: 44,
                      ),
                      const SizedBox(height: 6),
                      const Text('آخر 7 أيام', style: TextStyle(color: Colors.grey, fontSize: 11)),
                    ],
                  ),
                );
              },
            ),

            const SizedBox(height: 30),

            // زر تسجيل الخروج
            SizedBox(
              width: double.infinity,
              child: ElevatedButton.icon(
                onPressed: _logout,
                style: ElevatedButton.styleFrom(
                  backgroundColor: Colors.red.withOpacity(0.15),
                  foregroundColor: Colors.red,
                  padding: const EdgeInsets.symmetric(vertical: 14),
                ),
                icon: const Icon(Icons.logout),
                label: const Text('تسجيل الخروج'),
              ),
            ),
          ],
        ),
      ),
    );
  }

  // ------------------------------------------------------------ بطاقة الراوتر

  Widget _routerCard() {
    return FutureBuilder<RouterStatus?>(
      future: _routerFuture,
      builder: (context, snapshot) {
        final waiting = snapshot.connectionState == ConnectionState.waiting;
        final status = snapshot.data;
        final error = snapshot.error;

        Color accent = Colors.grey;
        String badge = '';
        Widget body;

        if (waiting) {
          badge = 'جاري الفحص';
          accent = Colors.amber;
          body = const Padding(
            padding: EdgeInsets.symmetric(vertical: 6),
            child: LinearProgressIndicator(minHeight: 3),
          );
        } else if (error != null) {
          badge = 'غير متصل';
          accent = const Color(0xFFEF4444);
          body = Column(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              Text(
                error is RouterOsException ? error.message : 'تعذّر الاتصال: $error',
                textAlign: TextAlign.right,
                style: const TextStyle(color: Color(0xFFEF4444), fontSize: 12.5, height: 1.5),
              ),
              const SizedBox(height: 8),
              Align(
                alignment: Alignment.centerLeft,
                child: TextButton.icon(
                  onPressed: _refreshRouter,
                  icon: const Icon(Icons.refresh, size: 18),
                  label: const Text('إعادة المحاولة'),
                ),
              ),
            ],
          );
        } else if (status == null) {
          badge = 'غير مربوط';
          accent = Colors.amber;
          body = Column(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              const Text(
                'ما في راوتر مربوط. جهّز راوترك من التطبيق ليشتغل نقل الكروت والمراقبة الحيّة.',
                textAlign: TextAlign.right,
                style: TextStyle(color: Colors.grey, fontSize: 12.5, height: 1.5),
              ),
              const SizedBox(height: 10),
              SizedBox(
                width: double.infinity,
                child: ElevatedButton.icon(
                  onPressed: () => _open(const RouterSetupWizardPage(), refreshAfter: true),
                  style: ElevatedButton.styleFrom(backgroundColor: const Color(0xFF14B8A6), foregroundColor: Colors.white),
                  icon: const Icon(Icons.rocket_launch_outlined, size: 18),
                  label: const Text('تجهيز راوتر'),
                ),
              ),
            ],
          );
        } else {
          badge = 'متصل';
          accent = const Color(0xFF22C55E);
          final title = [status.name, status.board].where((e) => e.isNotEmpty).join(' — ');
          body = Column(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              Text(
                '${title.isEmpty ? 'MikroTik' : title}  •  RouterOS ${status.version}',
                textAlign: TextAlign.right,
                style: const TextStyle(color: Colors.grey, fontSize: 12),
              ),
              const SizedBox(height: 12),
              Row(
                textDirection: TextDirection.rtl,
                children: [
                  Expanded(child: _miniStat('متصلون الآن', status.activeUsers?.toString() ?? '—', const Color(0xFF22D3EE))),
                  const SizedBox(width: 8),
                  Expanded(child: _miniStat('كروت على الراوتر', status.totalUsers?.toString() ?? '—', Colors.green)),
                  const SizedBox(width: 8),
                  Expanded(child: _miniStat('المعالج', '${status.cpuLoad}%', Colors.amber)),
                ],
              ),
              const SizedBox(height: 10),
              Text('مدة التشغيل: ${status.uptimeLabel}', style: const TextStyle(color: Colors.grey, fontSize: 11.5)),
            ],
          );
        }

        return Container(
          width: double.infinity,
          padding: const EdgeInsets.all(16),
          decoration: BoxDecoration(
            color: const Color(0xFF1F2937),
            borderRadius: BorderRadius.circular(14),
            border: Border.all(color: accent.withOpacity(0.5)),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              Row(
                textDirection: TextDirection.rtl,
                children: [
                  Container(
                    padding: const EdgeInsets.all(8),
                    decoration: BoxDecoration(
                      color: const Color(0xFF1E88E5).withOpacity(0.2),
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: const Icon(Icons.router, color: Color(0xFF1E88E5), size: 20),
                  ),
                  const SizedBox(width: 10),
                  const Expanded(
                    child: Text('حالة الراوتر', style: TextStyle(color: Colors.white, fontSize: 14, fontWeight: FontWeight.bold)),
                  ),
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                    decoration: BoxDecoration(
                      color: accent.withOpacity(0.15),
                      borderRadius: BorderRadius.circular(20),
                    ),
                    child: Text(badge, style: TextStyle(color: accent, fontSize: 10, fontWeight: FontWeight.bold)),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              body,
            ],
          ),
        );
      },
    );
  }

  // ------------------------------------------------------------ عناصر مساعدة

  Widget _balanceTile({
    required IconData icon,
    required String label,
    required String value,
    required List<Color> colors,
  }) {
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        gradient: LinearGradient(colors: colors, begin: Alignment.topRight, end: Alignment.bottomLeft),
        borderRadius: BorderRadius.circular(16),
      ),
      child: Row(
        textDirection: TextDirection.rtl,
        children: [
          Container(
            padding: const EdgeInsets.all(8),
            decoration: BoxDecoration(color: Colors.white.withOpacity(0.15), borderRadius: BorderRadius.circular(10)),
            child: Icon(icon, color: Colors.white, size: 22),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                Text(label, style: const TextStyle(color: Colors.white70, fontSize: 12)),
                const SizedBox(height: 2),
                Text(value, style: const TextStyle(color: Colors.white, fontSize: 20, fontWeight: FontWeight.bold)),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _actionTile(String title, IconData icon, Color color, VoidCallback onTap) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(16),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12),
        decoration: BoxDecoration(
          color: color.withOpacity(0.12),
          borderRadius: BorderRadius.circular(16),
          border: Border.all(color: color.withOpacity(0.45)),
        ),
        child: Row(
          textDirection: TextDirection.rtl,
          children: [
            Container(
              padding: const EdgeInsets.all(8),
              decoration: BoxDecoration(color: color.withOpacity(0.2), borderRadius: BorderRadius.circular(10)),
              child: Icon(icon, color: color, size: 22),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                title,
                textAlign: TextAlign.right,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(color: Colors.white, fontSize: 13.5, fontWeight: FontWeight.w600),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _miniStat(String label, String value, Color color) {
    return Container(
      padding: const EdgeInsets.symmetric(vertical: 10),
      decoration: BoxDecoration(
        color: const Color(0xFF111827),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: Colors.white12),
      ),
      child: Column(
        children: [
          Text(value, style: TextStyle(color: color, fontSize: 18, fontWeight: FontWeight.bold)),
          const SizedBox(height: 2),
          Text(label, style: const TextStyle(color: Colors.grey, fontSize: 11), textAlign: TextAlign.center),
        ],
      ),
    );
  }
}
