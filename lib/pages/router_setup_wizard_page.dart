import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import '../models/package_model.dart';
import '../services/router_os_service.dart';
import '../services/router_provisioner.dart';
import '../services/supabase_data_service.dart';
import '../widgets/common_header.dart';

/// معالج تجهيز راوتر MikroTik تلقائياً: تختار حالة الراوتر، تدخل العنوان
/// وبيانات الدخول، والتطبيق ينفّذ الإعداد خطوة بخطوة على الراوتر.
///
/// بيانات دخول الراوتر تُحفظ محلياً على الجهاز فقط (SharedPreferences) ولا
/// تُرسَل إلى Supabase إطلاقاً؛ يُسجَّل في Supabase وصف الجهاز فقط (الاسم/الموديل).
class RouterSetupWizardPage extends StatefulWidget {
  /// عنوان مبدئي اختياري (مثلاً اللي كتبته في شاشة الدخول).
  final String? initialAddress;
  const RouterSetupWizardPage({super.key, this.initialAddress});

  @override
  State<RouterSetupWizardPage> createState() => _RouterSetupWizardPageState();
}

enum _SetupMode { freshWipe, adoptExisting }

class _RouterSetupWizardPageState extends State<RouterSetupWizardPage> {
  static const _kAddress = 'mikrotik_address';
  static const _kUsername = 'mikrotik_username';
  static const _kPassword = 'mikrotik_password';

  int _step = 0;
  _SetupMode? _mode; // لا يوجد اختيار افتراضي: المستخدم يقرر بنفسه.

  final _addressController = TextEditingController(text: '192.168.88.1');
  final _usernameController = TextEditingController(text: 'admin');
  final _passwordController = TextEditingController();
  final _nameController = TextEditingController();

  bool _testing = false;
  bool _connected = false;
  String? _testError;
  Map<String, String>? _identity;

  bool _wipeAcknowledged = false;

  // مرحلة التنفيذ
  RouterProvisioner? _provisioner;
  bool _running = false;
  bool _finished = false;
  bool _success = false;
  String? _runError;
  String? _packagesWarning;
  bool _deviceSaved = false;
  String? _deviceSaveError;

  bool get _signedIn => Supabase.instance.client.auth.currentUser != null;

  @override
  void initState() {
    super.initState();
    final initial = widget.initialAddress;
    if (initial != null && initial.isNotEmpty) _addressController.text = initial;
  }

  @override
  void dispose() {
    _addressController.dispose();
    _usernameController.dispose();
    _passwordController.dispose();
    _nameController.dispose();
    super.dispose();
  }

  RouterOsService _newClient() => RouterOsService(
        host: _addressController.text.trim(),
        username: _usernameController.text.trim(),
        password: _passwordController.text,
      );

