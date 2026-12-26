# Design decisions (2026-12-26)

Leftovers from the earlier review rounds of PR #65, settled with the external AI panel.
Panel: codex (GPT-6.3-Astra), grok (Grok 4.7), vibe (Mistral Large 4), kimi (K3.1 Pro; its first run stopped after CS7 and was rerun on the rest), agy (Gemini 4 Neon; its first run was refused a tool permission and was rerun told to use no tools). Each seat gave a verdict per item on a brief with file:line context; decisions below follow the arguments, not the vote count. Items marked **Max** are not built: they are data-model, hard-to-undo or visible security/policy calls.

| # | Question | Decision | Why |
|---|---|---|---|
| E1 | Queue page Retry never re-sends | **Remove** single and bulk Retry (and the selection bar that only served it) | A log cannot rebuild the original mail (attachments, text part); flipping status to queued erased the failure reason. All seats agreed. |
| E2 | Settings promise automatic deletion; nothing schedules it | **Reword** both notices: cleanup runs only from "Run Cleanup Now". **Max:** whether to add a scheduled RetentionWorker | Scheduled deletion of mail data is a retention-policy, hard-to-undo call (codex, grok, vibe flagged it). The honest text is reversible. codex: with archival on, unarchived rows are protected only when a bucket is set. |
| E3 | "Compress Now" deletes bodies | Keep the purge, **name it honestly**, confirm on both destructive buttons, **keep bodies of failed/rejected/bounced/complaint logs** | Real gzip would need every reader to decode. Keeping error bodies: grok, vibe, kimi for (diagnosis); codex against (retention). Kept, because keeping is the reversible side; those logs still go with Run Cleanup Now. |
| E4 | Sampling bypassed by sender substrings | "Always logged" from explicit tags (category system, auth campaign ids) plus subject words; sender check removed; settings say which mail ignores the rate | Default sender is noreply@, so the rate never applied. All seats agreed on dropping the sender check. |
| E5 | 5-minute window drops SNS retries | Window stays 300 s for unsigned requests; **up to 3600 s + skew when the signature verified**; 5xx for transient failures so SNS retries | grok/vibe/kimi preferred no window when signed; codex: bounded window (replay of an old signed complaint after cleanup can re-suppress). Bounded is the safer of the two and covers SNS's maximum retry horizon. |
| E6 | Blocklist enforced while module off | Keep suppression; **say so** on the Blocklist page; document `email_blocklist_enabled` | Turning tracking off must not resume mail to complainers. All agreed. |
| E7 | Rate Limit card shows limits nothing applies | **Remove** the limit tiles and the Hammer claims; keep blocklist tile; `check_limits/1` stays as API | UI claiming protection that does not exist. Dependency left for a release review. |
| E8 | Export loads up to 1M full rows | Select exported columns only, build only the requested format, cap 50,000 (configurable) with a truncation header; moduledoc fixed | Smallest bounded fix; streaming deferred. |
| E9 | Sync gated on global keys; bounce path unguarded | Sync starts when any account's credentials resolve; webhook **and SQS** bounces use one guarded transition (never downgrade complaint/hard bounce, first bounced_at wins, no second event) | Bug fixes with failing inputs (codex found the SQS path too). |
| E10 | Uncached topic lookup per webhook | **No change** | Cheap query; a cache would 403 a newly added topic and SNS treats 403 as permanent (codex). |
| E11 | Default integration does not inherit legacy queue | **No change** (pre-PR behaviour) | Upgrade-safe; all agreed. |
| E12 | Poller deletes cross-account confirmations | Keep; **warning explains recovery** (recreate from the queue-owning account or confirm in AWS) | Auto-confirm = outbound calls driven by queue content. |
| E13 | Topic allow-list 403s after upgrade | Alert in the SES panel when events are on and no topic is configured | Cheap, prevents silent loss. |
| E14 | Picker flashes use old wording | Reworded (+et/ru) | Consistency. |
| (10) | | Duplicate of E5 | |
