import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../../../app/app_providers.dart';

import '../../../app/branding/daram_logo.dart';
import '../../../app/design_system/daram_widgets.dart';
import '../../../app/theme/daram_colors.dart';
import '../../../core/constants/app_info.dart';
import '../../../core/constants/app_version.dart';
import '../../../core/formatting/persian_formatting.dart';
import 'project_links_card.dart';

class AboutScreen extends ConsumerWidget {
  const AboutScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final colors = context.daram;
    final info = ref.watch(packageInfoProvider).value;
    final version = appVersionName(info);
    final build = appVersionCode(info);
    return Scaffold(
      backgroundColor: colors.background,
      appBar: AppBar(
        centerTitle: false,
        title: const Text('درباره دارام'),
        leading: IconButton(
          onPressed: () => Navigator.of(context).pop(),
          icon: const Icon(LucideIcons.arrowRight, size: 20),
        ),
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 14, 16, 110),
        children: [
          Center(
            child: Column(
              children: [
                const DaramMark(size: 76),
                const SizedBox(height: 14),
                Text(
                  'دارام',
                  style: Theme.of(context).textTheme.headlineMedium
                      ?.copyWith(fontWeight: FontWeight.w800),
                ),
                const SizedBox(height: 2),
                Text(
                  'DARAM · ${appVersionLabel(info)}',
                  textDirection: TextDirection.ltr,
                  style: Theme.of(context).textTheme.labelSmall
                      ?.copyWith(color: colors.textMuted, letterSpacing: 1.4),
                ),
                const SizedBox(height: 8),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 5,
                  ),
                  decoration: BoxDecoration(
                    color: colors.surfaceMuted,
                    borderRadius: BorderRadius.circular(99),
                    border: Border.all(color: colors.border),
                  ),
                  child: Text(
                    'نسخه ${PersianDigits.toPersian(version)} · '
                    'کد ساخت ${PersianDigits.toPersian(build)}',
                    style: Theme.of(context).textTheme.labelSmall
                        ?.copyWith(color: colors.textSecondary),
                  ),
                ),
                const SizedBox(height: 8),
                Text(
                  AppInfo.tagline,
                  textAlign: TextAlign.center,
                  style: Theme.of(context).textTheme.bodyMedium
                      ?.copyWith(color: colors.textSecondary),
                ),
              ],
            ),
          ),
          const SizedBox(height: 22),
          const ProjectLinksCard(),
          const SizedBox(height: 14),
          DaramCard(
            padding: const EdgeInsets.all(16),
            child: Text(
              '«امروز ۲۵۰ هزار تومن برای ناهار دادم.» همین را در گفت‌وگو بنویس تا دارام پیش‌نویس هزینه را آماده کند. مبلغ، حساب و دسته‌بندی را بررسی کن و اگر درست بود، تأییدش کن.',
              style: Theme.of(context).textTheme.bodyMedium
                  ?.copyWith(height: 1.9, color: colors.textSecondary),
            ),
          ),
          const SizedBox(height: 14),
          DaramCard(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                _AboutRow(
                  icon: LucideIcons.chartPie,
                  title: 'پولم کجا رفت؟',
                  body: 'هزینه و درآمدت را ثبت کن و پولی را که بین حساب‌هایت جابه‌جا می‌کنی جدا نگه دار. از دستیار بپرس «این ماه چقدر برای غذا خرج کردم؟» یا در گزارش‌ها سهم هر دسته را ببین.',
                ),
                const SizedBox(height: 14),
                _AboutRow(
                  icon: LucideIcons.calculator,
                  title: 'وام، دارایی و بدهی',
                  body: 'قبل از گرفتن وام، مبلغ، نرخ سود و مدت بازپرداخت را به دستیار بده تا جدول اقساط و مجموع بازپرداخت را ببینی. بعد از ثبت وام، پرداخت هر قسط را ثبت کن. دارایی‌ها، طلب‌ها و بدهی‌هایت را هم می‌توانی جداگانه پیگیری کنی.',
                ),
                const SizedBox(height: 14),
                _AboutRow(
                  icon: LucideIcons.messageSquare,
                  title: 'این برداشت برای چی بود؟',
                  body: 'در اندروید، با اجازهٔ تو دارام از پیامک‌های بانکی پیشنهاد تراکنش می‌سازد. اگر نام فروشگاه مشخص نیست، در گفت‌وگو دربارهٔ همان برداشت بپرس یا «پیشنهاد خودکار» را بزن. دستیار می‌تواند پیامک‌های همهٔ سرشماره‌ها را روی گوشی جست‌وجو کند و مبلغ و زمان برداشت را با رسید فروشگاه و نام پذیرنده در پیامک رمز پویا تطبیق دهد.',
                ),
                const SizedBox(height: 14),
                _AboutRow(
                  icon: LucideIcons.phone,
                  title: 'قبل از تأیید پیشنهاد',
                  body: 'دریافت رمز پویا به‌تنهایی نشانهٔ موفقیت خرید نیست. اگر چند خرید هم‌مبلغ داشته‌ای، ساعت خرید و نام فروشگاه را بررسی کن. می‌توانی پیشنهاد را ویرایش، تأیید یا رد کنی.',
                ),
              ],
            ),
          ),
          const SizedBox(height: 14),
          DaramCard(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                _AboutRow(
                  icon: LucideIcons.shieldCheck,
                  title: 'حریم خصوصی',
                  body: 'برای استفاده از دارام نیازی به ساخت حساب کاربری نداری. اطلاعات مالی روی دستگاهت ذخیره می‌شود. وقتی از دستیار استفاده می‌کنی، متن گفت‌وگو و اطلاعات مرتبط با درخواستت، مثل نام حساب‌ها، دسته‌بندی‌ها و جزئیات تراکنش‌ها، به سرویس هوش مصنوعی انتخابی تو فرستاده می‌شود.',
                ),
                const SizedBox(height: 14),
                _AboutRow(
                  icon: LucideIcons.phone,
                  title: 'چه چیزی از پیامک‌ها ارسال می‌شود؟',
                  body: 'جست‌وجو روی گوشی انجام می‌شود. برای تحلیل، دارام بخش‌های مرتبط پیامک‌های مالی را با پوشاندن اعداد و پیوندها به سرویس هوش مصنوعی می‌فرستد. نتیجه می‌تواند شامل سرشماره، زمان دریافت و نام فروشگاه باشد. از متن پیامک رمز پویا فقط نام پذیرنده استخراج می‌شود و خود رمز ارسال نمی‌شود.',
                ),
                const SizedBox(height: 14),
                _AboutRow(
                  icon: LucideIcons.lock,
                  title: 'کلید دسترسی به دستیار',
                  body: 'سرویس و مدل را در تنظیمات «دستیار هوشمند» انتخاب کن. دارام کلید API را در حافظهٔ امن دستگاه نگه می‌دارد و آن را در فایل پشتیبان ذخیره نمی‌کند.',
                ),
              ],
            ),
          ),
          const SizedBox(height: 14),
          DaramCard(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'منابع و مجوزها',
                  style: Theme.of(context).textTheme.titleSmall,
                ),
                const SizedBox(height: 10),
                _CreditRow(
                  label: 'قلم وزیرمتن',
                  value: 'SIL OFL 1.1 · rastikerdar/vazirmatn',
                ),
                _CreditRow(
                  label: 'لوگوی بانک‌ها',
                  value: 'CC0 1.0 · zegond/logos-per-banks',
                ),
                _CreditRow(
                  label: 'لوگوی بلوبانک',
                  value: 'CC BY-SA 4.0 · Wikimedia Commons (blubank)',
                ),
                _CreditRow(label: 'آیکون‌ها', value: 'Lucide · ISC License'),
                _CreditRow(
                  label: 'چارچوب',
                  value: 'Flutter · Dart · Drift · Riverpod',
                ),
                _CreditRow(
                  label: 'دارام و هویت بصری',
                  value: 'طراحی اختصاصی این پروژه',
                ),
              ],
            ),
          ),
          const SizedBox(height: 14),
          OutlinedButton.icon(
            onPressed: () => showLicensePage(
              context: context,
              applicationName: 'دارام',
              applicationVersion: appVersionLabel(info),
              applicationIcon: const Padding(
                padding: EdgeInsets.all(8),
                child: DaramMark(size: 48),
              ),
            ),
            icon: const Icon(LucideIcons.fileText, size: 16),
            label: const Text('مجوزهای نرم‌افزاری'),
          ),
          const SizedBox(height: 20),
          Center(
            child: Text(
              AppInfo.taglineEn,
              textDirection: TextDirection.ltr,
              style: Theme.of(context).textTheme.labelSmall
                  ?.copyWith(color: colors.textMuted, letterSpacing: 0.4),
            ),
          ),
        ],
      ),
    );
  }
}

