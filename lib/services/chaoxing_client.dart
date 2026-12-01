import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data' show BytesBuilder;

import 'package:encrypt/encrypt.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;

import '../models/homework.dart';
import 'session_store.dart';

class ChaoxingException implements Exception {
  final String message;
  final bool needLogin;

  const ChaoxingException(this.message, {this.needLogin = false});

  @override
  String toString() => message;
}

class _HttpResult {
  final Uri uri;
  final int statusCode;
  final String body;

  const _HttpResult(this.uri, this.statusCode, this.body);
}

class _ExamTimes {
  final DateTime? start;
  final DateTime? end;

  const _ExamTimes({this.start, this.end});
}

class _ExamLocation {
  final String courseId;
  final String classId;
  final String examId;

  const _ExamLocation({
    this.courseId = '',
    this.classId = '',
    this.examId = '',
  });
}

class _ExamFetchBundle {
  final List<Homework> items;
  final bool failed;

  const _ExamFetchBundle(this.items, this.failed);
}

/// 学习通（超星）只读客户端：登录 + 课程 / 作业 / 截止时间抓取。
///
/// 协议参考 xuexitong-cli-main/xuexitong_mcp/client.py：
///   - 登录：passport2.chaoxing.com/fanyalogin（账号密码 AES-128-CBC 加密）
///   - 课程：mooc2-ans.chaoxing.com/mooc2-ans/visit/courselistdata
///   - 作业：课程中间页取 workEnc/openc/enc → mooc1.chaoxing.com/mooc2/work/list
///   - 截止时间：逐份请求作业详情页，解析“作答时间 A 至 B”中的 B
class ChaoxingClient {
  ChaoxingClient([SessionStore? store]) : _store = store ?? SessionStore();

  final SessionStore _store;
  final HttpClient _http = HttpClient()
    ..connectionTimeout = const Duration(seconds: 20);

  /// 按域名分桶保存 Cookie（域名 -> 名字 -> 值）。
  ///
  /// 学习通各子域都会下发同名的会话 Cookie（JSESSIONID、route 等）。若只用一个
  /// 扁平 map，刷新时并发请求会让不同子域互相覆盖，随后打开的详情页就会拿到
  /// 不属于该子域的会话，返回没有作业字段的空页面。
  final Map<String, Map<String, String>> _cookies = {};

  Uri get _examListUri => Uri.parse(_examListUrl).replace(
    queryParameters: {'edition': '1', 'nohead': '0', 'fid': _fid ?? ''},
  );

  String? _phone;
  String? _password;
  String? _fid;
  bool _verified = false;
  bool _sessionLoaded = false;
  Future<void>? _ensuring;
  Future<void>? _loginInFlight;

  static const String _ua =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome/118.0.0.0 Safari/537.36';
  static const String _aesSecret = 'u2oh6Vu^HWe4_AES';

  static const String _baseUrl = 'https://i.chaoxing.com/base';
  static const String _loginUrl = 'https://passport2.chaoxing.com/fanyalogin';
  static const String _courseListUrl =
      'https://mooc2-ans.chaoxing.com/mooc2-ans/visit/courselistdata';
  static const String _courseMiddleUrl =
      'https://mooc1.chaoxing.com/visit/stucoursemiddle';
  static const String _workListUrl =
      'https://mooc1.chaoxing.com/mooc2/work/list';

  /// 手机版「作业」聚合列表：账号级接口，一次请求返回全部课程的作业。
  /// 结构参考 chaoxing-list 的 extractTasks（#chaoxing-assignment-wrapper）。
  static const String _workMobileListUrl =
      'https://mooc1-api.chaoxing.com/work/stu-work';
  static const String _examListUrl =
      'https://mooc1.chaoxing.com/exam-ans/exam/test/examcode/examlist';
  static const String _examMobileListUrl =
      'https://mooc1-api.chaoxing.com/exam-ans/exam/phone/examcode';
  static const String _examNotesUrl =
      'https://mooc1-api.chaoxing.com/exam-ans/exam/test/examcode/examnotes';

  static const Duration _timeout = Duration(seconds: 30);

  Future<void> loadSession() async {
    if (_sessionLoaded) return;
    _sessionLoaded = true;
    _cookies.addAll(await _store.readCookies());
    _phone = await _store.readPhone();
    _password = await _store.readPassword();
  }

  void dispose() {
    _http.close(force: true);
  }

  // ------------------------------------------------------------ 登录

  /// 账号密码登录（成功后持久化 Cookie 与凭据）。
  Future<void> login(String phone, String password) async {
    final p = phone.trim();
    if (p.isEmpty || password.isEmpty) {
      throw const ChaoxingException('请输入手机号与密码');
    }
    _phone = p;
    _password = password;

    final result = await _send(
      'POST',
      Uri.parse(_loginUrl),
      form: {
        'fid': '-1',
        'uname': _aesEncrypt(p),
        'password': _aesEncrypt(password),
        'refer': 'https%3A%2F%2Fi.chaoxing.com',
        't': 'true',
        'forbidotherlogin': '0',
        'validate': '',
        'doubleFactorLogin': '0',
        'independentId': '0',
      },
    ).timeout(_timeout);

    Map<String, dynamic>? json;
    try {
      final decoded = jsonDecode(result.body.replaceFirst('\uFEFF', '').trim());
      if (decoded is Map<String, dynamic>) json = decoded;
    } catch (_) {}

    if (json == null || json['status'] != true) {
      final msg = json?['msg2']?.toString();
      throw ChaoxingException(
        (msg == null || msg.isEmpty) ? '登录失败，请检查手机号与密码（或稍后重试）' : msg,
        needLogin: true,
      );
    }

    _verified = true;
    await _store.saveCredentials(p, password);
    await _store.saveCookies(_cookies);
  }

  /// 已登录则直接返回；Cookie 失效时用已保存凭据自动重登。
  Future<void> ensureLogin({bool force = false}) async {
    if (!force && _verified) return;
    final pending = _ensuring;
    if (pending != null) {
      await pending;
      if (!force && _verified) return;
    }
    final future = _doEnsureLogin(force: force);
    _ensuring = future;
    try {
      await future;
    } finally {
      if (identical(_ensuring, future)) _ensuring = null;
    }
  }

  Future<void> _doEnsureLogin({required bool force}) async {
    await loadSession();
    if (!force && _verified) return;
    _verified = false;

    if (_cookies.isNotEmpty) {
      try {
        final probe = await _get(Uri.parse(_baseUrl));
        if (!_isLoginPage(probe)) {
          _verified = true;
          return;
        }
      } catch (_) {
        // 网络异常时继续尝试用凭据登录
      }
    }

    final phone = _phone;
    final password = _password;
    if (phone == null || password == null || phone.isEmpty) {
      throw const ChaoxingException('尚未登录学习通账号', needLogin: true);
    }
    await _loginOnce(phone, password);
  }

