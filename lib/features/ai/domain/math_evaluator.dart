import 'dart:math' as math;

import '../../../core/errors/app_exception.dart';
import '../../../core/formatting/persian_formatting.dart';

/// Deterministic, safe arithmetic expression evaluator for AI tool calls.
///
/// Supports:
/// - Operators: `+`, `-`, `*`, `/`, `%` (modulo), `^` (right-associative power)
/// - Unary `+` and `-`, postfix `%` (percentage, e.g. `23%` -> `0.23`,
///   `10000000 * 23%` -> `2300000`)
/// - Parentheses `(...)`
/// - Persian/Arabic digits and thousand separators (`,` and `٬` and `_`)
/// - Common math symbols (`×`, `÷`, `−`, `٫` decimal separator)
/// - Functions: `round`, `floor`, `ceil`, `abs`, `sqrt`, `pow`, `min`, `max`
///
/// Never uses dynamic code execution and rejects NaN/infinity results.
class MathEvaluator {
  const MathEvaluator._();

  static const int maxExpressionLength = 500;
  static const int maxDepth = 64;

  static double evaluate(String expression) {
    final normalized = _normalize(expression);
    if (normalized.isEmpty) {
      throw const ValidationException('عبارت ریاضی خالی است.');
    }
    if (normalized.length > maxExpressionLength) {
      throw const ValidationException('عبارت ریاضی بیش از حد طولانی است.');
    }

    final tokens = _tokenize(normalized);
    if (tokens.isEmpty) {
      throw const ValidationException('عبارت ریاضی معتبر نیست.');
    }

    final parser = _Parser(tokens);
    final result = parser.parseExpression();
    if (!parser.isAtEnd) {
      throw ValidationException(
        'عبارت ریاضی قابل خواندن نیست: «${parser.current.text}»',
      );
    }
    if (result.isNaN || result.isInfinite) {
      throw const ValidationException(
        'نتیجهٔ محاسبه نامعتبر است (مثلاً تقسیم بر صفر).',
      );
    }
    // Avoid returning -0.0.
    return result == 0 ? 0.0 : result;
  }

  static String _normalize(String raw) {
    var text = PersianDigits.toLatin(raw).trim();
    text = text
        .replaceAll('×', '*')
        .replaceAll('÷', '/')
        .replaceAll('−', '-')
        .replaceAll('–', '-')
        .replaceAll('٫', '.')
        .replaceAll('٪', '%');
    return text;
  }

  static List<_Token> _tokenize(String input) {
    final tokens = <_Token>[];
    var i = 0;

    while (i < input.length) {
      final ch = input[i];
      if (_isWhitespace(ch)) {
        i++;
        continue;
      }

      if (_isDigit(ch) || ch == '.') {
        final start = i;
        var hasDot = false;
        final buffer = StringBuffer();
        while (i < input.length) {
          final c = input[i];
          if (_isDigit(c)) {
            buffer.write(c);
            i++;
          } else if (c == '.') {
            if (hasDot) {
              throw const ValidationException('عدد اعشاری نامعتبر است.');
            }
            hasDot = true;
            buffer.write(c);
            i++;
          } else if (c == ',' || c == '٬' || c == '_') {
            // Allow thousand separators inside numbers, but not as function
            // argument separators when followed by whitespace/non-3-digits.
            if (c == ',' && !_isThousandSeparator(input, i)) {
              break;
            }
            i++;
          } else {
            break;
          }
        }
        // Scientific notation: e.g. 1e6, 2.5e-3
        if (i < input.length && (input[i] == 'e' || input[i] == 'E')) {
          final expStart = i;
          buffer.write(input[i]);
          i++;
          if (i < input.length && (input[i] == '+' || input[i] == '-')) {
            buffer.write(input[i]);
            i++;
          }
          var hasExpDigits = false;
          while (i < input.length && _isDigit(input[i])) {
            hasExpDigits = true;
            buffer.write(input[i]);
            i++;
          }
          if (!hasExpDigits) {
            throw ValidationException(
              'نماد علمی نامعتبر در «${input.substring(start, expStart + 1)}».',
            );
          }
        }
        final text = buffer.toString();
        final number = double.tryParse(text);
        if (number == null) {
          throw ValidationException('عدد نامعتبر: «$text»');
        }
        tokens.add(_Token(_TokenKind.number, text, numberValue: number));
        continue;
      }

      if (_isLetter(ch)) {
        final start = i;
        while (i < input.length && (_isLetter(input[i]) || _isDigit(input[i]))) {
          i++;
        }
        final ident = input.substring(start, i).toLowerCase();
        tokens.add(_Token(_TokenKind.identifier, ident));
        continue;
      }

      switch (ch) {
        case '+':
          tokens.add(const _Token(_TokenKind.plus, '+'));
        case '-':
          tokens.add(const _Token(_TokenKind.minus, '-'));
        case '*':
          if (i + 1 < input.length && input[i + 1] == '*') {
            tokens.add(const _Token(_TokenKind.caret, '**'));
            i++;
          } else {
            tokens.add(const _Token(_TokenKind.star, '*'));
          }
        case '/':
          tokens.add(const _Token(_TokenKind.slash, '/'));
        case '%':
          tokens.add(const _Token(_TokenKind.percent, '%'));
        case '^':
          tokens.add(const _Token(_TokenKind.caret, '^'));
        case '(':
          tokens.add(const _Token(_TokenKind.lParen, '('));
        case ')':
          tokens.add(const _Token(_TokenKind.rParen, ')'));
        case ',':
          tokens.add(const _Token(_TokenKind.comma, ','));
        default:
          throw ValidationException('کاراکتر نامعتبر در عبارت ریاضی: «$ch»');
      }
      i++;
    }

    return tokens;
  }