class _AboutRow extends StatelessWidget {
  const _AboutRow({
    required this.icon,
    required this.title,
    required this.body,
  });

  final IconData icon;
  final String title;
  final String body;

  @override
  Widget build(BuildContext context) {
    final colors = context.daram;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Container(
          width: 32,
          height: 32,
          decoration: BoxDecoration(
            color: colors.surfaceMuted,
            borderRadius: BorderRadius.circular(10),
          ),
          child: Icon(icon, size: 16, color: colors.accent),
        ),
        const SizedBox(width: 10),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(title, style: Theme.of(context).textTheme.titleSmall),
              const SizedBox(height: 2),
              Text(
                body,
                style: Theme.of(context).textTheme.bodySmall
                    ?.copyWith(color: colors.textSecondary, height: 1.8),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

class _CreditRow extends StatelessWidget {
  const _CreditRow({required this.label, required this.value});

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    final colors = context.daram;
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 110,
            child: Text(
              label,
              style: Theme.of(context).textTheme.bodySmall
                  ?.copyWith(color: colors.textMuted),
            ),
          ),
          Expanded(
            child: Text(
              value,
              style: Theme.of(context).textTheme.labelSmall
                  ?.copyWith(color: colors.textSecondary),
            ),
          ),
        ],
      ),
    );
  }
}
