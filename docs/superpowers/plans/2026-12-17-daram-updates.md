# Daram Updates Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** چهار قابلیت/اصلاح را پیاده کند: پیشنهاد خودکار پیامک بر پایهٔ سابقه، دکمهٔ حداکثر مبلغ، ثبت بخشودگی با سابقه، و کانتکست کامل‌تر و بدون تداخل برای پاسخ/انتخاب/تاریخچهٔ چت.

**Architecture:** بخشودگی با ستون `kind` روی `obligation_payments` و مهاجرت نسخهٔ ۸ اضافه می‌شود. پیشنهاد خودکار پیامک یک سرویس مستقل کنار `SmsAiClassifier` است که فقط قالب پوشانده‌شده و خلاصهٔ سابقه را به مدل می‌فرستد و با `updateDraft` پیشنهاد را به‌روزرسانی می‌کند. کانتکست چت با ذخیرهٔ خلاصه‌های ساخت‌یافته در `metadata` پیام‌ها و رندر آن‌ها در تاریخچهٔ ارسالی به مدل حفظ می‌شود.

**Tech Stack:** Flutter، Riverpod، Drift 2.35، build_runner، providerهای AI موجود (`AIProvider`/`AIConfig`)، ابزارهای bundled `assets/ai/tools/*.json`.

**Spec:** `docs/superpowers/specs/2026-12-17-daram-updates-design.md`

## Global Constraints

- این مخزن از قبل تغییرات uncommitted دارد. هیچ commit جدیدی نسازید و فایل‌های نامرتبط را stage نکنید؛ پایان هر تسک با اجرای تست‌های مرتبط تأیید می‌شود.
- نسخهٔ دیتابیس `schemaVersion => 8` است؛ مهاجرت‌ها باید هم دیتابیس تازه و هم نسخه‌های ۴ تا ۷ را پشتیبانی کنند و اگر ستون `kind` از قبل وجود دارد دوباره اضافه نشود.
- متن فارسی رابط کاربری با ZWNJ و ارقام فارسی مطابق سبک فعلی پروژه نوشته شود؛ نام شناسه‌ها و کلیدهای دیتابیس لاتین بماند.
- درخواست‌های AI برای پیشنهاد خودکار فقط قالب پوشانده‌شده (`[n0]`/`[link]`) و خلاصه‌های محلی بفرستند، نه متن خام حاوی شماره کارت/مبلغ.
- تغییرات مبلغ/حساب/تاریخ پیشنهاد پیامکی در پیشنهاد خودکار نباید دست بخورد؛ فقط `type`، دسته و توضیح.
- در صورت نبود تنظیمات هوش مصنوعی، پیام روشن فارسی نشان داده شود و هیچ درخواست شبکه‌ای ارسال نشود.
- برای فیلدهای بخشودگی/پرداخت در یک تراکنش دیتابیس، مجموع نباید از مانده بیشتر شود؛ ثبت نیمه‌کاره ممنوع است.
- تمام تست‌های موجود باید سبز بمانند و `flutter analyze` خطای تازه نداشته باشد.

## Review Focus

- مهاجرت از دیتابیس تازه‌ساخته‌شده در `from < 4` که جدول `obligation_payments` را با ستون `kind` می‌سازد: تلاش دوباره برای `addColumn` نباید رخ دهد.
- رکوردهای بخشودگی دارایی‌محور (`amount_rial IS NULL`) و ریالی (`quantity_micros IS NULL`): پرس‌وجوی مانده و اعتبارسنجی نباید روی مقدار null خطا بدهد.
- بازگردانی پشتیبان قدیمی که ستون `kind` ندارد: باید بدون خطا و با پیش‌فرض `payment` بازیابی شود.
- پاسخ خودکار وقتی مدل JSON نامعتبر/دستهٔ نامرتبط/توضیح غیرمجاز برگرداند یا AI تنظیم نشده باشد: نباید پیش‌نویس فعلی خراب شود و باید پیام خطای روشن بدهد.
- تاریخچهٔ چت با پیام‌های قدیمی بدون کلیدهای snapshot یا پیام‌های هم‌نقش پشت‌سرهم: باید با رفتار قدیمی سازگار بماند و همهٔ providerها ورودی معتبر بگیرند.

---

### Task 1: مدل داده و مخزن بخشودگی + مهاجرت و پشتیبان‌گیری

**Files:**
- Modify: `lib/data/database/tables/portfolio_tables.dart`
- Modify: `lib/data/database/app_database.dart`
- Regenerate: `lib/data/database/app_database.g.dart`
- Modify: `lib/features/obligations/domain/obligation.dart`
- Modify: `lib/features/obligations/data/obligation_repository.dart`
- Modify: `lib/features/settings/data/export_service.dart`
- Test: `test/unit/obligation_repository_test.dart`, `test/unit/export_test.dart`

**Interfaces:**
- Consumes: جدول‌های فعلی `Obligations` و `ObligationPayments` و الگوی `_withPaid()`.
- Produces: ستون `kind` روی `ObligationPaymentRow`؛ فیلدهای `Obligation.forgiven` و `Obligation.forgivenQuantityMicros`؛ متدهای مخزن:
  - `Future<void> recordPayment(String id, {Rial? payment, Rial? forgiveness, required CalendarDate date})`
  - `Future<void> recordAssetPayment(String id, {AssetQuantity? payment, AssetQuantity? forgiveness, required CalendarDate date})`
  - `addPayment`/`addForgiveness` و `addAssetPayment`/`addAssetForgiveness` به‌عنوان wrapper.