  /// Treats `,` as a thousand separator only when immediately followed by
  /// exactly 3 digits (and not a 4th digit) and preceded by a digit.
  static bool _isThousandSeparator(String input, int index) {
    if (index == 0 || !_isDigit(input[index - 1])) return false;
    if (index + 3 >= input.length) return false;
    final threeDigits =
        _isDigit(input[index + 1]) &&
        _isDigit(input[index + 2]) &&
        _isDigit(input[index + 3]);
    if (!threeDigits) return false;
    final afterThree = index + 4;
    if (afterThree < input.length && _isDigit(input[afterThree])) {
      return false;
    }
    return true;
  }

  static bool _isWhitespace(String ch) =>
      ch == ' ' || ch == '\t' || ch == '\n' || ch == '\r';

  static bool _isDigit(String ch) =>
      ch.codeUnitAt(0) >= 0x30 && ch.codeUnitAt(0) <= 0x39;

  static bool _isLetter(String ch) {
    final c = ch.codeUnitAt(0);
    return (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A) || ch == '_';
  }
}

enum _TokenKind {
  number,
  identifier,
  plus,
  minus,
  star,
  slash,
  percent,
  caret,
  lParen,
  rParen,
  comma,
}

class _Token {
  const _Token(this.kind, this.text, {this.numberValue});

  final _TokenKind kind;
  final String text;
  final double? numberValue;
}

class _Parser {
  _Parser(this.tokens);

  final List<_Token> tokens;
  int _index = 0;
  int _depth = 0;

  bool get isAtEnd => _index >= tokens.length;
  _Token get current => tokens[_index];

  _Token _advance() => tokens[_index++];

  bool _match(_TokenKind kind) {
    if (!isAtEnd && current.kind == kind) {
      _index++;
      return true;
    }
    return false;
  }

  double parseExpression() {
    if (++_depth > MathEvaluator.maxDepth) {
      throw const ValidationException('عبارت ریاضی بیش از حد تو در تو است.');
    }
    try {
      return _parseAddSub();
    } finally {
      _depth--;
    }
  }

  double _parseAddSub() {
    var left = _parseMulDiv();
    while (!isAtEnd) {
      if (_match(_TokenKind.plus)) {
        left += _parseMulDiv();
      } else if (_match(_TokenKind.minus)) {
        left -= _parseMulDiv();
      } else {
        break;
      }
    }
    return left;
  }

  double _parseMulDiv() {
    var left = _parseUnary();
    while (!isAtEnd) {
      if (_match(_TokenKind.star)) {
        left *= _parseUnary();
      } else if (_match(_TokenKind.slash)) {
        final right = _parseUnary();
        if (right == 0) {
          throw const ValidationException('تقسیم بر صفر ممکن نیست.');
        }
        left /= right;
      } else if (_match(_TokenKind.percent)) {
        // Binary modulo only when followed by another operand; postfix `%` is
        // handled in `_parsePostfix`.
        final right = _parseUnary();
        if (right == 0) {
          throw const ValidationException('باقیمانده تقسیم بر صفر ممکن نیست.');
        }
        left = left % right;
      } else {
        break;
      }
    }
    return left;
  }

