/// 学习通作业 / 考试数据模型与分类规则。
///
/// 分类口径（作业与考试共用）：
///   - 未交：尚未提交，且未过截止时间
///   - 已交：已提交，且未过截止时间（已截止的项目不再出现在这里）
///   - 已截止：过了截止时间（不论是否提交）
///   - 全部：以上全部
class Course {
  final String name;
  final String teacher;
  final String courseid;
  final String clazzid;
  final String cpi;

  const Course({
    required this.name,
    required this.courseid,
    required this.clazzid,
    required this.cpi,
    this.teacher = '',
  });
}

enum HomeworkKind { homework, exam }

class Homework {
  final String course;
  final String title;
  final String status;
  final String url;
  final DateTime? deadline;
  final String deadlineText;
  final HomeworkKind kind;
  final DateTime? startTime;
  final String durationText;
  final String score;
  final String examMethod;
  final String examStatus;
  final String examId;
  final String courseId;
  final String classId;

  const Homework({
    required this.course,
    required this.title,
    this.status = '',
    this.url = '',
    this.deadline,
    this.deadlineText = '',
    this.kind = HomeworkKind.homework,
    this.startTime,
    this.durationText = '',
    this.score = '',
    this.examMethod = '',
    this.examStatus = '',
    this.examId = '',
    this.courseId = '',
    this.classId = '',
  });

  bool get isExam => kind == HomeworkKind.exam;

  String get kindLabel => isExam ? '考试' : '作业';

  /// 卡片与详情里的课程行；作业保持原样，考试额外标注类型，
  /// 课程名缺失时只显示“考试”，避免出现“学习通考试 · 考试”。
  String get courseLabel {
    final name = course.trim();
    if (!isExam) return name.isEmpty ? '作业' : name;
    return name.isEmpty ? '考试' : '$name · 考试';
  }

  static const List<String> _doneMarks = [
    '已完成',
    '已提交',
    '待批阅',
    '已批阅',
    '已批改',
    '已交',
    '已交卷',
    '已作答',
    '已互评',
    '待互评',
  ];

  /// 是否已提交/已交（学习通的“待批阅/已批阅”都代表交过了）。
  bool get isSubmitted {
    final s = status.trim();
    return _doneMarks.any(s.contains);
  }

  /// 是否已过截止时间。考试页面的“已结束”也按已截止归档；
  /// 列表里的剩余时间文案写“已截止”同样算。
  bool get isExpired {
    final states = '$status $examStatus $deadlineText';
    if (states.contains('已截止') ||
        states.contains('已过期') ||
        states.contains('已结束')) {
      return true;
    }
    final d = deadline;
    return d != null && d.isBefore(DateTime.now());
  }

  bool get isPending => !isSubmitted && !isExpired;

  /// 日历提醒对应的时间：作业用截止时间，考试优先用开考时间。
  DateTime? get reminderTime => isExam ? startTime ?? deadline : deadline;

  /// 列表排序时间：考试优先用结束时间，缺少结束时间时退回开考时间。
  DateTime? get sortTime => isExam ? deadline ?? startTime : deadline;

  /// 列表内唯一标识（刷新前后同一份作业或考试保持一致）。
  String get id {
    if (isExam) {
      if (examId.isNotEmpty) return 'exam|$courseId|$classId|$examId';
      // 没有考试 ID 时不要用链接兜底：同一列表页的链接可能被多行复用。
      return 'exam|$courseId|$classId|$title|'
          '${startTime?.millisecondsSinceEpoch ?? ''}|'
          '${deadline?.millisecondsSinceEpoch ?? ''}';
    }
    return url.isNotEmpty
        ? url
        : '$course|$title|$status|${deadline?.millisecondsSinceEpoch ?? ''}';
  }

  String get displayStatus {
    final s = status.trim();
    if (s.isEmpty) {
      if (isExpired) return isExam ? '已结束' : '已截止';
      return '未提交';
    }
    return s;
  }

  bool matches(HomeworkFilter filter) {
    switch (filter) {
      case HomeworkFilter.all:
        return true;
      case HomeworkFilter.pending:
        return isPending;
      case HomeworkFilter.submitted:
        return isSubmitted && !isExpired;
      case HomeworkFilter.expired:
        return isExpired;
    }
  }