- [ ] **Step 1: تست شکست‌خوردهٔ بخشودگی بنویس**
  در `test/unit/obligation_repository_test.dart` تستی با نام `records forgiveness alongside payments and keeps history` اضافه کنید: بدهی ۷۵ میلیون ریالی بسازید، `recordPayment(id, payment: Rial.fromToman(70000000), forgiveness: Rial.fromToman(5000000), date: day)` را صدا بزنید، انتظار `paid == Rial.fromToman(70000000)`، `forgiven == Rial.fromToman(5000000)`، `remaining == Rial.zero`، `isSettled == true` و دو ردیف در `watchPayments` با `kind`های `'payment'` و `'forgiveness'` داشته باشید. سپس ردیف بخشودگی را حذف کنید و انتظار `remaining == Rial.fromToman(5000000)` و `isSettled == false` داشته باشید. همچنین درخواست مجموع بیشتر از مانده باید `ValidationException` بدهد و بخشودگی فقط با مقدار ریالی خودش قابل ثبت باشد.
  تست دارایی‌محور هم اضافه کنید: طلب ۱۰۰ دلاری، بخشودگی ۲۰ دلاری، مانده ۸۰ دلار، و تلاش ثبت بخشودگی بیشتر از مانده رد شود.
- [ ] **Step 2: تست شکست‌خوردهٔ مهاجرت و پشتیبان‌بینی بنویس**
  در همان فایل تست مهاجرت v7 را اضافه کنید: دیتابیس با جدول قدیمی `obligation_payments` بدون ستون `kind` و `PRAGMA user_version = 7` بسازید، دوباره باز کنید، رکورد قدیمی باید `kind == 'payment'` داشته باشد و ثبت بخشودگی جدید کار کند. در `test/unit/export_test.dart` در تست round-trip یک بخشودگی روی بدهی اضافه کنید و بعد از restore هم `remaining` صحیح و هم وجود ردیف `kind == 'forgiveness'` را بررسی کنید؛ همچنین نسخه‌ای از فایل پشتیبان را که در ردیف‌های `obligation_payments` کلید `kind` ندارد بازیابی کنید و انتظار پیش‌فرض `payment` را داشته باشید.
- [ ] **Step 3: تست‌ها را اجرا کن و شکست را ببین**
  `flutter test test/unit/obligation_repository_test.dart test/unit/export_test.dart` باید به خاطر نبود `kind`/`forgiven`/`recordPayment` شکست بخورد.
- [ ] **Step 4: اسکیمای دیتابیس و مهاجرت را پیاده کن**
  در `ObligationPayments` ستون `TextColumn get kind => text().withDefault(const Constant('payment'))();` را اضافه کنید. در `app_database.dart` نسخه را `8` کنید و در `onUpgrade` بعد از بلوک نسخهٔ ۷:
  ```dart
  if (from < 8) {
    final columns = await customSelect(
      'PRAGMA table_info(obligation_payments)',
    ).get();
    final hasKind = columns.any(
      (row) => row.read<String>('name') == 'kind',
    );
    if (!hasKind) {
      await migrator.addColumn(obligationPayments, obligationPayments.kind);
    }
  }
  ```
  سپس `dart run build_runner build --delete-conflicting-outputs` را اجرا کنید تا `app_database.g.dart` به‌روز شود.
- [ ] **Step 5: دامنه و مخزن را پیاده کن**
  در `Obligation` فیلدهای `final Rial forgiven;` (پیش‌فرض `Rial.zero`) و `final int forgivenQuantityMicros;` (پیش‌فرض `0`) را اضافه کنید و `remaining` را `amount - paid - forgiven` و `remainingQuantityMicros` را `total - paidQuantityMicros - forgivenQuantityMicros` (حداقل صفر) کنید. `paid`/`paidQuantity` فقط پرداخت‌های واقعی را نشان دهند.
  در `ObligationRepository` جمع‌ها را با فیلتر نوع حساب کنید:
  ```dart
  late final Expression<int> _paidRial = _db.obligationPayments.amountRial
      .sum(filter: _db.obligationPayments.kind.equals('payment'));
  late final Expression<int> _forgivenRial = _db.obligationPayments.amountRial
      .sum(filter: _db.obligationPayments.kind.equals('forgiveness'));
  ```
  و همین الگو برای `quantityMicros`. `_map` هر دو مقدار را بخواند. اعتبارسنجی‌های قفل نوع/ارز، کاهش مبلغ کل و حداقل مقدار کل را روی `paid + forgiven` و `paidQuantityMicros + forgivenQuantityMicros` اعمال کنید. `recordPayment`/`recordAssetPayment` را با یک تراکنش دیتابیس پیاده کنید که فقط ردیف‌های غیرnull و مثبت را با `kind` مناسب و شناسهٔ uuid جدا درج می‌کند، mismatch ریالی/دارایی و صفر بودن هر دو را رد می‌کند و مجموع را با مانده می‌سنجد. wrapperهای قدیمی را روی همین متدها نگه دارید.
- [ ] **Step 6: پشتیبان‌گیری را به‌روزرسانی کن**
  در `ExportService` به `_allowedColumns['obligation_payments']` کلید `'kind'` را اضافه کنید. در `_validatePortfolio` مقدار `kind` را (اگر بود) فقط از `payment`/`forgiveness` بپذیرید و کسر مانده را برای هر دو نوع اعمال کنید؛ ردیف بدون `kind` را به‌عنوان `payment` در نظر بگیرید.
- [ ] **Step 7: تست‌ها را اجرا کن**
  `flutter test test/unit/obligation_repository_test.dart test/unit/export_test.dart test/unit/assets_migration_test.dart` باید سبز باشد.
- [ ] **Step 8: تأیید بدون commit**
  تغیيرات همین تسک را با `git diff --stat` مرور کنید؛ commit نزنید چون درخت کاری از قبل تغییرات uncommitted دارد.

---

