import '../models/package_model.dart';
import 'router_os_service.dart';

/// وضعا التجهيز التلقائي لراوتر MikroTik.
///
/// - [ProvisionMode.fresh]: برمجة جديدة — يمسح إعدادات الهوتسبوت القديمة فقط
///   (السيرفرات والملفات والمستخدمين) ثم يبنيها من جديد. لا يلمس إعدادات
///   الشبكة (IP/DHCP/الجدار الناري) حتى لا ينقطع الاتصال بالراوتر أثناء العمل.
/// - [ProvisionMode.adopt]: تبنّي الموجود — يضيف فقط ما هو ناقص ويتخطى أي
///   شيء موجود. لا يحذف شيئاً أبداً.
enum ProvisionMode { fresh, adopt }

enum ProvisionState { pending, running, done, skipped, failed }

class ProvisionStep {
  final String title;
  ProvisionState state = ProvisionState.pending;
  String? detail;
  ProvisionStep(this.title);
}

/// اسم ثابت للأشياء التي ينشئها التطبيق على الراوتر، حتى يعرفها لاحقاً
/// ويقدر يعيد التجهيز بدون تكرار.
class ProvisionNames {
  static const hotspotServer = 'abayazidnet';
  static const hotspotProfile = 'abayazidnet';
  static const adminBindingComment = 'abayazidnet-admin';

  /// اسم ملف المستخدم (user profile) المقابل لباقة في التطبيق.
  static String userProfileFor(PackageModel p) {
    final compact = p.id.replaceAll('-', '');
    final short = compact.length >= 8 ? compact.substring(0, 8) : compact;
    return 'ay-$short';
  }
}

class RouterProvisioner {
  final RouterOsService client;
  final ProvisionMode mode;
  final List<PackageModel> packages;
  final String host;
  final void Function() onChanged;

  late final List<ProvisionStep> steps;

  // نتائج الاكتشاف تُستخدم في الخطوات اللاحقة.
  String _lanInterface = '';
  String _routerIp = '';
  String _dhcpPool = '';
  bool _hotspotAlreadyOnInterface = false;

  String routerVersion = '';
  String boardName = '';
  String backupName = '';

  RouterProvisioner({
    required this.client,
    required this.mode,
    required this.packages,
    required this.host,
    required this.onChanged,
  }) {
    steps = [
      ProvisionStep('فحص الراوتر والإصدار'),
      ProvisionStep('أخذ نسخة احتياطية على الراوتر'),
      ProvisionStep('اكتشاف شبكة الراوتر الداخلية'),
      ProvisionStep('تفعيل DNS للمشتركين'),
      ProvisionStep(mode == ProvisionMode.fresh ? 'مسح إعدادات الهوتسبوت القديمة' : 'فحص الهوتسبوت الحالي'),
      ProvisionStep('إنشاء ملف الهوتسبوت'),
      ProvisionStep('تشغيل سيرفر الهوتسبوت'),
      ProvisionStep('استثناء جهازك من تسجيل الدخول'),
      ProvisionStep('إنشاء باقات الكروت على الراوتر'),
      ProvisionStep('التحقق النهائي'),
    ];
  }

  bool get succeeded => steps.every((s) => s.state == ProvisionState.done || s.state == ProvisionState.skipped);

  /// ينفّذ الخطوات بالترتيب ويتوقف عند أول فشل. يرجع true لو نجح كله.
  Future<bool> run() async {
    final actions = <Future<void> Function(ProvisionStep)>[
      _checkRouter,
      _backup,
      _discoverNetwork,
      _enableDns,
      _prepareHotspot,
      _createHotspotProfile,
      _createHotspotServer,
      _bypassAdminDevice,
      _createPackageProfiles,
      _verify,
    ];

    for (var i = 0; i < steps.length; i++) {
      final step = steps[i];
      if (step.state == ProvisionState.done || step.state == ProvisionState.skipped) continue;
      step.state = ProvisionState.running;
      step.detail = null;
      onChanged();
      try {
        await actions[i](step);
        if (step.state == ProvisionState.running) step.state = ProvisionState.done;
      } catch (e) {
        step.state = ProvisionState.failed;
        step.detail = e is RouterOsException ? e.message : '$e';
        onChanged();
        return false;
      }
      onChanged();
    }
    return true;
  }

  // ---------------------------------------------------------------- الخطوات

  Future<void> _checkRouter(ProvisionStep step) async {
    final rows = await client.command(['/system/resource/print']);
    final row = rows.isNotEmpty ? rows.first : <String, String>{};
    routerVersion = row['version'] ?? '';
    boardName = row['board-name'] ?? '';
    final major = int.tryParse(RegExp(r'^\d+').stringMatch(routerVersion) ?? '');
    if (major == null || major < 6) {
      throw RouterOsException('إصدار RouterOS غير مدعوم ($routerVersion) — المطلوب 6.43 أو أحدث');
    }
    step.detail = '$boardName — RouterOS $routerVersion';
  }