  Homework copyWithDeadline(DateTime? value, [String text = '']) {
    return Homework(
      course: course,
      title: title,
      status: status,
      url: url,
      deadline: value ?? deadline,
      deadlineText: text.isEmpty ? deadlineText : text,
      kind: kind,
      startTime: startTime,
      durationText: durationText,
      score: score,
      examMethod: examMethod,
      examStatus: examStatus,
      examId: examId,
      courseId: courseId,
      classId: classId,
    );
  }

  Homework copyWithCourse(String value) {
    if (value.isEmpty || value == course) return this;
    return Homework(
      course: value,
      title: title,
      status: status,
      url: url,
      deadline: deadline,
      deadlineText: deadlineText,
      kind: kind,
      startTime: startTime,
      durationText: durationText,
      score: score,
      examMethod: examMethod,
      examStatus: examStatus,
      examId: examId,
      courseId: courseId,
      classId: classId,
    );
  }

  HomeworkDetail toDetail() {
    return HomeworkDetail(
      title: title,
      status: status,
      startTime: startTime,
      deadline: deadline,
      score: score,
      kind: kind,
      durationText: durationText,
      examMethod: examMethod,
    );
  }
}

/// 单份作业详情（对应 CLI 的 get_homework_detail）。
///
/// 对应页面上“题量 / 满分 / 作答时间 / 得分”，解析不到的字段保持 null。
class HomeworkDetail {
  final String title;
  final String status;
  final int? questionCount;
  final int? fullScore;
  final DateTime? startTime;
  final DateTime? deadline;
  final String score;
  final HomeworkKind kind;
  final String durationText;
  final String examMethod;

  /// 详情页提示“作业提交成功、提交后不允许查看或修改答案”，没有作答时间。
  /// 这类作业已交且无法再操作，按已截止归档。
  final bool closed;

  const HomeworkDetail({
    required this.title,
    this.status = '',
    this.questionCount,
    this.fullScore,
    this.startTime,
    this.deadline,
    this.score = '',
    this.kind = HomeworkKind.homework,
    this.durationText = '',
    this.examMethod = '',
    this.closed = false,
  });
}

enum HomeworkFilter {
  all('全部'),
  pending('未交'),
  submitted('已交'),
  expired('已截止');

  final String label;
  const HomeworkFilter(this.label);
}

/// 列表显示范围：作业与考试混排、只看作业、只看考试。
enum HomeworkViewMode {
  all('混合'),
  homework('作业'),
  exam('考试');

  final String label;
  const HomeworkViewMode(this.label);

  bool matches(Homework homework) => switch (this) {
    HomeworkViewMode.all => true,
    HomeworkViewMode.homework => !homework.isExam,
    HomeworkViewMode.exam => homework.isExam,
  };
}

/// 按当前分类排序：未过期的按排序时间（作业截止 / 考试结束或开考）由近到远；
/// 过期的按时间由近到远排在后面；“全部”里已截止的沉底。没有时间的排最后。
List<Homework> sortedByFilter(List<Homework> source, HomeworkFilter filter) {
  final list = source.where((h) => h.matches(filter)).toList();
  list.sort((a, b) {
    final ad = a.sortTime;
    final bd = b.sortTime;
    if (filter == HomeworkFilter.all && a.isExpired != b.isExpired) {
      return a.isExpired ? 1 : -1;
    }
    if (ad == null && bd == null) return 0;
    if (ad == null) return 1;
    if (bd == null) return -1;
    if (filter == HomeworkFilter.expired ||
        (filter == HomeworkFilter.all && a.isExpired)) {
      return bd.compareTo(ad);
    }
    return ad.compareTo(bd);
  });
  return list;
}

class HomeworkFetchResult {
  final List<Homework> items;
  final List<String> failedCourses;
  final int totalCourses;
  final bool examFetchFailed;

  /// 本轮遇到学习通验证码风控，部分作业的截止时间没能读取。
  final bool antispiderHit;

  const HomeworkFetchResult({
    required this.items,
    required this.failedCourses,
    required this.totalCourses,
    this.examFetchFailed = false,
    this.antispiderHit = false,
  });
}