### Task 2: رابط کاربری پرداخت: دکمهٔ «حداکثر مبلغ» و بخشودگی + تاریخچه

**Files:**
- Modify: `lib/features/obligations/presentation/obligations_section.dart`
- Modify: `test/widget/navigation_test.dart`
- Test: `test/widget/obligation_forgiveness_test.dart` (جدید)

**Interfaces:**
- Consumes: `ObligationRepository.recordPayment` و `recordAssetPayment` از Task 1؛ `Obligation.forgiven` و `forgivenQuantityMicros`.
- Produces: دکمهٔ `'حداکثر مبلغ'` و فیلد `'بخشودگی یا تخفیف (اختیاری)'` در `_PaymentEditor`؛ ردیف‌های تاریخچه با برچسب `'بخشودگی'`؛ قفل ویرایش شامل بخشودگی.

- [ ] **Step 1: تست ویجت را بنویس/به‌روزرسانی کن**
  در `test/widget/navigation_test.dart` جای تپ روی `'واردکردن کل مانده'` از `'حداکثر مبلغ'` استفاده کنید. در `test/widget/obligation_forgiveness_test.dart` تستی بسازید که `ObligationsSection` را با یک بدهی ۷۵ میلیون تومانی seed کند، شیت `'پرداخت‌ها'` را باز کند، `'ثبت پرداخت'` بزند، در فیلد پرداخت `۷۰۰۰۰۰۰۰` و در فیلد `'بخشودگی یا تخفیف (اختیاری)'` `۵۰۰۰۰۰۰` وارد کند، ذخیره کند و بعد انتظار متن `'تسویه شده'` و در تاریخچه وجود برچسب `'بخشودگی'` را داشته باشد. تست دوم برای دکمهٔ حداکثر مبلغ: بدهی ۱۰ میلیون تومانی، بخشودگی ۲ میلیون تومان را وارد کنید، روی `'حداکثر مبلغ'` بزنید و متن فیلد پرداخت باید معادل ۸ میلیون تومان پر شود.
- [ ] **Step 2: تست‌ها را اجرا کن و شکست را ببین**
  `flutter test test/widget/navigation_test.dart test/widget/obligation_forgiveness_test.dart` باید به خاطر نبود متن دکمه/فیلد شکست بخورد.
- [ ] **Step 3: `_PaymentEditor` را به‌روزرسانی کن**
  یک `TextEditingController` و `Rial?` برای بخشودگی اضافه کنید (و dispose). برای موارد ریالی `AmountField` با `label: 'بخشودگی یا تخفیف (اختیاری)'` و برای دارایی‌محور فیلد متنی با همان برچسب و inputFormatters فعلی. دکمهٔ متنی قبلی را با `OutlinedButton.icon(icon: Icon(LucideIcons.chevronsUp, size: 16), label: Text('حداکثر مبلغ'))` عوض کنید؛ `_fillMax` برای ریالی `remaining - forgiveness` (حداقل صفر) و برای دارایی `remainingQuantityMicros - forgivenessMicros` (حداقل صفر) را در فیلد پرداخت بنویسد. در `onSave` مقادیر خالی/صفر را null در نظر بگیرید، مقدار نامعتبر دارایی را با `ValidationException` رد کنید و `recordPayment`/`recordAssetPayment` را با `payment` و `forgiveness` صدا بزنید.
- [ ] **Step 4: تاریخچه و قفل ویرایش را به‌روزرسانی کن**
  در `_PaymentHistory` برای هر `ObligationPaymentRow` بر اساس `kind == 'forgiveness'` آیکون/برچسب `'بخشودگی'` و برای بقیه `'پرداخت'`/`'دریافت'` نشان بدهید، tooltip و متن تأیید حذف را متناسب کن (`'حذف بخشودگی'`/`'مبلغ این بخشودگی به مانده برمی‌گردد.'`) و در صورت `forgiven > 0` یا بخشودگی دارایی خط خلاصهٔ بخشودگی را زیر مانده اضافه کنید. در `_ObligationEditorState._hasPayments` و هر جا قفل تغییر واحد هست، `forgiven` و `forgivenQuantityMicros` را هم لحاظ کنید.
- [ ] **Step 5: تست‌ها را اجرا کن**
  `flutter test test/widget/navigation_test.dart test/widget/obligation_forgiveness_test.dart test/unit/obligation_repository_test.dart` باید سبز باشد. در صورت overflow یا نیاز به scroll در تست ویجت، `ensureVisible` را مثل تست‌های موجود اضافه کنید.
- [ ] **Step 6: تأیید بدون commit**

---

### Task 3: پشتیبانی بخشودگی در ابزار چت `manage_obligation`

**Files:**
- Modify: `assets/ai/tools/manage_obligation.json`
- Modify: `lib/features/ai/data/tool_executor.dart`
- Modify: `lib/features/chat/data/confirmation_service.dart`
- Modify: `lib/features/chat/presentation/pending_action_card.dart`
- Modify: `assets/ai/system_prompt_fa.md`
- Test: `test/unit/tool_executor_test.dart`, `test/unit/confirmation_undo_test.dart`

**Interfaces:**
- Consumes: `recordPayment`/`recordAssetPayment` و فیلدهای `Obligation.forgiven`.
- Produces: فیلدهای اختیاری `forgiveness_amount`/`forgiveness_quantity` در `manage_obligation` action `add_payment`؛ فیلدهای canonical پِیلود `forgivenessRial`/`forgivenessQuantityMicros`؛ برچسب‌های نمایش `'بخشودگی'`.

