import 'package:flutter/services.dart';

import '../models/homework.dart';
import '../utils/reminder_text.dart';

class CalendarAddResult {
  final int added;
  final int skipped;
  final int failed;

  const CalendarAddResult({this.added = 0, this.skipped = 0, this.failed = 0});
}

/// 调用 Android 原生日历：申请读写日历权限，并按指定提前量设置提醒。
class CalendarService {
  static const MethodChannel _channel = MethodChannel(
    'com.frandre.homework_list/calendar',
  );

  /// 申请（或检查）日历读写权限，返回是否已获得。
  static Future<bool> ensurePermission() async {
    try {
      return await _channel.invokeMethod<bool>('ensurePermission') ?? false;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  /// 为作业或考试创建日程：作业落在截止时间，考试优先落在开考时间；
  /// [reminderMinutes] 为提前提醒分钟数。
  static Future<CalendarAddResult> addHomeworkEvents(
    List<Homework> items, {
    int reminderMinutes = 120,
  }) async {
    final minutes = reminderMinutes > 0 ? reminderMinutes : 120;
    final events = <Map<String, Object>>[];
    for (final hw in items) {
      // 作业用截止时间；考试优先用开考时间，只有结束时间时退回结束时间。
      final start = hw.reminderTime;
      if (start == null) continue;
      // 已经开考的考试不再创建过去的提醒；作业仍由调用方按截止时间过滤。
      if (hw.isExam && !start.isAfter(DateTime.now())) continue;
      final DateTime end;
      if (hw.isExam) {
        final deadline = hw.deadline;
        end = deadline != null && deadline.isAfter(start)
            ? deadline
            : start.add(const Duration(minutes: 15));
      } else {
        end = start.add(const Duration(minutes: 15));
      }
      final String description;
      final courseName = hw.course.trim().isEmpty ? '未关联课程' : hw.course;
      if (hw.isExam) {
        final deadline = hw.deadline;
        final range = deadline == null || !deadline.isAfter(start)
            ? _format(start)
            : '${_format(start)} 至 ${_format(deadline)}';
        description =
            '课程：$courseName\n'
            '考试时间：$range\n'
            '提醒：开考前 ${formatReminderLead(minutes)}';
      } else {
        description =
            '课程：$courseName\n'
            '截止时间：${_format(start)}\n'
            '提醒：截止前 ${formatReminderLead(minutes)}';
      }
      events.add({
        'title': hw.isExam ? '【考试】${hw.title}' : '【作业截止】${hw.title}',
        'description': description,
        'startMillis': start.millisecondsSinceEpoch,
        'endMillis': end.millisecondsSinceEpoch,
        'remindMinutes': minutes,
      });
    }
    if (events.isEmpty) return const CalendarAddResult();

    try {
      final result = await _channel.invokeMapMethod<String, dynamic>(
        'addEvents',
        {'events': events},
      );
      return CalendarAddResult(
        added: _asInt(result?['added']),
        skipped: _asInt(result?['skipped']),
        failed: _asInt(result?['failed']),
      );
    } on PlatformException catch (e) {
      throw Exception(e.message ?? '写入日历失败');
    } on MissingPluginException {
      throw Exception('当前平台不支持日历写入');
    }
  }

  static int _asInt(Object? value) =>
      value is num ? value.toInt() : int.tryParse('$value') ?? 0;

  static String _format(DateTime time) {
    String two(int n) => n.toString().padLeft(2, '0');
    return '${time.year}-${two(time.month)}-${two(time.day)} '
        '${two(time.hour)}:${two(time.minute)}';
  }
}