  /// 同一时刻只允许一次登录：并发请求同时发现会话失效时共用同一个登录结果，
  /// 避免多次登录互相顶掉会话。
  Future<void> _loginOnce(String phone, String password) {
    final pending = _loginInFlight;
    if (pending != null) return pending;
    final future = login(phone, password);
    _loginInFlight = future;
    return future.whenComplete(() {
      if (identical(_loginInFlight, future)) _loginInFlight = null;
    });
  }

  bool _isLoginPage(_HttpResult r) {
    final url = r.uri.toString();
    return url.contains('passport2.chaoxing.com/login') ||
        r.body.contains('用户登录');
  }

  // ------------------------------------------------------------ 数据接口

  /// 我学的全部课程。
  Future<List<Course>> fetchCourses() async {
    final base = await _getAuthed(Uri.parse(_baseUrl));
    final fid =
        RegExp(r'"fid"\s*:\s*"?(\d+)"?').firstMatch(base.body)?.group(1) ??
        RegExp(r"var fid = '(\d+)'").firstMatch(base.body)?.group(1) ??
        '427';
    _fid = fid;
    final uri = Uri.parse(_courseListUrl).replace(
      queryParameters: {
        'courseType': '1',
        'courseFid': fid,
        'courseTeacherid': '0',
        'courseOrderBy': '0',
      },
    );
    final result = await _getAuthed(uri);
    return _parseCourses(result.body);
  }

  /// 单门课的作业列表（尚未补截止时间）。
  ///
  /// 作为账号级手机列表不可用时的回退路径。中间页必须带 `pageHeader=8`
  /// （作业页签），否则部分课程返回的页面里没有 `workEnc` 签名字段。
  Future<List<Homework>> fetchHomeworkList(Course course) async {
    final page = await _getAuthedRetry(
      Uri.parse(_courseMiddleUrl).replace(
        queryParameters: {
          'courseid': course.courseid,
          'clazzid': course.clazzid,
          'cpi': course.cpi,
          'ismooc2': '1',
          'pageHeader': '8',
          'v': '2',
        },
      ),
    );
    final workEnc = _hiddenValue(page.body, 'workEnc');
    final openc = _hiddenValue(page.body, 'openc');
    final pageEnc = _hiddenValue(page.body, 'enc');
    if (workEnc.isEmpty) {
      throw ChaoxingException('课程「${course.name}」未开放作业功能');
    }

    final uri = Uri.parse(_workListUrl).replace(
      queryParameters: {
        'courseId': course.courseid,
        'classId': course.clazzid,
        'cpi': course.cpi,
        'ut': 's',
        'openc': openc,
        'enc': workEnc,
        't': DateTime.now().millisecondsSinceEpoch.toString(),
        'stuenc': pageEnc,
        'isdisplaytable': '2',
      },
    );
    final result = await _getAuthedRetry(uri);
    if (result.body.contains('没有此页面访问权限')) {
      throw ChaoxingException('课程「${course.name}」作业签名校验失败，请稍后重试');
    }
    return _parseHomeworkList(result.body, course.name);
  }

  /// 刷新时抓取过的作业详情（按详情 URL 索引）。
  ///
  /// 学习通的作业页短时间内被重复访问会触发 antispider 图片验证码，
  /// 所以刷新抓截止时间时顺手把详情解析好缓存下来，点开卡片不再发第二次请求。
  final Map<String, HomeworkDetail> _detailCache = {};

  /// 账号级作业列表（手机版）：一次请求返回全部课程的作业。
  ///
  /// 相比逐门课程取 `workEnc` 再读列表，这里只有 1 个请求，不会被限流，
  /// 也不受课程数量影响，是作业列表的首选来源。返回的条目带有标题、
  /// 状态、课程名与详情链接；剩余时间只用于兜底展示，精确截止时间仍需
  /// 逐份读详情页（见 [fetchAllHomework]）。
  Future<List<Homework>> fetchMobileHomework() async {
    final result = await _getAuthedRetry(Uri.parse(_workMobileListUrl));
    if (_isLoginPage(result)) {
      throw const ChaoxingException('登录状态已失效，请重新登录', needLogin: true);
    }
    if (result.statusCode >= 400) {
      throw ChaoxingException('手机版作业列表请求失败（${result.statusCode}）');
    }
    final body = result.body;
    // 结构变化时必须报错而不是返回空列表，否则会误显示成“没有作业”。
    final looksRight =
        body.contains('chaoxing-assignment') ||
        (body.contains('role="option"') && body.contains('taskrefId')) ||
        body.contains('role=\'option\'');
    if (!looksRight) {
      throw const ChaoxingException('手机版作业列表结构已变化');
    }
    return parseMobileWorkList(body);
  }

  /// 单份作业详情：题量 / 满分 / 作答起止时间 / 得分。
  ///
  /// 详情 URL 来自作业列表条目的 data 属性（work/task 页，自带签名），
  /// 直接复用即可，无需重新拼 enc。
  Future<HomeworkDetail> fetchHomeworkDetail(Homework homework) async {
    if (homework.url.isEmpty) {
      throw const ChaoxingException('该作业没有详情链接（可能未开放查看）');
    }
    final cached = _detailCache[homework.url];
    if (cached != null) return cached;

    final uri = Uri.parse(homework.url);
    final result = await _getAuthed(uri);
    _throwIfLoginOrVerify(result);
    final detail = _parseHomeworkDetail(result.body, homework, DateTime.now());
    if (_hasDetailData(detail)) {
      _detailCache[homework.url] = detail;
      return detail;
    }

    // 拿到的是没有作业字段的空页面（会话被并发请求顶掉等），
    // 重新登录换一个新会话后再请求一次。
    var last = result;
    try {
      await ensureLogin(force: true);
      last = await _get(uri);
      _throwIfLoginOrVerify(last);
      final retried = _parseHomeworkDetail(last.body, homework, DateTime.now());
      if (_hasDetailData(retried)) {
        _detailCache[homework.url] = retried;
        return retried;
      }
    } on ChaoxingException catch (e) {
      if (e.needLogin) rethrow;
    } catch (_) {
      // 重新登录失败时保留下面的诊断信息
    }
    throw ChaoxingException('详情页没有返回作业信息（${_detailDiagnostics(last)}）');
  }

  /// 刷新时顺带抓一次作业页，同时解析截止时间与完整详情。
  ///
  /// 只请求一次是刻意的：详情页重复访问会触发学习通的反爬验证码。
  Future<Homework> _loadHomeworkDetail(Homework hw) async {
    if (hw.url.isEmpty) return hw;
    try {
      final page = await _getAuthedRetry(Uri.parse(hw.url));
      if (_isLoginPage(page) || _isVerifyPage(page)) return hw;
      final detail = _parseHomeworkDetail(page.body, hw, DateTime.now());
      if (_hasDetailData(detail)) _detailCache[hw.url] = detail;
      return hw.copyWithDeadline(detail.deadline);
    } catch (_) {
      return hw;
    }
  }