- [ ] **Step 1: تست‌های شکست‌خورده بنویس**
  در `test/unit/tool_executor_test.dart` تستی اضافه کنید که با بدهی ۷۵ میلیون تومانی، `manage_obligation` با `action: 'add_payment'`، `payment_amount: 70000000`، `amount_unit: 'toman'`، `forgiveness_amount: 5000000` اجرا شود؛ انتظار fields شامل `amountRial == 700000000` و `forgivenessRial == 50000000` و summary شامل «بخشودگی» باشد. تست «بخشودگی تنها» بدون `payment_amount` هم باید پیش‌نویس بسازد. در `test/unit/confirmation_undo_test.dart` تست confirm همان پیش‌نویس را اضافه کنید و بعد از confirm انتظار `paid == 70M`، `forgiven == 5M`، `remaining == zero` و دو ردیف تاریخچه با kindهای درست داشته باشید.
- [ ] **Step 2: تست‌ها را اجرا کن و شکست را ببین**
  `flutter test test/unit/tool_executor_test.dart test/unit/confirmation_undo_test.dart` باید شکست بخورد.
- [ ] **Step 3: اسکیمای ابزار و executor را پیاده کن**
  در JSON دو پراپرتی اختیاری عددی با حداقل صفر اضافه و توضیح `add_payment` را به‌روزرسانی کنید. در `ToolExecutor._buildManagedObligation` بخش `add_payment` را طوری تغییر دهید که برای دارایی `payment_quantity` (یا `quantity`/`payment_amount`) و `forgiveness_quantity` هرکدام اگر داده شده بود parse شوند، و برای ریالی `payment_amount` و `forgiveness_amount` هرکدام اگر null نبودند parse شوند؛ در هر دو حالت حداقل یکی باید مثبت باشد و مجموع نباید از مانده بیشتر شود. پیلود را با کلیدهای موجود و کلیدهای `forgivenessRial`/`forgivenessQuantityMicros` فقط وقتی مقدار مثبت دارند بسازید و summary/userMessage را در صورت وجود بخشودگی صریحاً ذکر کنید.
- [ ] **Step 4: سرویس تأیید و کارت را به‌روزرسانی کن**
  در `ConfirmationService._applyObligation` شاخهٔ `add_payment` را به فراخوانی `recordAssetPayment`/`recordPayment` با payment و forgiveness اختیاری عوض کنید (بر اساس وجود `quantityMicros`/`forgivenessQuantityMicros` و `amountRial`/`forgivenessRial`). در `pending_action_card.dart` به `_fieldLabels` کلیدهای `'forgivenessRial': 'بخشودگی'` و `'forgivenessQuantityMicros': 'بخشودگی'` را اضافه کنید و در `_recordValue` شرط مقدار دارایی را برای `forgivenessQuantityMicros` هم اعمال کنید. در system prompt در بخش طلب/بدهی یک جمله اضافه کنید که بخشودگی با `add_payment` و فیلدهای بخشودگی ثبت شود و مبلغ کل بدهی را کم نکنید.
- [ ] **Step 5: تست‌ها را اجرا کن**
  `flutter test test/unit/tool_executor_test.dart test/unit/confirmation_undo_test.dart test/unit/prompt_builder_test.dart` باید سبز باشد.
- [ ] **Step 6: تأیید بدون commit**

---

### Task 4: سرویس پیشنهاد خودکار پیامک + سابقهٔ تأییدشده‌ها

**Files:**
- Modify: `lib/features/sms/data/sms_review_repository.dart`
- Create: `lib/features/sms/data/sms_auto_suggest_service.dart`
- Test: `test/unit/sms_auto_suggest_test.dart` (جدید)

**Interfaces:**
- Consumes: `AIProvider`, `AIConfig`, `AIMessage`, `AIStreamText`, `TransactionDraft`, `Category`, الگوهای اعتبارسنجی `SmsAiClassifier`.
- Produces:
  - `SmsReviewRepository.confirmedHistory({int limit = 30})`
  - `class SmsAutoSuggestion { final TransactionType type; final String? categoryId; final String? description; }`
  - `SmsAutoSuggestService.suggest({required TransactionType currentType, String? currentCategoryId, String? currentDescription, required String template, String? contextTemplate, required Map<String, String> categories, required List<Map<String, Object?>> history})`
  - `TransactionDraft applySmsAutoSuggestionToDraft({required TransactionDraft draft, required SmsAutoSuggestion suggestion, required List<Category> categories})`

- [ ] **Step 1: تست‌های سرویس را بنویس**
  فایل `test/unit/sms_auto_suggest_test.dart` با یک `AIProvider` جعلی که `messages` را نگه می‌دارد: تست کنید درخواست بدون tools است، system prompt دستور داخل پیامک را رد می‌کند، JSON ورودی شامل `template` پوشانده‌شده (مثلاً `'برداشت: [n0] ریال'`)، `contextTemplate`، `categories` و یک نمونه از `history` است. پاسخ معتبر `{"type":"expense","categoryId":"cat_transport","description":"پارکینگ"}` باید `SmsAutoSuggestion` درست بدهد؛ دسته‌ای که نوعش با `type` نمی‌خواند باید null شود؛ توضیح با رقم/غیرفارسی/نام نامعتبر باید null شود؛ پاسخ غیرJSON یا خطای provider باید `ValidationException` بدهد.
  تست `applySmsAutoSuggestionToDraft` تأیید کند مبلغ، حساب، تاریخ دست‌نخورده می‌مانند، `categoryId`/`categoryName` و `description` درست تغییر می‌کنند و در تغییر نوع به income با دستهٔ نامعتبر، دستهٔ پیش‌فرض `cat_other_income` انتخاب می‌شود (و در نبود آن دسته null می‌شود).
- [ ] **Step 2: تست‌ها را اجرا کن و شکست را ببین**
  `flutter test test/unit/sms_auto_suggest_test.dart` باید به خاطر نبود فایل/کلاس شکست بخورد.
