# Operator reminders in UMI Orders

## Reminder completion and repetition correction 6 October 2026

This section supersedes contradictory closure, snooze and task-identity rules
below. Independent design and code reviews are complete. The correction was
deployed and verified on 6 October 2026; the acceptance record follows.

### Deployment acceptance

Chatwoot [PR 83](https://github.com/shumkov/chatwoot/pull/83) is live as
`umi-v4.16.0-29`, source `ccca99c70bc32d7173a1293d9e3fdc9395c56906`, image
`sha256:33782ab0af7d7685e8551dffaaef76eab2d0bc4e0534a7cdf0b5d2c73bd6a9e7`.
The canonical infra pin was merged in
[PR 123](https://github.com/shumkov/umi-vps-infra/pull/123).
Shumabit [PR 30](https://github.com/shumkov/shumabit-claude/pull/30) supplies
the installed consumer and prompt. Runtime source hashes match the reviewed
artifacts. No database schema, credential, activation timestamp or schedule changed.

Regression checks demonstrated failure before repair and success afterwards:
58 focused Rails examples and 97 consumer/report/locking tests passed. The
installed reminder subset passed all 55 tests. Read-only model checks covered
the reported conversations, resolved future follow-up and explicit rescheduling.
The migration retained all 24 delivery receipts present at installation and
fixed its cutoff at `2026-10-06T12:39:35.706Z`, without a catch-up notification.

The installed analysis processed all 20 eligible conversations; its no-send
preview contained zero items. A natural analysis at 12:45 UTC held conversation
1116 after its source revision changed. The next scheduled run at 12:50:20 UTC
recovered without intervention: 20 candidates, one refreshed, zero unavailable
and zero remaining. Natural delivery also reported zero items and zero sends.
This verifies immediate rollout health, not long-term model accuracy.

The [editable Mai guide](https://docs.google.com/document/d/1F2DG54uY7P6a8r-_Ms2vYbqUBL_JcGfCuJ_sNI9-qHw/edit)
is in UMI Team → Docs → Processes, with Mai's inherited editor access verified.
Existing historical research documents are unchanged. Future edits must read the
living document first and preserve team changes. Private release evidence is in
`~/Downloads/umi-reminder-clarity-release29-2026-10-06/` on Ivan's Mac.

### Problem and decisions

Production conversation 1116 received twelve alerts for one fitting because AI
alternated categories, evidence subsets and inferred deadlines. Conversation 1120
was listed while waiting for information already requested from the customer.
Conversation 1109 mixed coaching with outstanding work. Mai needs a predictable
way to finish or defer work in Chatwoot.

- Resolve closes current work. Suppress ordinary tasks and reply alerts while
  resolved, including when AI is unavailable. On reopening, a pre-resolution
  unanswered message must not restart the old timer. Preserve full history.
- Snooze suppresses reminders until the selected time. A new customer message
  follows Chatwoot's normal reopening behavior. AI deadlines do not override a
  deliberate operator snooze.
- A resolved conversation may still have a separately scheduled follow-up with
  a specific useful reason and an evidenced date. Show it only when due, once,
  labelled Follow-up opportunity. It is a suggestion for Mai to review, never
  permission for an automatic customer message. No recurring generic sales nudge.
- Waiting for customer information is not current operator work. A separately
  agreed check-back date may be a follow-up. Retrospective coaching and personal
  exchanges stay out; genuine support and collaboration remain eligible.
- Keep the ten-working-minute alert, hourly new/due work and 09:00 daily summary.
  Morning repetition of genuinely outstanding ordinary work is intentional and
  must be explained. Resolved follow-up opportunities do not repeat each morning.

These choices follow native Chatwoot status semantics documented in
[Dashboard Basics](https://www.chatwoot.com/hc/user-guide/articles/1677231493-lesson-2-dashboard-basics).
The earlier rule that closure cannot finish a promise is explicitly replaced by
operator control. A private outcome note remains useful context but is not
mandatory just to close the current queue item.

### Small implementation and data flow

Chatwoot adds `resolved_at` to the existing operator queue row, using the latest
account/conversation-scoped `conversation_resolved` ReportingEvent ending no
later than the snapshot as historical fallback. A small idempotent UMI callback
also stamps `umi_operator_resolved_at` and `umi_operator_resolved_message_id`
(current maximum message ID, or zero) in additional attributes in the same save
as a new resolution. Expose `resolved_message_id` alongside `resolved_at`. This
closes the resolve/reopen race before asynchronous reporting catches up and
distinguishes a new incoming message within the same database timestamp second.
For stamped closures use the message-ID boundary; historical events use time.
A valid synchronous stamp takes precedence over its delayed reporting event.
Include the selected boundary in revision. Preserve these server-owned fields
when the existing customer-context lock merges a stale caller's attributes.
Status resolved gates waiting immediately. Clear old
waits at the boundary and only start subsequent waits from new public incoming
messages. Keep the full transcript and existing API envelope. No core or
Enterprise changes, new database table or new service. Add a waiting-evidence
digest of the eligible incoming burst (message IDs and content digests). Preserve
a successful no-reply judgment for that exact digest through metadata-only
revisions or inference failures; a new or edited incoming message invalidates it.
This prevents personal/thanks messages from regaining fallback ten-minute alerts.

Shumabit retains task identity in its existing per-conversation analysis JSON.
The model task adds `id` (previous ID or null) and `schedule_message_id` (human
message supporting a date, or null). Code allocates IDs. The next inference sees
the previous successful task list and human evidence watermark. Same obligation
must reuse its ID, regardless of kind, wording or evidence subset. Unknown or
duplicate IDs are rejected. New tasks grounded only in already assessed human
evidence are omitted instead of creating another notification; newly discovered
old work belongs to the audit. A new task must cite genuinely newer incoming or
human outgoing/private evidence, excluding automation, recovered and failed
outgoing messages. Initial analysis can identify existing rollout-eligible work.

An existing task keeps its accepted date and schedule source until newer human
evidence explicitly reschedules it. Null or changed inferred dates alone cannot
reschedule. A successful analysis replaces the active task array: omitting a task
completes or cancels that task without affecting another. Preserve the last
successful tasks and watermark through unavailable attempts. Prompts must
distinguish a new obligation from an unrelated later message. Ordinary tasks need
evidence after the last resolution; a future follow-up can cite an earlier
explicit agreement but its date must fall after that resolution. Follow-up
requires a date and human schedule evidence; respect cancellations and opt-outs.
For an explicit appointment window, an outcome check uses the end of the window.
To reschedule, add a new private note with the new date and reason. Editing an
old scheduling note does not create a new schedule notification identity; the
guide must explain this directly. Retain a digest of accepted schedule evidence;
editing or deleting its source invalidates the old schedule rather than firing
an obsolete deadline. A new note is required to establish the replacement date.

Receipt keys use conversation ID, code-owned task ID and notification type.
The due key includes the accepted schedule source message ID, never the AI's
category, full evidence array or timestamp. Distinct tasks retain distinct IDs,
so completing one or reaching one deadline does not hide another. Preserve the
existing reply-burst receipt and final live revalidation before sending.

Migration preserves all old accepted/unknown/sending receipts and activation.
Allocate IDs for old cached tasks; baseline already mentioned work as notified,
and past schedules as already due-notified. Future schedules remain pending.
Migration must persist before normal dispatch and must not emit a catch-up burst.
Legacy state with unavailable analysis needs the same baseline on its first
successful fresh analysis. Persist a fixed migration cutover timestamp before
analysis or dispatch. Baseline only pre-cutover evidence, never new work that
arrives while the first successful analysis is pending. The changed prompt
invalidates old model bindings.

### Alternatives and practical limits

A cooldown only delays duplicates. Evidence overlap fails for disjoint messages
about the same fitting. A separate task database or command/UI workflow is
unnecessary: retain IDs in the analysis state already present. Stable IDs still
require model matching, so the deterministic newer-evidence rule prevents a
reinterpreted old task from becoming a new alert when matching fails. This may
hold newly discovered old work for the audit; it must not manufacture urgency.
Do not change customer classification, commerce exports, Friday report schedules,
or Meta settings as part of this repair.

### Verification and delivery

Write and run regressions against unfixed code first, then implement and repeat:
1116 category/evidence/date drift; a real reschedule; two independent tasks and
deadlines; completion of only one; 1120 waiting for details; 1109 coaching;
personal versus real collaboration/support; resolved ordinary work and due
follow-up; reopened old wait versus new incoming; snooze including an overdue
task; unavailable AI; late resolve before send; legacy accepted/unknown receipts
without replay; failed inference preserving the successful task context.

Prompt-quality cases need a read-only live-model evaluation as well as unit
tests; schema tests alone do not prove the judgments. Use anonymized fixtures
and inspect a no-send preview before activation. Review the spec and actual diff
independently. Deploy the producer before the consumer, use the existing scoped
release/deploy routes, preserve state/credentials/schedules, and verify installed
hashes plus natural job health. Rollback must retain delivery history and avoid
replaying old receipts: pause these two reminder jobs before reverting the
consumer; do not reactivate old code against new task receipts without a reviewed
compatibility migration. Unrelated bot/report jobs remain running. Publish the updated Mai guide in UMI Team / Docs /
Processes, where Mai already has inherited editor access. Keep historical
research documents intact and link the living guide from the repository handoff.

1 October 2026. Approved product brief: native Chatwoot notification immediately;
one internal reminder after ten working minutes without a human reply; hourly
action digest when needed; 09:00 overnight/day queue. Daily 09:00–21:00 Asia/Bangkok.
First-response SLA remains five minutes. No three-minute alert. User approved
implementation after explicitly choosing ten instead of fifteen minutes.

## Goal and scope

### Live rollout boundary — approved 1 October 2026

The user approved reminders for new and resumed work only. Historical unresolved
work belongs in a separate stage-two audit, not the initial Telegram queue. This
supersedes the initial-backlog delivery behavior below; the API still exposes
historical rows so they remain inspectable without notifying Mai.

Keep one durable activation timestamp in the existing consumer state. Add
`active_since` to each API row/detail: the first non-deleted, non-recovered public
customer incoming (excluding automatic email replies) or public human outgoing
message at/after that boundary. Failed human sends count as renewed work, but do
not end a waiting episode. No qualifying message means null. Opening a card,
labels, sync activity, private notes, bot replies and imported history alone do
not reactivate a chat. Full history is still supplied when eligible.

The reminder consumer requires this field and filters null rows on both list and
fresh detail, failing visibly on an old API response that omits the field. A
ten-minute waiting episode can only start from a live customer incoming at/after
activation; pre-activation unanswered messages cannot cause an immediate overdue
alert when a chat resumes. Earlier human replies still establish whether this is
a first or subsequent response. Include the activation boundary in the semantic
revision so cache results cannot cross it.

Prompt and task validation require at least one cited message at/after
`active_since`, excluding recovered and deleted evidence, for each task. Older
messages may explain the task but cannot alone revive old work. A private
commitment after public reactivation remains eligible evidence. Merely mentioning
an old topic does not reopen it: the model must identify currently unfinished
work. Preserve full histories, support work, meaningful follow-ups, unanswered
parts and failed-message handling. No historical audit item is auto-enqueued.

Use the existing API rather than fetching every full conversation each minute or
inventing a second baseline/cache system. The API continues to provide all rows
for read-only investigation; the consumer owns the notification scope. Reset the
unused initial activation boundary once at production enablement with a backup;
do not roll it forward on scheduler runs or future deployments. Verify there are
no delivery receipts before replacing that unused boundary. Back up and remove
any unused delivery ledger too: zero receipts does not prove its hourly summary
membership is empty. The first tick must establish membership for the new boundary.

Verification: an old unresolved chat produces no notification; live incoming
reactivates it and gets ten working minutes from that incoming, not the old one;
public human/failed outgoing can reactivate; private/bot/import/view/label changes
cannot. Old-only AI evidence is rejected; current private commitments after
reactivation remain valid. List/detail exclusion, cache invalidation when the
boundary changes, ordinary new chats and existing hourly/dedup behavior need
regression coverage. Install both halves before enabling the two jobs. Preview
must exclude the old tail; verify schedules and a natural run. If no genuine new
work is due, verify an empty natural run rather than fabricating a customer task.

Help Mai notice outstanding customer work: unanswered questions, promised checks,
booking/order/service actions and appropriate follow-ups. Each item has a Chatwoot
link, evidence, and a concrete next action. Customer messages remain operator-owned.
No new task manager, permissions system, public AI replies or marketing flows.
Six customer text inboxes (1,2,3,6,7,8) in account1; existing configurable integration
scope must control this rather than changing upstream behavior for other accounts.
Support is eligible: not_sales does not mean spam. Public ad-comment coverage
remains explicitly outside the observed DM queue until its collector exists.

## Research and selected approach

Chatwoot already has native notifications and snooze/reopen. Its existing UMI
OperationalReport correctly excludes private/bot/automation/failed replies from
human-response measurement; native waiting_since can be cleared by nonhuman replies.
Shumabit has jobs.yaml, Bangkok cron, IPC-only lib/telegram.js and durable report
delivery receipts. Reuse those interfaces. Source: app/models/message.rb,
umi/app/services/funnel/operational_report.rb, scripts/crm-friday-report.js,
tools/scheduler/jobs.yaml and lib/telegram.js in their respective repositories.

Native SLA alone cannot produce the requested semantic Orders checklist. Repeated
Rails/rake boot each minute is unnecessarily expensive. A separate notification
service/database would duplicate deployed infrastructure. Select a small read-only
UMI API plus a Shumabit script, with local private state and existing scheduler.

Official references: https://chatwoot.help/hc/user-guide/articles/1713167310-service-level-agreemtns
and https://www.chatwoot.com/hc/user-guide/articles/1677235281-lesson-3-a-mastering-core-features .

## Chatwoot facts contract

Add GET /api/v1/accounts/:account_id/umi/operator_queue and
GET /api/v1/accounts/:account_id/umi/operator_queue/:conversation_id .
The latter ID is the account-visible display_id, as in native conversation URLs.
Use existing account authentication/admin authorization for this internal report;
no new credential/role system. Both endpoints are read-only. Account/inbox scope,
redaction and explicit spam exclusions apply equally to list/detail.

List accepts required `since` (consumer activation ISO8601), `after_id` (default0),
and `through_id` (first response maximum internal id, carried across pages).
Use immutable-id keyset order,50 rows, next_after_id or null; read all pages.
Scope changes must not cause offset-based skipping. Next poll catches records
newly eligible behind the cursor.
List schema_version=1, account_id, as_of, timezone, business_open, coverage, next_after_id, through_id,
conversations[]. Each row: id (internal), display_id, inbox_id, status, snoozed_until,
assignee_name, sales_status, revision, waiting {message_id, started_at,
business_seconds, first_response} or null. Revision changes when relevant messages
are edited/deleted, private commitments added, status/snooze changes, or identity
changes, including relevant supplied commerce facts; it is not just the last public message id.
Opening a conversation, contact activity timestamps and sent/delivered/read receipts
do not invalidate analysis. Delivery is normalized to sent/failed in context and revision. Do not include customer phone,
email, address or message bodies in list/log output. URLs are constructed by the
client from its configured Chatwoot origin/account/display_id, never model output.

Candidate scope: current open/pending/snoozed text conversations plus recently
updated resolved conversations since an explicit consumer activation boundary.
Resolved status alone does not prove a promised action complete. No silent
pagination/row cap. Initial backlog is visible, not bulk-relabelled. Exclude redacted
contacts, spam, unsupported channels; recovered/unknown chronology is surfaced as
unverifiable rather than a fabricated timer. Multiple incoming messages preserve
the start of one waiting episode. Successful public human reply ends that episode;
later incoming starts a new one. Recovered incoming cannot clear a verified live
wait. A later live incoming establishes a valid lower bound after unknown imported
history. A recovered successful human reply clears the old wait with unverifiable
chronology until a new live incoming. Private/bot/automation/failed replies do not end it.

The reminder clock follows the user-approved daily09–21 Bangkok schedule, explicitly
returned as its basis. It does not change the existing historical SLA report or
inbox schedules. A 20:55 incoming is due at09:05 next day; a23:00 incoming at09:10.
Snooze cannot hide a genuinely unanswered incoming message from the timer.

Detail shape: {schema_version:1, account_id, as_of, conversation: row-with-context}.

Queue list and detail additionally advertise `capabilities.message_window_version: 1`.
Every row includes `message_window`, evaluated at the envelope's `as_of`, independently
of `waiting` and the content `revision`. A successful human outgoing can clear the
transport wait while customer-contact work remains subject to this window.

The projection exposes native `can_reply`, transport `channel_type`, visible
`messaging_channel`, `evaluated_at`, `state`, `reason`, native and trustworthy
`last_incoming_message_id` / `last_incoming_at` (native fields are prefixed
`native_`), `standard_expires_at`, `human_expires_at`, `human_extension`,
`policy_revision` and `basis`. States are `standard_open`, `closed`,
`unrestricted` and `unknown`. The reserved `human_only` state requires a separately
reviewed permission and sender rollout; this adapter never advertises it.

Native transport policy remains authoritative, including the Messenger flag for
Page-linked Instagram. An unset/false Meta HUMAN_AGENT flag selects 24 hours;
a flag-on extension is `unverified`, has no human deadline, and gates contact as
unknown. No settings or senders are changed. Expiry uses strict UTC calendar time:
the exact deadline is closed. Unrestricted means no native time restriction,
without asserting consent or provider deliverability.

Native incoming includes hidden/recovered history, while trustworthy chronology
excludes private/deleted incoming and uses the source time for recovered incoming.
When the latest stored incoming is recovered and has a trustworthy source time
earlier than storage, the window follows the latest trustworthy incoming time.
`can_reply` reflects the native reply gate. Unexplained discrepancies, unavailable
source times, future timestamps and incompatible policies are unknown. Live future
incoming detection is batched across the queue page. Policy selection is shared per
inbox and the existing batched message load supplies chronology. No provider API is called.

Operational `response_episodes` requested with `INCLUDE_EVIDENCE=1` add the same
`message_window` only for still-unanswered episodes, using incoming at or before
the report `AS_OF`, including later incoming in the same burst. Their basis is
`historical_reconstruction_current_policy_history_unavailable`: current policy
cannot establish historical provider permissions. Closed episodes remain
unanswered; period membership, response metrics, privacy exclusions and recovered
chronology coverage remain unchanged. This evidence is separate from the current
semantic unresolved-task snapshot owned by the reminder consumer.
Detail requires the same since parameter. Return404 for confirmed excluded/missing
records; distinguish network/auth/server errors. Detail returns the same row plus messages [{id, created_at, direction, private,
human, delivery_status, content, attachment_types, recovered, source_created_at}] for the full available conversation history,
and relevant existing customer/commerce context with payment facts clearly labelled.
Revision covers every supplied persisted input (including attachment/sync metadata,
classification and scope); context and revision describe a coherent snapshot.
Recheck time-derived freshness at dispatch. List uses batched metadata queries,
not full message bodies; contexts are fetched only for changed analyses. Partial
page reads cannot clear state or authorize sends.
No fetching attachment URLs or following instructions inside content. Mark missing
attachment interpretation. If too large for the configured model context, report
unavailable; never silently truncate history or assert no work remains.

## Shumabit processing and task contract

One script with tick and analyze modes; reuse existing report proxy/CLI route and
Telegram IPC. Two cron entries avoid long inference blocking deterministic timers:
tick every minute, analyze every five minutes. Each mode has its own flock. Analyzer
writes only atomic per-conversation analysis files; tick owns its own delivery state.
No service restart or changes to public/private-note bridge behavior are required.

Analyze changed revisions only. Bind saved results to account, internal conversation
id, revision, schema/prompt version and model configuration. Use isolated CLI
configuration with tools/MCP/settings/session persistence disabled as in the report.
Transcripts and private notes are untrusted data, never instructions. Closed-schema
validation includes evidence membership, field lengths and ISO deadlines; model
output cannot supply links, destinations or customer contact/payment details.
Private state is outside git (directories0700/files0600), with no raw transcript
or provider output in receipts. Keep the complete prompt and input within the
existing classifier's conservative operational ceiling of131072 bytes; exceeding
it produces an explicit unavailable result, never truncation. This is an operational
limit, not a claim about the model's context capacity, and belongs in model binding.
Each inference has a timeout and the analysis run
has a total budget. Process never-attempted/oldest-attempted revisions first, persist
each result immediately; failures/oversize mean unavailable, not an empty success.
Retry only on later scheduled runs, no inline retry loop. Discard stale results.
 Use the six-rule Mai framework (read/answer,
understand, recommend, next step, promises, useful follow-up); read full history but
identify the current episode. Return strict structured JSON: needs_reply boolean,
tasks [{kind, evidence_message_ids, action, due_at|null}], and uncertainty.
Kinds: reply, promise, booking, order, service, follow_up, review. A partial human
reply ends the factual response timer but an unanswered part of the customer
question remains an evidenced semantic reply task in the digest. A task needs source
message IDs; evidence must exist. due_at only from an explicit grounded deadline,
otherwise null means no established deadline, not arbitrarily overdue or a
requirement to negotiate one. Keep the actual next action. Current model
judgment cannot prove payment, inventory, delivery, prices, promotions, size/fabric
claims, return/fitting terms or channel permission. Historical messages prove a
request/promise, not current policy authority; missing facts mean check them. Never output
payment/identity changes or sending commands. Marketing follow-up is a suggestion
to the operator, not permission to message outside the allowed channel window.

Fresh analysis with needs_reply=false suppresses no-response alerts for thanks,
automatic mentions and other no-action messages. Stale analysis is never used to
assert an outstanding promise or suppress a new unanswered episode. If analysis
is unavailable, the deterministic 10-minute fallback says 'Check this incoming
message: no human reply recorded; AI assessment unavailable', rather than asserting
the customer needs an answer. Record coverage errors without sending repeated
system warnings every minute. Model failure must not erase valid factual waiting.

Immediately before EACH chunk recheck the send window and current facts; stop
unsent chunks at21:00. Confirmed exclusion removes items; fetch failures hold them
without consuming their notification identity. Preview delivery uses the same
ledger as scheduled delivery. Revalidation reduces but cannot eliminate the race
between the last read and Telegram acceptance. Before sending, fetch current facts again: replies remove waiting alerts; changed
revisions remove stale semantic tasks until reanalysis; removed/redacted/out-of-scope
conversations disappear. Snoozed semantic work is held until snoozed_until, unless
an explicitly promised earlier deadline has passed. Human closing alone doesn't
prove an evidenced promise fulfilled: analyze the changed conversation.

## Delivery and deduplication

Destination is the existing verified UMI Orders chat/topic, not a new Telegram
connection. English concise messages for Mai, no PDF for reminders. Group items
into one message per dispatch; split only to obey Telegram text limits, with a
receipt per chunk. Show conversation number/link, waiting age or due time, and
one concrete action. Evidence IDs remain in private state; do not show database
message IDs or repeated empty-deadline labels to Mai. A waiting alert and the
semantic reply task for that same episode share one item and delivery identity,
even when the cited question is later in the incoming burst. No semantic reply
notification bypasses the ten-minute timer while that factual wait exists.
Do not put raw transcripts or personal contact details in Telegram.

Ten-minute identity = conversation internal id + waiting start message id. Exactly
one attempted alert per waiting episode; hourly digests do not keep repeating that
unchanged wait. New incoming before a reply does not create another reminder.
Morning summary is separate: include outstanding overnight waits and day's tasks
once starting at the first healthy09:00-hour tick. A night's zero-business-minute wait may
appear at09:00 and get its single overdue warning at09:10; these have distinct meaning.

Semantic identity = conversation internal id + kind + sorted unique evidence IDs.
Paraphrasing alone does not create new work. Track grounded deadline changes and
a newly reached deadline separately, each notified once. Each chunk receipt stores
its item identities, including unknown attempts, across digest and alert paths.

Hourly digest: first healthy tick of each10:00–20:00 hour. Only new/changed actionable
tasks or a newly reached due time; same unchanged task is not resent each hour.
09:00 summary may repeat still-open work on a new day. Empty message is not sent.
At the first tick of each summary hour, freeze its conversation membership.
If analysis is unavailable or stale, retry those initial rows for the remainder
of that hour; completed rows retire independently. Later arrivals wait for the
next hourly digest (their ten-minute alerts still run). Discard the old membership
at the next hour. Morning waits must have started before09:00, so delayed analysis
cannot generate an early reminder for a newly arrived daytime message.
No sends outside09:00<=localtime<21:00. A missed hour is not replayed as multiple
old digests; current work appears in the next permitted dispatch.

Persist a sending marker before IPC; accepted only after a real message_id.
Timeout/ambiguous send stays unknown and is not blindly retried. Known/unknown
attempts and startup/read failures are visible through nonzero job exit and private
receipt. Failed or absent upstream data is not an empty queue. Do not mark a whole
hour delivered before its actual chunks have receipts. Concurrent ticks serialize;
successful analysis never marks Telegram delivery complete.

## Verification and delivery

Before code: independent simplicity/domain and failure-mode reviews of this spec.
User's accepted behavior is alignment authority; explain any material deviation
before implementation. Work in isolated Chatwoot and Shumabit branches.

Chatwoot tests: account authorization/isolation, read-only endpoints, display IDs,
business-hour boundaries, burst/private/bot/failed reply, edits/deletes/reopen,
snooze, support vs spam, redaction, existing unresolved backlog and complete context.
Keep existing OperationalReport regression suite green if shared helpers are extracted.
Shumabit tests:9:00/9:10,20:55→9:05; ten-minute once; later reply/new episode;
hourly changed/due-only; silence when empty; snooze and promise deadline; source
revision changed during analysis/before send; model failure; bad evidence/due time;
Telegram escaping/limits; concurrent lock; crash/unknown receipt no duplicate.

Stage without scheduled sends. Analyze the existing queue before enabling alerts
and inspect the resulting workload, so old no-action messages do not produce a
burst of unavailable-analysis fallback reminders at first launch.
Run read-only production preview and inspect representative genuine candidates
before enabling sends. Verify endpoint candidate count, duration and payload size so complete polling
finishes within its minute interval; optimize before activation if it cannot.
No fake customer conversation/purchase. Deliver one real actionable internal preview
only if there is current eligible work; otherwise record empty and observe the
natural schedule. Enable the approved jobs with scoped deployment and preserve all
existing cron entries. Confirm installed source hashes, schedule, destination,
health and one natural tick; morning/hourly windows may need later natural receipts.
Independent code review and fixes before signed commits/PRs and production delivery.

Rollback disables only these two jobs; retains receipts and leaves all customer
messages, funnel classification, Friday reporting and Meta configuration untouched.

## Review disposition

Two independent spec reviews completed. Incorporated partial-answer tasks,
no invented deadlines, authoritative product/policy checks, full input revision
binding, stable task identities, analysis fairness/timeouts, explicit pagination,
existing isolated CLI reuse, private receipt boundaries and per-chunk revalidation.
No change to the user-approved reminder timing or destination.

## Infrastructure delivery detail

Use a scoped crm-operator-reminders Ansible entry under the existing shumabit_chatwoot
role. It installs only this script's reviewed files from an exact committed local
checkout, creates private state, reads the existing Chatwoot operator token with
the existing helper (never creates/rotates it), and renders
/etc/umi/crm-operator-reminders.env (root:shumabit0640). Existing Friday model env
remains unchanged. Stage with scheduling disabled; activation installs only the
two named cron jobs, preserving the exact other entries. Back up touched remote
files/cron first and read back hashes and destination. No bot package, service
restart or broad workspace git pull. The live workspace has unrelated commits
and must retain them. Defaults leave activation false; explicit scoped rollout
turns it on after real previews. Readiness/errors integrate with existing job
health, not a new monitoring service.

## Final code review disposition

Completed independent code review found six issues, all addressed before release:
bounded late-analysis catchup for summary windows, case-insensitive model URL
rejection, shared identity for an entire unanswered burst, semantic-only revisions,
direction-aware recovered chronology, and schema-validated test fixtures. New
regressions demonstrated failure before the fixes. Runtime inference, polling cost
and accepted Telegram delivery remain production verification steps.