  void _throwIfLoginOrVerify(_HttpResult result) {
    if (_isLoginPage(result)) {
      throw const ChaoxingException('登录状态已失效，请重新登录', needLogin: true);
    }
    if (_isVerifyPage(result)) {
      throw const ChaoxingException(
        '学习通要求输入图片验证码（短时间内重复访问了同一页面），请稍后再试，'
        '或先在浏览器里打开这份作业完成验证',
      );
    }
  }

  bool _isVerifyPage(_HttpResult result) =>
      result.body.contains('antispiderShowVerify') ||
      result.body.contains('请输入图片中的验证码');

  /// 只把题量 / 满分 / 得分当作“详情页有效”，避免骨架页里的作答时间造成误判。
  bool _hasDetailData(HomeworkDetail detail) =>
      detail.questionCount != null ||
      detail.fullScore != null ||
      detail.score.isNotEmpty;

  /// 详情页异常时的现场信息，便于定位是会话、跳转还是页面结构变化。
  String _detailDiagnostics(_HttpResult result) {
    final text = _stripTags(result.body);
    final snippet = text.length <= 60 ? text : text.substring(0, 60);
    return 'HTTP ${result.statusCode} · '
        '${result.uri.host}${result.uri.path} · '
        '正文 ${result.body.length} 字 · ${snippet.isEmpty ? '空' : snippet}';
  }

  /// 读取全部考试。新版表格提供完整字段，手机版列表作为回退来源。
  Future<List<Homework>> fetchAllExams(List<Course> courses) async {
    List<Homework>? tableExams;
    List<Homework>? mobileExams;
    var tableFailed = false;

    try {
      final result = await _getAuthed(_examListUri);
      if (result.statusCode >= 400 ||
          (!result.body.contains('dataTable') &&
              !result.body.contains('暂无考试'))) {
        throw const ChaoxingException('新版考试列表请求失败');
      }
      final parsed = parseExamTable(result.body);
      if (parsed.isEmpty && result.body.contains('dataTr')) {
        throw const ChaoxingException('新版考试列表结构已变化');
      }
      tableExams = parsed;
    } catch (_) {
      // 保留手机版回退机会；手机版也没有结果时再向页面报告。
      tableFailed = true;
    }
    try {
      final result = await _getAuthed(Uri.parse(_examMobileListUrl));
      if (result.statusCode >= 400 ||
          (!result.body.contains('ks_list') && !result.body.contains('暂无考试'))) {
        throw const ChaoxingException('手机版考试列表请求失败');
      }
      mobileExams = parseMobileExamList(result.body);
    } catch (_) {
      // 单个来源失败不影响另一个来源展示。
    }

    if (tableExams == null && mobileExams == null) {
      throw const ChaoxingException('考试列表读取失败，请稍后重试');
    }
    // 新版表格失败、手机版又为空时无法确认“真的没有考试”，
    // 宁可提示读取失败，也不要把空列表当成正常结果。
    if (tableFailed && (mobileExams == null || mobileExams.isEmpty)) {
      throw const ChaoxingException('考试列表读取失败，请稍后重试');
    }

    return mergeExamSources(
      primary: tableExams ?? const <Homework>[],
      fallback: mobileExams ?? const <Homework>[],
      courses: courses,
    );
  }

  /// 合并新版表格与手机版考试：新版字段更完整，优先保留；
  /// 手机版只补充新版没有的考试，并用课程 ID / 班级 ID 映射课程名。
  List<Homework> mergeExamSources({
    required List<Homework> primary,
    required List<Homework> fallback,
    required List<Course> courses,
  }) {
    final merged = <Homework>[...primary];

    // 两个来源的 examId 与 taskrefId 口径可能不同：ID 相同必定重复；
    // ID 不同时，仅当标题、课程、班级和时间都一致才视为同一场考试，
    // 避免把同课程同名但时间不同的考试误删。
    bool sameExam(Homework a, Homework b) {
      if (a.examId.isNotEmpty && b.examId.isNotEmpty && a.examId == b.examId) {
        return true;
      }
      if (a.title != b.title) return false;
      if (a.courseId.isNotEmpty &&
          b.courseId.isNotEmpty &&
          a.courseId != b.courseId) {
        return false;
      }
      if (a.classId.isNotEmpty &&
          b.classId.isNotEmpty &&
          a.classId != b.classId) {
        return false;
      }
      final aStart = a.startTime;
      final bStart = b.startTime;
      if (aStart != null && bStart != null && aStart != bStart) return false;
      final aEnd = a.deadline;
      final bEnd = b.deadline;
      if (aEnd != null && bEnd != null && aEnd != bEnd) return false;
      return true;
    }

    for (final exam in fallback) {
      if (!merged.any((existing) => sameExam(existing, exam))) {
        merged.add(exam);
      }
    }

    final byCourseAndClass = <String, String>{
      for (final course in courses)
        '${course.courseid}|${course.clazzid}': course.name,
    };
    final namesByCourse = <String, Set<String>>{};
    for (final course in courses) {
      namesByCourse
          .putIfAbsent(course.courseid, () => <String>{})
          .add(course.name);
    }

    return merged.map((exam) {
      final exact = byCourseAndClass['${exam.courseId}|${exam.classId}'];
      final sameCourse = namesByCourse[exam.courseId];
      final courseName =
          exact ?? (sameCourse?.length == 1 ? sameCourse!.single : '');
      return exam.copyWithCourse(courseName);
    }).toList();
  }

  /// 读取作业与考试（含已提交 / 已截止），并补全截止时间。
  ///
  /// 作业优先走账号级手机列表（1 个请求）；该接口不可用时才回退到
  /// 逐门课程扫描。回退路径请求量大、容易被限流，因此并发压到 2，
  /// 且每门课带一次重试。
  Future<HomeworkFetchResult> fetchAllHomework({
    void Function(int done, int total)? onProgress,
  }) async {
    final courses = await fetchCourses();
    final failed = <String>[];
    final items = <Homework>[];
    var examFetchFailed = false;
    _detailCache.clear();

    // 考试是账号级列表，与作业读取并行；立即接管错误，
    // 避免考试失败在作业扫描结束前变成未处理的异步异常。
    final examsFuture = fetchAllExams(courses).then<_ExamFetchBundle>(
      (exams) => _ExamFetchBundle(exams, false),
      onError: (_) => const _ExamFetchBundle(<Homework>[], true),
    );

    List<Homework>? mobileItems;
    try {
      final fetched = await fetchMobileHomework();
      // 接口不可用时常表现为返回空列表（而不是报错），这时要回退到
      // 逐门课程扫描，否则会误显示成「没有作业」。
      mobileItems = fetched.isEmpty ? null : fetched;
    } catch (_) {
      mobileItems = null;
    }

    if (mobileItems != null) {
      items.addAll(await _fillDeadlines(mobileItems));
    } else {
      // 回退：逐门课程取 workEnc 再读作业列表。
      var done = 0;
      onProgress?.call(0, courses.length);
      await _mapLimit<Course>(courses, 2, (course) async {
        try {
          final list = await fetchHomeworkList(course);
          items.addAll(await _fillDeadlines(list));
        } catch (_) {
          failed.add(course.name);
        }
        done++;
        onProgress?.call(done, courses.length);
      });
    }

    final examsResult = await examsFuture;
    items.addAll(examsResult.items);
    examFetchFailed = examsResult.failed;

    return HomeworkFetchResult(
      items: items,
      failedCourses: failed,
      totalCourses: courses.length,
      examFetchFailed: examFetchFailed,
    );
  }

