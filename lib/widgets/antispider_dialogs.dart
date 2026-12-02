import 'package:flutter/foundation.dart';
import 'package:flutter_miuix/miuix.dart';
// ignore: deprecated_member_use
import 'package:flutter/material.dart'
    as flutter_material
    show DefaultMaterialLocalizations, Material, MaterialType;
import 'package:material_ui/material_ui.dart';

/// 弹出学习通图片验证码输入框。
///
/// [loadImage] 重新取一张验证码图，[onSubmit] 提交用户输入的内容；
/// 返回 true 表示验证通过，取消或失败返回 false。
Future<bool> showAntispiderCaptchaDialog(
  BuildContext context, {
  required Future<Uint8List?> Function() loadImage,
  required Future<bool> Function(String code) onSubmit,
}) async {
  final result = await showDialog<bool>(
    context: context,
    barrierDismissible: false,
    builder: (_) =>
        _AntispiderCaptchaDialog(loadImage: loadImage, onSubmit: onSubmit),
  );
  return result ?? false;
}

class _AntispiderCaptchaDialog extends StatefulWidget {
  const _AntispiderCaptchaDialog({
    required this.loadImage,
    required this.onSubmit,
  });

  final Future<Uint8List?> Function() loadImage;
  final Future<bool> Function(String code) onSubmit;

  @override
  State<_AntispiderCaptchaDialog> createState() =>
      _AntispiderCaptchaDialogState();
}

