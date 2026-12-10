import 'router_card_sync.dart';

/// حالة حيّة للراوتر المربوط (تُعرض في الشاشة الرئيسية).
class RouterStatus {
  final String name;
  final String board;
  final String version;
  final String uptime;
  final int cpuLoad;
  final int? activeUsers;
  final int? totalUsers;

  const RouterStatus({
    required this.name,
    required this.board,
    required this.version,
    required this.uptime,
    required this.cpuLoad,
    this.activeUsers,
    this.totalUsers,
  });

  /// يحوّل uptime بصيغة RouterOS (مثل 1w2d3h4m5s) لنص عربي قصير.
  String get uptimeLabel {
    final m = RegExp(r'(?:(\d+)w)?(?:(\d+)d)?(?:(\d+)h)?(?:(\d+)m)?(?:(\d+)s)?').firstMatch(uptime);
    if (m == null) return uptime;
    final weeks = int.tryParse(m.group(1) ?? '') ?? 0;
    final days = (int.tryParse(m.group(2) ?? '') ?? 0) + weeks * 7;
    final hours = int.tryParse(m.group(3) ?? '') ?? 0;
    final minutes = int.tryParse(m.group(4) ?? '') ?? 0;
    if (days > 0) return '$days يوم و$hours ساعة';
    if (hours > 0) return '$hours ساعة و$minutes دقيقة';
    return '$minutes دقيقة';
  }
}

class RouterStatusService {
  /// يرجع null لو ما في راوتر محفوظ. يرمي RouterOsException عند فشل الاتصال.
  static Future<RouterStatus?> fetch() async {
    if (!await RouterCardSync.hasSavedConnection()) return null;
    final client = await RouterCardSync.connectSaved();
    try {
      final res = await client.command(['/system/resource/print']);
      final identity = await client.identity();
      final r = res.isNotEmpty ? res.first : <String, String>{};

      int? active;
      try {
        final rows = await client.command(['/ip/hotspot/active/print', '=.proplist=user']);
        active = rows.where((e) => e.containsKey('user')).length;
      } catch (_) {}

      int? total;
      try {
        final rows = await client.command(['/ip/hotspot/user/print', '=.proplist=name']);
        total = rows.where((e) => e.containsKey('name')).length;
      } catch (_) {}

      return RouterStatus(
        name: identity['name'] ?? '',
        board: r['board-name'] ?? '',
        version: r['version'] ?? '',
        uptime: r['uptime'] ?? '',
        cpuLoad: int.tryParse(r['cpu-load'] ?? '') ?? 0,
        activeUsers: active,
        totalUsers: total,
      );
    } finally {
      await client.close();
    }
  }
}