- [ ] **Step 3: متد سابقه را به مخزن اضافه کن**
  در `SmsReviewRepository` متد `confirmedHistory({int limit = 30})` را اضافه کنید که ردیف‌های `status == 'confirmed'` را به ترتیب نزولی `receivedAt` با `limit` برمی‌گرداند.
- [ ] **Step 4: سرویس و تابع اعمال را پیاده کن**
  `SmsAutoSuggestService` با `streamChat` و `tools: const []` و `temperature: 0`، `maxTokens: 600` و timeout حدود ۲۰ ثانیه درخواست بدهد. ورودی کاربر `jsonEncode({...})` با `current`, `template`, `context_template`, `categories`, `history` باشد. پاسخ را بین اولین `{` و آخرین `}` parse کنید؛ `type` باید `income` یا `expense` باشد؛ `categoryId` فقط اگر در `categories` بود و پیشوند `'${type.name} /'` داشت پذیرفته شود؛ `description` با همان قواعد `SmsAiClassifier` (فقط حروف/فاصله/ZWNJ فارسی، حداکثر ۶۰ rune، بدون رقم و بدون «رمز/محرمانه») پاک‌سازی شود. خطای network/timeout/پاسخ نامعتبر را به `ValidationException('پیشنهاد خودکار دریافت نشد. دوباره تلاش کن.')` یا پیام معتبر فارسی تبدیل کنید. تابع `applySmsAutoSuggestionToDraft` را طبق تست پیاده کنید و در صورت null بودن پیشنهاد دسته/توضیح، مقدار موجود سازگار با نوع جدید را حفظ کند.
- [ ] **Step 5: تست‌ها را اجرا کن**
  `flutter test test/unit/sms_auto_suggest_test.dart` باید سبز باشد.
- [ ] **Step 6: تأیید بدون commit**

---

### Task 5: دکمهٔ «پیشنهاد خودکار» در چت و صفحهٔ بازبینی پیامک

**Files:**
- Create: `lib/features/sms/presentation/sms_auto_suggest_action.dart`
- Modify: `lib/features/chat/presentation/sms_suggestion_cards.dart`
- Modify: `lib/features/sms/presentation/sms_review_screen.dart`
- Test: `test/widget/sms_review_test.dart`

**Interfaces:**
- Consumes: `SmsAutoSuggestService` و `applySmsAutoSuggestionToDraft` از Task 4؛ `SmsReviewRepository.updateDraft` و `confirmedHistory`؛ `settingsControllerProvider`، `aiProviderRegistryProvider`، `categoryRepositoryProvider`، `smsInboxProvider`، `smsReviewRepositoryProvider`.
- Produces: `Future<void> applySmsAutoSuggestion(WidgetRef ref, SmsSuggestionRow row)` که تنظیمات AI را بررسی می‌کند، متن پوشانده‌شده از inbox (در صورت وجود) یا `row.template` و `contextMessageId` را می‌گیرد، سابقه و دسته‌ها را جمع می‌کند، سرویس را صدا می‌زند و `updateDraft` را اجرا می‌کند؛ در نبود AI `ValidationException('برای پیشنهاد خودکار اول سرویس هوش مصنوعی را در تنظیمات فعال کن.')` پرتاب می‌کند.

- [ ] **Step 1: تست ویجت را به‌روزرسانی کن**
  در `test/widget/sms_review_test.dart` در تست اول انتظار وجود دکمه/متن `'پیشنهاد خودکار'` را اضافه کنید و بعد از تپ روی آن در نبود AI تنظیم‌شده پیام SnackBar `'برای پیشنهاد خودکار اول سرویس هوش مصنوعی را در تنظیمات فعال کن.'` را ببینید. در تست پنل ۳۲۰ عرض انتظار `find.byTooltip('پیشنهاد خودکار')` به تعداد ردیف‌ها و نبود exception overflow را اضافه کنید. در تست جزئیات، وجود دکمهٔ `'پیشنهاد خودکار'` را در شیت بررسی کنید.
- [ ] **Step 2: تست‌ها را اجرا کن و شکست را ببین**
  `flutter test test/widget/sms_review_test.dart` باید شکست بخورد.
- [ ] **Step 3: اکشن مشترک را پیاده کن**
  فایل `sms_auto_suggest_action.dart` را بسازید. اگر settings نبود یا `isAIConfigured` false بود، همان `ValidationException` را پرتاب کنید. دسته‌ها را از `categoryRepositoryProvider` با قالب `'${category.type.name} / ${category.name}'` بسازید. تاریخچه را از `confirmedHistory` به لیست mapهای `template/type/categoryId/description/sender` تبدیل کنید (فیلدهای null را حذف کنید). اگر `SmsInbox.supported` بود، با try/catch `inbox.message(row.id)` و در صورت وجود `row.contextMessageId` پیام مرتبط را بگیرید و با `SmsShape(...).aiTemplate` قالب پوشانده‌شده بسازید؛ در غیر این صورت `row.template` و `contextTemplate: null`. سرویس را با `AIProviderRegistry.forKind(config.provider)` بسازید، پیشنهاد بگیرید و `applySmsAutoSuggestionToDraft` را با `draftOf(row)` و دسته‌ها اعمال کنید و `updateDraft` را صدا بزنید.