  /// 逐份读取作业详情页补截止时间；已截止的条目不再请求（用不上）。
  /// 并发压到 3：学习通对同一账号的并发请求比较敏感，过高会整批失败。
  ///
  /// 每份作业只请求一次，同时解析截止时间与详情并缓存，点开卡片时不再重复
  /// 访问同一地址（重复访问会触发 antispider 图片验证码）。
  Future<List<Homework>> _fillDeadlines(List<Homework> list) async {
    return _mapLimitResult<Homework, Homework>(list, 3, (hw) async {
      if (hw.url.isEmpty || hw.deadline != null || hw.isExpired) return hw;
      return _loadHomeworkDetail(hw);
    });
  }

  // ------------------------------------------------------------ HTTP

  Future<_HttpResult> _get(Uri uri) async {
    return _send('GET', uri).timeout(_timeout);
  }

  Future<_HttpResult> _getAuthed(Uri uri) async {
    await ensureLogin();
    var result = await _get(uri);
    if (_isLoginPage(result)) {
      await ensureLogin(force: true);
      result = await _get(uri);
    }
    return result;
  }

  /// 带一次重试的鉴权 GET：学习通在短时间大量请求时会偶发超时或空响应，
  /// 单次失败直接丢弃会让“部分作业读不到”，这里退避后重试一次。
  Future<_HttpResult> _getAuthedRetry(Uri uri, {int retries = 1}) async {
    var attempt = 0;
    while (true) {
      try {
        final result = await _getAuthed(uri);
        if (result.statusCode >= 500 && attempt < retries) {
          attempt++;
          await Future<void>.delayed(Duration(milliseconds: 400 * attempt));
          continue;
        }
        return result;
      } catch (error) {
        if (attempt >= retries) rethrow;
        attempt++;
        await Future<void>.delayed(Duration(milliseconds: 400 * attempt));
      }
    }
  }

  Future<_HttpResult> _send(
    String method,
    Uri uri, {
    Map<String, String>? form,
  }) async {
    var current = uri;
    for (var hop = 0; hop < 6; hop++) {
      final request = await _http.openUrl(method, current);
      request.followRedirects = false;
      request.headers.set(HttpHeaders.userAgentHeader, _ua);
      request.headers.set(
        HttpHeaders.acceptHeader,
        'text/html,application/xhtml+xml,application/json;q=0.9,*/*;q=0.8',
      );
      request.headers.set(HttpHeaders.acceptLanguageHeader, 'zh-CN,zh;q=0.9');
      final cookieHeader = _cookieHeaderFor(current.host);
      if (cookieHeader.isNotEmpty) {
        request.headers.set(HttpHeaders.cookieHeader, cookieHeader);
      }
      if (form != null) {
        request.headers.contentType = ContentType(
          'application',
          'x-www-form-urlencoded',
          charset: 'utf-8',
        );
        request.write(_encodeForm(form));
      }

      final response = await request.close().timeout(_timeout);
      _captureCookies(current, response);

      final location = response.headers.value(HttpHeaders.locationHeader);
      if (response.isRedirect && location != null && hop < 5) {
        await response.drain<void>();
        current = current.resolve(location);
        continue;
      }

      final builder = BytesBuilder(copy: false);
      await for (final chunk in response) {
        builder.add(chunk);
      }
      return _HttpResult(
        current,
        response.statusCode,
        _decodeBody(response, builder.takeBytes()),
      );
    }
    throw const ChaoxingException('请求重定向次数过多');
  }

  /// 按域名收集请求应携带的 Cookie：精确域名优先，再按上级域兜底，
  /// 与浏览器的行为一致；同名 Cookie 以更精确的域为准。
  String _cookieHeaderFor(String host) {
    final target = host.toLowerCase();
    final domains = _cookies.keys.toList()
      ..sort((a, b) => b.length.compareTo(a.length));
    final seen = <String>{};
    final parts = <String>[];
    for (final domain in domains) {
      if (domain.isNotEmpty &&
          target != domain &&
          !target.endsWith('.$domain')) {
        continue;
      }
      _cookies[domain]!.forEach((name, value) {
        if (seen.add(name)) parts.add('$name=$value');
      });
    }
    return parts.join('; ');
  }

  void _captureCookies(Uri uri, HttpClientResponse response) {
    final values = response.headers[HttpHeaders.setCookieHeader];
    if (values == null) return;
    for (final raw in values) {
      final segments = raw.split(';');
      final pair = segments.first;
      final index = pair.indexOf('=');
      if (index <= 0) continue;
      final name = pair.substring(0, index).trim();
      final value = pair.substring(index + 1).trim();
      if (name.isEmpty) continue;

      // 没有 Domain 属性时只属于当前主机；有则存到该域，供其子域共享。
      var domain = uri.host.toLowerCase();
      for (final segment in segments.skip(1)) {
        final attr = segment.trim().toLowerCase();
        if (attr.startsWith('domain=')) {
          final rawDomain = attr.substring(7).trim();
          domain = rawDomain.startsWith('.')
              ? rawDomain.substring(1)
              : rawDomain;
          break;
        }
      }
      if (domain.isEmpty) continue;
      (_cookies[domain] ??= {})[name] = value;
    }
  }

  String _decodeBody(HttpClientResponse response, List<int> bytes) {
    try {
      return utf8.decode(bytes);
    } catch (_) {
      return latin1.decode(bytes, allowInvalid: true);
    }
  }

  String _encodeForm(Map<String, String> form) => form.entries
      .map(
        (e) =>
            '${Uri.encodeQueryComponent(e.key)}=${Uri.encodeQueryComponent(e.value)}',
      )
      .join('&');

  String _aesEncrypt(String text) {
    final key = Key.fromUtf8(_aesSecret);
    final iv = IV.fromUtf8(_aesSecret);
    final encrypter = Encrypter(AES(key, mode: AESMode.cbc, padding: 'PKCS7'));
    return encrypter.encrypt(text, iv: iv).base64;
  }

  // ------------------------------------------------------------ 解析