  Future<void> _backup(ProvisionStep step) async {
    final now = DateTime.now();
    String two(int n) => n.toString().padLeft(2, '0');
    backupName = 'abayazidnet-before-${now.year}${two(now.month)}${two(now.day)}-${two(now.hour)}${two(now.minute)}';
    await client.command(['/system/backup/save', '=name=$backupName']);
    step.detail = 'ملف $backupName.backup داخل Files في الراوتر';
  }

  Future<void> _discoverNetwork(ProvisionStep step) async {
    final addresses = await client.command(['/ip/address/print']);

    // نفضّل العنوان اللي اتصلنا عليه، وإلا أول عنوان على bridge.
    Map<String, String>? chosen;
    for (final a in addresses) {
      final addr = a['address'] ?? '';
      if (addr.startsWith('$host/') && a['disabled'] != 'true') {
        chosen = a;
        break;
      }
    }
    chosen ??= addresses.cast<Map<String, String>?>().firstWhere(
          (a) => (a?['interface'] ?? '').toLowerCase().startsWith('bridge') && a?['disabled'] != 'true',
          orElse: () => null,
        );
    if (chosen == null) {
      throw RouterOsException('ما لقيت شبكة داخلية (LAN) على الراوتر. تأكد أن الاتصال من داخل شبكة الراوتر وعنوان الـ IP صحيح');
    }

    _lanInterface = chosen['interface'] ?? '';
    _routerIp = (chosen['address'] ?? '').split('/').first;
    if (_lanInterface.isEmpty || _routerIp.isEmpty) {
      throw RouterOsException('تعذّر تحديد واجهة الشبكة الداخلية');
    }

    final dhcp = await client.command(['/ip/dhcp-server/print']);
    Map<String, String>? server;
    for (final d in dhcp) {
      if (d['interface'] == _lanInterface && d['disabled'] != 'true') {
        server = d;
        break;
      }
    }
    final pool = server?['address-pool'] ?? '';
    if (server == null || pool.isEmpty || pool == 'static-only') {
      throw RouterOsException(
        'ما في DHCP يعمل على الواجهة $_lanInterface. فعّل DHCP Server على الشبكة الداخلية '
        'ثم أعد المحاولة (التطبيق لا يغيّر إعدادات الشبكة الأساسية حفاظاً على الاتصال).',
      );
    }
    _dhcpPool = pool;
    step.detail = 'الواجهة $_lanInterface — $_routerIp — pool: $_dhcpPool';
  }

  Future<void> _enableDns(ProvisionStep step) async {
    final rows = await client.command(['/ip/dns/print']);
    final allow = rows.isNotEmpty ? rows.first['allow-remote-requests'] : null;
    if (allow == 'true') {
      step.state = ProvisionState.skipped;
      step.detail = 'مفعّل أصلاً';
      return;
    }
    await client.command(['/ip/dns/set', '=allow-remote-requests=yes']);
    step.detail = 'تم تفعيل allow-remote-requests';
  }

  Future<void> _prepareHotspot(ProvisionStep step) async {
    final servers = await client.command(['/ip/hotspot/print']);

    if (mode == ProvisionMode.adopt) {
      _hotspotAlreadyOnInterface = servers.any((s) => s['interface'] == _lanInterface);
      step.state = ProvisionState.skipped;
      step.detail = _hotspotAlreadyOnInterface
          ? 'يوجد هوتسبوت يعمل على $_lanInterface — سيتم تبنّيه بدون تغيير'
          : 'لا يوجد هوتسبوت على $_lanInterface — سيُنشأ جديد';
      return;
    }

    // وضع البرمجة الجديدة: نمسح الهوتسبوت القديم بالترتيب الصحيح (من الأعلى للأسفل).
    var removed = 0;
    for (final s in servers) {
      final id = s['.id'];
      if (id == null) continue;
      await client.command(['/ip/hotspot/remove', '=.id=$id']);
      removed++;
    }

    final users = await client.command(['/ip/hotspot/user/print']);
    for (final u in users) {
      final id = u['.id'];
      if (id == null) continue;
      await client.command(['/ip/hotspot/user/remove', '=.id=$id']);
      removed++;
    }

    final bindings = await client.command(['/ip/hotspot/ip-binding/print']);
    for (final b in bindings) {
      final id = b['.id'];
      if (id == null) continue;
      await client.command(['/ip/hotspot/ip-binding/remove', '=.id=$id']);
      removed++;
    }

    final userProfiles = await client.command(['/ip/hotspot/user/profile/print']);
    for (final p in userProfiles) {
      final id = p['.id'];
      if (id == null || p['default'] == 'true') continue;
      await client.command(['/ip/hotspot/user/profile/remove', '=.id=$id']);
      removed++;
    }

    final profiles = await client.command(['/ip/hotspot/profile/print']);
    for (final p in profiles) {
      final id = p['.id'];
      if (id == null || p['default'] == 'true') continue;
      await client.command(['/ip/hotspot/profile/remove', '=.id=$id']);
      removed++;
    }
    _hotspotAlreadyOnInterface = false;
    step.detail = removed == 0 ? 'لا يوجد شيء قديم' : 'تم حذف $removed عنصر قديم';
  }

