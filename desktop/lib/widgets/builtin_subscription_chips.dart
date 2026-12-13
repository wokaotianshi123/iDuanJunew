import 'package:material_ui/material_ui.dart';
import '../core/builtin_subscriptions.dart';
import '../theme/idj_theme.dart';

/// 内置推荐订阅的快捷导入区。
///
/// 五个地址硬编码在 `core/builtin_subscriptions.dart`，点一下等于把地址填进
/// 输入框再按「立即导入」——走的是完全相同的 `compat.import` 路径，所以这里
/// 不判格式、不做特殊处理，只负责省掉一次复制粘贴。
///
/// 导入弹窗（`AddPluginOrCmsDialog`）与首页快速导入面板共用这一个组件，
/// 放独立文件是为了让首页不必引入整个对话框文件。
class BuiltinSubscriptionChips extends StatelessWidget {
  /// 是否有导入正在进行（其余按钮此时置灰）。
  final bool busy;

  /// 正在导入的那一条（按钮上显示转圈）。
  final String? activeUrl;

  final Future<void> Function(BuiltinSubscription sub) onPick;

  /// 紧凑模式：首页面板空间小，省掉标题行。
  final bool compact;

  const BuiltinSubscriptionChips({
    super.key,
    required this.busy,
    required this.activeUrl,
    required this.onPick,
    this.compact = false,
  });

  IconData _iconFor(String kind) {
    if (kind.contains('py')) return Icons.code_rounded;
    if (kind.contains('js')) return Icons.javascript_rounded;
    if (kind.contains('XBPQ')) return Icons.travel_explore_rounded;
    if (kind.contains('模块')) return Icons.extension_rounded;
    return Icons.dns_rounded;
  }

  @override
  Widget build(BuildContext context) {
    final c = context.idj;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (!compact) ...[
          Row(
            children: [
              Icon(Icons.auto_awesome_rounded, size: 14, color: c.accent),
              const SizedBox(width: 6),
              Text(
                '推荐订阅 · 点一下直接导入',
                style: TextStyle(
                  color: c.text,
                  fontSize: 12.5,
                  fontWeight: FontWeight.w700,
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  '五个来源已逐个实测可用',
                  style: TextStyle(color: c.tertiary, fontSize: 11),
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
        ],
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            for (final sub in kBuiltinSubscriptions) _chip(c, sub),
          ],
        ),
      ],
    );
  }

  Widget _chip(IdjColors c, BuiltinSubscription sub) {
    final isActive = activeUrl == sub.url;
    final disabled = busy && !isActive;
    final fg = disabled ? c.tertiary : c.accent;
    return Tooltip(
      message: '${sub.hint}\n${sub.url}',
      waitDuration: const Duration(milliseconds: 400),
      child: InkWell(
        onTap: disabled ? null : () => onPick(sub),
        borderRadius: BorderRadius.circular(999),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 6),
          decoration: BoxDecoration(
            color: isActive ? c.accentSoft : c.surface,
            borderRadius: BorderRadius.circular(999),
            border: Border.all(
              color: isActive ? c.accent : c.hairline,
              width: isActive ? 1.4 : 1,
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (isActive)
                SizedBox(
                  width: 12,
                  height: 12,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    valueColor: AlwaysStoppedAnimation<Color>(c.accent),
                  ),
                )
              else
                Icon(_iconFor(sub.kind), size: 14, color: fg),
              const SizedBox(width: 6),
              Text(
                sub.label,
                style: TextStyle(
                  color: disabled ? c.tertiary : c.text,
                  fontSize: 12,
                  fontWeight: FontWeight.w700,
                ),
              ),
              const SizedBox(width: 6),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                decoration: BoxDecoration(
                  color: isActive ? c.accent : c.hairline,
                  borderRadius: BorderRadius.circular(6),
                ),
                child: Text(
                  sub.kind,
                  style: TextStyle(
                    color: isActive ? c.onAccent : c.secondary,
                    fontSize: 9.5,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
