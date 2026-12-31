import 'package:flutter/material.dart';

import '../../../app/theme/daram_colors.dart';
import '../../../core/formatting/persian_formatting.dart';

/// One disclosure for provider-supplied thinking and user-facing tool labels.
class ChatActivity extends StatefulWidget {
  const ChatActivity({
    super.key,
    this.live = false,
    this.status,
    this.thinking = '',
    this.steps = const [],
  });

  final bool live;
  final String? status;
  final String thinking;
  final List<String> steps;

  @override
  State<ChatActivity> createState() => _ChatActivityState();
}

class _ChatActivityState extends State<ChatActivity> {
  bool _expanded = false;

  bool _failed(String step) => step.endsWith(': ناموفق');

  @override
  Widget build(BuildContext context) {
    final colors = context.daram;
    final steps = widget.steps;
    final count = steps.length;
    final failures = steps.where(_failed).length;
    final hasThinking = widget.thinking.trim().isNotEmpty;
    final canExpand = count > 0 || hasThinking;
    final expanded = _expanded && canExpand;
    final summary = count == 0
        ? 'روند بررسی'
        : PersianDigits.toPersian(
            failures == 0
                ? '$count مرحله انجام شد'
                : '$count مرحله، $failures ناموفق',
          );
    final title = widget.live ? widget.status ?? 'در حال فکر کردن…' : summary;
    final reduced = MediaQuery.disableAnimationsOf(context);
    final duration = reduced
        ? Duration.zero
        : const Duration(milliseconds: 180);
    final tint = widget.live
        ? colors.accent
        : failures > 0
        ? colors.expense
        : colors.textSecondary;
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Material(
        color: expanded ? colors.surfaceMuted : Colors.transparent,
        borderRadius: BorderRadius.circular(16),
        clipBehavior: Clip.antiAlias,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.end,
          children: [
            Semantics(
              liveRegion: widget.live,
              expanded: canExpand ? expanded : null,
              button: canExpand,
              child: InkWell(
                onTap: canExpand
                    ? () => setState(() => _expanded = !expanded)
                    : null,
                child: ConstrainedBox(
                  constraints: const BoxConstraints(minHeight: 48),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 6,
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        if (widget.live && !reduced)
                          SizedBox.square(
                            dimension: 16,
                            child: CircularProgressIndicator(
                              strokeWidth: 2,
                              color: tint,
                              backgroundColor: colors.accentSoft,
                            ),
                          )
                        else
                          Icon(
                            failures > 0
                                ? Icons.error_outline
                                : Icons.auto_awesome_outlined,
                            size: 18,
                            color: tint,
                          ),
                        const SizedBox(width: 9),
                        Flexible(
                          child: Text(
                            title,
                            style: context.texts.labelLarge?.copyWith(
                              color: colors.textPrimary,
                              height: 1.6,
                            ),
                          ),
                        ),
                        if (canExpand) ...[
                          const SizedBox(width: 6),
                          AnimatedRotation(
                            turns: expanded ? .5 : 0,
                            duration: duration,
                            child: Icon(
                              Icons.keyboard_arrow_down_rounded,
                              size: 20,
                              color: colors.textSecondary,
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
              ),
            ),
            AnimatedSize(
              alignment: Alignment.topCenter,
              duration: duration,
              curve: Curves.easeOut,
              child: !expanded
                  ? const SizedBox.shrink()
                  : ConstrainedBox(
                      constraints: BoxConstraints(
                        maxHeight: MediaQuery.sizeOf(context).height * .38,
                      ),
                      child: ListView.builder(
                        primary: false,
                        shrinkWrap: true,
                        padding: const EdgeInsets.fromLTRB(14, 0, 14, 12),
                        itemCount: count + (hasThinking ? 1 : 0),
                        itemBuilder: (context, index) {
                          if (index == count) {
                            return Padding(
                              padding: const EdgeInsets.only(top: 8),
                              child: SelectableText(
                                widget.thinking,
                                style: context.texts.bodyMedium?.copyWith(
                                  height: 1.8,
                                  color: colors.textSecondary,
                                ),
                              ),
                            );
                          }
                          final step = steps[index];
                          final failed = _failed(step);
                          return Padding(
                            padding: const EdgeInsets.symmetric(vertical: 5),
                            child: Row(
                              children: [
                                Icon(
                                  failed
                                      ? Icons.error_outline
                                      : Icons.check_circle_outline,
                                  size: 16,
                                  color: failed
                                      ? colors.expense
                                      : colors.income,
                                ),
                                const SizedBox(width: 8),
                                Expanded(
                                  child: Text(
                                    step,
                                    style: context.texts.bodyMedium?.copyWith(
                                      color: colors.textSecondary,
                                      height: 1.6,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          );
                        },
                      ),
                    ),
            ),
          ],
        ),
      ),
    );
  }
}