  Future<void> _createHotspotProfile(ProvisionStep step) async {
    if (_hotspotAlreadyOnInterface) {
      step.state = ProvisionState.skipped;
      step.detail = 'نستخدم ملف الهوتسبوت الموجود';
      return;
    }
    final existing = await client.command(['/ip/hotspot/profile/print', '?name=${ProvisionNames.hotspotProfile}']);
    if (existing.isNotEmpty) {
      step.state = ProvisionState.skipped;
      step.detail = 'موجود أصلاً';
      return;
    }
    await client.command([
      '/ip/hotspot/profile/add',
      '=name=${ProvisionNames.hotspotProfile}',
      '=hotspot-address=$_routerIp',
      '=login-by=http-chap,http-pap,cookie',
    ]);
    step.detail = 'hotspot-address = $_routerIp';
  }

  Future<void> _createHotspotServer(ProvisionStep step) async {
    if (_hotspotAlreadyOnInterface) {
      step.state = ProvisionState.skipped;
      step.detail = 'سيرفر الهوتسبوت موجود على $_lanInterface';
      return;
    }
    final existing = await client.command(['/ip/hotspot/print', '?name=${ProvisionNames.hotspotServer}']);
    if (existing.isNotEmpty) {
      step.state = ProvisionState.skipped;
      step.detail = 'موجود أصلاً';
      return;
    }
    await client.command([
      '/ip/hotspot/add',
      '=name=${ProvisionNames.hotspotServer}',
      '=interface=$_lanInterface',
      '=address-pool=$_dhcpPool',
      '=profile=${ProvisionNames.hotspotProfile}',
      '=disabled=no',
    ]);
    step.detail = 'على $_lanInterface';
  }

  /// بدون هذه الخطوة جهازك نفسه (اللي بتشغّل منه التطبيق) كان حيتحوّل لصفحة
  /// تسجيل الدخول وينقطع عنه الإنترنت وSupabase. هي اختيارية: لو فشلت ما توقف التجهيز.
  Future<void> _bypassAdminDevice(ProvisionStep step) async {
    final local = client.localAddress;
    if (local == null || local.isEmpty || !_sameSubnet24(local, _routerIp)) {
      step.state = ProvisionState.skipped;
      step.detail = 'عنوان جهازك ($local) ليس على نفس الشبكة الداخلية';
      return;
    }
    try {
      final existing = await client.command(['/ip/hotspot/ip-binding/print', '?address=$local']);
      if (existing.isNotEmpty) {
        step.state = ProvisionState.skipped;
        step.detail = '$local مستثنى أصلاً';
        return;
      }
      await client.command([
        '/ip/hotspot/ip-binding/add',
        '=address=$local',
        '=type=bypassed',
        '=comment=${ProvisionNames.adminBindingComment}',
      ]);
      step.detail = 'تم استثناء $local';
    } catch (e) {
      step.state = ProvisionState.skipped;
      step.detail = 'تعذّر الاستثناء (${e is RouterOsException ? e.message : e}) — ادخل صفحة الهوتسبوت يدوياً لو انقطع الإنترنت عن جهازك';
    }
  }

  Future<void> _createPackageProfiles(ProvisionStep step) async {
    if (packages.isEmpty) {
      step.state = ProvisionState.skipped;
      step.detail = 'لا توجد باقات في حسابك بعد';
      return;
    }
    var created = 0;
    for (final p in packages) {
      final name = ProvisionNames.userProfileFor(p);
      final existing = await client.command(['/ip/hotspot/user/profile/print', '?name=$name']);
      if (existing.isNotEmpty) continue;
      await client.command([
        '/ip/hotspot/user/profile/add',
        '=name=$name',
        '=shared-users=1',
        '=comment=${p.name}',
      ]);
      created++;
    }
    step.detail = created == 0 ? 'كل الباقات موجودة' : 'تم إنشاء $created ملف باقة';
  }

  Future<void> _verify(ProvisionStep step) async {
    final servers = await client.command(['/ip/hotspot/print']);
    final ok = servers.any((s) => s['interface'] == _lanInterface && s['disabled'] != 'true');
    if (!ok) {
      throw RouterOsException('ما لقيت سيرفر هوتسبوت شغّال على $_lanInterface بعد التجهيز');
    }
    step.detail = 'الهوتسبوت شغّال على $_lanInterface';
  }

  bool _sameSubnet24(String a, String b) {
    final pa = a.split('.');
    final pb = b.split('.');
    if (pa.length != 4 || pb.length != 4) return false;
    return pa[0] == pb[0] && pa[1] == pb[1] && pa[2] == pb[2];
  }
}
