import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

/// 本机持久化：学习通凭据与会话 Cookie。
class SessionStore {
  static const _phoneKey = 'chaoxing_phone';
  static const _passwordKey = 'chaoxing_password';
  static const _cookiesKey = 'chaoxing_cookies';

  Future<SharedPreferences> get _prefs => SharedPreferences.getInstance();

  Future<String?> readPhone() async => (await _prefs).getString(_phoneKey);
  Future<String?> readPassword() async =>
      (await _prefs).getString(_passwordKey);

  Future<void> saveCredentials(String phone, String password) async {
    final prefs = await _prefs;
    await prefs.setString(_phoneKey, phone);
    await prefs.setString(_passwordKey, password);
  }

  /// 读取按域名分桶的 Cookie（域名 -> 名字 -> 值）。
  ///
  /// 旧版本保存的是扁平的 名字 -> 值，这里统一放进无域名的共享桶，
  /// 下次登录后会被新格式覆盖。
  Future<Map<String, Map<String, String>>> readCookies() async {
    final raw = (await _prefs).getString(_cookiesKey);
    if (raw == null || raw.isEmpty) return {};
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map) {
        final result = <String, Map<String, String>>{};
        decoded.forEach((key, value) {
          final name = key.toString();
          if (value is Map) {
            result[name] = value.map(
              (k, v) => MapEntry(k.toString(), v.toString()),
            );
          } else {
            (result[''] ??= {})[name] = value.toString();
          }
        });
        return result;
      }
    } catch (_) {}
    return {};
  }

  Future<void> saveCookies(Map<String, Map<String, String>> cookies) async {
    final prefs = await _prefs;
    final data = <String, Map<String, String>>{
      for (final entry in cookies.entries)
        if (entry.key.isNotEmpty && entry.value.isNotEmpty)
          entry.key: entry.value,
    };
    await prefs.setString(_cookiesKey, jsonEncode(data));
  }

  Future<bool> hasCredentials() async {
    final prefs = await _prefs;
    return (prefs.getString(_phoneKey) ?? '').isNotEmpty &&
        (prefs.getString(_passwordKey) ?? '').isNotEmpty;
  }

  Future<void> clear() async {
    final prefs = await _prefs;
    await prefs.remove(_phoneKey);
    await prefs.remove(_passwordKey);
    await prefs.remove(_cookiesKey);
  }
}