  List<Course> _parseCourses(String html) {
    final result = <Course>[];
    final seen = <String>{};
    final reg = RegExp(
      r'stucoursemiddle\?courseid=(\d+)&clazzid=(\d+)&cpi=(\d+)',
    );
    for (final match in reg.allMatches(html)) {
      final courseid = match.group(1)!;
      final clazzid = match.group(2)!;
      final cpi = match.group(3)!;
      final key = '$courseid/$clazzid/$cpi';
      if (!seen.add(key)) continue;

      final start = match.end;
      final end = min(start + 2500, html.length);
      final segment = html.substring(start, end);
      final nameMatch = RegExp(
        r'course-name[^>]*title="([^"]+)"',
      ).firstMatch(segment);
      String teacher = '';
      final teacherMatch = RegExp(
        r'<p class="line2 color3"[^>]*title="([^"]+)"',
      ).firstMatch(segment);
      if (teacherMatch != null) {
        teacher = _htmlUnescape(teacherMatch.group(1)!).trim();
      }

      result.add(
        Course(
          name: nameMatch == null ? '未知课程' : _htmlUnescape(nameMatch.group(1)!),
          teacher: teacher,
          courseid: courseid,
          clazzid: clazzid,
          cpi: cpi,
        ),
      );
    }
    return result;
  }

  List<Homework> _parseHomeworkList(String html, String courseName) {
    final result = <Homework>[];
    final reg = RegExp(
      r'<li onclick="goTask\(this\);" data="([^"]+)"[\s\S]*?'
      r'<p class="overHidden2 fl">([^<]+)</p>[\s\S]*?'
      r'<p class="status fl">([^<]*)</p>',
    );
    for (final match in reg.allMatches(html)) {
      final rawUrl = _htmlUnescape(match.group(1)!).trim();
      final title = _htmlUnescape(match.group(2)!).trim();
      final status = _htmlUnescape(match.group(3)!).trim();
      result.add(
        Homework(
          course: courseName,
          title: title.isEmpty ? '未命名作业' : title,
          status: status,
          url: _decodeUrl(rawUrl),
        ),
      );
    }
    return result;
  }

  /// 解析手机版作业列表（`mooc1-api.chaoxing.com/work/stu-work`）。
  ///
  /// 结构（参考 chaoxing-list 的 extractTasks）：
  /// ```
  /// #chaoxing-assignment-wrapper ul.nav > li[data="详情链接"]
  ///   div[role=option]
  ///     p                    标题
  ///     span:nth-of-type(1)  状态（未交 / 已交）
  ///     span:nth-of-type(2)  课程名
  ///     span.fr              剩余时间（已截止 / 剩余 x 天）
  /// ```
  /// 该接口一次返回所有课程的作业，课程名直接来自条目，不再需要课程表映射。
  @visibleForTesting
  List<Homework> parseMobileWorkList(String html) {
    final result = <Homework>[];
    final seen = <String>{};

    // 只在作业容器内匹配，避免误抓页面里其它列表。
    var scope = html;
    final wrapper = RegExp(
      r'''id=["']chaoxing-assignment-wrapper["']''',
      caseSensitive: false,
    ).firstMatch(html);
    if (wrapper != null) scope = html.substring(wrapper.start);

    final items = RegExp(
      r'<li\b([^>]*)>([\s\S]*?)</li>',
      caseSensitive: false,
    ).allMatches(scope);

    for (final item in items) {
      final attrs = item.group(1)!;
      final body = item.group(2)!;
      final hasOption = RegExp(
        r'''role=["']option["']''',
        caseSensitive: false,
      ).hasMatch(body);
      final rawData =
          RegExp(
            r'''\bdata=["']([^"']*)["']''',
            caseSensitive: false,
          ).firstMatch(attrs)?.group(1) ??
          '';

      // 只保留“带 role=option 的作业条目”，跳过导航项等噪声。
      if (!hasOption || rawData.isEmpty) continue;

      final titleMatch = RegExp(
        r'<p\b[^>]*>([\s\S]*?)</p>',
        caseSensitive: false,
      ).firstMatch(body);
      final title = titleMatch == null
          ? ''
          : _stripTags(titleMatch.group(1)!).trim();
      if (title.isEmpty) continue;

      // 参考脚本是 CSS 选择器 span:nth-of-type(1/2)：只看 div[role=option]
      // 里的同级 span。标题 p 里可能嵌套 span（字数、图标），li 里 option
      // 之外也可能有 span，因此先截到 role="option" 起、剔除 p，再按位置取。
      final optionMark = RegExp(
        r'''role=["']option["']''',
        caseSensitive: false,
      ).firstMatch(body);
      var content = optionMark == null
          ? body
          : body.substring(optionMark.start);
      content = content.replaceAll(
        RegExp(r'<p\b[^>]*>[\s\S]*?</p>', caseSensitive: false),
        '',
      );

      final spans = RegExp(
        r'''<span\b([^>]*)>([\s\S]*?)</span>''',
        caseSensitive: false,
      ).allMatches(content).toList();
      String spanText(int index) =>
          index < spans.length ? _stripTags(spans[index].group(2)!).trim() : '';
      String spanClass(int index) =>
          index < spans.length ? (spans[index].group(1)!) : '';

      bool isFr(int index) => RegExp(
        r'''class=["'][^"']*\bfr\b''',
        caseSensitive: false,
      ).hasMatch(spanClass(index));

      // 剩余时间在带 fr 类的 span 里（位置不固定），其余 span 按位置：
      // 第 1 个是状态、第 2 个是课程名。
      var leftTime = '';
      final positional = <int>[];
      for (var i = 0; i < spans.length; i++) {
        if (isFr(i)) {
          if (leftTime.isEmpty) leftTime = spanText(i);
        } else {
          positional.add(i);
        }
      }

      final statusIndex = positional.isNotEmpty ? positional[0] : -1;
      final courseIndex = positional.length > 1 ? positional[1] : -1;
      final statusText = statusIndex >= 0 ? spanText(statusIndex) : '';
      final statusClass = statusIndex >= 0 ? spanClass(statusIndex) : '';
      final courseText = courseIndex >= 0 ? spanText(courseIndex) : '';

      // 与参考脚本一致：状态 span 的 class 含 "status" 才是未交；
      // 其余（已完成 / 已互评 / 待批阅 …）都算已提交，不能只看文字。
      final classSaysPending = statusClass.contains('status');
      final String statusText0;
      if (classSaysPending && statusText != '已完成') {
        statusText0 = statusText.isEmpty ? '未交' : statusText;
      } else {
        statusText0 = statusText;
      }

      final url = _normalizeWorkUrl(rawData);
      if (url.isEmpty) continue;
      if (!seen.add(url)) continue;

      final expired =
          leftTime.contains('已截止') ||
          leftTime.contains('已结束') ||
          leftTime.contains('已过期');
      final status = expired && statusText0.isEmpty ? '已截止' : statusText0;

      result.add(
        Homework(
          course: courseText,
          title: title,
          status: status,
          url: url,
          deadlineText: leftTime,
          courseId: _queryOf(url, const ['courseId', 'moocId']),
          classId: _queryOf(url, const ['classId', 'clazzId', 'clazzid']),
        ),
      );
    }
    return result;
  }

