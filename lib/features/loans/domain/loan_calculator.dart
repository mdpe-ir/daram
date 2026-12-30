import 'dart:math' as math;

import 'package:meta/meta.dart';

import '../../../core/errors/app_exception.dart';
import '../../../core/money/rial.dart';
import '../../../core/time/calendar_date.dart';
import 'loan.dart';

/// Supported bank loan interest calculation methods in Iran.
enum LoanInterestMethod {
  /// Standard reducing-balance equal-installment (annuity) formula used by
  /// Iranian banks (فرمول جدید بانک مرکزی / اقساط مساوی).
  annuity('annuity', 'اقساط مساوی بانکی (فرمول جدید بانک مرکزی)'),

  /// Classic Iranian bank simple reducing formula:
  /// `interest = P * annualRate * (n + 1) / 2400`.
  iranianOld('iranian_old', 'فرمول قدیم بانک مرکزی'),

  /// Simple annual interest: `interest = P * (annualRate / 100) * (n / 12)`.
  flatAnnual('flat_annual', 'سود ساده سالانه'),

  /// Flat percentage applied once to the whole principal:
  /// `interest = P * (rate / 100)`.
  flatTotal('flat_total', 'درصد سود ثابت روی کل وام');

  const LoanInterestMethod(this.wireName, this.labelFa);

  final String wireName;
  final String labelFa;

  static LoanInterestMethod tryParse(Object? raw) {
    if (raw is LoanInterestMethod) return raw;
    if (raw is! String) return LoanInterestMethod.annuity;
    return switch (raw.trim().toLowerCase()) {
      'annuity' || 'equal' || 'bank' || 'reducing' => LoanInterestMethod.annuity,
      'iranian_old' || 'old_cbi' || 'cbi_old' => LoanInterestMethod.iranianOld,
      'flat_annual' || 'simple_annual' || 'simple' => LoanInterestMethod.flatAnnual,
      'flat_total' || 'flat' || 'total' => LoanInterestMethod.flatTotal,
      _ => LoanInterestMethod.annuity,
    };
  }
}

/// Complete deterministic result of a loan interest calculation.
@immutable
final class LoanCalculationResult {
  const LoanCalculationResult({
    required this.principal,
    required this.totalInterest,
    required this.totalRepayment,
    required this.installmentCount,
    required this.baseInstallment,
    required this.lastInstallment,
    required this.method,
    required this.annualInterestRate,
    required this.schedule,
  });

  final Rial principal;
  final Rial totalInterest;
  final Rial totalRepayment;
  final int installmentCount;
  final Rial baseInstallment;
  final Rial lastInstallment;
  final LoanInterestMethod method;
  final double annualInterestRate;
  final List<InstallmentDraft> schedule;
}

/// Deterministic loan schedule and bank interest calculations.
///
/// The assistant may explain a schedule but never computes it: this class is
/// the only place where interest and installments are calculated. Remainders
/// are assigned to the last installment instead of being silently rounded away.
class LoanCalculator {
  const LoanCalculator._();

  static const int maxInstallments = 360;
  static const double maxInterestRate = 1000.0;

  /// Calculates total interest, installment amount, and full schedule from an
  /// interest rate using [method] (defaults to [LoanInterestMethod.annuity]).
  static LoanCalculationResult calculate({
    required Rial principal,
    required int installmentCount,
    required double annualInterestRate,
    LoanInterestMethod method = LoanInterestMethod.annuity,
    CalendarDate? startDate,
    List<CalendarDate> dueDates = const [],
  }) {
    _validateBasics(
      principal: principal,
      installmentCount: installmentCount,
      dueDates: dueDates,
    );
    if (annualInterestRate.isNaN ||
        annualInterestRate.isInfinite ||
        annualInterestRate < 0 ||
        annualInterestRate > maxInterestRate) {
      throw const ValidationException(
        'نرخ سود باید عددی بین ۰ تا ۱۰۰۰ درصد باشد.',
      );
    }

    final effectiveStart = startDate ?? CalendarDate.today();
    final dates = _resolveDates(effectiveStart, installmentCount, dueDates);

    if (annualInterestRate == 0) {
      final schedule = buildSchedule(
        principal: principal,
        installmentCount: installmentCount,
        startDate: effectiveStart,
        interest: Rial.zero,
        dueDates: dates,
      );
      return LoanCalculationResult(
        principal: principal,
        totalInterest: Rial.zero,
        totalRepayment: principal,
        installmentCount: installmentCount,
        baseInstallment: schedule.first.amountRial,
        lastInstallment: schedule.last.amountRial,
        method: method,
        annualInterestRate: 0,
        schedule: schedule,
      );
    }

    if (method == LoanInterestMethod.annuity) {
      return _calculateAnnuity(
        principal: principal,
        installmentCount: installmentCount,
        annualInterestRate: annualInterestRate,
        dates: dates,
      );
    }

    final totalInterestRial = switch (method) {
      LoanInterestMethod.iranianOld =>
        (principal.value * annualInterestRate * (installmentCount + 1) / 2400.0)
            .round(),
      LoanInterestMethod.flatAnnual =>
        (principal.value * (annualInterestRate / 100.0) * (installmentCount / 12.0))
            .round(),
      LoanInterestMethod.flatTotal =>
        (principal.value * (annualInterestRate / 100.0)).round(),
      LoanInterestMethod.annuity => 0,
    };

    final interest = Rial(totalInterestRial < 0 ? 0 : totalInterestRial);
    final schedule = buildSchedule(
      principal: principal,
      installmentCount: installmentCount,
      startDate: effectiveStart,
      interest: interest,
      dueDates: dates,
    );
    return LoanCalculationResult(
      principal: principal,
      totalInterest: interest,
      totalRepayment: principal + interest,
      installmentCount: installmentCount,
      baseInstallment: schedule.first.amountRial,
      lastInstallment: schedule.last.amountRial,
      method: method,
      annualInterestRate: annualInterestRate,
      schedule: schedule,
    );
  }