- [ ] **Step 4: پنل چت و شیت جزئیات را به‌روزرسانی کن**
  `_SuggestionRow` را به `ConsumerStatefulWidget` با `bool _suggesting` تبدیل کنید. در حالت `!selecting` کنار دکمهٔ پاسخ یک `Tooltip(message: 'پیشنهاد خودکار', child: IconButton(...))` با آیکون `LucideIcons.sparkles` (یا spinner کوچک هنگام اجرا) اضافه کنید؛ فقط وقتی `isOpen` و `!_suggesting` فعال باشد. متد `_autoSuggest` را بنویسید که `applySmsAutoSuggestion(ref, row)` را صدا بزند، در موفقیت SnackBar `'پیشنهاد خودکار اعمال شد.'` و در `AppException` پیام `error.message` و در خطای دیگر `'پیشنهاد خودکار انجام نشد. دوباره تلاش کن.'` نشان دهد. در `_SmsSuggestionDetailsSheetState` یک `_suggesting` جدا اضافه و دکمهٔ `OutlinedButton.icon` با برچسب `'پیشنهاد خودکار'` (هنگام اجرا `'در حال پیشنهاد…'`) اضافه کنید؛ دکمه‌های تأیید/ویرایش/رد را هنگام `_suggesting` غیرفعال نگه دارید.
- [ ] **Step 5: صفحهٔ بازبینی را به‌روزرسانی کن**
  در `_SmsReviewScreenState` فیلد `String? _suggestingId` و متد `_autoSuggest` (با الگوی catch/snackbar مثل بالا) اضافه کنید. به `_ReviewCard` پارامترهای `onAutoSuggest` و `suggesting` بدهید و دکمهٔ `OutlinedButton.icon` با آیکون `LucideIcons.sparkles`/spinner و برچسب `'پیشنهاد خودکار'`/`'در حال پیشنهاد…'` را در Wrap اکشن‌ها اضافه کنید.
- [ ] **Step 6: تست‌ها را اجرا کن**
  `flutter test test/widget/sms_review_test.dart` باید سبز باشد.
- [ ] **Step 7: تأیید بدون commit**

---

### Task 6: رندر کانتکست ساخت‌یافتهٔ چت در تاریخچه و سازگاری providerها

**Files:**
- Modify: `lib/features/chat/data/sms_focus_prompt.dart`
- Create: `lib/features/chat/data/chat_context_prompt.dart`
- Modify: `lib/features/ai/data/ai_chat_service.dart`
- Test: `test/unit/chat_context_prompt_test.dart` (جدید), `test/unit/ai_service_test.dart`, `test/unit/sms_focus_prompt_test.dart`

**Interfaces:**
- Consumes: `SmsSuggestionRow`، `PendingAction`، `ChatMessage`، `formatSmsContextRow` (تابع عمومی جدید که منطق `_formatSmsRow` را در دسترس قرار می‌دهد).
- Produces:
  - `String formatSmsContextRow({required SmsSuggestionRow row, required Set<String> accountIds, required Set<String> categoryIds, required CurrencyUnit currency})` در `sms_focus_prompt.dart`
  - `String buildReplyTargetContext({required ChatMessage target, required List<PendingAction> actions, required List<SmsSuggestionRow> smsRows, required Set<String> accountIds, required Set<String> categoryIds, required CurrencyUnit currency})`
  - `String buildSmsFocusSnapshot({required List<SmsSuggestionRow> rows, required Set<String> accountIds, required Set<String> categoryIds, required CurrencyUnit currency})`
  - `String renderChatHistoryMessage(ChatMessage message)`
  - `AIChatService._historyMessages` از `renderChatHistoryMessage` استفاده می‌کند و پیام‌های هم‌نقش user/assistant پشت‌سرهم را (از جمله پیام کاربر فعلی) با `\n\n` ادغام می‌کند.

- [ ] **Step 1: تست‌های رندر را بنویس**
  فایل `test/unit/chat_context_prompt_test.dart`: تست `buildReplyTargetContext` برای پیام دستیار دارای `smsSuggestionIds` و اکشن پیوست، بررسی وجود شناسه/عنوان/وضعیت اکشن و متن `formatSmsContextRow` برای پیشنهاد؛ تست `buildSmsFocusSnapshot` برای چند ردیف؛ تست `renderChatHistoryMessage` برای پیام کاربر با `replyToContext` و `smsFocusContext` (باید هر دو را داشته باشد و از پیام قدیمی فقط `replyToPreview`/`smsFocusLabel` هم باید همان رشته‌های قدیمی `«پاسخ به پیام: ...»` و `«پاسخ به کارت پیامکی: ...»` را برگرداند)، و برای پیام دستیار با `smsSuggestionSummaries`/`pendingActionSummaries`/`reports` باید خلاصه‌ها را در خروجی داشته باشد.
  در `test/unit/ai_service_test.dart` تستی با `_ScriptedProvider` اضافه کنید که history دارای metadataهای جدید باشد و `provider.lastMessages` شامل متن snapshotها باشد؛ همچنین تست ادغام دو پیام user پشت‌سرهم (یکی در history و پیام فعلی) را بررسی کند که تعداد/نقش پیام‌ها معتبر و محتوا شامل هر دو باشد. تست قدیمی `quoted replies stay visible...` باید همچنان سبز بماند.
- [ ] **Step 2: تست‌ها را اجرا کن و شکست را ببین**
  `flutter test test/unit/chat_context_prompt_test.dart test/unit/ai_service_test.dart test/unit/sms_focus_prompt_test.dart` باید شکست بخورد.
- [ ] **Step 3: تابع فرمت مشترک ردیف پیامک را عمومی کن**
  در `sms_focus_prompt.dart` منطق `_formatSmsRow` را با `formatSmsContextRow` جایگزین/نمایش بدهید (همان خروجی شامل `suggestion_id`، نوع، مبلغ، حساب، دسته، تاریخ، سرشماره، توضیح، الگوی پیامک، وضعیت، ویرایش‌شده، آماده تأیید) و در `buildSmsFocusPrompt`/`buildUserMessageWithContext` از آن استفاده کنید تا خروجی قبلی تغییر نکند.