  /// 手机版条目的 data 有时是 `/mooc2/work/task?...` 相对地址。
  String _normalizeWorkUrl(String raw) {
    final value = _htmlUnescape(raw).trim();
    if (value.isEmpty) return '';
    if (value.startsWith('//')) return 'https:$value';
    if (value.startsWith('/')) return 'https://mooc1.chaoxing.com$value';
    if (!value.startsWith('http')) return '';
    return value;
  }

  String _queryOf(String url, List<String> keys) {
    try {
      final uri = Uri.parse(url);
      for (final key in keys) {
        final value = uri.queryParameters[key]?.trim() ?? '';
        if (value.isNotEmpty) return value;
      }
    } catch (_) {}
    return '';
  }

  /// 解析新版考试表格。列顺序与学习通考试列表一致：
  /// 序号 / 名称 / 考试时间 / 时长 / 考试状态 / 作答状态 / 成绩 / 方式 / 操作。
  List<Homework> parseExamTable(String html, {DateTime? now}) {
    final result = <Homework>[];
    final rows = RegExp(
      r'''<tr\b[^>]*class=["'][^"']*\bdataTr\b[^"']*["'][^>]*>([\s\S]*?)</tr>''',
      caseSensitive: false,
    ).allMatches(html);
    for (final row in rows) {
      final cells = RegExp(
        r'''<td\b[^>]*>([\s\S]*?)</td>''',
        caseSensitive: false,
      ).allMatches(row.group(1)!).toList();
      if (cells.length < 9) continue;

      String textAt(int index) => _stripTags(cells[index].group(1)!);
      final title = textAt(1);
      if (title.isEmpty) continue;
      final timeRange = textAt(2);
      final examStatus = textAt(4);
      final answerStatus = textAt(5);
      final actionHtml = _htmlUnescape(cells[8].group(1)!);
      final goMatch = RegExp(
        r'''go\(\s*["']([^"']+)["']''',
      ).firstMatch(actionHtml);
      final location = _parseExamLocation(
        goMatch?.group(1) ?? actionHtml,
        _examListUri,
      );
      final times = _parseExamTimeRange(timeRange, now ?? DateTime.now());
      final durationText = _cleanExamField(textAt(3));
      // 有些考试只给开考时间，结束时间需要靠“考试时长”补出来。
      var end = times.end;
      if (end == null && times.start != null) {
        final minutes = _parseDurationMinutes(durationText);
        if (minutes != null) {
          end = times.start!.add(Duration(minutes: minutes));
        }
      }

      result.add(
        Homework(
          course: '',
          title: title,
          status: answerStatus.isEmpty ? examStatus : answerStatus,
          url: _examItemUrl(location, goMatch?.group(1) ?? ''),
          deadline: end,
          deadlineText: timeRange,
          kind: HomeworkKind.exam,
          startTime: times.start,
          durationText: durationText,
          score: _cleanExamField(textAt(6)),
          examMethod: _cleanExamField(textAt(7)),
          examStatus: examStatus,
          examId: location.examId,
          courseId: location.courseId,
          classId: location.classId,
        ),
      );
    }
    return result;
  }

  /// 解析手机版考试列表，作为新版表格不可用或字段缺失时的回退。
  List<Homework> parseMobileExamList(String html, {DateTime? now}) {
    final result = <Homework>[];
    final items = RegExp(
      r'''<li\b[^>]*\bdata=["']([^"']+)["'][^>]*>([\s\S]*?)</li>''',
      caseSensitive: false,
    ).allMatches(html);
    for (final item in items) {
      final rawUrl = _htmlUnescape(item.group(1)!).trim();
      final body = item.group(2)!;
      final title = _examTagText(body, 'dt');
      if (title.isEmpty) continue;
      final timeText = _examTagText(body, 'dd');
      final statusMatch = RegExp(
        r'''<span\b[^>]*class=["'][^"']*\bks_state\b[^"']*["'][^>]*>([\s\S]*?)</span>''',
        caseSensitive: false,
      ).firstMatch(body);
      final status = statusMatch == null
          ? ''
          : _stripTags(statusMatch.group(1)!);
      final expired = RegExp(
        r'''<img\b[^>]*src=["'][^"']*ks_02[^"']*["']''',
        caseSensitive: false,
      ).hasMatch(body);
      final location = _parseExamLocation(
        rawUrl,
        Uri.parse(_examMobileListUrl),
      );
      final times = _parseExamTimeRange(timeText, now ?? DateTime.now());

      result.add(
        Homework(
          course: '',
          title: title,
          status: status,
          url: _examItemUrl(location, rawUrl),
          deadline: times.end,
          deadlineText: timeText,
          kind: HomeworkKind.exam,
          startTime: times.start,
          examStatus: expired ? '已结束' : '',
          examId: location.examId,
          courseId: location.courseId,
          classId: location.classId,
        ),
      );
    }
    return result;
  }

  String _examTagText(String html, String tag) {
    final match = RegExp(
      '<$tag\\b[^>]*>([\\s\\S]*?)</$tag>',
      caseSensitive: false,
    ).firstMatch(html);
    return match == null ? '' : _stripTags(match.group(1)!);
  }

  String _cleanExamField(String value) {
    final text = value.trim();
    return text == '-' || text == '--' || text == '---' ? '' : text;
  }

  /// 从“120分钟 / 2小时 / 1小时30分钟”里取总分钟数。
  int? _parseDurationMinutes(String text) {
    final hour = RegExp(r'(\d+)\s*(?:小时|时)').firstMatch(text);
    final minute = RegExp(r'(\d+)\s*分钟').firstMatch(text);
    if (hour == null && minute == null) return null;
    final total =
        (int.tryParse(hour?.group(1) ?? '') ?? 0) * 60 +
        (int.tryParse(minute?.group(1) ?? '') ?? 0);
    return total > 0 ? total : null;
  }