  /// Derives total interest and effective flat/annualized rate when the user
  /// knows the exact installment amount.
  static LoanCalculationResult calculateFromInstallment({
    required Rial principal,
    required int installmentCount,
    required Rial installmentAmount,
    CalendarDate? startDate,
    List<CalendarDate> dueDates = const [],
  }) {
    _validateBasics(
      principal: principal,
      installmentCount: installmentCount,
      dueDates: dueDates,
    );
    if (installmentAmount <= Rial.zero) {
      throw const ValidationException('مبلغ قسط باید بزرگ‌تر از صفر باشد.');
    }
    final totalRepayment = Rial(installmentAmount.value * installmentCount);
    if (totalRepayment < principal) {
      throw const ValidationException(
        'مجموع اقساط از اصل وام کمتر است؛ مبلغ قسط یا تعداد اقساط را بررسی کنید.',
      );
    }
    final totalInterest = totalRepayment - principal;
    final effectiveStart = startDate ?? CalendarDate.today();
    final dates = _resolveDates(effectiveStart, installmentCount, dueDates);
    final schedule = buildSchedule(
      principal: principal,
      installmentCount: installmentCount,
      startDate: effectiveStart,
      interest: totalInterest,
      dueDates: dates,
    );

    final estimatedAnnualRate = _estimateAnnuityAnnualRate(
      principal: principal.value.toDouble(),
      payment: installmentAmount.value.toDouble(),
      installmentCount: installmentCount,
    );

    return LoanCalculationResult(
      principal: principal,
      totalInterest: totalInterest,
      totalRepayment: totalRepayment,
      installmentCount: installmentCount,
      baseInstallment: schedule.first.amountRial,
      lastInstallment: schedule.last.amountRial,
      method: LoanInterestMethod.annuity,
      annualInterestRate: estimatedAnnualRate,
      schedule: schedule,
    );
  }

  static LoanCalculationResult _calculateAnnuity({
    required Rial principal,
    required int installmentCount,
    required double annualInterestRate,
    required List<CalendarDate> dates,
  }) {
    final monthlyRate = annualInterestRate / 100.0 / 12.0;
    final factor = math.pow(1.0 + monthlyRate, installmentCount).toDouble();
    final exactPayment =
        principal.value * (monthlyRate * factor) / (factor - 1.0);
    final basePayment = exactPayment.round();

    var remaining = principal.value;
    final schedule = <InstallmentDraft>[];
    var totalInterest = 0;

    for (var i = 0; i < installmentCount; i++) {
      final isLast = i == installmentCount - 1;
      final interestPart = (remaining * monthlyRate).round();
      final int principalPart;
      if (isLast) {
        principalPart = remaining;
      } else {
        final proposedPrincipal = basePayment - interestPart;
        principalPart = proposedPrincipal < 0
            ? 0
            : (proposedPrincipal > remaining ? remaining : proposedPrincipal);
      }
      remaining -= principalPart;
      totalInterest += interestPart;
      schedule.add(
        InstallmentDraft(
          number: i + 1,
          dueDate: dates[i].stored,
          principalRial: Rial(principalPart),
          interestRial: Rial(interestPart),
          amountRial: Rial(principalPart + interestPart),
        ),
      );
    }

    return LoanCalculationResult(
      principal: principal,
      totalInterest: Rial(totalInterest),
      totalRepayment: Rial(principal.value + totalInterest),
      installmentCount: installmentCount,
      baseInstallment: schedule.first.amountRial,
      lastInstallment: schedule.last.amountRial,
      method: LoanInterestMethod.annuity,
      annualInterestRate: annualInterestRate,
      schedule: schedule,
    );
  }