class _AntispiderCaptchaDialogState extends State<_AntispiderCaptchaDialog> {
  final TextEditingController _controller = TextEditingController();
  Uint8List? _image;
  bool _loading = true;
  bool _submitting = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    final bytes = await widget.loadImage();
    if (!mounted) return;
    setState(() {
      _image = bytes;
      _loading = false;
      _error = bytes == null ? '验证码图片加载失败，请重试' : null;
    });
  }

  Future<void> _submit() async {
    if (_submitting) return;
    final code = _controller.text.trim();
    if (code.isEmpty) {
      setState(() => _error = '请输入图片中的验证码');
      return;
    }
    setState(() {
      _submitting = true;
      _error = null;
    });
    final ok = await widget.onSubmit(code);
    if (!mounted) return;
    if (ok) {
      Navigator.of(context).pop(true);
      return;
    }
    _controller.clear();
    setState(() {
      _submitting = false;
      _error = '验证码不正确或已过期，请重新输入';
    });
    await _load();
  }

  @override
  Widget build(BuildContext context) {
    final theme = MiuixTheme.of(context);
    return Dialog(
      backgroundColor: Colors.transparent,
      insetPadding: const EdgeInsets.symmetric(horizontal: 28, vertical: 24),
      // flutter_miuix 的 MiuixTextField 内部是 Flutter 自带 TextField，需要
      // flutter/material 的 Material 祖先与 MaterialLocalizations；
      // material_ui 的同名类属于另一套类型，无法满足该检查。
      child: Localizations.override(
        context: context,
        delegates: const [
          flutter_material.DefaultMaterialLocalizations.delegate,
        ],
        child: flutter_material.Material(
          type: flutter_material.MaterialType.transparency,
          child: MiuixSurface(
            cornerRadius: 24,
            color: theme.colors.background,
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(22, 22, 22, 16),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  MiuixText(
                    '学习通需要验证',
                    style: theme.textStyles.title4.copyWith(
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  const SizedBox(height: 6),
                  MiuixText(
                    '输入图片中的验证码（字母不区分大小写），验证通过后自动继续',
                    style: theme.textStyles.footnote2.copyWith(height: 1.4),
                    color: theme.colors.onSurfaceVariantSummary,
                  ),
                  const SizedBox(height: 16),
                  Row(
                    children: [
                      Expanded(
                        child: Container(
                          height: 64,
                          decoration: BoxDecoration(
                            color: Colors.white,
                            borderRadius: BorderRadius.circular(10),
                            border: Border.all(color: theme.colors.dividerLine),
                          ),
                          clipBehavior: Clip.antiAlias,
                          alignment: Alignment.center,
                          child: _loading
                              ? const MiuixCircularProgressIndicator(
                                  size: 20,
                                  strokeWidth: 2,
                                )
                              : _image == null
                              ? MiuixText(
                                  '加载失败',
                                  style: theme.textStyles.footnote2,
                                  color: theme.colors.onSurfaceVariantSummary,
                                )
                              : GestureDetector(
                                  onTap: _loading ? null : _load,
                                  child: Image.memory(
                                    _image!,
                                    height: 56,
                                    fit: BoxFit.contain,
                                    gaplessPlayback: true,
                                  ),
                                ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      MiuixTextButton(
                        '换一张',
                        onPressed: _loading || _submitting ? null : _load,
                        minWidth: 0,
                        minHeight: 40,
                        insideMargin: const EdgeInsets.symmetric(horizontal: 8),
                        textStyle: theme.textStyles.footnote1,
                      ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  MiuixTextField(
                    controller: _controller,
                    label: '验证码',
                    singleLine: true,
                    autofocus: true,
                    keyboardType: TextInputType.text,
                    textInputAction: TextInputAction.done,
                    onSubmitted: (_) => _submit(),
                    insideMargin: const EdgeInsets.all(14),
                  ),
                  if (_error != null) ...[
                    const SizedBox(height: 10),
                    MiuixText(
                      _error!,
                      style: theme.textStyles.footnote2.copyWith(height: 1.4),
                      color: theme.colors.error,
                    ),
                  ],
                  const SizedBox(height: 18),
                  Row(
                    children: [
                      Expanded(
                        child: MiuixTextButton(
                          '取消',
                          onPressed: _submitting
                              ? null
                              : () => Navigator.of(context).pop(false),
                          minHeight: 46,
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        flex: 2,
                        child: MiuixButton(
                          onPressed: _submitting ? null : _submit,
                          minHeight: 46,
                          colors: MiuixButtonDefaults.buttonColorsPrimary(
                            context,
                          ),
                          child: MiuixText(_submitting ? '校验中…' : '确定'),
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 批量补全截止时间的进度状态。
class DeadlineBatchProgress {
  final int done;
  final int total;
  final String title;
  final bool waitingVerify;
  final bool stopping;

  const DeadlineBatchProgress({
    required this.done,
    required this.total,
    this.title = '',
    this.waitingVerify = false,
    this.stopping = false,
  });
}

/// 显示批量补全的进度弹窗；点取消会回调 [onCancel]，由调用方收尾后关闭。
Future<void> showDeadlineBatchDialog(
  BuildContext context, {
  required ValueListenable<DeadlineBatchProgress> progress,
  required VoidCallback onCancel,
}) {
  return showDialog<void>(
    context: context,
    barrierDismissible: false,
    builder: (_) =>
        _DeadlineBatchDialog(progress: progress, onCancel: onCancel),
  );
}

class _DeadlineBatchDialog extends StatelessWidget {
  const _DeadlineBatchDialog({required this.progress, required this.onCancel});

  final ValueListenable<DeadlineBatchProgress> progress;
  final VoidCallback onCancel;

  @override
  Widget build(BuildContext context) {
    final theme = MiuixTheme.of(context);
    return PopScope(
      canPop: false,
      child: Dialog(
        backgroundColor: Colors.transparent,
        insetPadding: const EdgeInsets.symmetric(horizontal: 32, vertical: 24),
        child: MiuixSurface(
          cornerRadius: 24,
          color: theme.colors.background,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(22, 22, 22, 16),
            child: ValueListenableBuilder<DeadlineBatchProgress>(
              valueListenable: progress,
              builder: (context, value, _) {
                final ratio = value.total == 0 ? 0.0 : value.done / value.total;
                return Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    MiuixText(
                      '补全截止时间',
                      style: theme.textStyles.title4.copyWith(
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    const SizedBox(height: 8),
                    MiuixText(
                      value.waitingVerify
                          ? '等待输入验证码，完成后自动继续'
                          : '已读取 ${value.done} / ${value.total}',
                      style: theme.textStyles.footnote1,
                      color: theme.colors.onSurfaceVariantSummary,
                    ),
                    if (value.title.isNotEmpty) ...[
                      const SizedBox(height: 4),
                      MiuixText(
                        value.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textStyles.footnote2,
                        color: theme.colors.onSurfaceVariantSummary,
                      ),
                    ],
                    const SizedBox(height: 14),
                    MiuixLinearProgressIndicator(progress: ratio),
                    const SizedBox(height: 14),
                    MiuixText(
                      '遇到验证码会暂停，输入后自动继续',
                      style: theme.textStyles.footnote2,
                      color: theme.colors.onSurfaceVariantSummary,
                    ),
                    const SizedBox(height: 16),
                    MiuixTextButton(
                      value.stopping ? '正在停止…' : '取消',
                      onPressed: value.stopping ? null : onCancel,
                      minHeight: 44,
                    ),
                  ],
                );
              },
            ),
          ),
        ),
      ),
    );
  }
}