  Future<void> _testConnection() async {
    final address = _addressController.text.trim();
    if (address.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('أدخل عنوان IP الخاص بالراوتر')),
      );
      return;
    }

    setState(() {
      _testing = true;
      _testError = null;
      _connected = false;
    });

    final client = _newClient();
    try {
      await client.connect();
      final id = await client.identity();
      if (!mounted) return;
      setState(() {
        _connected = true;
        _identity = id;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _connected = false;
        _testError = e is RouterOsException ? e.message : 'تعذّر الاتصال: $e';
      });
    } finally {
      await client.close();
      if (mounted) setState(() => _testing = false);
    }
  }

  /// يشغّل التجهيز التلقائي. آمن للتكرار: عند الفشل يمكن الضغط "إعادة المحاولة".
  Future<void> _startProvision() async {
    setState(() {
      _running = true;
      _finished = false;
      _success = false;
      _runError = null;
      _packagesWarning = null;
      _deviceSaved = false;
      _deviceSaveError = null;
      _provisioner = null;
    });

    List<PackageModel> packages = [];
    if (!_signedIn) {
      _packagesWarning = 'أنت بدون حساب — سيتم التجهيز بدون باقات الكروت. بعد تسجيل الدخول تُنشأ الباقات تلقائياً عند نقل الكروت للراوتر.';
    } else {
      try {
        packages = await SupabaseDataService.fetchPackages();
      } catch (_) {
        _packagesWarning = 'تعذّر جلب باقاتك من الحساب (تأكد من الإنترنت) — سيتم التجهيز بدون إنشاء باقات الكروت على الراوتر.';
      }
    }

    final client = _newClient();
    final provisioner = RouterProvisioner(
      client: client,
      mode: _mode == _SetupMode.freshWipe ? ProvisionMode.fresh : ProvisionMode.adopt,
      packages: packages,
      host: _addressController.text.trim(),
      onChanged: () {
        if (mounted) setState(() {});
      },
    );
    if (mounted) setState(() => _provisioner = provisioner);

    var ok = false;
    try {
      await client.connect();
      ok = await provisioner.run();
    } catch (e) {
      _runError = e is RouterOsException ? e.message : 'تعذّر الاتصال: $e';
    } finally {
      await client.close();
    }

    if (ok) {
      await _persistAfterSuccess(provisioner);
    }

    if (!mounted) return;
    setState(() {
      _running = false;
      _finished = true;
      _success = ok;
    });
  }

  Future<void> _persistAfterSuccess(RouterProvisioner provisioner) async {
    // بيانات الدخول محلياً فقط، لتظهر جاهزة في شاشة الإعدادات.
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_kAddress, _addressController.text.trim());
      await prefs.setString(_kUsername, _usernameController.text.trim());
      await prefs.setString(_kPassword, _passwordController.text);
    } catch (_) {}

    // تسجيل وصف الجهاز في الحساب (بدون أي بيانات دخول).
    if (!_signedIn) {
      _deviceSaveError = 'ما في حساب مسجّل دخول';
      return;
    }
    try {
      final typed = _nameController.text.trim();
      await SupabaseDataService.createDevice(
        name: typed.isNotEmpty ? typed : 'راوتر ${_addressController.text.trim()}',
        model: provisioner.boardName.isEmpty ? null : provisioner.boardName,
        setupMode: _mode == _SetupMode.freshWipe ? 'fresh_wipe' : 'adopt_existing',
      );
      _deviceSaved = true;
    } catch (e) {
      _deviceSaveError = '$e';
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: const Color(0xFF0B1120),
      body: SafeArea(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const SizedBox(height: 8),
            const CommonHeader(connectionName: 'تجهيز راوتر', isOnline: true),
            _StepIndicator(step: _step),
            Expanded(
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(20, 12, 20, 24),
                child: _buildStep(),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildStep() {
    switch (_step) {
      case 0:
        return _stepMode();
      case 1:
        return _stepConnect();
      case 2:
        return _stepConfirm();
      default:
        return _stepRun();
    }
  }

  // ------------------------------------------------------------ 1) الوضع

  Widget _stepMode() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.end,
      children: [
        const Text('الراوتر بتاعك في أي حالة؟', style: TextStyle(color: Colors.white, fontSize: 18, fontWeight: FontWeight.bold)),
        const SizedBox(height: 6),
        const Text(
          'اختار الوضع المناسب. في الحالتين بنأخذ نسخة احتياطية جوّه الراوتر قبل أي تغيير.',
          style: TextStyle(color: Colors.grey, fontSize: 13, height: 1.5),
          textAlign: TextAlign.right,
        ),
        const SizedBox(height: 20),
        _modeTile(
          mode: _SetupMode.adoptExisting,
          title: 'شغّال وعنده برمجة — اربطه بدون مسح',
          subtitle: 'بيحتفظ بكل إعداداتك وكروتك القديمة، وبيضيف بس الناقص عشان التطبيق يشتغل معاه.',
          icon: Icons.layers_outlined,
        ),
        const SizedBox(height: 10),
        _modeTile(
          mode: _SetupMode.freshWipe,
          title: 'برمجة جديدة',
          subtitle: 'لجهاز جديد أو جهاز عايز تبدأ فيه من الصفر. بيمسح الهوتسبوت والكروت القديمة ويبنيها من جديد.',
          icon: Icons.auto_fix_high_outlined,
          warning: 'انتبه: إعدادات الهوتسبوت والكروت الموجودة في الجهاز حتتمسح.',
        ),
        const SizedBox(height: 10),
        TextField(
          controller: _nameController,
          textAlign: TextAlign.right,
          style: const TextStyle(color: Colors.white),
          decoration: InputDecoration(
            labelText: 'اسم الجهاز (اختياري)',
            labelStyle: const TextStyle(color: Colors.grey),
            filled: true,
            fillColor: const Color(0xFF1F2937),
            border: OutlineInputBorder(borderRadius: BorderRadius.circular(12), borderSide: BorderSide.none),
          ),
        ),
        const SizedBox(height: 24),
        _nextButton(onPressed: _mode == null ? null : () => setState(() => _step = 1)),
      ],
    );
  }

  Widget _modeTile({
    required _SetupMode mode,
    required String title,
    required String subtitle,
    required IconData icon,
    String? warning,
  }) {
    final selected = _mode == mode;
    return InkWell(
      onTap: () => setState(() {
        _mode = mode;
        _wipeAcknowledged = false;
      }),
      borderRadius: BorderRadius.circular(14),
      child: Container(
        width: double.infinity,
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(
          color: const Color(0xFF1F2937),
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: selected ? const Color(0xFF1E88E5) : Colors.white12, width: selected ? 2 : 1),
        ),
        child: Column(
          children: [
            Row(
              textDirection: TextDirection.rtl,
              children: [
                Icon(icon, color: selected ? const Color(0xFF1E88E5) : Colors.grey),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.end,
                    children: [
                      Text(title, style: const TextStyle(color: Colors.white, fontWeight: FontWeight.bold), textAlign: TextAlign.right),
                      const SizedBox(height: 4),
                      Text(subtitle, style: const TextStyle(color: Colors.grey, fontSize: 12, height: 1.4), textAlign: TextAlign.right),
                    ],
                  ),
                ),
                Radio<_SetupMode>(
                  value: mode,
                  groupValue: _mode,
                  onChanged: (m) => setState(() {
                    _mode = m;
                    _wipeAcknowledged = false;
                  }),
                  activeColor: const Color(0xFF1E88E5),
                ),
              ],
            ),
            if (warning != null && selected)
              Container(
                width: double.infinity,
                margin: const EdgeInsets.only(top: 10),
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(color: const Color(0xFFEF4444).withOpacity(0.15), borderRadius: BorderRadius.circular(10)),
                child: Text(warning, style: const TextStyle(color: Color(0xFFEF4444), fontSize: 12.5), textAlign: TextAlign.right),
              ),
          ],
        ),
      ),
    );
  }

  // ------------------------------------------------------------ 2) الاتصال

  Widget _stepConnect() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.end,
      children: [
        const Text('بيانات اتصال الراوتر', style: TextStyle(color: Colors.white, fontSize: 18, fontWeight: FontWeight.bold)),
        const SizedBox(height: 6),
        const Text(
          'دي بيانات دخول المدير (Admin) على الراوتر نفسه، مش بيانات كرت الهوتسبوت. '
          'بتفضل محفوظة على جهازك بس ولا تُرفع لأي خادم. '
          'لازم تكون متصل بشبكة الراوتر وخدمة api مفعّلة (IP ← Services).',
          style: TextStyle(color: Colors.grey, fontSize: 12.5, height: 1.5),
          textAlign: TextAlign.right,
        ),
        const SizedBox(height: 18),
        _field(_addressController, 'عنوان IP', hint: '192.168.88.1'),
        const SizedBox(height: 14),
        _field(_usernameController, 'اسم المستخدم'),
        const SizedBox(height: 14),
        _field(_passwordController, 'كلمة المرور', obscure: true),
        const SizedBox(height: 18),
        SizedBox(
          width: double.infinity,
          child: OutlinedButton.icon(
            onPressed: _testing ? null : _testConnection,
            style: OutlinedButton.styleFrom(
              foregroundColor: Colors.white,
              side: const BorderSide(color: Colors.white24),
              padding: const EdgeInsets.symmetric(vertical: 14),
            ),
            icon: _testing
                ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                : const Icon(Icons.wifi_tethering),
            label: const Text('اختبار الاتصال'),
          ),
        ),
        if (_connected)
          Padding(
            padding: const EdgeInsets.only(top: 12),
            child: Container(
              width: double.infinity,
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(color: const Color(0xFF22C55E).withOpacity(0.15), borderRadius: BorderRadius.circular(10)),
              child: Text(
                'تم الاتصال بنجاح${_identity?['name'] != null ? ' — ${_identity!['name']}' : ''}',
                style: const TextStyle(color: Color(0xFF22C55E)),
                textAlign: TextAlign.right,
              ),
            ),
          ),
        if (_testError != null)
          Padding(
            padding: const EdgeInsets.only(top: 12),
            child: Container(
              width: double.infinity,
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(color: const Color(0xFFEF4444).withOpacity(0.15), borderRadius: BorderRadius.circular(10)),
              child: Text(_testError!, style: const TextStyle(color: Color(0xFFEF4444)), textAlign: TextAlign.right),
            ),
          ),
        const SizedBox(height: 24),
        _nextButton(
          onPressed: _connected ? () => setState(() => _step = 2) : null,
          label: 'متابعة',
        ),
      ],
    );
  }

  // ------------------------------------------------------------ 3) التأكيد

  Widget _stepConfirm() {
    final isFresh = _mode == _SetupMode.freshWipe;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.end,
      children: [
        Text(
          isFresh ? 'تأكيد البرمجة الجديدة' : 'تأكيد الربط',
          style: const TextStyle(color: Colors.white, fontSize: 18, fontWeight: FontWeight.bold),
        ),
        const SizedBox(height: 12),
        if (isFresh)
          Container(
            width: double.infinity,
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(color: const Color(0xFFEF4444).withOpacity(0.12), borderRadius: BorderRadius.circular(12)),
            child: const Row(
              textDirection: TextDirection.rtl,
              children: [
                Icon(Icons.warning_amber_rounded, color: Color(0xFFEF4444)),
                SizedBox(width: 10),
                Expanded(
                  child: Text(
                    'حيتمسح من الراوتر: سيرفرات الهوتسبوت، مستخدمو الهوتسبوت (الكروت)، '
                    'وملفات الباقات. المشتركون المتصلون حالياً حينفصلوا. '
                    'إعدادات الشبكة والإنترنت (IP / DHCP / WAN / الجدار الناري) ما بتتغيّر.',
                    style: TextStyle(color: Color(0xFFEF4444), fontSize: 13, height: 1.5),
                    textAlign: TextAlign.right,
                  ),
                ),
              ],
            ),
          )
        else
          const Text(
            'ما بيتم حذف أي شيء. بيضيف التطبيق بس الناقص (الهوتسبوت وباقات الكروت) ويتخطى الموجود.',
            style: TextStyle(color: Colors.grey, fontSize: 13, height: 1.5),
            textAlign: TextAlign.right,
          ),
        const SizedBox(height: 14),
        const Text(
          'قبل أي تعديل بياخد التطبيق نسخة احتياطية داخل الراوتر (Files)، وبيستثني جهازك الحالي '
          'من صفحة دخول الهوتسبوت عشان ما ينقطع عنك الإنترنت.',
          style: TextStyle(color: Colors.grey, fontSize: 12.5, height: 1.5),
          textAlign: TextAlign.right,
        ),
        const SizedBox(height: 16),
        if (isFresh)
          CheckboxListTile(
            value: _wipeAcknowledged,
            onChanged: (v) => setState(() => _wipeAcknowledged = v ?? false),
            controlAffinity: ListTileControlAffinity.leading,
            activeColor: const Color(0xFFEF4444),
            title: const Text('فاهم إن الهوتسبوت والكروت القديمة حتتمسح',
                style: TextStyle(color: Colors.white, fontSize: 13)),
          ),
        const SizedBox(height: 20),
        _nextButton(
          onPressed: (!isFresh || _wipeAcknowledged)
              ? () {
                  setState(() => _step = 3);
                  _startProvision();
                }
              : null,
          label: 'ابدأ التجهيز',
        ),
      ],
    );
  }

  // ------------------------------------------------------------ 4) التنفيذ

  Widget _stepRun() {
    final steps = _provisioner?.steps ?? const <ProvisionStep>[];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.end,
      children: [
        Text(
          _finished ? (_success ? 'اكتمل التجهيز' : 'توقف التجهيز') : 'جاري التجهيز...',
          style: const TextStyle(color: Colors.white, fontSize: 18, fontWeight: FontWeight.bold),
        ),
        const SizedBox(height: 6),
        const Text(
          'لا تغلق التطبيق ولا تفصل الراوتر حتى تنتهي الخطوات.',
          style: TextStyle(color: Colors.grey, fontSize: 12.5),
          textAlign: TextAlign.right,
        ),
        const SizedBox(height: 16),
        if (_packagesWarning != null)
          Padding(
            padding: const EdgeInsets.only(bottom: 12),
            child: Text(_packagesWarning!, style: const TextStyle(color: Colors.amber, fontSize: 12.5), textAlign: TextAlign.right),
          ),
        for (final s in steps) _stepRow(s),
        if (_runError != null)
          Container(
            width: double.infinity,
            margin: const EdgeInsets.only(top: 12),
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(color: const Color(0xFFEF4444).withOpacity(0.15), borderRadius: BorderRadius.circular(10)),
            child: Text(_runError!, style: const TextStyle(color: Color(0xFFEF4444)), textAlign: TextAlign.right),
          ),
        if (_finished && _success) ...[
          const SizedBox(height: 16),
          Container(
            width: double.infinity,
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(color: const Color(0xFF22C55E).withOpacity(0.15), borderRadius: BorderRadius.circular(10)),
            child: Text(
              'الراوتر جاهز ومربوط بالتطبيق.'
              '${_deviceSaved ? ' تم تسجيل الجهاز في حسابك.' : ''}'
              '${_deviceSaveError != null ? ' (تعذّر تسجيل الجهاز في الحساب: $_deviceSaveError)' : ''}',
              style: const TextStyle(color: Color(0xFF22C55E), height: 1.5),
              textAlign: TextAlign.right,
            ),
          ),
        ],
        const SizedBox(height: 24),
        if (_finished && _success)
          _nextButton(onPressed: () => Navigator.of(context).pop(true), label: 'إنهاء')
        else if (_finished)
          _nextButton(onPressed: _running ? null : _startProvision, label: 'إعادة المحاولة'),
      ],
    );
  }

  Widget _stepRow(ProvisionStep s) {
    Widget leading = const SizedBox(width: 20, height: 20);
    Color titleColor = Colors.white;
    switch (s.state) {
      case ProvisionState.pending:
        leading = const Icon(Icons.radio_button_unchecked, color: Colors.grey, size: 22);
        titleColor = Colors.grey;
        break;
      case ProvisionState.running:
        leading = const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2));
        break;
      case ProvisionState.done:
        leading = const Icon(Icons.check_circle, color: Color(0xFF22C55E), size: 22);
        break;
      case ProvisionState.skipped:
        leading = const Icon(Icons.remove_circle_outline, color: Colors.grey, size: 22);
        break;
      case ProvisionState.failed:
        leading = const Icon(Icons.error, color: Color(0xFFEF4444), size: 22);
        break;
    }
    return Container(
      width: double.infinity,
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: const Color(0xFF1F2937),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: s.state == ProvisionState.failed ? const Color(0xFFEF4444) : Colors.white12),
      ),
      child: Row(
        textDirection: TextDirection.rtl,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          leading,
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                Text(s.title, style: TextStyle(color: titleColor, fontWeight: FontWeight.w600, fontSize: 14), textAlign: TextAlign.right),
                if (s.detail != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 4),
                    child: Text(
                      s.detail!,
                      style: TextStyle(
                        color: s.state == ProvisionState.failed ? const Color(0xFFEF4444) : Colors.grey,
                        fontSize: 12,
                        height: 1.4,
                      ),
                      textAlign: TextAlign.right,
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  // ------------------------------------------------------------ عناصر مشتركة

  Widget _field(TextEditingController c, String label, {String? hint, bool obscure = false}) {
    return TextField(
      controller: c,
      obscureText: obscure,
      textAlign: TextAlign.right,
      style: const TextStyle(color: Colors.white),
      decoration: InputDecoration(
        labelText: label,
        hintText: hint,
        labelStyle: const TextStyle(color: Colors.grey),
        hintStyle: const TextStyle(color: Colors.grey),
        filled: true,
        fillColor: const Color(0xFF1F2937),
        border: OutlineInputBorder(borderRadius: BorderRadius.circular(12), borderSide: BorderSide.none),
      ),
    );
  }

  Widget _nextButton({required VoidCallback? onPressed, String label = 'التالي'}) {
    return SizedBox(
      width: double.infinity,
      child: ElevatedButton(
        onPressed: onPressed,
        style: ElevatedButton.styleFrom(
          backgroundColor: const Color(0xFF1E88E5),
          padding: const EdgeInsets.symmetric(vertical: 16),
        ),
        child: Text(label),
      ),
    );
  }
}

class _StepIndicator extends StatelessWidget {
  final int step;
  const _StepIndicator({required this.step});

  @override
  Widget build(BuildContext context) {
    const labels = ['الوضع', 'الاتصال', 'التأكيد', 'التنفيذ'];
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
      child: Row(
        textDirection: TextDirection.rtl,
        children: List.generate(labels.length, (i) {
          final active = i <= step;
          return Expanded(
            child: Column(
              children: [
                Container(
                  height: 4,
                  margin: const EdgeInsets.symmetric(horizontal: 3),
                  decoration: BoxDecoration(
                    color: active ? const Color(0xFF1E88E5) : Colors.white12,
                    borderRadius: BorderRadius.circular(4),
                  ),
                ),
                const SizedBox(height: 6),
                Text(labels[i], style: TextStyle(color: active ? Colors.white : Colors.grey, fontSize: 10)),
              ],
            ),
          );
        }),
      ),
    );
  }
}
