import 'package:flutter_test/flutter_test.dart';
import 'package:xuexitong_homework/services/chaoxing_client.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('作业列表解析标题、状态与相对时间', () {
    final client = ChaoxingClient();
    addTearDown(client.dispose);

    const html = '''
<ul class="work-list">
  <li onclick="goTask(this);" data="https://mooc1.chaoxing.com/mooc-ans/mooc2/work/task?courseId=1&amp;classId=2&amp;workId=3">
    <p class="overHidden2 fl">第四章题目</p>
    <p class="time fr notOver">剩余 3 天 2 小时</p>
    <p class="status fl">未交</p>
  </li>
  <li onclick="goTask(this);" data="https://mooc1.chaoxing.com/mooc-ans/mooc2/work/task?courseId=1&amp;classId=2&amp;workId=4">
    <p class="overHidden2 fl">关系代数题目2</p>
    <p class="time fr">已结束</p>
    <p class="status fl">待批阅</p>
  </li>
  <li onclick="goTask(this);" data="https://mooc1.chaoxing.com/mooc-ans/mooc2/work/task?courseId=1&amp;classId=2&amp;workId=5">
    <p class="overHidden2 fl">章节练习</p>
    <p class="time fr notOver">剩余90小时37分钟</p>
    <p class="status fl">未交</p>
  </li>
</ul>
''';

    final now = DateTime(2099, 12, 1, 12);
    final items = client.parseHomeworkList(html, '数据库原理及应用', now: now);

    expect(items, hasLength(3));
    expect(items[0].title, '第四章题目');
    expect(items[0].status, '未交');
    expect(items[0].deadline, now.add(const Duration(days: 3, hours: 2)));
    expect(items[0].isExpired, isFalse);

    // 已交且列表时间显示“已结束”的条目要归入已截止，而不是留在已交里。
    expect(items[1].status, '待批阅');
    expect(items[1].isSubmitted, isTrue);
    expect(items[1].isExpired, isTrue);
    expect(items[1].deadlineText, '已结束');
    expect(items[1].deadline, isNotNull);

    expect(
      items[2].deadline,
      now.add(const Duration(hours: 90, minutes: 37)),
    );
  });
}