- [ ] **Step 4: ماژول کانتکست را پیاده کن**
  `chat_context_prompt.dart` را با سه تابع بالا بسازید. قواعد: `buildReplyTargetContext` نقش فرستنده و متن (حداکثر ۱۰۰۰ کاراکتر) و برای اکشن‌ها شناسه/ابزار/عنوان از `FinancialDraft.fromPendingAction(action)?.title ?? payload['summary'] ?? action.actionType`/وضعیت `action.status.labelFa` را بنویسد؛ پیشنهادهای پیامکی را بر اساس `smsSuggestionIds` متادیتای پیام هدف با `formatSmsContextRow` (و برای idهای ناموجود خط «در دسترس نیست») رندر کند؛ گزارش‌ها را از `metadata['reports']` با `jsonEncode` حداکثر ۱۲۰۰ کاراکتر بیاورد. `renderChatHistoryMessage` برای پیام کاربر اولویت را به `replyToContext`/`smsFocusContext` بدهد و در نبودشان دقیقاً رفتار legacy فعلی `_withQuote` را حفظ کند؛ برای پیام دستیار محتوای اصلی را نگه دارد و در صورت وجود `smsSuggestionSummaries`/`pendingActionSummaries`/`reports` بخش‌های خلاصه با عنوان فارسی و شناسه‌ها اضافه کند (اگر فقط `smsSuggestionIds` یا `pendingActionIds` بود، همان idها را فهرست کند).
- [ ] **Step 5: AIChatService را وصل کن**
  در `ai_chat_service.dart` متد `_withQuote` را با فراخوانی `renderChatHistoryMessage` جایگزین کنید (می‌توانید helperهای خصوصی legacy را حذف کنید) و در `run` پس از ساختن لیست `messages` یک مرحلهٔ ادغام پیام‌های user/assistant هم‌نقش پشت‌سرهم انجام دهید؛ system role باید جدا و در ابتدا بماند و tool callها/نقش‌های دیگر دست‌نخورده بمانند.
- [ ] **Step 6: تست‌ها را اجرا کن**
  `flutter test test/unit/chat_context_prompt_test.dart test/unit/ai_service_test.dart test/unit/sms_focus_prompt_test.dart test/unit/open_code_provider_test.dart` باید سبز باشد.
- [ ] **Step 7: تأیید بدون commit**

---

### Task 7: ذخیرهٔ snapshotها، اتصال Prompt/User message و انحصار پاسخ/انتخاب در UI

**Files:**
- Modify: `lib/features/chat/presentation/chat_controller.dart`
- Modify: `lib/features/chat/data/sms_focus_prompt.dart`
- Modify: `lib/features/ai/data/prompt_builder.dart`
- Modify: `lib/features/chat/presentation/chat_screen.dart`
- Modify: `lib/features/chat/presentation/sms_suggestion_cards.dart`
- Modify: `assets/ai/system_prompt_fa.md`
- Test: `test/unit/sms_focus_prompt_test.dart`, `test/unit/prompt_builder_test.dart`, `test/unit/sms_chat_context_test.dart`, `test/widget/sms_review_test.dart`

**Interfaces:**
- Consumes: `buildReplyTargetContext`، `buildSmsFocusSnapshot`، `formatSmsContextRow` از Task 6؛ `ChatRepository.pendingActionsForMessage`؛ `SmsReviewRepository.find`.
- Produces: کلیدهای متادیتای `replyToContext` و `smsFocusContext` روی پیام کاربر؛ `smsSuggestionSummaries` و `pendingActionSummaries` روی پیام دستیار؛ پارامتر `String? replyContext` در `PromptContext` و `buildUserMessageWithContext`؛ رندر `replyContext` در پرامپت/پیام؛ پاک‌کردن متقابل reply/SMS focus در UI.

- [ ] **Step 1: تست‌های کنترلر و پرامپت را بنویس/به‌روزرسانی کن**
  در `test/unit/sms_chat_context_test.dart` سرویس `_RecordingChatService` را طوری گسترش دهید که `history` و `userMessage` آخرین درخواست را هم نگه دارد. تست جدید: به پیام دستیار دارای `smsSuggestionIds: [firstId, secondId]` ریپلای کنید؛ بعد از `send` متادیتای پیام کاربر باید `replyToContext` شامل `sms-1`، `پارکینگ` و `۲ پیشنهاد`/جزئیات باشد، `service.userMessage` هم آن را داشته باشد و پیام کاربر فعلی در `history` دورهای بعد قابل رندر باشد. تست دیگر: پیام دستیار دارای `pendingActionIds` (یک اکشن seed/پیوست) را ریپلای کنید و انتظار وجود شناسه و عنوان اکشن در `replyToContext` را داشته باشید. تست سوم: با `smsFocus: SmsChatFocus(replyToId: 'sms-1')` ارسال کنید، متادیتای کاربر باید `smsFocusContext` شامل شناسه/توضیح/مبلغ باشد. در `test/unit/sms_focus_prompt_test.dart` تست `buildUserMessageWithContext(..., replyContext: '...')` اضافه کنید و در `prompt_builder_test.dart` تست `PromptContext(replyContext: '...')` که در خروجی prompt ظاهر می‌شود.
- [ ] **Step 2: تست‌ها را اجرا کن و شکست را ببین**
  `flutter test test/unit/sms_chat_context_test.dart test/unit/sms_focus_prompt_test.dart test/unit/prompt_builder_test.dart` باید شکست بخورد.
