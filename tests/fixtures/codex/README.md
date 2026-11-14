# Codex protocol fixtures

Captured from codex-cli 0.169.0 against a scripted fake Responses API. These contain synthetic prompts and tool results, with project paths replaced by `/proj`.

The `turn-*` and `subagent` files hold app-server notifications. The `rollout-*` files are JSON arrays of selected rollout records (session metadata and completed items); tests serialize them to JSONL. Authentication, generated system instructions, host settings and unrelated events are omitted. The different casing and nested shapes of live and persisted items are intentional.
