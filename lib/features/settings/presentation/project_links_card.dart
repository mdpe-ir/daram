import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../../app/design_system/daram_widgets.dart';
import '../../../app/theme/daram_colors.dart';

class ProjectLinksCard extends StatelessWidget {
  const ProjectLinksCard({super.key, this.openLink});

  final Future<bool> Function(Uri)? openLink;
  static const _repo = 'https://github.com/mdpe-ir/daram';
  static const _links = [
    (
      LucideIcons.send,
      'کانال تلگرام',
      'خبرهای دارام و معرفی قابلیت‌های تازه',
      'https://t.me/MdDaily',
    ),
    (
      LucideIcons.star,
      'پروژه در گیت‌هاب',
      'اگر دارام به کارت اومده، به پروژه ستاره بده.',
      _repo,
    ),
    (
      LucideIcons.bug,
      'گزارش مشکل',
      'مشکل رو بدون اطلاعات شخصی و بانکی در گیت‌هاب بنویس.',
      '$_repo/issues/new',
    ),
  ];

  Future<void> _open(BuildContext context, String url) async {
    final uri = Uri.parse(url);
    try {
      final opened = openLink != null
          ? await openLink!(uri)
          : await launchUrl(uri, mode: LaunchMode.externalApplication);
      if (opened) return;
    } on Exception {
      // A browser or another URL handler might not be installed.
    }
    if (!context.mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: const Text('لینک باز نشد. می‌تونی نشانی رو کپی کنی.'),
        action: SnackBarAction(
          label: 'کپی لینک',
          onPressed: () {
            Clipboard.setData(ClipboardData(text: url));
          },
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final colors = context.daram;
    final text = Theme.of(context).textTheme;
    return DaramCard(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Material(
        type: MaterialType.transparency,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 6),
              child: Text(
                'دارام را Md Daily توسعه داده است.',
                style: text.titleMedium,
              ),
            ),
            for (final (icon, title, caption, url) in _links) ...[
              if (url != _links.first.$4)
                Divider(
                  height: 1,
                  indent: 16,
                  endIndent: 16,
                  color: colors.border,
                ),
              ListTile(
                leading: Icon(icon, size: 21, color: colors.accent),
                title: Text(title, style: text.bodyLarge),
                subtitle: Text(
                  caption,
                  style: text.bodySmall?.copyWith(color: colors.textSecondary),
                ),
                trailing: Icon(
                  LucideIcons.externalLink,
                  size: 16,
                  color: colors.textSecondary,
                ),
                onTap: () => _open(context, url),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