  /// Estimates the nominal annual annuity interest rate (%) via binary search.
  static double _estimateAnnuityAnnualRate({
    required double principal,
    required double payment,
    required int installmentCount,
  }) {
    if (payment * installmentCount <= principal) return 0.0;
    var low = 0.0;
    var high = 10.0; // up to 1000% annual
    for (var i = 0; i < 60; i++) {
      final mid = (low + high) / 2.0;
      final r = mid / 12.0;
      final factor = math.pow(1.0 + r, installmentCount).toDouble();
      final calc = principal * (r * factor) / (factor - 1.0);
      if (calc < payment) {
        low = mid;
      } else {
        high = mid;
      }
    }
    return ((low + high) / 2.0) * 100.0;
  }

  static void _validateBasics({
    required Rial principal,
    required int installmentCount,
    required List<CalendarDate> dueDates,
  }) {
    if (principal <= Rial.zero) {
      throw const ValidationException('مبلغ وام باید بزرگ‌تر از صفر باشد.');
    }
    if (installmentCount < 1 || installmentCount > maxInstallments) {
      throw const ValidationException('تعداد اقساط باید بین ۱ تا ۳۶۰ باشد.');
    }
    if (dueDates.isNotEmpty && dueDates.length != installmentCount) {
      throw const ValidationException(
        'تعداد تاریخ‌های سررسید با تعداد اقساط برابر نیست.',
      );
    }
  }

  static List<CalendarDate> _resolveDates(
    CalendarDate startDate,
    int installmentCount,
    List<CalendarDate> dueDates,
  ) {
    final dates = dueDates.isNotEmpty
        ? dueDates
        : List<CalendarDate>.generate(
            installmentCount,
            (index) => startDate.addJalaliMonths(index + 1),
          );

    for (var i = 1; i < dates.length; i++) {
      if (!dates[i].isAfter(dates[i - 1])) {
        throw const ValidationException('تاریخ سررسید اقساط باید صعودی باشد.');
      }
    }
    return dates;
  }

  /// Builds a schedule of [installmentCount] installments.
  ///
  /// [dueDates] must contain exactly one date per installment. When it is
  /// omitted, due dates are generated monthly from [startDate] — callers must
  /// only rely on that for user-visible, editable defaults.
  static List<InstallmentDraft> buildSchedule({
    required Rial principal,
    required int installmentCount,
    required CalendarDate startDate,
    Rial interest = Rial.zero,
    List<CalendarDate> dueDates = const [],
  }) {
    _validateBasics(
      principal: principal,
      installmentCount: installmentCount,
      dueDates: dueDates,
    );
    if (interest < Rial.zero) {
      throw const ValidationException('سود وام نمی‌تواند منفی باشد.');
    }

    final dates = _resolveDates(startDate, installmentCount, dueDates);

    final principalBase = principal.value ~/ installmentCount;
    final principalRemainder = principal.value % installmentCount;
    final interestBase = interest.value ~/ installmentCount;
    final interestRemainder = interest.value % installmentCount;

    return List<InstallmentDraft>.generate(installmentCount, (index) {
      final isLast = index == installmentCount - 1;
      final principalPart = principalBase + (isLast ? principalRemainder : 0);
      final interestPart = interestBase + (isLast ? interestRemainder : 0);
      return InstallmentDraft(
        number: index + 1,
        dueDate: dates[index].stored,
        principalRial: Rial(principalPart),
        interestRial: Rial(interestPart),
        amountRial: Rial(principalPart + interestPart),
      );
    });
  }

  /// The base installment amount shown on the loan card.
  static Rial baseInstallment({
    required Rial principal,
    required Rial interest,
    required int installmentCount,
  }) {
    if (installmentCount < 1) return Rial.zero;
    return Rial((principal.value + interest.value) ~/ installmentCount);
  }

  /// Outstanding principal: principal minus the principal parts already paid.
  static Rial outstanding({
    required Rial principal,
    required Iterable<Rial> paidPrincipalParts,
  }) {
    final paid = Rial.sum(paidPrincipalParts);
    final remaining = principal - paid;
    return remaining.isNegative ? Rial.zero : remaining;
  }
}
