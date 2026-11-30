import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xuexitong_homework/models/homework.dart';
import 'package:xuexitong_homework/services/chaoxing_client.dart';
import 'package:xuexitong_homework/services/homework_cache.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('新版考试表格解析名称、时间、状态、成绩与课程参数', () {
    final client = ChaoxingClient();
    addTearDown(client.dispose);
    const html = '''
<table class="dataTable">
  <tr class="dataTr">
    <td>1</td>
    <td>期末考试</td>
    <td>2099-12-01 09:00 至 2099-12-01 11:00</td>
    <td>120分钟</td>
    <td>未结束</td>
    <td>未交</td>
    <td>---</td>
    <td>线上考试</td>
    <td><a onclick="go('/exam/test?refer=https%3A%2F%2Fmooc1.chaoxing.com%2Fexamnotes%3FcourseId%3D101%26classId%3D202%26examId%3D303')">进入考试</a></td>
  </tr>
</table>
''';

    final exams = client.parseExamTable(
      html,
      now: DateTime(2026, 11, 29, 12),
    );

    expect(exams, hasLength(1));
    final exam = exams.single;
    expect(exam.kind, HomeworkKind.exam);
    expect(exam.title, '期末考试');
    expect(exam.status, '未交');
    expect(exam.startTime, DateTime(2099, 12, 1, 9));
    expect(exam.deadline, DateTime(2099, 12, 1, 11));
    expect(exam.durationText, '120分钟');
    expect(exam.examMethod, '线上考试');
    expect(exam.score, isEmpty);
    expect(exam.courseId, '101');
    expect(exam.classId, '202');
    expect(exam.examId, '303');
    expect(exam.reminderTime, DateTime(2099, 12, 1, 9));
    expect(exam.url, contains('courseId=101'));
    expect(exam.url, contains('classId=202'));
    expect(exam.url, contains('examId=303'));
    expect(exam.matches(HomeworkFilter.pending), isTrue);
  });

  test('手机版考试列表可回退解析，并按已结束状态归档', () {
    final client = ChaoxingClient();
    addTearDown(client.dispose);
    const html = '''
<ul class="ks_list">
  <li data="https://mooc1-api.chaoxing.com/examnotes?courseId=101&classId=202&taskrefId=404">
    <div class="ks_pic"><img src="https://example.com/ks_02.png" /></div>
    <dl><dt>期中考试</dt><dd>2026-11-01 08:00 至 2026-11-01 10:00</dd></dl>
    <span class="ks_state">未交</span>
  </li>
</ul>
''';

    final exams = client.parseMobileExamList(
      html,
      now: DateTime(2026, 11, 29, 12),
    );

    expect(exams, hasLength(1));
    final exam = exams.single;
    expect(exam.title, '期中考试');
    expect(exam.examId, '404');
    expect(exam.deadline, DateTime(2026, 11, 1, 10));
    expect(exam.examStatus, '已结束');
    expect(exam.matches(HomeworkFilter.expired), isTrue);
    expect(exam.matches(HomeworkFilter.pending), isFalse);
  });

  test('考试缓存保留类型、元数据和读取失败标记', () async {
    SharedPreferences.setMockInitialValues({});
    final cache = HomeworkCache();
    final start = DateTime(2026, 12, 3, 8);
    final end = DateTime(2026, 12, 3, 10);
    final exam = Homework(
      course: '大学英语',
      title: '期末考试',
      status: '未交',
      url: 'https://example.com/exam/1',
      deadline: end,
      deadlineText: '2026-12-03 08:00 至 2026-12-03 10:00',
      kind: HomeworkKind.exam,
      startTime: start,
      durationText: '120分钟',
      score: '',
      examMethod: '线上考试',
      examStatus: '未结束',
      examId: '303',
      courseId: '101',
      classId: '202',
    );

    await cache.save(
      HomeworkFetchResult(
        items: [exam],
        failedCourses: const [],
        totalCourses: 1,
        examFetchFailed: true,
      ),
    );

    final entry = await cache.read();
    expect(entry, isNotNull);
    expect(entry!.examFetchFailed, isTrue);
    final cached = entry.items.single;
    expect(cached.kind, HomeworkKind.exam);
    expect(cached.startTime, start);
    expect(cached.durationText, '120分钟');
    expect(cached.examMethod, '线上考试');
    expect(cached.examStatus, '未结束');
    expect(cached.examId, '303');
    expect(cached.courseId, '101');
    expect(cached.classId, '202');
    expect(cached.toDetail().durationText, '120分钟');

    await cache.clear();
    expect(await cache.read(), isNull);
  });

  test('考试时间兼容斜杠、中文日期和省略结束日期', () {
    final client = ChaoxingClient();
    addTearDown(client.dispose);
    String table(String time, {String duration = '120分钟'}) => '''
<table class="dataTable">
  <tr class="dataTr">
    <td>1</td>
    <td>期末考试</td>
    <td>$time</td>
    <td>$duration</td>
    <td>未结束</td>
    <td>未交</td>
    <td>---</td>
    <td>线上考试</td>
    <td><a onclick="go('/exam')">进入考试</a></td>
  </tr>
</table>
''';
    final at = DateTime(2026, 11, 29, 12);

    final slash = client
        .parseExamTable(table('2026/12/01 09:00~11:00'), now: at)
        .single;
    expect(slash.startTime, DateTime(2026, 12, 1, 9));
    expect(slash.deadline, DateTime(2026, 12, 1, 11));

    final chinese = client
        .parseExamTable(
          table('2026年12月2日 14:00 至 2026年12月2日 16:30'),
          now: at,
        )
        .single;
    expect(chinese.startTime, DateTime(2026, 12, 2, 14));
    expect(chinese.deadline, DateTime(2026, 12, 2, 16, 30));

    final shortEnd = client
        .parseExamTable(table('2026-12-03 09:00-10:30'), now: at)
        .single;
    expect(shortEnd.startTime, DateTime(2026, 12, 3, 9));
    expect(shortEnd.deadline, DateTime(2026, 12, 3, 10, 30));

    // 只给开考时间时，用考试时长补出结束时间。
    final byDuration = client
        .parseExamTable(
          table('2026-12-04 09:00', duration: '90分钟'),
          now: at,
        )
        .single;
    expect(byDuration.startTime, DateTime(2026, 12, 4, 9));
    expect(byDuration.deadline, DateTime(2026, 12, 4, 10, 30));
  });

  test('两个考试来源按 ID 或同名同课程同时间判重', () {
    final client = ChaoxingClient();
    addTearDown(client.dispose);
    Homework exam(String id, DateTime start, DateTime end) => Homework(
      course: '',
      title: '期末考试',
      status: '未交',
      kind: HomeworkKind.exam,
      startTime: start,
      deadline: end,
      examId: id,
      courseId: '101',
      classId: '202',
    );

    final merged = client.mergeExamSources(
      primary: [
        exam('303', DateTime(2026, 12, 1, 9), DateTime(2026, 12, 1, 11)),
      ],
      fallback: [
        // 同一场考试，两个来源的 ID 不同，但课程、班级和时间一致。
        exam('404', DateTime(2026, 12, 1, 9), DateTime(2026, 12, 1, 11)),
        // ID 相同必然重复，即使时间解析有差异。
        exam('303', DateTime(2026, 12, 9, 9), DateTime(2026, 12, 9, 11)),
        // 同课程同名但时间不同，是另一场考试。
        exam('405', DateTime(2026, 12, 2, 9), DateTime(2026, 12, 2, 11)),
      ],
      courses: const [],
    );

    expect(merged, hasLength(2));
    expect(merged.map((item) => item.examId).toList(), ['303', '405']);
  });

  test('手机版作业列表解析标题、状态、课程与详情链接', () {
    final client = ChaoxingClient();
    addTearDown(client.dispose);
    const html = '''
<div id="chaoxing-assignment-wrapper">
  <ul class="nav">
    <li data="https://mooc1.chaoxing.com/mooc2/work/task?courseId=101&amp;classId=202&amp;taskrefId=9001">
      <span class="noise">option 之外的干扰 span</span>
      <div role="option">
        <p><span class="count">p 内嵌套 span</span>实验四 数据链路层</p>
        <span class="status">未交</span>
        <span>计算机网络</span>
        <span class="fr">剩余 3 天</span>
      </div>
    </li>
    <li data="/mooc2/work/task?courseId=102&amp;classId=203&amp;taskrefId=9002">
      <div role="option">
        <p>第一章作业</p>
        <span>已完成</span>
        <span>高等数学</span>
        <span class="fr">剩余 12 小时</span>
      </div>
    </li>
    <li data="/mooc2/work/task?courseId=103&amp;classId=204&amp;taskrefId=9003">
      <div role="option">
        <p>互评作业</p>
        <span>已互评</span>
        <span>大学物理</span>
        <span class="fr">已截止</span>
      </div>
    </li>
    <li data="">
      <div role="option"><p>没有链接的噪声条目</p></div>
    </li>
  </ul>
</div>
''';

    final items = client.parseMobileWorkList(html);

    expect(items, hasLength(3));
    expect(items.first.title, contains('实验四 数据链路层'));
    expect(items.first.course, '计算机网络');
    // class 含 status -> 未交
    expect(items.first.status, '未交');
    expect(items.first.isSubmitted, isFalse);
    expect(items.first.url, contains('courseId=101&classId=202&taskrefId=9001'));
    expect(items.first.courseId, '101');
    expect(items.first.classId, '202');
    // 相对地址补全为完整链接；「已完成」按文字判定为已提交。
    expect(items[1].url, startsWith('https://mooc1.chaoxing.com/mooc2/work/task'));
    expect(items[1].status, '已完成');
    expect(items[1].course, '高等数学');
    expect(items[1].isSubmitted, isTrue);
    // 「已互评」也算已提交。
    expect(items[2].status, '已互评');
    expect(items[2].isSubmitted, isTrue);
    expect(items[2].isExpired, isTrue);
  });
}
