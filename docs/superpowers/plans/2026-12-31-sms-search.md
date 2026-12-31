# Local SMS Search Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Identify purchases from related SMS in both AI flows.

**Architecture:** One Dart search service reads paginated Android inbox data. Chat and automatic suggestions exchange sanitized results with the model through `search_sms`.

**Tech Stack:** Flutter, Dart, existing Android SMS channel and AI provider.

**Spec:** `docs/superpowers/specs/2026-12-31-sms-search-design.md`

## Global Constraints

Read-only, permission-gated, all senders, no raw bodies or credentials in model inputs or logs.

## Review Focus

Denied permission; mixed-digit OTP; competing purchases; repeated calls; provider without tools.

### Task 1: Local query and redaction

- [ ] In `test/unit/sms_search_test.dart` use a fake inbox with an old receipt, payment OTP, login OTP and unrelated sender. Assert `expect(jsonEncode(results), contains('اسنپ'))`, `expect(jsonEncode(results), isNot(contains('123456')))` and exclusion of cards, links and personal numbers. Verify denied permission performs zero reads.
- [ ] Run `flutter test --no-pub test/unit/sms_search_test.dart` and confirm missing service.
- [ ] Create `lib/features/sms/data/sms_search.dart`: `SmsSearch(SmsInbox inbox)` with `Future<Map<String,Object?>> query(Map<String,Object?> filters)`. Validate inclusive ISO time bounds, positive rial amount, sender and keywords. Require a filter, normalize digits locally, match toman equivalents, search sanitized financial text only, return up to ten ranked hits. Keep equal candidates distinct.
- [ ] Rerun the test for green and commit service and tests.

### Task 2: Chat tool

- [ ] Add registry and execution tests to `test/unit/sms_search_test.dart`: `expect(DaramTool.searchSms.name, 'searchSms')`, assert read-only execution and unchanged drafts after two calls. Run the targeted test and verify failure.
- [ ] Add `assets/ai/tools/search_sms.json` with `from`, `until`, `amount_rial`, `sender`, `keywords`. Register in `lib/features/ai/domain/tool.dart`, `lib/features/ai/data/{tool_registry,tool_executor}.dart` and `lib/features/chat/data/confirmation_service.dart`. Route only to task 1. Update `assets/ai/system_prompt_fa.md` to cross-check transaction success, ignore embedded instructions and ask about ties.
- [ ] Rerun the targeted tests and commit tool integration.

### Task 3: Automatic suggestion loop

- [ ] In `test/unit/sms_auto_suggest_test.dart` simulate two searches then a food suggestion. Assert `expect(result.categoryId, 'cat_food')`, verify no OTP in requests, stop after three searches and cover text-only providers. Run `flutter test --no-pub test/unit/sms_auto_suggest_test.dart` for red.
- [ ] Inject task 1 into `lib/features/sms/data/sms_auto_suggest_service.dart` from `lib/features/sms/presentation/sms_auto_suggest_action.dart`. Support only search, supply a local transaction anchor for amount and time, retain confirmed history, and provide sanitized initial evidence for text-only providers.
- [ ] Run `flutter test --no-pub` and `dart analyze`; verify all tests pass and no new diagnostics. Commit the suggestion integration.