  _ExamTimes _parseExamTimeRange(String text, DateTime now) {
    // 兼容 2026-12-01、2026/12/01、2026年12月1日，
    // 以及“至 / 到 / - / ~ / ～”等区间分隔符；结束日期可以省略。
    final range = RegExp(
      r'(?:(\d{4})[-/.年])?(\d{1,2})[-/.月](\d{1,2})日?'
      r'\s*(\d{1,2}):(\d{2})(?::\d{2})?'
      r'\s*(?:至|到|[-–—~～])\s*'
      r'(?:(?:(\d{4})[-/.年])?(\d{1,2})[-/.月](\d{1,2})日?\s*)?'
      r'(\d{1,2}):(\d{2})(?::\d{2})?',
    ).firstMatch(text);

    if (range != null) {
      final start = _buildDate(
        year: range.group(1),
        month: range.group(2),
        day: range.group(3),
        hour: range.group(4),
        minute: range.group(5),
        today: now,
      );
      DateTime? end;
      final endMonth = range.group(7);
      final endDay = range.group(8);
      if (endMonth == null || endDay == null) {
        // “09:00-11:00”：结束时间沿用开始日期。
        if (start != null) {
          end = _buildDate(
            year: '${start.year}',
            month: '${start.month}',
            day: '${start.day}',
            hour: range.group(9),
            minute: range.group(10),
            today: now,
          );
        }
      } else if (range.group(6) == null && start != null) {
        // 结束日期省略年份时优先沿用开始年份，避免跨年时前后落到不同年份。
        end = _buildDate(
          year: '${start.year}',
          month: endMonth,
          day: endDay,
          hour: range.group(9),
          minute: range.group(10),
          today: now,
        );
      } else {
        end = _buildDate(
          year: range.group(6),
          month: endMonth,
          day: endDay,
          hour: range.group(9),
          minute: range.group(10),
          today: now,
        );
      }
      // 跨天（23:00~01:00）或跨年（12-31~01-01）的考试，结束时间要落到后一天。
      if (start != null && end != null && end.isBefore(start)) {
        if (endMonth == null || endDay == null) {
          end = end.add(const Duration(days: 1));
        } else if (range.group(6) == null) {
          end = DateTime(
            end.year + 1,
            end.month,
            end.day,
            end.hour,
            end.minute,
          );
        }
      }
      return _ExamTimes(start: start, end: end);
    }

    // 有些页面把起止时间用 <br> 分行而没有分隔符，此时按“第一个是开始、
    // 第二个是结束”兜底。
    final matches = RegExp(
      r'(?:(\d{4})[-/.年])?(\d{1,2})[-/.月](\d{1,2})日?'
      r'\s*(\d{1,2}):(\d{2})(?::\d{2})?',
    ).allMatches(text).toList();
    if (matches.isEmpty) return const _ExamTimes();

    DateTime? dateAt(int index) {
      final match = matches[index];
      return _buildDate(
        year: match.group(1),
        month: match.group(2),
        day: match.group(3),
        hour: match.group(4),
        minute: match.group(5),
        today: now,
      );
    }

    if (matches.length >= 2) {
      return _ExamTimes(start: dateAt(0), end: dateAt(1));
    }

    final only = dateAt(0);
    final isDeadline = text.contains('截止') || text.contains('结束');
    return _ExamTimes(
      start: isDeadline ? null : only,
      end: isDeadline ? only : null,
    );
  }

  _ExamLocation _parseExamLocation(String raw, Uri base) {
    Uri? resolve(String value) {
      if (value.trim().isEmpty) return null;
      try {
        return base.resolveUri(Uri.parse(_htmlUnescape(value).trim()));
      } catch (_) {
        return null;
      }
    }

    String pick(Uri? uri, List<String> keys) {
      if (uri == null) return '';
      for (final key in keys) {
        final value = uri.queryParameters[key]?.trim() ?? '';
        if (value.isNotEmpty) return value;
      }
      return '';
    }

    final uri = resolve(raw);
    final refer = resolve(uri?.queryParameters['refer'] ?? '');
    final referCourse = pick(refer, const ['courseId', 'moocId']);
    final referClass = pick(refer, const ['classId', 'clazzid']);
    final referExam = pick(refer, const ['examId', 'taskrefId']);
    var courseId = referCourse.isNotEmpty
        ? referCourse
        : pick(uri, const ['courseId', 'moocId']);
    var classId = referClass.isNotEmpty
        ? referClass
        : pick(uri, const ['classId', 'clazzid']);
    var examId = referExam.isNotEmpty
        ? referExam
        : pick(uri, const ['examId', 'taskrefId']);

    // 操作列有时不是合法 URL，只保留 moocId / clazzid / examId 文本。
    if (courseId.isEmpty || classId.isEmpty || examId.isEmpty) {
      final text = _htmlUnescape(raw);
      String fallback(String pattern) =>
          RegExp(pattern, caseSensitive: false).firstMatch(text)?.group(1) ??
          '';
      if (courseId.isEmpty) courseId = fallback(r'moocId=(\d+)');
      if (classId.isEmpty) classId = fallback(r'clazzid=(\d+)');
      if (examId.isEmpty) examId = fallback(r'examId=(\d+)');
    }

    return _ExamLocation(courseId: courseId, classId: classId, examId: examId);
  }

  String _examItemUrl(_ExamLocation location, String fallback) {
    if (location.courseId.isNotEmpty &&
        location.classId.isNotEmpty &&
        location.examId.isNotEmpty) {
      return Uri.parse(_examNotesUrl)
          .replace(
            queryParameters: {
              'courseId': location.courseId,
              'classId': location.classId,
              'examId': location.examId,
            },
          )
          .toString();
    }
    if (fallback.isEmpty) return '';
    try {
      return _examListUri
          .resolveUri(Uri.parse(_htmlUnescape(fallback)))
          .toString();
    } catch (_) {
      return fallback;
    }
  }

  String _decodeUrl(String raw) {
    if (!raw.startsWith('http')) return '';
    try {
      return Uri.decodeFull(raw);
    } catch (_) {
      return raw;
    }
  }

  String _hiddenValue(String html, String id) {
    final first = RegExp('id="$id"[^>]*value="([^"]*)"').firstMatch(html);
    if (first != null) return first.group(1)!;
    final second = RegExp('value="([^"]*)"[^>]*id="$id"').firstMatch(html);
    return second?.group(1) ?? '';
  }

  DateTime? _parseDeadline(String html, DateTime now) {
    final text = _stripTags(html);

    // 作答时间: 06-21 18:51 至 07-01 18:51（年份可能缺省，也可能带 2026-）
    final span = RegExp(
      r'作答时间[:：]\s*(?:(\d{4})-)?(\d{1,2})-(\d{1,2})\s+(\d{1,2}):(\d{2})'
      r'\s*至\s*(?:(\d{4})-)?(\d{1,2})-(\d{1,2})\s+(\d{1,2}):(\d{2})',
    ).firstMatch(text);
    if (span != null) {
      return _buildDate(
        year: span.group(6),
        month: span.group(7),
        day: span.group(8),
        hour: span.group(9),
        minute: span.group(10),
        today: now,
      );
    }

    // 兜底：详情页单独标注“截止时间”
    final single = RegExp(
      r'截止时间[:：]\s*(?:(\d{4})-)?(\d{1,2})-(\d{1,2})\s+(\d{1,2}):(\d{2})',
    ).firstMatch(text);
    if (single != null) {
      return _buildDate(
        year: single.group(1),
        month: single.group(2),
        day: single.group(3),
        hour: single.group(4),
        minute: single.group(5),
        today: now,
      );
    }

    // 再兜底：页面上任意“A 至 B”时间段，取 B
    final loose = RegExp(
      r'(\d{1,2})-(\d{1,2})\s+(\d{1,2}):(\d{2})\s*至\s*'
      r'(\d{1,2})-(\d{1,2})\s+(\d{1,2}):(\d{2})',
    ).firstMatch(text);
    if (loose != null) {
      return _buildDate(
        year: null,
        month: loose.group(5),
        day: loose.group(6),
        hour: loose.group(7),
        minute: loose.group(8),
        today: now,
      );
    }
    return null;
  }