- [ ] **Step 3: PromptBuilder و buildUserMessageWithContext را به‌روزرسانی کن**
  به `PromptContext` فیلد `final String? replyContext;` اضافه کنید و در `replyText` اگر `context.replyContext` غیرخالی بود همان را با عنوان «کانتکست پیام مرجع» یا متن آماده برگردانید؛ در غیر این صورت رفتار فعلی `context.replyTo` حفظ شود. به `buildUserMessageWithContext` پارامتر اختیاری `String? replyContext` اضافه کنید؛ اگر غیرخالی بود بخش `'[پاسخ به این پیام]:\n${replyContext.trim()}'` را جایگزین ساخت قبلی از `replyTo.content` کند و در غیر این صورت مسیر legacy را نگه دارد.
- [ ] **Step 4: ChatController را به‌روزرسانی کن**
  در `send`، برای پیام مرجع `pendingActionsForMessage` و پیشنهادهای SMS متادیتای آن (`smsSuggestionIds`) را با `SmsReviewRepository.find` بگیرید؛ شناسه حساب‌ها/دسته‌ها را از repositoryها بخوانید و `replyToContext` را با `buildReplyTargetContext` بسازید. اگر `smsFocus.hasContent` بود `smsFocusContext` را با `buildSmsFocusSnapshot` بسازید (برای ردیف‌های ناموجود هم رشتهٔ «در دسترس نیست» ذخیره شود). این دو کلید را به متادیتای پیام کاربر اضافه کنید و `replyContext` را به `_run` پاس بدهید. `_run` نیز `replyContext` را به `PromptContext` و `buildUserMessageWithContext` بدهد. در `regenerate` مقدار `replyToContext` ذخیره‌شده در متادیتا را بخوانید و به `_run` بدهید (اگر نبود مثل قبل از `replyTo` استفاده شود). در `_completeRun` قبل از ذخیرهٔ پاسخ، از `event.actions` فهرست `pendingActionSummaries` (شناسه/ابزار/عنوان/وضعیت با `FinancialDraft` یا summary) و اگر `event.smsSuggestionIds` غیرخالی بود با گرفتن ردیف‌ها و حساب/دسته‌ها فهرست `smsSuggestionSummaries` را با `formatSmsContextRow` بسازید و به متادیتای پیام دستیار اضافه کنید؛ اگر ردیفی پیدا نشد خط شناسه + «جزئیات در دسترس نیست» بگذارید.
- [ ] **Step 5: انحصار reply و SMS focus را در UI اعمال کن**
  در `chat_screen.dart` هنگام `onReply` پیام چت، `ref.read(smsChatFocusProvider.notifier).clear()` را قبل از `replyTo(message)` صدا بزنید. یک `ref.listen<SmsChatFocus>(smsChatFocusProvider, ...)` در build اضافه کنید که اگر `next.hasContent` شد و `replyTo` چت فعال بود آن را پاک کند. در `sms_suggestion_cards.dart` در شروع انتخاب/انتخاب همه/تغییر انتخاب و در `_reply` جزئیات و ردیف، `ref.read(chatControllerProvider.notifier).clearReplyTo()` را صدا بزنید (ایمپورت `chat_controller.dart`). مطمئن شوید Composer هنگام وجود یکی از این دو، دیگری را نشان نمی‌دهد و تست‌های موجود «SMS panel supports reply and group selection» و «chat composer shows SMS selection context» نشکنند.
- [ ] **Step 6: prompt سیستمی را تقویت کن**
  در `assets/ai/system_prompt_fa.md` بخش «حافظه گفتگو و پیوستگی» را به‌روزرسانی کنید: کانتکست پیام مرجع/انتخاب پیامکی و خلاصهٔ کارت‌های پیام‌های قبلی در تاریخچه و بخش‌های همین پیام اولویت دارند، شناسه‌ها را از همان‌ها بردار و پیش‌نهاد/پرداخت دیگری را قاطی نکن.
- [ ] **Step 7: تست ویجت انحصار را اضافه کن و تست‌ها را اجرا کن**
  در `test/widget/sms_review_test.dart` تستی اضافه کنید که قبل از تپ روی `'پاسخ در چت'` یک `ChatMessage` را با `chatControllerProvider.notifier.replyTo(...)` تنظیم کند و بعد از تپ روی پاسخ پیشنهاد، `replyTo` صاف شده باشد (یا در تست کامل چت: بعد از long-press روی پیام و سپس انتخاب پیامک، `replyTo` پاک شود). سپس `flutter test test/unit/sms_chat_context_test.dart test/unit/sms_focus_prompt_test.dart test/unit/prompt_builder_test.dart test/widget/sms_review_test.dart` را اجرا کنید و باید سبز باشد.
- [ ] **Step 8: تأیید بدون commit**

---

### Task 8: تأیید نهایی کل پروژه

**Files:** فقط بررسی و اجرای دستورات.

- [ ] **Step 1: تولیدات Drift را تازه کن**
  `dart run build_runner build --delete-conflicting-outputs` باید بدون خطا تمام شود.
- [ ] **Step 2: فرمت و آنالیز**
  فایل‌های Dart تغییر‌یافته را با `dart format <files>` فرمت کنید و `flutter analyze` را اجرا کنید؛ نباید خطای تازه‌ای نسبت به قبل وجود داشته باشد.
- [ ] **Step 3: همهٔ تست‌ها**
  `flutter test` را اجرا کنید؛ همهٔ تست‌های واحد، مهاجرت، ویجت و integration باید سبز باشند. اگر تستی به خاطر انتظارهای قدیمی متن دکمه‌ها شکست، تست را با رفتار جدید هم‌راستا کنید (نه رفتار را خراب).
- [ ] **Step 4: مرور تغییرات**
  `git diff --stat` و diff فایل‌های تغییریافته را مرور کنید تا هیچ فایل نامرتبطی دست نخورده باشد و همهٔ معیارهای پذیرش spec پوشش داده شده باشند. commit نزنید.
