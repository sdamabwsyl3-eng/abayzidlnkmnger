import 'package:shared_preferences/shared_preferences.dart';

import '../models/card_model.dart';
import '../models/package_model.dart';
import 'router_os_service.dart';
import 'router_provisioner.dart';
import 'supabase_data_service.dart';

class CardSyncResult {
  final int added;
  final int alreadyThere;
  final int skipped;
  final int failed;
  final String? firstError;

  const CardSyncResult({
    required this.added,
    required this.alreadyThere,
    required this.skipped,
    required this.failed,
    this.firstError,
  });

  /// ملخص عربي قصير لعرضه للمستخدم.
  String get summary {
    final parts = <String>['اتنقل $added كرت للراوتر'];
    if (alreadyThere > 0) parts.add('$alreadyThere موجود أصلاً');
    if (failed > 0) parts.add('$failed فشل${firstError != null ? ' ($firstError)' : ''}');
    return parts.join(' — ');
  }
}

/// ينقل كروت التطبيق إلى الراوتر كمستخدمي هوتسبوت، بحيث يشتغل الكرت فعلياً
/// على الشبكة. الراوتر هو مصدر الحقيقة لحالة النقل: نقرأ أسماء المستخدمين
/// الموجودين فيه وننقل الناقص فقط، فيمكن تكرار العملية بأمان.
///
/// بيانات الراوتر تُقرأ من التخزين المحلي (نفس مفاتيح شاشة الإعدادات والمعالج).
class RouterCardSync {
  static const _kAddress = 'mikrotik_address';
  static const _kUsername = 'mikrotik_username';
  static const _kPassword = 'mikrotik_password';

  static Future<bool> hasSavedConnection() async {
    final prefs = await SharedPreferences.getInstance();
    final address = prefs.getString(_kAddress) ?? '';
    final user = prefs.getString(_kUsername) ?? '';
    return address.isNotEmpty && user.isNotEmpty;
  }

  /// يفتح اتصالاً بالراوتر المحفوظ. يرمي RouterOsException لو ما في راوتر
  /// محفوظ أو فشل الاتصال.
  static Future<RouterOsService> connectSaved() async {
    final prefs = await SharedPreferences.getInstance();
    final address = prefs.getString(_kAddress) ?? '';
    final user = prefs.getString(_kUsername) ?? '';
    if (address.isEmpty || user.isEmpty) {
      throw RouterOsException('ما في راوتر مربوط — اعمل "تجهيز راوتر" أو احفظ بيانات الاتصال من الإعدادات');
    }
    final client = RouterOsService(
      host: address,
      username: user,
      password: prefs.getString(_kPassword) ?? '',
    );
    try {
      await client.connect();
    } catch (e) {
      await client.close();
      rethrow;
    }
    return client;
  }

  /// ينقل الكروت المعطاة (غير المستخدمة) للراوتر.
  static Future<CardSyncResult> sync(List<CardModel> cards, List<PackageModel> packages) async {
    final client = await connectSaved();
    try {
      final packageById = {for (final p in packages) p.id: p};

      final existingRows = await client.command(['/ip/hotspot/user/print', '=.proplist=name']);
      final existing = <String>{
        for (final r in existingRows)
          if ((r['name'] ?? '').isNotEmpty) r['name']!,
      };

      final profileRows = await client.command(['/ip/hotspot/user/profile/print', '=.proplist=name']);
      final profiles = <String>{
        for (final r in profileRows)
          if ((r['name'] ?? '').isNotEmpty) r['name']!,
      };

      var added = 0;
      var already = 0;
      var skipped = 0;
      var failed = 0;
      String? firstError;

      for (final c in cards) {
        if (c.status == 'used') {
          skipped++;
          continue;
        }
        if (existing.contains(c.code)) {
          already++;
          continue;
        }

        final pkg = packageById[c.packageId];
        final profile = pkg == null ? null : ProvisionNames.userProfileFor(pkg);

        try {
          if (pkg != null && profile != null && !profiles.contains(profile)) {
            await client.command([
              '/ip/hotspot/user/profile/add',
              '=name=$profile',
              '=shared-users=1',
              '=comment=${pkg.name}',
            ]);
            profiles.add(profile);
          }
          // الكود هو اسم المستخدم، وكلمة المرور فاضية: العميل يكتب الكود فقط.
          await client.command([
            '/ip/hotspot/user/add',
            '=name=${c.code}',
            if (profile != null) '=profile=$profile',
            if (pkg != null) '=limit-uptime=${pkg.durationDays}d',
            if (pkg != null) '=comment=${pkg.name}',
          ]);
          existing.add(c.code);
          added++;
        } catch (e) {
          failed++;
          firstError ??= e is RouterOsException ? e.message : '$e';
          // لو الاتصال نفسه مات ما فائدة المحاولة على باقي الكروت.
          if (failed >= 5 && added == 0) break;
        }
      }

      return CardSyncResult(
        added: added,
        alreadyThere: already,
        skipped: skipped,
        failed: failed,
        firstError: firstError,
      );
    } finally {
      await client.close();
    }
  }

  /// يجلب كل كروت وباقات الحساب وينقل الناقص للراوتر.
  static Future<CardSyncResult> syncAll() async {
    final cards = await SupabaseDataService.fetchMyCards();
    final packages = await SupabaseDataService.fetchPackages();
    return sync(cards, packages);
  }
}