  /// 解析作业详情页（mooc-ans/mooc2/work/task），规则参考 CLI 的
  /// parse_homework_detail：页面 stripTags 后形如
  /// “作业详情 实验4 题量: 1 满分: 100 作答时间: ... 智能分析 68 分”。
  HomeworkDetail _parseHomeworkDetail(
    String html,
    Homework homework,
    DateTime now,
  ) {
    final text = _stripTags(html);

    // 标题夹在最后一个“作业详情”与“题量”之间（<title> 也含该词）。
    var title = homework.title;
    final countIndex = text.indexOf('题量');
    if (countIndex >= 0) {
      final head = text.substring(0, countIndex);
      final mark = head.lastIndexOf('作业详情');
      if (mark >= 0) {
        final parsed = head.substring(mark + 4).trim();
        if (parsed.isNotEmpty) title = parsed;
      }
    }

    final countMatch = RegExp(r'题量[:：]\s*(\d+)').firstMatch(text);
    final fullScoreMatch = RegExp(r'满分[:：]\s*(\d+)').firstMatch(text);
    final scoreMatch =
        RegExp(r'智能分析\s*(\d+(?:\.\d+)?)\s*分').firstMatch(text) ??
        RegExp(r'(?:得分|总评|成绩|批阅)[:：]?\s*(\d+(?:\.\d+)?)\s*分').firstMatch(text);

    DateTime? startTime;
    DateTime? deadline;
    final span = RegExp(
      r'作答时间[:：]\s*((?:\d{4}-)?\d{1,2}-\d{1,2}\s+\d{1,2}:\d{2})'
      r'\s*至\s*((?:\d{4}-)?\d{1,2}-\d{1,2}\s+\d{1,2}:\d{2})',
    ).firstMatch(text);
    if (span != null) {
      startTime = _parseDetailTime(span.group(1), now);
      deadline = _parseDetailTime(span.group(2), now);
    }
    deadline ??= _parseDeadline(html, now);

    return HomeworkDetail(
      title: title,
      status: homework.status,
      questionCount: countMatch == null
          ? null
          : int.tryParse(countMatch.group(1)!),
      fullScore: fullScoreMatch == null
          ? null
          : int.tryParse(fullScoreMatch.group(1)!),
      startTime: startTime,
      deadline: deadline,
      score: scoreMatch?.group(1) ?? '',
    );
  }

  DateTime? _parseDetailTime(String? raw, DateTime now) {
    if (raw == null) return null;
    final match = RegExp(
      r'(?:(\d{4})-)?(\d{1,2})-(\d{1,2})\s+(\d{1,2}):(\d{2})',
    ).firstMatch(raw);
    if (match == null) return null;
    return _buildDate(
      year: match.group(1),
      month: match.group(2),
      day: match.group(3),
      hour: match.group(4),
      minute: match.group(5),
      today: now,
    );
  }

  DateTime? _buildDate({
    required String? year,
    required String? month,
    required String? day,
    required String? hour,
    required String? minute,
    required DateTime today,
  }) {
    if (month == null || day == null || hour == null || minute == null) {
      return null;
    }
    final mo = int.tryParse(month);
    final d = int.tryParse(day);
    final h = int.tryParse(hour);
    final mi = int.tryParse(minute);
    if (mo == null || d == null || h == null || mi == null) return null;
    if (mo < 1 || mo > 12 || d < 1 || d > 31) return null;
    if (h < 0 || h > 23 || mi < 0 || mi > 59) return null;

    if (year != null) {
      final y = int.tryParse(year);
      if (y == null) return null;
      final candidate = DateTime(y, mo, d, h, mi);
      if (candidate.month != mo || candidate.day != d) return null;
      return candidate;
    }
    return _nearestDateTime(mo, d, h, mi, today);
  }

  /// 详情页日期没有年份时，取与今天最接近的年份（跨年作业才不会排错）。
  DateTime? _nearestDateTime(
    int month,
    int day,
    int hour,
    int minute,
    DateTime today,
  ) {
    DateTime? best;
    for (final year in [today.year - 1, today.year, today.year + 1]) {
      final candidate = DateTime(year, month, day, hour, minute);
      if (candidate.month != month || candidate.day != day) continue;
      if (best == null ||
          candidate.difference(today).inDays.abs() <
              best.difference(today).inDays.abs()) {
        best = candidate;
      }
    }
    return best;
  }

  String _stripTags(String html) {
    var text = html.replaceAll(
      RegExp(r'<script[\s\S]*?</script>|<style[\s\S]*?</style>'),
      ' ',
    );
    text = text.replaceAll(RegExp(r'<[^>]+>'), ' ');
    text = _htmlUnescape(text);
    return text.replaceAll(RegExp(r'\s+'), ' ').trim();
  }

  String _htmlUnescape(String text) {
    var out = text
        .replaceAll('&nbsp;', ' ')
        .replaceAll('&amp;', '&')
        .replaceAll('&lt;', '<')
        .replaceAll('&gt;', '>')
        .replaceAll('&quot;', '"')
        .replaceAll('&#39;', "'")
        .replaceAll('&apos;', "'");
    out = out.replaceAllMapped(RegExp(r'&#(\d+);'), (m) {
      final code = int.tryParse(m.group(1)!);
      return code == null ? m.group(0)! : String.fromCharCode(code);
    });
    return out;
  }

  // ------------------------------------------------------------ 并发工具

  Future<void> _mapLimit<T>(
    List<T> input,
    int limit,
    Future<void> Function(T item) action,
  ) async {
    if (input.isEmpty) return;
    var index = 0;
    Future<void> worker() async {
      while (true) {
        final current = index;
        index++;
        if (current >= input.length) return;
        await action(input[current]);
      }
    }

    await Future.wait(List.generate(min(limit, input.length), (_) => worker()));
  }

  Future<List<R>> _mapLimitResult<T, R>(
    List<T> input,
    int limit,
    Future<R> Function(T item) action,
  ) async {
    if (input.isEmpty) return <R>[];
    final output = List<R?>.filled(input.length, null);
    var index = 0;
    Future<void> worker() async {
      while (true) {
        final current = index;
        index++;
        if (current >= input.length) return;
        output[current] = await action(input[current]);
      }
    }

    await Future.wait(List.generate(min(limit, input.length), (_) => worker()));
    return output.cast<R>();
  }
}
