# Chat activity implementation plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Preserve transaction clues and make long tool runs easy to follow.

**Architecture:** Keep the existing chat service and controller. Separate outbound SMS content from local template matching.

**Tech Stack:** Dart, Flutter, flutter_test.

**Spec:** `docs/superpowers/specs/2026-12-31-chat-activity-design.md`

## Global Constraints
RTL Persian, no new dependencies, no numeric tool cap, preserve OTP exclusions.

## Review Focus
Eleventh search, repeated query, verification SMS, long links, failed tool in a completed turn.

### Tool loop
- [ ] In `test/unit/ai_service_test.dart` script 12 distinct searches plus a duplicate and final answer in both provider modes; assert `expect(searches, 12)` and final answer.
- [ ] Run `flutter test test/unit/ai_service_test.dart` and verify premature termination.
- [ ] In `lib/features/ai/data/ai_chat_service.dart` remove round and search budgets, retain per-turn cache, stop on final answer or cancellation. Rerun and commit on pass.

### SMS
- [ ] In `test/unit/sms_search_test.dart` and `test/unit/sms_auto_suggest_test.dart` assert `expect(payload, contains(original))` for multiline text with digits and links and exclude OTP.
- [ ] Run both tests with `flutter test` to verify masking.
- [ ] Update `lib/features/sms/data/sms_search.dart`, `sms_nearby_matcher.dart` and suggestion/classification callers to send original eligible text. Update prompts and consent, rerun and commit on pass.

### Activity and release
- [ ] Add `test/widget/chat_activity_test.dart`: verify `findsOneWidget` for summary, tap to reveal failures and thinking, re-collapse. Run `flutter test test/widget/chat_activity_test.dart` to verify failure.
- [ ] Update `lib/features/chat/presentation/chat_screen.dart` and `chat_controller.dart` to render live and saved stages in one disclosure. Verify widget test.
- [ ] Update `pubspec.yaml` and `CHANGELOG.md` for 1.11.0+21. Run `flutter analyze` and `flutter test`, review diff, commit and push main after checks.
