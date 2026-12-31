# Local SMS search

Identify the merchant behind a bank transaction in chat and automatic suggestions.
With Android SMS permission, search the entire inbox across all senders by
time, amount, sender and keywords. Allow follow-up searches and comparison
with confirmed purchases. A payment OTP is evidence of intent only.

## Approaches

The user chose local filtering with sanitized excerpts: these retain merchant
context that fixed structured fields can miss. Never upload the inbox. Strip
secrets locally before results reach a model, log or history. For payment
OTPs extract only safe merchant context; omit uncertain cases and login codes.

Use a shared read-only search service. Bound results and retries; allow
ambiguous purchases to remain unresolved. Keep existing confirmation rules.