  double _parseUnary() {
    if (_match(_TokenKind.plus)) {
      return _parseUnary();
    }
    if (_match(_TokenKind.minus)) {
      return -_parseUnary();
    }
    return _parsePower();
  }

  double _parsePower() {
    final base = _parsePostfix();
    if (_match(_TokenKind.caret)) {
      final exponent = _parseUnary();
      final result = math.pow(base, exponent).toDouble();
      if (result.isNaN || result.isInfinite) {
        throw const ValidationException('نتیجهٔ توان نامعتبر است.');
      }
      return result;
    }
    return base;
  }

  double _parsePostfix() {
    var value = _parsePrimary();
    while (!isAtEnd && current.kind == _TokenKind.percent) {
      // Treat `%` as postfix percentage (`/ 100`) when it is at end, followed
      // by `)`, `,`, or another binary operator (`+`, `-`, `*`, `/`, `^`).
      final next = _index + 1 < tokens.length ? tokens[_index + 1].kind : null;
      final isPostfix =
          next == null ||
          next == _TokenKind.rParen ||
          next == _TokenKind.comma ||
          next == _TokenKind.plus ||
          next == _TokenKind.minus ||
          next == _TokenKind.star ||
          next == _TokenKind.slash ||
          next == _TokenKind.caret ||
          next == _TokenKind.percent;
      if (!isPostfix) break;
      _advance();
      value /= 100.0;
    }
    return value;
  }

  double _parsePrimary() {
    if (isAtEnd) {
      throw const ValidationException('عبارت ریاضی ناقص است.');
    }

    final token = _advance();
    switch (token.kind) {
      case _TokenKind.number:
        return token.numberValue!;
      case _TokenKind.lParen:
        final value = parseExpression();
        if (!_match(_TokenKind.rParen)) {
          throw const ValidationException('پرانتز بسته نشده است.');
        }
        return value;
      case _TokenKind.identifier:
        return _parseFunctionOrConstant(token.text);
      default:
        throw ValidationException('عبارت ریاضی نامعتبر در «${token.text}».');
    }
  }

  double _parseFunctionOrConstant(String name) {
    if (name == 'pi') return math.pi;
    if (name == 'e') return math.e;

    if (!_match(_TokenKind.lParen)) {
      throw ValidationException('تابع یا شناسه ناشناخته: «$name»');
    }

    final args = <double>[];
    if (!isAtEnd && current.kind != _TokenKind.rParen) {
      args.add(parseExpression());
      while (_match(_TokenKind.comma)) {
        args.add(parseExpression());
      }
    }
    if (!_match(_TokenKind.rParen)) {
      throw ValidationException('پرانتز تابع «$name» بسته نشده است.');
    }

    switch (name) {
      case 'round':
        _expectArgCount(name, args, min: 1, max: 2);
        if (args.length == 1) return args[0].roundToDouble();
        final decimals = args[1].round();
        if (decimals < 0 || decimals > 12) {
          throw const ValidationException('تعداد اعشار round باید بین ۰ تا ۱۲ باشد.');
        }
        final factor = math.pow(10, decimals).toDouble();
        return (args[0] * factor).roundToDouble() / factor;
      case 'floor':
        _expectArgCount(name, args, min: 1, max: 1);
        return args[0].floorToDouble();
      case 'ceil':
        _expectArgCount(name, args, min: 1, max: 1);
        return args[0].ceilToDouble();
      case 'abs':
        _expectArgCount(name, args, min: 1, max: 1);
        return args[0].abs();
      case 'sqrt':
        _expectArgCount(name, args, min: 1, max: 1);
        if (args[0] < 0) {
          throw const ValidationException('جذر عدد منفی تعریف نشده است.');
        }
        return math.sqrt(args[0]);
      case 'pow':
        _expectArgCount(name, args, min: 2, max: 2);
        return math.pow(args[0], args[1]).toDouble();
      case 'min':
        _expectArgCount(name, args, min: 2, max: 20);
        return args.reduce(math.min);
      case 'max':
        _expectArgCount(name, args, min: 2, max: 20);
        return args.reduce(math.max);
      default:
        throw ValidationException('تابع ریاضی ناشناخته: «$name»');
    }
  }

  void _expectArgCount(
    String name,
    List<double> args, {
    required int min,
    required int max,
  }) {
    if (args.length < min || args.length > max) {
      throw ValidationException('تعداد ورودی‌های تابع «$name» معتبر نیست.');
    }
  }
}
