# UMI patches

The `umi` branch currently sits on upstream **`v4.16.0`**.
Each patch below is a commit on top of that tag. Keep this list in sync on every rebase.

| # | Patch | Files | Why | Remove when |
|---|---|---|---|---|
| 1 | Facebook Graph API v21 pin | `config/initializers/zz_umi_facebook_fix.rb`, `app/services/instagram/messenger/send_on_instagram_service.rb` | Bundled `facebook-messenger` gem pins removed Graph API **v3.2** → outbound FB fails. Repins v21.0. Also pins the one hardcoded **v11.0** URL in the Instagram-via-Messenger send path, which survived only because Meta silently upgrades calls to retired versions. **The HUMAN_AGENT half was removed 2026-08-11** — it never took effect (`GlobalConfigService` reads `InstallationConfig` before ENV, and this install holds an explicit `false`), and reviving it would stamp `HUMAN_AGENT` on *every* outbound message, breaking all messaging if the app lacks Meta's `human_agent` permission — to recover 4 late replies per 60 days, 3 of them an internal test. | Upstream bumps the gem's Graph version and pins the Instagram send URL. |
| 2 | Widget home: storefront-aligned assistance UI | `app/javascript/widget/views/Home.vue`, `.../Home/UmiHomeComposer.vue`, `.../Home/UmiInboxLinks.vue`, `.../Home/UmiHomeWelcome.vue`, `.../Home/Article/{ArticleContainer,ArticleBlock,ArticleListItem}.vue`, `app/javascript/widget/components/{ChatHeader.vue,HeaderActions.vue,UmiIcon.vue,layouts/ViewWithHeader.vue}` (+ `components/specs/{UmiIcon,HeaderActions,ChatHeader}.spec.js`, `Home/specs/UmiHomeComposer.spec.js`), conversation: `components/{UmiMessageMeta,UmiDateLabel}.vue`, `helpers/umiMessageTime.js` (+ `components/specs/{UmiMessageMeta,UmiDateLabel,AgentMessageSignature,UserMessageSignature}.spec.js`, `helpers/specs/umiMessageTime.spec.js`), edits in `components/{AgentMessage,UserMessage,ConversationWrap,AgentTypingBubble,ChatSendButton,ChatInputWrap,MessageReplyButton,FileBubble,FooterReplyTo,ReplyToChip,template/EmailInput}.vue`, `app/javascript/widget/i18n/locale/{en,th}.json`, `app/javascript/widget/assets/scss/{woot.scss,_umi-theme.scss}`, `app/javascript/widget/helpers/umiIosWebview.js` (+ `helpers/specs/umiIosWebview.spec.js`), `app/javascript/entrypoints/widget.js`; docs: `docs/UMI-WIDGET-HOME-SPEC.md`, `docs/UMI-ASSISTANCE-DRAWER-CHROME-SPEC.md`, `docs/UMI-ASSISTANCE-CONVERSATION-SPEC.md` | Make the widget home a self-contained assistant matching the UMI storefront (drawer shell shipped theme-side). Header shows a translatable **"Assistance"** (overrides the inbox name so the agent UI stays "Website"); a **time-aware welcome** ("available within minutes" during 9 AM–9 PM Bangkok, every day; otherwise a countdown to 9 AM); a single input block — **type-to-chat composer** when there's no conversation, **"Continue conversation"** when one exists; **quick links to WhatsApp / LINE / Messenger / Instagram**; and Help Center articles that open on the **storefront** (`/blogs/help/<slug>`, "View all" → `/pages/help`) instead of the in-drawer viewer. Order: welcome → articles → links → composer. A storefront-alignment SCSS layer (`_umi-theme.scss`, imported at the end of `woot.scss`) restyles the widget to the theme: Cy Grotesk Key Regular only (loaded from the storefront's own Shopify CDN URL), the theme's ink, lines, focus ring and 16/24 px inset, squared corners, white surfaces, flat. The header uses the theme's one close cross and back arrow (`UmiIcon.vue`, the theme's own artwork) in 44 px tap areas aligned as in the cart drawer. | **Frontend core edit — keep** while the storefront relies on it (UMI product behaviour). Re-check `Home.vue`, `ViewWithHeader.vue`, `ChatHeader.vue`, `HeaderActions.vue` (close-button icon swap), `ArticleContainer` and the `conversation/sendMessage` action on each rebase; for the transcript also `AgentMessage`, `UserMessage`, `ConversationWrap`, `AgentTypingBubble`, `EmailInput`, `ChatSendButton`, `ChatInputWrap`, `MessageReplyButton`, `FileBubble`, `FooterReplyTo`, `ReplyToChip`, `entrypoints/widget.js` and the classes `_umi-theme.scss` hooks (`chat-bubble`, `agent-message`, `user-message`, `has-attachment`, `conversation-wrap`). If the theme changes its font file, update the `@font-face` URL in `_umi-theme.scss`. Keep `umiIosWebview.js` identical to the theme's `snippets/ios-field-zoom.liquid`; drop it when the theme stops treating iOS in-app browsers differently. |
| 3 | Help Center → Shopify "help" blog sync | `umi/app/services/shopify/help_center_sync_service.rb`, `umi/app/jobs/shopify/help_center_sync_job.rb`, `umi/app/models/shopify_help_center_syncable.rb`, `config/initializers/zz_umi_shopify_help_center.rb`, `lib/tasks/umi_help_center.rake`, `spec/services/umi/shopify/help_center_sync_service_spec.rb`; **core edit:** `config/application.rb` (wires the `umi/` overlay under the `Umi::` namespace via `push_dir`); docs: `UMI-SHOPIFY-HELP-CENTER-SPEC.md`, `UMI-SHOPIFY-HELP-CENTER-REVIEW.md`, `UMI-SHOPIFY-HELP-CENTER-RESILIENCE-SPEC.md` | Mirror Chatwoot Help Center articles to the storefront so the FAQ is server-rendered + SEO-indexed at `/blogs/help/<article>`. Reuses the **existing Shopify integration token** (Integrations::Hook `app_id:"shopify"`) — adds `read_content`/`write_content` + `read_online_store_navigation`/`write_online_store_navigation` to its OAuth scopes. Chatwoot stays the source of truth. | A native Chatwoot ↔ Shopify content sync ships upstream, or UMI stops mirroring the FAQ to the storefront. |
| 4 | Voice (calls): inbound Twilio → SIP softphone | `umi/app/services/voice.rb`, `umi/app/services/voice/twiml/dial_builder.rb`, `umi/app/services/voice/inbound_resolver.rb`, `umi/app/controllers/voice/webhooks_controller.rb`, `umi/app/models/channel/twilio_sms.rb`, `config/initializers/zz_umi_voice.rb`, `spec/umi/voice/twiml/dial_builder_spec.rb`, `spec/umi/call_spec.rb`; docs: `docs/CALLS_BACKEND_SPEC.md`, `docs/GROUNDWIRE_AGENT_SETUP.md` | Agent calling on phones via Twilio + Acrobits Groundwire SIP softphone — no native app, no premium-gated EE voice. Inbound Twilio call → `<Dial><Sip>` rings the on-duty agents' Groundwire with the Chatwoot contact name injected via `Remote-Party-ID`, **and logs the call** (Contact→Conversation→`voice_call` message screen-pop + status/duration tracking). **Outbound click-to-call** rings the agent's softphone then bridges to the contact, plus **optional call recording**. WhatsApp follows. Includes `Umi::Call#direction_label` so upstream's native `GET /calls` serializer renders the repointed `calls` association without a 500. | **Remove-when now firing:** upstream v4.16.0 shipped native voice on the same `calls` table (a `GET /calls` endpoint + a native `Call` model). Reconcile `Umi::Call` with that native `Call` (extend it, or retire the repoint) — see the reconciliation note below — or drop this patch once native voice is unlocked/usable for UMI. |
| 5 | Email inbox: read a Gmail label, not INBOX | `umi/app/services/imap/configurable_folder.rb`, `umi/app/services/imap/preserve_provider_config.rb`, `config/initializers/zz_umi_email_imap_folder.rb` | Stock Chatwoot hardcodes `imap.select('INBOX')`, so a shared reader mailbox (`shumabit@`, a member of the `info@`/`support@` Google Groups) would pull its whole inbox in. Prepends a configurable folder read from `channel.provider_config['imap_folder']` (+ a companion that preserves that key across OAuth token refresh); a Gmail filter labels only the group mail → the inbox ingests only that label, leaving the mailbox's other mail untouched (no archiving, no extra Workspace seat). | Upstream adds a per-inbox source folder/label for the email channel. |
| 6 | Featured Help Center articles (storefront FAQ shortlist) | `umi/app/models/article_featurable.rb`, `umi/app/controllers/public/api/v1/portals/articles_controller.rb`, `config/initializers/zz_umi_featured_articles.rb`, `spec/models/umi/article_featurable_spec.rb`; **edits (UMI-owned):** `umi/app/models/shopify_help_center_syncable.rb`, `umi/app/services/shopify/help_center_sync_service.rb`, `spec/services/umi/shopify/help_center_sync_service_spec.rb`; **widget:** `app/javascript/widget/api/{article,endPoints}.js`, `app/javascript/widget/store/modules/articles.js` (+ spec) | A `featured` axis on Help Center articles, stored in `meta` (orthogonal to `category_id` — no duplication). Concern adds `featured` / `order_by_featured_position` scopes; a prepend extends the public articles endpoint with `?featured=true&sort=featured`; the sync projects `featured`→`featured` tag + `featured_position`→`custom.featured_position` metafield; the widget fetches the featured set (fallback to most-read). Drives the storefront Assistance drawer + Explore FAQ from one curated list. | Upstream ships native article tags / multi-category, or a first-class featured/pinned-article flag. |
| 7 | Shopify customers → Chatwoot contacts sync | `umi/app/services/shopify/{client_factory,sync_lock,contact_sync_watermark,customer_contact_mapper,contact_sync_service}.rb`, `umi/app/jobs/shopify/{contact_backfill_job,contact_poll_job}.rb`, `umi/app/controllers/webhooks/shopify_compliance.rb`, `umi/app/controllers/shopify/persist_customer_link.rb`, `config/initializers/zz_umi_shopify_contacts.rb`, `lib/tasks/umi_shopify_contacts.rake`, specs in `spec/services/umi/shopify/`, `spec/jobs/umi/shopify/`, `spec/controllers/`; refactors patch #3's client construction into the shared `Umi::Shopify::ClientFactory`; docs: `UMI-SHOPIFY-CONTACT-SYNC-INVESTIGATION.md`, `UMI-SHOPIFY-CONTACT-SYNC-SPEC.md` | Proactively seed every Shopify customer as a Chatwoot contact (one-time throttled backfill + 30-min watermark poll on the existing integration token) so first-ever inbound calls/WhatsApp resolve to a real name (voice caller-ID injection is synchronous — only a pre-existing contact helps), agents can outbound-call any customer, and the base is segmentable. Adds the `customers/redact`/`customers/data_request` compliance handlers (core ignores them) and on-touch persistence of `shopify_customer_id` from the orders sidebar. Anonymization erases the whole identifiable set, not just the Shopify half: a Meta DM contact stays identifiable through their Instagram handle and profile photo, so `anonymize_contact` purges the avatar and drops `social_*`/`umi_profile_*` alongside `shopify_*`, and leaves a permanent `umi_profile_redacted` tombstone so profile enrichment cannot re-derive either from the source_id on a later pass. Inert by default: backfill is a manual rake task; the poll cron registers only with `UMI_SHOPIFY_CONTACT_SYNC_ENABLED`. | Upstream ships a native Shopify customer sync, or UMI stops proactive contact seeding. |
| 8 | FB/IG inbound message tracing | `config/initializers/zz_umi_fbig_trace.rb`, `umi/app/services/fbig_trace.rb`, `spec/umi/fbig_trace_spec.rb`; docs: `docs/UMI-FBIG-MESSAGE-LOSS-SPEC.md` | Meta delivers each webhook once (no history API) and the stock FB/IG inbound pipeline drops messages **silently** in many places (signature 400/401s, `standby` entries, unknown channels/pages, dedup, builder early-returns, reauth skips). Every decision point now logs one grep-able `[UMI-FBIG] stage=… key=value` line (`webhook_received` / `dispatch` / `rejected` / `dropped` / `persisted` with reasons + mids), so a production drop leaves a diagnosable trail. Never changes control flow; kill switch `UMI_FBIG_TRACE_DISABLED=true`. | Upstream ships equivalent per-message observability for the Meta webhook pipeline. |
| 9 | IG mixed-batch event dispatch fix | `config/initializers/zz_umi_ig_event_dispatch_fix.rb`, `umi/app/jobs/webhooks_instagram_event_dispatch.rb`, `spec/umi/webhooks/instagram_events_job_dispatch_spec.rb` | Upstream `Webhooks::InstagramEventsJob#event_name` memoizes the first messaging item's event type across the batch loop, so a webhook batching `read` + `message` items dispatches later items to the wrong handler — the message crashes ReadStatusService and is **permanently lost**. Prepend resolves the event per item. | Upstream drops the `@event_name ||=` memoization (good first-PR candidate to chatwoot/chatwoot). |
| 10 | IG fallback contact (persist DMs when profile fetch fails) | `config/initializers/zz_umi_ig_fallback_contact.rb`, `umi/app/services/instagram_fallback_contact.rb`, `spec/umi/services/instagram/messenger/message_text_fallback_spec.rb` | On the FB-page-linked IG path, a first-time contact's DM is silently dropped whenever the Graph profile fetch fails — missing **Advanced Access** to `instagram_manage_messages` (chatwoot#11578), error 230 (user consent), 9010, expired token. Prepend creates the contact from the IG-scoped id with a placeholder name (`Instagram user <last4>`) so the DM always persists; placeholder sticks until an agent renames it. | Upstream persists the message (or creates a fallback contact) on profile-fetch failure, and UMI's `instagram_manage_messages` Advanced Access is approved + verified. |
| 11 | Keep FB/IG message when attachment download fails | `config/initializers/zz_umi_fbig_attachment_resilience.rb`, `umi/app/builders/messenger_attachment_resilience.rb`, `spec/umi/builders/messages/facebook/message_builder_attachment_spec.rb` | Both Messenger-family builders download attachments **inside** the message-creation transaction; an expired Meta CDN URL (`Down::Error`) rolled back the message row and lost the whole message, text included. Prepend rescues per attachment (logs `stage=attachment_failed` + tracker) so the message survives with whatever attachments could be stored. | Upstream moves attachment downloads out of the message transaction or rescues per attachment. |
| 12 | FB/IG reconciliation vs Meta Conversations API (+flag-gated auto-heal) | `umi/app/services/fbig/{conversation_recon_service,message_heal_service}.rb`, `umi/app/jobs/fbig/conversation_recon_job.rb`, `config/initializers/zz_umi_fbig_recon.rb`, `config/initializers/zz_umi_fbig_recovery_provenance.rb`, `umi/app/models/fbig/recovery_context.rb`, `umi/app/builders/fbig_recovery_provenance.rb`, specs in `spec/services/umi/fbig/`, `spec/jobs/umi/fbig/`, `spec/builders/umi/fbig_recovery_provenance_spec.rb`; docs: `docs/UMI-FBIG-RECON-SPEC.md`, `docs/UMI-FUNNEL-SOURCE-PROVENANCE-SPEC.md` | Webhook-side code can't see messages **Meta never delivered** (subscription outages/misconfig — e.g. the `message_echoes` gap found 2026-07-22 — or drops predating the pipeline patches). Hourly cron (`low` queue) lists all in-window (6 h) message ids from the Graph Conversations API for both platforms and anti-joins against `messages.source_id`: misses log `reconcile_missing` lines (direction+sender, `suspect=multipart` labeling for the N-parts-one-row outbound class) + an always-emitted per-platform `reconcile_summary` (from `ensure`; auth errors stand down without retries). With `UMI_FBIG_RECON_HEAL=true` (default **off** in the image, **on** in production via `umi-vps-infra`), inbound hard misses are replayed through the regular webhook builders with `umi_recovered` and original `external_created_at` persisted before creation callbacks; the unsupported-inbound class (voice notes, story/reel shares) cannot be healed and surfaces as `heal_failed`, which the netdata alarm in `umi-vps-infra` watches for. A per-channel/platform/mid Redis owner lock prevents concurrent healers from replaying the same message. Kill switch `UMI_FBIG_RECON_DISABLED=true`. Spike-validated against prod (mid formats match; found a real missing FB message from 2026-06-29 — the Business-Suite echo class). | Upstream ships webhook-delivery reconciliation for Meta channels, or Meta provides delivery guarantees/replay. |
| 13 | FB contact names via Conversations participants (John Doe fix) | `umi/app/services/fbig/participant_name_service.rb`, `umi/app/builders/facebook_contact_name_fallback.rb`, `config/initializers/zz_umi_fb_contact_name_fallback.rb`, `spec/umi/builders/messages/facebook/message_builder_name_fallback_spec.rb`; **core-spec edit:** one stub line in `spec/builders/messages/facebook/message_builder_spec.rb` | Meta denies the `/PSID` profile API without the **Business Asset User Profile Access** feature (never requested pre-2026-07-23; App Review pending) and for pre-app-connection threads (error 100/33) — upstream then permanently names contacts "John Doe". Fallback resolves the name via the page-inbox Conversations API `participants` field (`?user_id=<psid>`; the source Business Suite shows; needs only already-held permissions); any lookup failure keeps stock behaviour. Prod-verified: resolved all 12 profile-locked senders. | Business Asset User Profile Access granted + profile API resolving all new senders in practice (`stage=participant_name_used` lines go quiet), or upstream ships an equivalent fallback. |
| 15 | Single Shopify Admin API version | `umi/app/services/shopify/client_factory.rb`, `config/initializers/zz_umi_shopify_api_version.rb`, `spec/umi/shopify_shared_api_version_spec.rb`, `spec/services/umi/shopify/client_factory_spec.rb`, `Gemfile.lock` (`shopify_api` 14.8.0 → 16.2.0) | `ShopifyAPI::Context` is process-global, but the core orders-sidebar controller pinned its own API version literal while the UMI jobs pinned another — last writer won for the whole process. Worse, the pinned `2025-01` had been out of support since 2026-01-01, so Shopify silently served whatever the oldest supported version happened to be (`2025-10` when this landed) and would move again each quarter with no deploy. The gem also hard-capped at `2025-01`, so the pin could not move without the upgrade. Now one constant (`Umi::Shopify::ClientFactory::API_VERSION`, `2026-01`) pins it, and a prepend routes the controller through the factory — which also puts it behind the `Context.setup` mutex it was bypassing. | Upstream reads its Shopify API version from configuration instead of a literal, or the fork stops carrying its own Shopify services. |
| 20 | Meta ad attribution capture | `umi/app/builders/fbig_ad_attribution.rb`, `config/initializers/zz_umi_fbig_ad_attribution.rb`, `db/migrate/20260811000000_create_umi_meta_ad_attribute_definitions.rb`, `umi/app/controllers/webhooks/shopify_compliance.rb`, `umi/app/services/meta/ad_attribute_definition_setup.rb`, `umi/app/services/shopify/customer_redaction_service.rb`, `umi/app/jobs/shopify/customer_redaction_retry_job.rb`, `lib/tasks/umi_meta.rake`, specs in `spec/builders/umi/`, `spec/jobs/webhooks/`, `spec/services/umi/meta/`, `spec/controllers/webhooks/`; docs: `docs/UMI-FBIG-AD-ATTRIBUTION-SPEC-R4.md` | Chatwoot captures Meta's ad `referral` object for WhatsApp (`whatsapp/incoming_message_service_helpers.rb:74`) and Twilio (`twilio/referral_params_helper.rb`) but **not** for Facebook/Instagram, so a conversation started by clicking an ad is indistinguishable from an organic one. Prepends store the whole object on `message.content_attributes[:referral]` and promote `ad_id`/`ref`/`ads_context_data.ad_title` to conversation custom attributes, with idempotent account-scoped definition provisioning (the migration seeds current Meta accounts; `umi:meta:create_ad_attribute_definitions` covers later inboxes). **Meta nests `referral` inside `message`, not beside it** — verified against a production payload; reading the top-level key returns `nil`, indistinguishable from organic, and specs pin the nesting. Promotion runs *after* the builder transaction commits, because a rescued DB error inside it would abort the transaction and kill the customer's message at COMMIT. Its telemetry rescue is itself non-raising, so even a tracker/logger failure cannot abort sibling webhook messages. Only `source == 'ADS'` promotes — Meta reuses the same key for Instagram Shops product taps. Conversation writes lock and reload before merging so concurrent sidebar attributes survive, and `conversation_updated` remains the intentional automation/webhook fanout. Erasure strips both layers atomically and enqueues a durable retry when Shopify acknowledges a failed redaction. | Upstream captures Meta `referral` for the FB/IG channels as it already does for WhatsApp and Twilio. |
| 16 | Lazy Team validation localization | `app/models/team.rb`, `spec/models/team_spec.rb` | Resolve the translated presence message when Team validation runs instead of when the model class loads. This keeps validation correct across locale/reload boundaries and avoids boot-order coupling exposed by the migration test suite. | Upstream lazily resolves Team validation translations. |
| 19 | FB/IG contact profile refresher | `umi/app/services/fbig/profile_enrichment_service.rb`, `umi/app/jobs/fbig/profile_refresh_job.rb`, `umi/app/models/profile_ledger_entry.rb`, `config/initializers/zz_umi_fbig_profile_refresh.rb`, `db/migrate/20260806000000_create_umi_profile_ledger_entries.rb`, `db/schema.rb`, specs in `spec/services/umi/fbig/`, `spec/jobs/umi/fbig/`; docs: `docs/UMI-FBIG-PROFILE-REFRESH-SPEC.md` | Chatwoot fetches a Meta profile **once**, at contact creation, and never looks again (`ContactInboxWithContactBuilder` returns early on an existing contact_inbox; the IG path gates on `contacts_first_message?`) — so contacts created while Meta denied the profile API keep their placeholder name and missing avatar forever. Prod census 2026-08-06: 154 Instagram placeholder names, 75 Facebook contacts with no avatar. Nightly capped job (04:15 Bangkok, `low` queue) walks contacts oldest-checked-first, resolving name via stored handle → profile API → Conversations `participants`, and gap-filling avatars via `SafeFetch` + lock/recheck (never `AvatarFromUrlJob`, whose guard races the patch #17 uniqueness index). Renames only exact placeholder shapes matched **per contact_inbox**, or a name still equal to the `umi_profile_name` it previously wrote — so an agent's edit ends the claim. Every write is ledgered (Contact carries no audit trail); the ledger is swept for retention, orphans, and erased contacts. Kill switch `UMI_FBIG_PROFILE_REFRESH_DISABLED=true`. | Upstream re-fetches contact profile data after contact creation, so these gaps self-heal without a sweep. |
| 18 | Instagram contacts named from their handle | `umi/app/services/instagram_handle_name.rb`, `config/initializers/zz_umi_ig_handle_name.rb`, `spec/umi/services/instagram/messenger/message_text_handle_name_spec.rb`; shared service: `umi/app/services/fbig/participant_name_service.rb` (+ `spec/services/umi/fbig/`) | With Business Asset User Profile Access granted, Meta's Instagram profile fetch **succeeds but omits `name`**, returning only `username`/`profile_pic`. Upstream passes that nil to `ContactInboxWithContactBuilder#contact_name`, which falls back to `Haikunator` — minting contacts called `lingering-sun-586`. Worse than the placeholder it replaced: a random adjective-noun name is indistinguishable from an agent's own wording, so no repair pass can safely rewrite it. Prepend on `Instagram::WebhooksBaseService#find_or_create_contact` names the contact from the handle and records it in `umi_profile_name` so enrichment may still upgrade it later. Distinct from patch #10, which covers the fetch *raising* (no contact at all). Prod census 2026-08-06: 7 such contacts, all minted within 30 days, newest the day before. `ParticipantNameService` also gained a platform keyword — Instagram participants carry only `username`, and that path answers for ids the profile API refuses with error 230 (12/12 in probe). | Upstream falls back to `username` when Meta returns no `name`, or Meta starts returning Instagram display names. |
| 22 | Instagram profile fields surfaced + Business Discovery | `umi/app/services/meta/instagram_profile_attributes.rb`, `umi/app/services/fbig/{business_discovery_service,business_discovery_enrichment,platform_resolver}.rb`, `umi/app/services/{instagram_profile_projection,instagram_profile_fields}.rb`, `config/initializers/zz_umi_ig_profile_attributes.rb`, `db/migrate/20260813000000_create_umi_instagram_profile_attribute_definitions.rb`, `db/schema.rb`, `lib/tasks/umi_meta.rake`; **edits (UMI-owned):** `umi/app/services/fbig/profile_enrichment_service.rb`, `umi/app/jobs/fbig/profile_refresh_job.rb`; specs in `spec/services/umi/meta/`, `spec/services/umi/fbig/`, `spec/jobs/umi/fbig/`, `spec/umi/services/instagram/messenger/`; docs: `docs/UMI-META-PROFILE-ENRICHMENT-SPEC.md`, `docs/UMI-META-PROFILE-FIELDS-SPEC.md` | Meta returns `follower_count`, `is_verified_user` and both follow relationships on **every** Instagram profile fetch Chatwoot already makes — unrequested — and `Instagram::WebhooksBaseService` files them in `additional_attributes`, which no sidebar, filter, automation rule or AI assistant reads. Prod census 2026-08-13: **569 contacts carried them invisibly** (196 with 5,000+ followers, 18 above 100,000, 230 following UMI, 73 verified) while **0 contacts had any `custom_attributes`** — and influencer barter is a real part of this business. Projects them into `custom_attributes` with a definition row each, live (prepend on `update_instagram_profile_link`, shared by both IG paths) and nightly. The band `instagram_audience` exists because **a `number` attribute offers only equal_to/not_equal_to in both filter UIs** (`automationHelper.js:68`, `components-next/filter/operators.js`), so "over 10,000 followers" is not authorable against the raw count — the investigation's claim that it is does not hold on this version. A second nightly pass adds **Business Discovery**, which answers for the Instagram accounts the messaging profile API refuses with error 230 (77 of 121 in probe; 43 above 10,000 followers, 20 above 100,000, largest 613,737 — all shown to agents as a bare handle with no photo) and supplies the website (often a LINE link, the only off-Meta identity Meta gives) and bio. **All 121 are reachable in one call, not two**: 117 carry the handle as a `contacts.name` that still equals the `umi_profile_name` patch 19 wrote through the participants endpoint. Rate limit is the binding constraint — the quota is shared with live message delivery and ~550 calls took it to 94% — so the pass has its **own** cap (25/night), a 90-day cooldown that doubles as the quarterly refresh (measured drift: median 6 followers/month, none over 10%, so nobody crosses a band), gap-first ordering, and it **stamps error 110 as a definitive answer** so the 44 permanently-undiscoverable personal accounts are not re-asked nightly. Resolution is split from writing: Business Discovery never reimplements the rename claim, ledger, avatar uniqueness handling or erasure re-check. The handle is validated against Instagram's own rule before being interpolated into a Graph field expression, since it can originate from an agent-typed name. Nothing writes an email — Meta yields none, and the `<psid>@facebook.com` string it does return would make a contact permanently unmergeable. | Upstream surfaces the Instagram profile fields it already stores (a sidebar section, a filter, or first-class custom attributes) and fetches public profiles for consent-blocked Instagram contacts. |
| 17 | Contact avatar uniqueness invariant | `db/migrate/20260724000000_add_unique_contact_avatar_attachment_index.rb`, `db/schema.rb`, `spec/models/active_storage/attachment_contact_avatar_constraint_spec.rb` | Enforce at most one Active Storage `avatar` attachment per `Contact` while preserving normal avatar replacement and unrelated attachments. The invariant protects ordinary live writers as well as reconciliation healing. | Upstream enforces the same Contact-avatar invariant, or Contact avatars no longer use this Active Storage attachment shape. |
| 21 | Orders sidebar honours the stored `shopify_customer_id` | `umi/app/controllers/shopify/prefer_linked_customer.rb`, `config/initializers/zz_umi_shopify_linked_customer_orders.rb`, `spec/controllers/api/v1/accounts/integrations/shopify_linked_customer_orders_spec.rb` | The core orders sidebar resolves the customer only through `customers/search.json` on `"email:<x> OR phone:<y>"` (Chatwoot's own docs say matching is by phone or email). Patch #7 has meanwhile stored the id Shopify itself returned on `contact.additional_attributes['shopify_customer_id']` for ~795 production contacts — from the backfill/poll sync and from the on-touch link — and the controller ignored it, so a contact we know is a customer still rendered an **empty sidebar** whenever the search failed to reproduce the match (phone held in a different shape on either side, an email the agent has since edited, an id inherited through a contact merge). Prepend returns the linked id straight to the action and skips the search entirely; absent or blank id falls through to upstream's search untouched. No new API scopes and no extra calls — it removes one request on the linked path. Only the id is needed: the action reads `customers.first['id']` and `fetch_orders` sends it as `customer_id`, taking nothing else from the customer record. | Upstream matches the sidebar's customer on a stored customer id rather than only email/phone. |
| 22 | Ad context private note | `umi/app/services/meta/ad_welcome_message_service.rb`, `umi/app/services/meta/ad_context_note_presenter.rb`, `umi/app/services/meta/ad_context_note_trigger.rb`, `umi/app/jobs/meta/ad_context_note_job.rb`, `umi/app/models/ad_context_note_liquid_exempt.rb`, `config/initializers/zz_umi_meta_ad_context_note.rb`, `lib/tasks/umi_meta.rake`, specs in `spec/services/umi/meta/`, `spec/jobs/umi/meta/`, fixture `spec/fixtures/files/umi/meta_ad_creative.json`; docs: `docs/UMI-META-AD-CONTEXT-NOTE-SPEC.md` | Meta answers a tapped ad menu option in 1-5s, but on Messenger that answer never reaches Chatwoot — measured 0 of 22 Messenger tap conversations over 90 days, against 8 of 8 on Instagram. The agent opens the thread, sees only the bare tap, and sends a canned block that may repeat or contradict it. A background job reads the ad creative with the page access token already on the channel and posts a **private note** carrying the greeting, which option was tapped, the options not taken, the answer the ad is configured to send, and the campaign/ad set/ad hierarchy Meta's webhook omits. **The page token reading Ads API nodes is undocumented** (it works because the grant carries `ads_read`/`ads_management`) so every failure posts a visible note rather than nothing — `SENTRY_DSN` is empty here and the Sidekiq dead set is unwatched, so an exception is not a signal. Four things are load-bearing: Koala sends an **unversioned** URL that the Ads API rejects with #2635, so `api_version` must be passed as a **symbol** key (this is the only Ads API caller in the tree); the documented `creative.page_welcome_message` is **nil** and the payload is nested and JSON-encoded, so the extractor scans rather than walking a path; `media_type` selects which `*_format` block is live, the others holding copy no customer saw; and the note is **exempted from Liquid** — Meta's greeting contains `{{user_full_name}}`, which Liquid renders to empty string, and escaping with `{% raw %}` does not work because Liquidable pre-wraps backtick spans and raw blocks do not nest. The idempotency guard is evaluated in **Ruby**: `messages.content_attributes` is double-encoded, so `::jsonb -> 'key'` matches nothing silently. Guard and insert run inside `conversation.with_lock` — two taps or a redelivered webhook otherwise race, and the bad outcome is not a duplicate but a correct note followed by a contradictory failure note. Erasure deletes the notes with patch 20's `purge_for`. | **When the ad's `ice_breakers[].response` values are made per-option and relevant, and Meta's replies become visible in Chatwoot.** Note this is deliberately *not* an upstream-shaped remove-when: upstream cannot do this (Meta documents Page tokens as unable to read ad nodes), so the honest reading is that this patch is a code workaround for a Meta-side configuration decision that has not been taken. Re-examine it when that decision is made. |
| 23 | LINE dual consumer: Chatwoot → Lumo forwarding | `config/initializers/zz_umi_line_dual_consumer.rb`, `umi/app/services/line/{dual_consumer,line_events_job_forwarding}.rb`, `umi/app/jobs/line/forward_events_job.rb`, focused LINE specs, `docs/UMI-LINE-DUAL-CONSUMER-SPEC.md` | Keep LINE's single webhook URL pointed at Chatwoot while forwarding validated raw events and the original signature to Lumo asynchronously, without putting Lumo in front of the customer inbox. | Lumo supports LINE module-channel attachment for this channel, or LINE/Chatwoot/Lumo ships a supported native fan-out mechanism. |
| 18 | LINE dual consumer: Chatwoot → Lumo forwarding | `config/initializers/zz_umi_line_dual_consumer.rb`, `umi/app/services/line/{dual_consumer,line_events_job_forwarding}.rb`, `umi/app/jobs/line/forward_events_job.rb`, focused LINE specs, `docs/UMI-LINE-DUAL-CONSUMER-SPEC.md` | Keep LINE's single webhook URL pointed at Chatwoot while forwarding validated raw events and the original signature to Lumo asynchronously, without putting Lumo in front of the customer inbox. | Lumo supports LINE module-channel attachment for this channel, or LINE/Chatwoot/Lumo ships a supported native fan-out mechanism. |
| 24 | LINE identity binding for Klaviyo marketing opt-in | `config/initializers/zz_umi_line_identity_binding.rb`, `umi/app/controllers/line_connect_controller.rb`, `umi/app/services/line/`, `umi/app/jobs/line/`, `umi/app/views/line_connect/`, `vitest.config.ts`, `docs/UMI-LINE-IDENTITY-BINDING-*`, focused specs | Bind a Klaviyo form email to a same-provider LINE identity through a signed Redis claim, LIFF verification, explicit consent, and asynchronous Klaviyo profile properties. The storefront artifact mints only from configured origins, rewrites the personalized button and QR, and supports a stronger welcome-email entry path. | Remove when Klaviyo ships a native LINE identity property or when the LINE Login channel is retired; either condition makes this integration surface unnecessary. |
| 25 | Shopify order → originating Chatwoot conversation attribution | `config/initializers/zz_umi_shopify_order_link.rb`, `umi/app/services/shopify/{message_order_linkable,order_link_token_service,order_attribution_service}.rb`, `umi/app/controllers/webhooks/shopify_order_link.rb`, `umi/app/jobs/shopify/order_attribution_canary_job.rb`, `umi/app/models/shopify_order_attribution.rb`, `db/migrate/20260817000000_create_umi_shopify_order_attributions.rb`, `db/schema.rb`, focused specs, `docs/UMI-SHOPIFY-ORDER-LINK-*`, `docs/snippets/umi-order-link.js` | Rewrites outbound Chatwoot `umi.store` links before the Message commit with a 30-day signed, Redis-backed single-use claim; the storefront carries it as the **private** cart attribute `__cw` (double underscore is Shopify's privacy marker — the order still gets the attribute, but Liquid and the Ajax API cannot read it back, so no other app on the shop origin can lift the token out of `/cart.js`; the carrier was `_cw` until a review found a single underscore is the line item property convention and leaves a cart attribute public); the HMAC-verified `orders/create` branch verifies account and customer identity before writing a durable attribution row. Mismatches are retained as `unverified` candidates and never sent to Meta/Klaviyo. Includes Shopify delivery-id idempotency, terminal/transient response semantics, Shopify redaction detachment, a low-queue canary, a runtime rewrite kill switch, and the storefront handoff without editing the theme in this repo. | Remove when Chatwoot or Shopify provides a first-class, identity-verified conversation/order attribution carrier and durable reporting surface, including webhook idempotency and compliance erasure hooks. This is an upstream capability unlikely to arrive soon; review at each upstream release. |
| 26 | Foreign-owned WhatsApp number (Chatwoot as the second app) | `config/initializers/zz_umi_foreign_owned_whatsapp.rb`, `umi/app/models/channel/foreign_owned_whatsapp.rb`, `umi/app/services/whatsapp/foreign_owned_webhook_setup.rb`, `lib/tasks/umi_whatsapp.rake`, `spec/umi/whatsapp/foreign_owned_channel_spec.rb`, `docs/UMI-SHARED-NUMBER-SPEC.md` §2.1 | UMI's WhatsApp number is provisioned and owned by **Klaviyo**; Chatwoot is a second app subscribed to the same WABA. Opt in per channel with `provider_config['umi_foreign_owned'] = true` — without the marker nothing changes. Three guards: (1) `perform` never calls `POST /{phone-number-id}/register`, and `register_phone_number` **raises** if any caller reaches it — that call is scoped to the *number*, Chatwoot invents the PIN with `SecureRandom`, so **success** is the damaging outcome (it resets the owner's two-step PIN) and failure is swallowed as `Rails.logger.warn(… "but continuing")` on an install with no Sentry. (2) The after-create auto-setup is suppressed, so saving the channel performs zero Graph writes; an operator runs `rake 'umi:whatsapp:foreign_owned_setup[<inbox_id>]'`, which aborts on failure instead of degrading to a log line plus a reauthorization banner. That also fixes the ordering — Meta refuses the phone-level override with error 100 until this app's dashboard callback is verified and `messages`-subscribed, and the URL and verify token to paste there only exist once the row is saved; the mode appends what actually has to change to Meta's misleading message. (3) `enable_voice_calling!` raises rather than POSTing `/{phone-number-id}/settings` — calling status is a setting on the **number**, not on this app, and the damaging outcome is the call succeeding, so a toggle that only raises on failure protects nobody. **Deliberately not guarded:** the phone-level override write and its teardown clear, both proven app-keyed live (spec §1.2) — blocking them would break routing and would strand Chatwoot's callback on a number UMI does not own. | Klaviyo stops owning the number, or upstream grows a first-class 'do not own this number' setup mode. |
| 27 | Help Center translations ride the Shopify sync | `umi/app/services/shopify/{article_translation_sync_service,translation_reconciler,help_center_graphql,help_center_locales,help_center_content}.rb`, `umi/app/services/help_center/{html_to_markdown,translation_import_service,translation_status_service,translation_review_list}.rb`, `lib/tasks/umi_help_center_translations.rake`; **edits (UMI-owned):** `umi/app/models/shopify_help_center_syncable.rb`, `umi/app/jobs/shopify/help_center_sync_job.rb`, `umi/app/services/shopify/{client_factory,help_center_sync_service}.rb`, `lib/tasks/umi_help_center.rake`, `config/initializers/zz_umi_shopify_help_center.rb`; specs in `spec/services/umi/help_center/`, `spec/services/umi/shopify/`, `spec/models/umi/`; docs: `docs/UMI-HELP-CENTER-THAI-SPEC.md`, `docs/UMI-HELP-CENTER-THAI-RUNBOOK.md` | Patch #3 syncs only `en`, so UMI's Thai FAQ lived **only** in Shopify as hand-written `translationsRegister` values with nothing on the Chatwoot side to keep them true. Every English edit pushed new English, Shopify marked the Thai `outdated`, and nothing surfaced it: **33 of 48 articles were stale** before the 2026-08-25 refill, one of them ("Do your clothes run true to size?") saying the *opposite* of the current English. A translation-locale article now lands as a **translation of** the English Shopify article (GraphQL `translationsRegister`, pinned to the source's `translatableContentDigest`) rather than as a second article — which is what the old locale gate existed to prevent, and does not arise for a translation because it has no handle of its own. `handle` is deliberately never translated, so Thai URLs stay identical to English. Three things carry the design. (a) **The sync is a reconciler, not a writer**: per field, absent → write, `outdated` → replace, present-and-current → *leave alone*. A fourth clause writes a current field only when it is **backed by a real Chatwoot field** and ours differs — that is what lets an author's edit reach the storefront, while derived values stay untouchable. `meta_title` has no Chatwoot field, so the *locale* decides: backed only where its `meta_title` still equals its `title`, which protects the 26 a translator phrased separately and keeps the 22 plainly-derived ones in step with a title edit. Consequence: seeding the locale writes **nothing at all** — all 228 fields present, none outdated, `translation_status` reports `0 would change` on every key; a plain writer would have replaced 26 hand-written Thai `meta_title`s and 10 `summary_html`s. (b) The **importer** that seeds Chatwoot from the Thai already in Shopify derives markdown from the stored HTML and re-renders it through Chatwoot's own renderer, refusing any article that does not come back equivalent — 96/96 bodies (48 en + 48 th) proved lossless against the live corpus. The gate covers `body_html` only, because the Thai summaries were derived from the Thai body rather than translated from the English summaries and would fail an equality check for a reason that is not an error. (c) **Drift is measured from Chatwoot's timestamps, not Shopify's `outdated` flag**, because saving any translation pins the current digest and clears that flag, so an unrelated typo fix would erase the warning while the translation was still a version behind; `translation_reviewed` exists because a review that changes nothing writes no row and so cannot move `updated_at`. (d) When English moves the reconciler replaces the Thai written against the old English — the one case where a machine string supersedes a person's — so each replacement is stamped on the translation article and rendered by `translation_review` for the translator: English title, both Thai values with markup stripped, and a link to the editor. Narrow by design: an absent field had no prior translation to review, and a field written because the Chatwoot article changed is the translator's own edit arriving. **`translationsRemove` is off by default** (`UMI_HC_TRANSLATION_REMOVE`): the mutation is per-field, but this passes every key, so it erases the whole locale for the article including values this sync never wrote — on a hand-populated locale a single mis-saved draft would take the whole article's translation, and the staging-as-drafts rollout would have wiped all 228 fields. The unpublish-vs-served divergence is reported by `translation_status` instead; narrowing removal to the article's *backed* keys would make unpublish mean unpublish safely, using the same predicate in both directions, and is the obvious follow-up. **Needs a one-time reconnect** of the Shopify integration for `read_translations`/`write_translations`, and `th` added to the portal's `allowed_locales` (Chatwoot validates category locales against it). | Upstream syncs Help Center content to Shopify with locale support, or UMI stops mirroring the FAQ to the storefront (same condition as patch #3, which this extends). |
| 28 | Assistance drawer reaches a Thai reader | `app/javascript/widget/components/pageComponents/Home/UmiInboxLinks.vue` (+ its spec), `app/javascript/widget/i18n/locale/{en,th}.json`; storefront: `snippets/chatwoot-embed.liquid` in `umi-store-theme`; docs: `docs/UMI-HELP-CENTER-THAI-SPEC.md` §12 | Loading production's widget at `?locale=th` showed the header and welcome already Thai (patch #2) but **the entire FAQ block absent** — not English, nothing: `ArticleContainer.vue` intersects the widget locale with the portal's `allowed_locales`, production allows only `en`, so the intersection is empty and the block renders zero articles. That is the acceptance criterion that fails silently, and it fails today. Fixed in three places: the storefront passes `locale: {{ request.locale.iso_code }}` to the SDK (one line, and it must **not** ship before the portal allows `th` and holds Thai articles, or the drawer gets worse); `UmiInboxLinks.vue` stops hardcoding `'Chat with us on'` and `'Call'` as JS literals — nothing outside that file mentioned them, so no translator could reach them, and its spec now asserts the i18n keys rather than the English; and 25 reachable `th.json` keys that were still English become Thai (day names, every "we will be back online…" variant, `YOU`, `POWERED_BY`, the emoji picker, the reply-to chip). 15 stay English deliberately — the pre-chat form is disabled on this inbox, Dyte is not enabled, and `PORTAL.*` is dead in this fork since patch #2 replaced the in-drawer article view. The translator's three "quick question guide" strings were traced and **match no surface that exists** in either system (nearest thing is Shopify's own MCP tool description, which is machine-facing) — recorded rather than built into a feature. | Upstream ships Thai for these widget strings, or the drawer stops being UMI-specific. |
| 29 | Paid-order reconciliation for messaging pilot | `umi/app/services/shopify/paid_order_report.rb`, `lib/tasks/umi_funnel.rake`, specs in `spec/services/umi/shopify/paid_order_report_spec.rb` and `spec/lib/tasks/rake/task_umi_funnel_spec.rb`; docs: `docs/UMI-FUNNEL-PAID-REPORT-SPEC.md` | Read-only bounded report verifies Shopify payments and refunds, separates unpaid fitting/pickup reservations from paid sales, and shows only existing verified conversation attribution. Reuses the existing Shopify token/client; no customer messages, CAPI or profile writes. | The full paid-event campaign reporting path supplies this reconciliation view, or upstream provides equivalent transaction-aware reporting. |
| 30 | Durable messaging funnel and paid outcomes | `umi/app/{models,services,jobs}/funnel/`, `umi/app/models/{conversation_event,conversion_delivery,shopify_order_financial_state}.rb`, `umi/app/services/shopify/order_financial_state_service.rb`, Shopify financial job/webhook overlay, `config/initializers/zz_umi_funnel_events.rb`, migration `20260927000000`, `lib/tasks/umi_funnel.rake`, focused specs; `docs/UMI-FUNNEL-EVENTS-SPEC.md` | Records immutable conversation evidence, operator-confirmed qualification and authoritative paid outcomes. Keeps current financial/refund state separate, queues durable delivery intent, protects commerce-owned status and clears erased identities. Account-gated, with bounded reconciliation and operational reporting. | Upstream supplies equivalent auditable conversation outcomes, Shopify transaction reconciliation and erasure-aware delivery intent, or UMI retires campaign outcome tracking. |
| 31 | Meta and Klaviyo funnel outcome delivery | `umi/app/services/funnel/{meta_client,klaviyo_client,profile_binding,delivery_service}.rb`, `lib/tasks/umi_funnel_delivery.rake`, focused service/task specs; `docs/UMI-FUNNEL-DELIVERY-{SPEC,RUNBOOK}.md` | Prepares frozen destinations, sends Messenger/Instagram qualified leads with channel-scoped identities, verifies existing Klaviyo identity, sends eligible outcomes once and records accepted/confirmed/rejected/unknown states. Rechecks erasure and qualification corrections; preserves original paid value through later refunds. No profile creation, subscription changes or customer messages. | Upstream or the native commerce integration supplies equivalent verified messaging outcomes, paid-only metrics and observable delivery/readback. |
| 32 | Confirm sales status in the existing conversation sidebar | `umi/app/controllers/funnel/operator_status.rb`, `config/initializers/zz_umi_funnel_operator_status.rb`, funnel configuration, existing custom-attribute sidebar/store/API wiring, focused request/Vitest specs; `docs/UMI-FUNNEL-OPERATOR-STATUS-SPEC.md` | Staff explicitly confirms qualification in the native dropdown; the event core records live conversation evidence while Shopify owns paid statuses. The edited-key marker prevents stale full hashes from reclassifying a customer, and rejected updates reach the existing error alert. The small frontend edits cannot be installed through a Ruby initializer. | Upstream supplies a first-class audited sales-status action with immutable commerce outcomes and explicit attribute edit intent, or UMI retires this funnel. |
| 33 | Messaging conversation cohort export | `umi/app/services/funnel/cohort_report.rb`, `lib/tasks/umi_funnel_cohorts.rake`, focused service/task specs; `docs/UMI-FUNNEL-COHORT-REPORT-SPEC.md`, `docs/UMI-FUNNEL-COHORT-REPORTING.md` | Compares first-recorded live conversation cohorts over equal outcome horizons, separates immature and incomplete evidence, deduplicates verified paid orders and keeps original paid value separate from latest refund cash. Missing spend stays unknown; no inferred ad attribution or customer data in output. | Upstream or the reporting platform supplies equivalent evidence-backed fixed-horizon paid conversation cohorts with financial coverage and privacy semantics. |
| 34 | Scheduled outcome delivery and website paid-customer linkage | Funnel delivery/readback jobs, delivery automation/customer-link/privacy services, Shopify financial/compliance integration, readback-counter migration, focused job/service/privacy specs; `docs/UMI-FUNNEL-AUTOMATION-SPEC.md` | Existing reconciliation schedules eligible outcomes and three bounded Klaviyo readbacks. Exact synced Shopify customer IDs link website buyers without inventing chat attribution. Identity/preparation holds stop export, including concurrent workers, while pre-read erasure creates durable order tombstones. | Native integrations provide equivalent paid-only outcomes, exact customer identity, bounded receipt verification and compliance erasure without custom jobs. |
| 35 | Keep upstream Heroku review-app checks on upstream PRs | `.github/workflows/deploy_check.yml` | The review-app URL belongs to upstream and uses its PR number; running this check in a fork tests an unrelated app. Fork CI skips this job; UMI image and VPS health checks remain separate deployment evidence. | Upstream guards this workflow for forks or UMI owns a review-app deployment checked by this job. |
| 36 | Manual Shopify customer and conversation purchase links | `umi/app/{controllers/shopify,services/shopify,jobs/shopify,models}/` commerce link classes; funnel projection/privacy/reconciliation; `zz_umi_shopify_manual_links.rb`; migration `20260928000000`; conversation Shopify sidebar and API; focused specs | Lets an operator associate an existing Shopify customer, draft or order with a chat, including PromptPay orders. Follows drafts into orders and reconciles payment without creating Shopify objects. Keeps customer history separate from conversion attribution. | Upstream provides explicit conversation-to-draft/order attribution and draft reconciliation, or UMI retires conversation conversion reporting. |
| 37 | Automatic exact Klaviyo profile association | `umi/app/services/funnel/{profile_binding,klaviyo_client,delivery_service,delivery_automation}.rb`, focused service specs; `docs/UMI-FUNNEL-PROFILE-RESOLUTION-SPEC.md` | Finds a unique existing profile for eligible outcomes without a manual command. Preserves manual bindings and frozen recipients, holds conflicting identities and rotates unresolved deliveries through a bounded scheduler. No profile creation or consent changes. | Upstream or native integrations resolve verified existing customer identities for these outcomes, or UMI retires the custom export. |
| 38 | Automatic conversation classification | UMI funnel classifier/client/job, transition provenance and correction watermark, scheduled reconciliation, event/report fields and focused specs; `docs/UMI-FUNNEL-CLASSIFICATION-SPEC.md` | Classifies live public sales evidence through the existing proxy, with shadow evaluation before automatic status/topic projection. Human corrections and Shopify payment states win; no public replies or orders. | Upstream provides equivalent evaluated Thai/English sales classification with evidence, operator correction and paid-state preservation, or UMI retires automatic qualification. |
| 39 | Customer context and managed labels | `config/initializers/zz_umi_customer_context.rb`; `umi/app/{controllers,jobs,models,services}/funnel/customer_*`; funnel configuration, privacy and profile binding; native custom-attribute editors and contact-store error handling; focused customer context specs | Account-scoped, default-disabled local customer facts, transactional role intent, eight customer labels and private notes; protects managed writes and customer-facing payloads, preserves lifecycle/merge/erasure ownership. `UMI_CUSTOMER_CONTEXT_ACCOUNT_IDS` enables only accounts whose schema and replacement writers have been verified. Provisioning is additive; legacy cleanup and network sync are separate operations. | Upstream supports the same customer state, transactional projection and customer-origin protection contract. |
| 40 | Human response and assessment reporting | `umi/app/services/funnel/operational_report.rb`, `lib/tasks/umi_funnel.rake`, focused operational report and rake specs | Aggregate first/subsequent human response intervals, unanswered waits, business-hours SLA and 24-hour assessment coverage. Excludes private/bot responses, distinguishes uncertain assessments from unevaluated cases, and reports missing schedule/history coverage. Read-only JSON for the weekly report; no public replies or timer service. | Upstream reports equivalent human-response cohorts, uncertainty queues and explicit schedule/history coverage. |
| 41 | Klaviyo customer context synchronization | UMI funnel Klaviyo client, profile binding and context sync, profile/segment jobs, contact/message hooks, customer mutation/projection/payload and focused specs | Resolves exact existing identities on new activity, reconciles four typed customer roles in both directions, and projects fully read configured segment membership alongside verified paid lifecycle facts. Preserves operator corrections, handles rate limits and stale reads, and prevents erased or rebound customer state from returning. Normalizes Klaviyo-cleared null payment counts only for explicit incomplete, unclassified history. Uses the customer-context account rollout flag; no profile creation or consent changes. | Native integrations provide equivalent exact identity, typed role reconciliation, segment freshness and customer privacy behavior. |
| 42 | Disjoint weekly funnel windows | `umi/app/services/funnel/report.rb`, `spec/services/umi/funnel/report_spec.rb` | Use an exclusive report end so a payment observed exactly at Friday midnight is counted in only the following week. | The funnel report is replaced by an equivalent native report with half-open period boundaries. |
| 43 | Private chat-settlement confirmation | UMI funnel settlement command/controller/job, Purchase source/delivery/privacy, Shopify financial source fields, attribution pointer migration and focused request/concurrency specs | An operator confirms or cancels the chat origin of an already-linked, verified paid order in a private note. Rechecks source identity and payment before one frozen Meta claim, excludes website checkouts, and keeps Purchase channels disabled until provider acceptance. Automation reads Shopify only for Purchases that local rows cannot already hold (unlinked, unconfirmed, canceled, missing evidence, disabled channel, over 7 days old), and an inline refresh does not also queue the same reconcile job. | Native conversation commerce supports explicit settlement origin, cancellation and equivalent verified messaging conversion delivery. |
| 44 | Current customer context aggregates | `umi/app/services/funnel/customer_context_report.rb`, report integration and focused specs | Adds non-identifying account-wide stage/role, binding and sync freshness counts to the weekly reporting source. Distinguishes unknown and expired observations without exporting customer records. | Native reports provide equivalent current customer context and explicit data freshness. |
| 45 | Complete conversation classification context | UMI classifier context/client/review export, topic correction fences, customer role/note integration, private review renderer and focused/race specs | Evaluates all available public history with verified customer facts and exact incoming evidence; keeps human corrections, applies one combined private summary and holds stale, unresolved or unaccepted model decisions. Locks captured messages through the final application boundary. Explicit offline retrospective review evaluates archived examples without changing live conversion eligibility. Uses the supported provider schema subset; evidence uniqueness remains enforced locally. Qualification evidence excludes support-only follow-up; topics retain supported earlier history. Basic shopping enquiries, reciprocal fit consultation and automatic story notices have explicit classification rules. | Native evaluated classification provides equivalent full context, evidence and correction semantics with private operator review. |
| 46 | Service reservation context | UMI customer context sync/projection and focused specs | Imports the verified Shopify service hold and its independent freshness through Klaviyo into the private customer summary, without duplicate notes on timestamp refresh. | Native customer context exposes equivalent service reservation state and observation freshness. |
| 47 | Paid ad referral continuity | UMI FB/IG attribution builder, ad context job/trigger, conversation qualification, source/race specs and delivery runbook | Keeps each ad tap and private context note tied to its retained source, freezes the eligible referral when a later message qualifies, and suppresses obsolete messaging identities after rebinding. | Native messaging attribution preserves equivalent per-source history, qualification cutoffs and private ad context. |
| 48 | Retired CRM data cleanup | `Umi::Funnel::LegacyCleanup`, rake entrypoints, privacy/reconciliation hooks and focused specs | Removes the fixed account-owned legacy labels and attributes after their writers stop; retains private expiring before-images and conditional recovery without resurrecting erased contacts or operator changes. | Stage-one cleanup is accepted, its recovery window has expired and no retained runtime needs the migration. |

| 49 | Read-only operator reminder facts | `umi/app/services/funnel/operator_queue.rb`, UMI operator queue controller/routes and focused service/request specs | Complete scoped context, revision-bound keyset queue, explicit live-activity boundary and daily Bangkok human-response timers for internal operator reminders. Old history stays available without triggering the live queue. Reuses funnel account/classifier inbox allowlists independently of classifier mode; no customer sends or new background service. | Native operator reminders provide equivalent full-history promises, human-response timing and freshness-bound internal delivery. |

| 50 | Reviewed historical conversation classification | `umi/app/services/funnel/historical_classification.rb`, historical customer projection, live classifier/context/transition and commerce fallback; focused historical and concurrency specs; `docs/UMI-HISTORICAL-CRM-AUDIT-SPEC.md` | Applies reviewed full-history classifications and customer labels to unchanged archives without reopening chats or producing advertising outcomes. Keeps manual corrections and live commerce authoritative, records one private summary, and permits later genuine buying intent to qualify with new evidence. | Historical enrichment is accepted and no retained reconstruction needs this writer; retain the evidence boundary until an equivalent native mechanism replaces it. |

| 51 | Automatic-email fact for weekly quality selection | `umi/app/services/funnel/operator_queue.rb`, `spec/services/umi/funnel/operator_queue_spec.rb` | Exposes the native automatic-email boolean in full message context so weekly quality reports exclude automatic replies without duplicating email parsing. Changes remain bound to the queue revision. | Native conversation reporting exposes equivalent automatic-message provenance. |

| 52 | Labels API token account context | `config/initializers/zz_umi_labels_api_account.rb`, `spec/requests/umi/labels_api_access_spec.rb` | Resolves account membership before the labels controller’s inherited API-access check; its duplicate account callback otherwise leaves `Current.account` unset and makes valid token requests return 500. Keeps native authentication, membership and API-feature denials. | Upstream removes the duplicate labels account callback or otherwise ensures account context precedes token API validation. |

| 53 | Instagram CAPI account field | `umi/app/services/funnel/delivery_service.rb`, `spec/services/umi/funnel/settlement_command_spec.rb` | Sends `ig_account_id`, required by live Graph v23, instead of the rejected `instagram_business_account_id`; preserves the configured account ID and existing Purchase eligibility gates. | The custom messaging conversion sender is replaced by an equivalent native sender or the supported Meta wire contract changes. |

| 54 | Collaboration customer context | `umi/app/services/funnel/{configuration,customer_context_sync,customer_mutation,customer_projection}.rb`; focused customer sync/projection/identity/request specs; CRM data contract | Adds the operator-correctable Model role and derived barter-history fact from Klaviyo to managed labels and private summaries. Reuses existing freshness, two-way role reconciliation, identity erasure and protected-field rules; missing barter evidence clears a prior label to unknown. Does not expand AI roles or payment/conversion rules. | Native customer context provides equivalent typed collaboration roles and independently derived barter history with identity and freshness semantics. |

| 55 | Private settlement command progress | `umi/app/services/funnel/settlement_command.rb`, focused settlement/request/race specs; command feedback specification | A private payment command immediately acknowledges queueing and edits the same note with its result. Preserves deleted messages, privacy erasure and existing payment/Meta eligibility. | Native conversation commerce provides equivalent private asynchronous command feedback. |

| 56 | Automatic recent conversation audience | `umi/app/jobs/funnel/segment_refresh_job.rb`, `umi/app/services/funnel/klaviyo_client.rb`, focused job/client specs; recent-intent specification | Provisions the native 30-day Klaviyo audience after a genuine confirmed qualification, with provider readback and one durable create claim. Reuses existing scheduler and keeps Chooser/Seeker refresh independent. | Native integration automatically provisions the equivalent audience from confirmed conversation outcomes. |

| 57 | Operator reminder completion boundary | `umi/app/models/funnel/operator_resolution.rb`, `umi/app/models/funnel/customer_conversation.rb`, `umi/app/services/funnel/operator_queue.rb`, `config/initializers/zz_umi_operator_queue.rb`, focused queue service/request specs | Commits a resolution time and message boundary with the native status, preserves it across stale customer projection updates, and clears resolved/pre-resolution reply waits without truncating history. Supplies a stable incoming-burst evidence digest so sync-only changes cannot revive dismissed no-reply alerts. Historical resolutions use scoped reporting events bounded by the snapshot. | Native operator reminder facts provide equivalent synchronous closure, reopen boundaries and stable waiting evidence. |

| 58 | Serialize Instagram conversation creation | `umi/app/builders/instagram_conversation_serialization.rb`, `config/initializers/zz_umi_instagram_conversation_serialization.rb`, concurrent builder specs | Holds the contact row while the existing Instagram builder selects or creates its conversation, preventing overlapping shared-post and ad-question messages from splitting into two open threads. Preserves channel and resolved-thread behavior. | Upstream serializes equivalent Instagram conversation selection/creation across workers. |
| 59 | Private weekly business report evidence | `umi/app/services/funnel/{weekly_activity_report,report,operational_report,cohort_report}.rb`, funnel rake exports and focused specs | Opt-in occurrence-time distinct activity, verified order attribution evidence, paid-customer workflow candidates (not attribution), raw response episodes and exact cohort entry records let the weekly report audit customer obligations and compare like periods. Default exports retain their aggregate privacy contract; no customer, order or delivery writes. | Native reporting supplies equivalent auditable weekly activity, fixed-cutoff response evidence and verified conversation-order attribution. |
| 60 | Revision-bound collaboration queue labels | UMI operator queue service/controller/routes and focused service/request specs | Exposes full waiting-burst IDs and label-aware analysis revisions; projects only `collaboration-pending` under the conversation lock, preserving human labels/status and safely removing lifecycle-excluded work. | Native operator queues provide equivalent purpose routing, incremental labels and revision-bound exclusion cleanup. |
| 61 | Shared label links respect explicit filters | `app/javascript/dashboard/components/{ChatList,ConversationItem}.vue`, `ConversationBasicFilter.vue`, focused component specs | Applies validated status and owner query parameters before fetching shared label queues and preserves them on card navigation, while sort changes preserve saved status preferences and native inbox permissions. | Upstream label routes support equivalent temporary query filters. |

| 62 | Customer waiting acknowledgements | `umi/app/services/customer_acknowledgement.rb`, UMI job/message/conversation callbacks, `umi/app/services/customer_acknowledgement_email_notification.rb`, `zz_umi_customer_acknowledgements.rb`, focused acknowledgement and queue specs | Configurable Facebook/Instagram, WebWidget, LINE and Twilio WhatsApp acknowledgements: immediate out of hours or once after five unanswered daytime minutes. Per-inbox activation preserves queued work for existing inboxes. Uses native template delivery, preserves human SLA, cancels closed/snoozed waits and deduplicates both modes. Marked WebWidget acknowledgements skip email continuity without consuming its Redis lock or counter; later human replies keep continuity. Channel support is code readiness, not activation. | Native Chatwoot provides equivalent delayed unanswered-message acknowledgements with cross-mode deduplication, lifecycle cancellation and channel-appropriate website continuity. |
| 63 | Quiet customer and ad context notes | `umi/app/services/funnel/customer_projection.rb`, `umi/app/services/meta/ad_context_note_presenter.rb`, focused specs | Keeps verified customer facts and the selected ad answer visible without repeating unknown fields, sync metadata, the customer's tap or campaign wrapper. Withdraws a last verified fact when it becomes unsupported. Classification audit, durable attributes/labels, source markers and erasure remain intact. | Native Chatwoot presents equivalent concise customer and ad evidence with the same privacy and audit semantics. |

## Patch details

### 1. Facebook send fix (`zz_umi_facebook_fix.rb`)
Idempotent initializer (safe even if upstream fixes it): re-pins
`Facebook::Messenger::{Bot,Profile,Subscriptions}` base_uri to
`graph.facebook.com/v21.0/me`. Paired with a one-line pin of the hardcoded
`v11.0` URL in `Instagram::Messenger::SendOnInstagramService#send_message` —
the only Graph URL in the send path the initializer cannot reach, since it is
built inline with no seam to override. A `prepend` there would have to copy the
whole method and would silently drift if upstream changed it.

**The HUMAN_AGENT half was removed 2026-08-11.** It set
`ENABLE_MESSENGER_CHANNEL_HUMAN_AGENT` via `ENV[...] ||= 'true'` intending to
put replies in Meta's 7-day human-agent window, but `GlobalConfigService` reads
`InstallationConfig` before ENV and this install holds an explicit `false`
(row 26, 2026-06-12) — so the patch documented behaviour that was never
happening. Not revived, because `merge_human_agent_tag` stamps
`messaging_type=MESSAGE_TAG` + `tag=HUMAN_AGENT` on **every** outbound message
rather than only those past 24 hours: without Meta's `human_agent` permission
granted, that breaks all outbound messaging. Measured upside is 4 replies in 60
days past the 24-hour mark, 3 of them an internal test conversation. To enable
it properly, confirm the permission and set the `InstallationConfig` row.

### 2. Widget home: composer + messenger links

Two new self-contained Vue components rendered on the widget **home** screen
(`views/Home.vue`, +2 imports / +2 template lines):

- `UmiHomeComposer.vue` — a textbox; on submit it dispatches
  `conversation/sendMessage` (the same action `ChatFooter` uses — it creates the
  conversation when none exists) and routes to the `messages` view. Visitors
  type to start chatting instead of clicking a "Start conversation" button.
  Falls back to the standard pre-chat-form flow when one is configured for a
  brand-new visitor.
- `UmiInboxLinks.vue` — quick links to UMI's other channels (WhatsApp, LINE,
  Messenger, Instagram). **URLs are hardcoded** for UMI; icons are inlined so the
  component doesn't depend on a bundled icon set.

The placeholder, the "Chat with us on" heading and the header buttons' accessible
names go through the `UMI` i18n namespace (`en.json`, `th.json`).

Help Center articles already render on home via `ArticleContainer` — connect a
portal to the inbox to populate them.

**Theme chrome (Oct 2026).** The drawer follows the storefront theme's overlay
chrome: one 10 px hairline close cross and back arrow (`UmiIcon.vue`, the theme's
own `icon-close` / `icon-back` / `icon-arrow` artwork) in 44 px tap areas that
overhang the inset as the cart drawer does, Cy Grotesk Key Regular with no weight
above 400, the cart's section-label style, the theme's outlined controls and its
dashed focus ring. `HeaderActions.vue` keeps the `close-button` class (woot.scss
uses it to show the button under `.is-mobile` / `.is-bubble-hidden`). See
`docs/UMI-ASSISTANCE-DRAWER-CHROME-SPEC.md`. The back arrow, close cross and online dot share one axis, the title's line box (`ChatHeader.vue` aligns its row to the top so the status line stays outside it); the theme centres its drawer cross the same way.

**Conversation as a transcript (Nov 2026).** No bubbles: team messages are plain
text on white, visitor messages a squared 5 % ink block, each group signed under
it by `UmiMessageMeta` (a 20 px photo for people, the name, the time in the
reader's language; "UMI, automatic" for Chatwoot's templates and automation;
"Not sent" for a failed visitor message). Day labels are `UmiDateLabel` (Intl),
typing is the word "Typing…", the email prompt wears the composer box, the send
arrows are the theme's. Cards, options, forms, articles, CSAT and the unread
popout keep Chatwoot's look. See `docs/UMI-ASSISTANCE-CONVERSATION-SPEC.md`
sections 2–3.

**Thai (Nov 2026).** `<html lang>` follows the widget's language (a watcher in
`entrypoints/widget.js`; it was empty), and Thai body and meta text get a 1.6 line
height under `:lang(th)` for its stacked vowels and tone marks. Times and day
labels already come from Intl in the reader's language. See
`docs/UMI-ASSISTANCE-CONVERSATION-SPEC.md` section 4.

**iOS in-app browsers (Nov 2026).** Fields are 14 px. Mobile Safari is kept from
zooming on focus by the storefront's `maximum-scale` viewport; in-app browsers
(Instagram, Facebook, LINE, TikTok…) and other iOS browsers keep pinch zoom, so
the storefront marks them `ios-webview` with 16 px fields instead. The widget is a
cross-origin iframe the class cannot reach, so `umiIosWebview.js` runs the theme's
exact test at load and marks the widget's own root; `_umi-theme.scss` puts fields
back to 16 px there. See `docs/UMI-ASSISTANCE-CONVERSATION-SPEC.md` section 5.

### 3. Help Center → Shopify "help" blog sync

Rebase-safe initializer (`zz_umi_shopify_help_center.rb`) that, at boot:

1. Adds `read_content` + `write_content` + `read_online_store_navigation` +
   `write_online_store_navigation` to `Shopify::IntegrationHelper::REQUIRED_SCOPES`
   (reassigns the frozen constant — no edit to the helper file), so the
   **existing** Shopify OAuth token can write blog content and URL redirects.
   **Requires a one-time reconnect** of the Shopify integration to grant the new
   scopes. The reassign is guarded: if upstream renames the constant or changes it
   from an Array, the patch no-ops and logs loudly. Upstream value as of v4.16.0 (unchanged since v4.14.2):
   `%w[read_customers read_orders read_fulfillments]` (re-verify on each rebase).
2. Includes `Umi::ShopifyHelpCenterSyncable` into `Article` — `after_commit`
   hooks enqueue `Umi::Shopify::HelpCenterSyncJob` on create/update/destroy, but
   only for the configured portal + locale (`UMI_HC_PORTAL_SLUG` default
   `umi-help`, `UMI_HC_LOCALE` default `en`).

`Umi::Shopify::HelpCenterSyncService` (namespaced under `Umi::` to avoid colliding
with a future upstream `Shopify::` content sync) does the work off the save path:
- builds a `ShopifyAPI::Clients::Rest::Admin` from the account's
  `Integrations::Hook` (same pattern as the orders sidebar), API `2025-01`;
- renders the body with **`ChatwootMarkdownRenderer#render_article`** so the
  storefront HTML matches the portal exactly;
- upserts the article into the `help` blog, matched idempotently by the
  `custom.chatwoot_id` metafield, falling back to handle match so a dropped or
  unavailable metafield can't duplicate (also sets `chatwoot_slug`,
  `chatwoot_category_slug`, `chatwoot_position`, and `global.title_tag` /
  `description_tag` for SEO). Every `single_line_text_field` value is squished to one
  line before it is sent — Shopify rejects a line break in one with a `422` that fails
  the whole article — and the `description_tag` length cap is applied after squishing;
- sends the category as a single tag: `tags` is comma-separated on Shopify's side, so a
  comma inside a category name would otherwise split it into two unrelated tags;
- published → `published:true`; draft/archived → `published:false`;
  destroyed → delete + a `301` from `/blogs/help/<slug>` to
  `UMI_HC_DELETE_REDIRECT` (default `/pages/help`); slug rename → `301` old→new
  (only while published — never 301s to a draft handle);
- transient Shopify errors (429/5xx) re-raise so Sidekiq retries; permanent 4xx
  (incl. a duplicate-handle 409) are reported once and skipped, not retried forever.

If the Shopify hook is absent or lacks `write_content`, the sync no-ops with a
single log line (so it's inert until the integration is reconnected).

`ShopifyAPI::Context.setup` reloads the `shopify_api` gem's shared Zeitwerk loader
on every call, so running it per job across Sidekiq's concurrent worker threads
raced the loader and raised `Zeitwerk::SetupRequired`. The service now configures
the context **once per process**, guarded by `ShopifyAPI::Context.setup?` +
a class `Mutex` (double-checked locking), instead of on every `#client` build.

The full design, the multi-reviewer findings, and the remaining open items /
accepted MVP limitations (per-edit N+1 metafield scan, 250-article lookup cap,
category-rename/portal-move propagation) live in `UMI-SHOPIFY-HELP-CENTER-SPEC.md`
and `UMI-SHOPIFY-HELP-CENTER-REVIEW.md`.

Config (all optional): `UMI_HC_PORTAL_SLUG`, `UMI_HC_LOCALE`, `UMI_HC_BLOG_HANDLE`
(default `help`), `UMI_HC_BLOG_TITLE`, `UMI_HC_ARTICLE_AUTHOR`,
`UMI_HC_DELETE_REDIRECT`, `UMI_HC_BACKFILL_SPACING_SECONDS` (default `3`).

### 4. Voice (calls): inbound Twilio → SIP softphone

Agents take calls on their phones in **Acrobits Groundwire** (a SIP softphone, ~$10,
no app to build) registered to a **Twilio SIP Domain**; Chatwoot orchestrates + logs.
This P0 increment wires the **inbound** path:

- `config/initializers/zz_umi_voice.rb` appends the Twilio webhook routes
  (`/umi/voice/:phone/{incoming,status,dial_status}`) and prepends
  `Umi::Channel::TwilioSms` onto `Channel::TwilioSms` (in `to_prepare`) — no core-file edits.
- `Umi::Voice::WebhooksController#incoming` resolves the channel by `:phone`, validates the
  Twilio request signature (proxy-aware URL via `FRONTEND_URL`; skippable in dev with
  `UMI_VOICE_SKIP_SIGNATURE`), and renders `Umi::Voice::Twiml::DialBuilder` output.
- `Umi::Voice::Twiml::DialBuilder` emits `<Dial answerOnBridge><Sip>` for each on-duty agent,
  **dialing the GLOBAL SIP domain** (`…sip.twilio.com`, not the edge — edge dialing fails with
  Twilio error 32220) and injecting the contact name into the **`Remote-Party-ID`** header.
  Groundwire shows that name only when its *Incoming Caller ID* priority lists Remote-Party-ID
  first (see `docs/GROUNDWIRE_AGENT_SETUP.md`).
- Agents register on the **Singapore edge** (`…sip.singapore.twilio.com`); the Twilio account is
  US1 (data residency US). Config: `UMI_VOICE_SIP_DOMAIN`, `UMI_VOICE_AGENTS` (override the
  ring set, e.g. the pilot's `agent1`), `FRONTEND_URL`.

Call logging is owned by `Umi::Call` (on the existing `calls` table); the host `:call`/`:calls`
associations are repointed to it in the initializer, and the inbound flow runs through
`Umi::Voice::{InboundCallBuilder, CallMessageBuilder, StatusUpdateService}` +
`Umi::Voice::CallStatus::Manager` (terminal-state guards). The `status` and `<Dial action>`
(`dial_status`) callbacks drive status/duration.

**Validated live** on a real iPhone + Trial account: a locked, backgrounded phone rings via
Acrobits SIPIS push, and the injected contact name shows on the call screen. App boots, 19 umi
voice specs green, rubocop clean. Full design + spike results: `docs/CALLS_BACKEND_SPEC.md`.

Outbound **click-to-call**: `POST contacts/:id/call` (overrides the premium-gated enterprise
route via `routes.prepend`) → `Umi::Voice::OutboundCallBuilder` rings the initiating agent's
SIP softphone via the Twilio REST API, then the agent's `outbound_twiml` bridges to the contact;
logged as an outgoing `voice_call`.

**Optional call recording** (opt-in via `UMI_VOICE_RECORDING`, off by default for consent/legal):
`<Dial record="record-from-answer-dual">` → the `recording` callback → `Umi::Voice::RecordingStatusService`
enqueues `Umi::Voice::RecordingAttachmentJob`, which downloads the audio via `SafeFetch` (SSRF-safe,
audio-only) and attaches it to the `Call` (idempotent, row-locked).

**Frontend** (core edits, `ConversationCallButton.vue`, `helper/voice.js`, `conversation.json`):
the header Call button fires click-to-call + a toast (no in-browser Twilio Device), and the
**inbound** in-browser call widget is suppressed via the `UMI_EXTERNAL_SOFTPHONE` flag in
`helper/voice.js` — agents answer on the softphone, while the `voice_call` bubble / call log
still renders and its status keeps updating.

**Mobile tap-to-call** (no app fork). Spiked on a real iOS device: a `link`-type custom attribute is
**copied, not opened**, so the primary mobile trigger is a **macro** (confirmed to run server-side
from the app). A global "📞 Call contact" macro (`umi:voice:create_call_macro[account_id]`) uses
Chatwoot's `send_webhook_event` action to POST the conversation to `POST /umi/voice/macro_dial`
(`macro_dial_controller.rb`, guarded by a static shared secret `Umi::Voice.macro_secret`). The
endpoint rings the conversation **assignee's** softphone and bridges to the contact (reusing the
click-to-call origination), so the call is logged and uses the business number.

An alternative signed-link trigger (`GET/POST /umi/voice/dial/:token`, `mobile_dial_controller.rb`,
`Umi::Voice.dial_url`; attribute + per-contact links provisioned via `Umi::Voice::CallLinkSetup` —
`umi:voice:create_call_attribute` + `backfill_call_links`) remains for surfaces that *open* links
(e.g. a link inside a message) rather than copy them.

**Number onboarding helper** (`otp_capture`): a phoneless Twilio number can't receive a normal
verification call, so `POST /umi/voice/:phone/otp_capture` bridges a provider's voice OTP to a
human. With `?to=+E164` it forwards to a real phone with **answerOnBridge** (the provider waits for
the human to answer before reading, so the full code is heard — and a human answer avoids the
machine-answer errors some providers return); with no `to` it falls back to `<Record transcribe>`.
Point a number's Twilio **Voice URL** here while registering it on a provider that delivers the OTP
by voice (e.g. Meta/WhatsApp Cloud API), then revert the Voice URL to `incoming`. Signature-validated.

**Still WIP** (next): hide the `voice_call` bubble's Join/Call-back buttons for the external-softphone
model; optionally ring the whole on-duty group (conference) on tap-to-call instead of just the
assignee; WhatsApp-via-Twilio — gated on the WhatsApp↔SIP live spike (spec §12 R1).

**Reconciliation with upstream native voice (follow-up, triggered by v4.16.0).** Upstream
v4.16 now ships its own voice on the shared `calls` table: an enterprise `GET /calls`
index (`CallFinder` → `@current_account.calls`) with a native `Call` model, plus
`Channel::TwilioSms#inbound_calls_enabled?` + `set_inbound_calls`, and native
`twilio/voice`/conference webhooks. Because `zz_umi_voice.rb` repoints
`account/conversation/inbox has_many :calls` and `message has_one :call` to `Umi::Call`
(same table), the native `/calls` serializer runs against `Umi::Call`. That endpoint is
enterprise-gated but **has no UI caller in the fork or upstream**, so the only real gap was
its serializer calling `direction_label` — added to `Umi::Call` (mirrors upstream) so it
renders instead of 500-ing; pinned by `spec/enterprise/controllers/api/v1/accounts/calls_controller_spec.rb`.
Remaining `Umi::Call` vs native `Call` gaps (only reached via the dormant native
webhooks/conference flow, which UMI doesn't wire): `from/to_number`, `ringing?`,
`in_progress?`, `default_conference_sid`, `by_conference_sid` scopes, several class
methods/consts, and a `STATUSES` divergence (`Umi::Call` has `missed`, upstream has
`rejected`). **Follow-up:** rework the voice patch to extend the native `Call` (or retire
the repoint and adopt native voice) in a dedicated spec — don't chase full parity inside a
rebase. Re-check this note on each upstream bump; the surface will keep growing as upstream
builds out native voice.

### 5. Email inbox: read a Gmail label instead of INBOX

`Imap::BaseFetchEmailService#build_imap_client` hardcodes `imap.select('INBOX')` (and
`fetch_available_mail_sequence_numbers` searches everything `SINCE` yesterday — no label
or read/unread filter). So an Email inbox connected to a **shared reader mailbox** —
`shumabit@`, a member of the `info@` and `support@` Google Groups — would ingest that
mailbox's *entire* inbox, not just the group mail.

`zz_umi_email_imap_folder.rb` prepends `Umi::Imap::ConfigurableFolder`, which re-selects
the folder named in `channel.provider_config['imap_folder']` after `super` (unset / `INBOX`
→ stock behaviour; a bad label name fails loud on the next fetch rather than silently
ingesting the whole inbox). Paired with a Gmail filter that applies a label (e.g. `Chatwoot`)
to mail addressed to the groups, and that label set to **Show in IMAP**, the inbox ingests
only the labelled group mail — the reader mailbox's other inbox mail is left untouched (no
archiving, no dedicated Workspace seat).

It also prepends `Umi::Imap::PreserveProviderConfig` onto `BaseRefreshOauthTokenService`:
stock `update_channel_provider_config` *replaces* the whole `provider_config` with just the
refreshed tokens, which would drop `imap_folder` on the first Google token refresh (~hourly)
and silently revert to a full-INBOX read — so it **merges** the tokens instead.

`provider_config['imap_folder']` has no UI/API (it's excluded from `Channel::Email::EDITABLE_ATTRS`);
set it via console:
`channel.update!(provider_config: channel.provider_config.merge('imap_folder' => 'Chatwoot'))`.

### 7. Shopify customers → Chatwoot contacts sync

Full design + three-lens review record in `UMI-SHOPIFY-CONTACT-SYNC-SPEC.md`
(pros/cons + alternatives in `UMI-SHOPIFY-CONTACT-SYNC-INVESTIGATION.md`). Summary:

- **Backfill**: `rake umi:shopify_contacts:backfill[account_id]` — a self-enqueuing
  page chain (250 customers/page, spaced, own `retry_on` with long backoff because
  the global Sidekiq retry cap is 3), ceiling-guarded by `customers/count.json`.
  Idempotent. **Runbook: after the chain finishes, verify
  `hook.settings['umi_contact_sync_watermark']` exists** — absence means the chain
  died (also reported to the tracker).
- **Poll**: every 30 min (sidekiq-cron, registered via per-job `create` with
  `source: 'umi'` — never `load_from_hash!`, whose purge filter is hardcoded to
  `source: "schedule"` and would wipe the core schedule), fetches
  `updated_at_min=watermark−5min`, advances the watermark only after a fully
  successful run, aborts (without advancing) past a page cap.
- **Single-writer Redis lock** per account (`Redis::Alfred`, NX+EX; the production
  Rails.cache is per-container FileStore and can't lock) shared by backfill + poll.
- **Upsert rules**: match by email then phone; fill-blanks-only (placeholder names —
  phone number / email local part / Haikunator — count as blank); never overwrite a
  different existing `shopify_customer_id` (`conflicted`); in-batch phone dedup
  (no unique DB index on phone); no-change saves skipped.
- **Compliance**: `customers/redact` → destroy (no conversations) / anonymize (has
  conversations) / strip-only on a phone-only match; `customers/data_request` →
  tracker + error log (manual export). Always answers 200 (Shopify never
  redelivers — failures go to the tracker). **Deploy gate closed 2026-07-22**: the
  app is a Dev-Dashboard app (org UMI, handle `umi-chatwoot` — not Partner/admin-
  created); app version `umi-chatwoot-4` subscribes all three privacy-compliance
  topics to `https://chat.umi.store/webhooks/shopify`, and the app config is
  version-controlled at `umi-vps-infra/shopify/umi-chatwoot/shopify.app.toml`
  (redeploy with `shopify app deploy --allow-updates`).
- Patch #3's help-center sync now builds its client through the shared
  `Umi::Shopify::ClientFactory` (single `Context.setup` mutex for all UMI Shopify
  services — two mutexes would reintroduce the Zeitwerk race).

Rollout status (2026-07-22): backfill run on production (787 contacts linked, 175
E.164 phones, watermark set); poll enabled via `UMI_SHOPIFY_CONTACT_SYNC_ENABLED`
+ `UMI_SHOPIFY_SHOP_DOMAIN` in `umi-vps-infra` (chatwoot env template) and
verified advancing the watermark each tick. **Known gap: production has no Sentry
DSN configured, so every "reported to the tracker" path (dead chains, compliance
alerts, data_request pages) currently degrades to container-log lines only** —
wire up error tracking or a log alert on `[umi-contact-sync]`/`[umi-shopify-compliance]`
errors to make those alerts real.

### 8–11. FB/IG inbound message loss (tracing + three fixes)

One investigation, four patches — full drop-point map (F1–F8 / I1–I8), design,
alternatives and runbook in `docs/UMI-FBIG-MESSAGE-LOSS-SPEC.md`. Background:
Meta delivers webhooks once; upstream drops inbound FB/IG messages silently in
several places (chatwoot#11578, #12055, #10465, #8333). All patched files were
verified byte-identical to upstream v4.16.0 before patching.

- **#8 tracing** (`zz_umi_fbig_trace.rb` + `Umi::FbigTrace`): one
  `[UMI-FBIG] stage=… key=value` line per decision point — gem rack server
  (`webhook_received`, signature `rejected`, `standby` drops, batch `error`),
  IG controller signature rejects, IG job unknown-channel drops, FB creator
  unknown-page drops, job-level `stage=error` lines with mids/sender ids
  (dead-set jobs become grep-able), and per-message `persisted` /
  `dropped reason=…` from the builders. Log-only (no control-flow change);
  every trace-field computation runs inside the helper's own rescue so a trace
  bug can lose a log line, never a webhook (pinned by a signed-webhook 200
  spec); `UMI_FBIG_TRACE_DISABLED=true` silences. Ids/mids only — never
  message text.
- **#9 dispatch fix**: red→green regression specs proved a `[read, message]`
  batch (mixed messaging array AND read-entry-before-message-entry) loses the
  message via the memoized `@event_name`.
- **#10 fallback contact**: red→green spec proved a first-time contact's DM is
  dropped when the profile fetch raises (Advanced Access / 230 / auth errors);
  now persists with contact name `Instagram user <last4>`. **Product-visible
  behaviour change**: placeholder contacts appear in the CRM (name is permanent
  until renamed — enrichment only runs on first contact), including for echo
  threads (agent DMs a new user from the native app). Kill switch:
  `UMI_IG_FALLBACK_CONTACT=off` restores stock drop behaviour.
- **#11 attachment resilience**: red→green spec proved a `Down::TimeoutError`
  during attachment download rolled back the whole FB message; the prepend on
  `Messages::Messenger::MessageBuilder#attach_file` (covers the FB and IG
  builders; deliberately NOT the whole `process_attachment`, so a rescued
  DB-level error can't poison the open transaction) keeps the row's
  `external_url`, reports to the tracker, and lets the message survive.

Prod verification: DM the IG account + FB page, then
`docker compose logs rails | grep '\[UMI-FBIG\]'` should show
`webhook_received → persisted`; any real drop now leaves a
`rejected/dropped/error reason=…` line. Env-level causes still apply (Advanced
Access approval, token freshness, subscription fields) — see the spec's runbook.

### 12. FB/IG reconciliation vs Meta's Conversations API

Design + three-lens review record + spike results in
`docs/UMI-FBIG-RECON-SPEC.md`. The third layer of the FB/IG stack: webhooks
(live) → trace #8 (diagnose) → recon #12 (detect what Meta never delivered).
Hourly scan, 6 h window (six-fold cover of the cadence), grep-able
`reconcile_missing` / `reconcile_summary` lines in the same `[UMI-FBIG]`
prefix (own logging helper — removable independently of #8). Auth failures
stand down without Sidekiq retries (sustained 4xx against Graph is itself a
subscription-health risk). Auto-heal (`UMI_FBIG_RECON_HEAL=true`, default
off in the image, on in production) replays inbound hard misses through the
regular webhook builders — contact creation, dedup and attachment degradation
behave exactly as live. A scoped, source-matched builder extension stores
`content_attributes.umi_recovered` and the original provider timestamp in
`content_attributes.external_created_at` before creation callbacks. Missing or
invalid source time remains null; the recovered marker still excludes fresh
funnel evidence. Existing live messages found during replay are not relabeled.
Recovered rows carry heal-time `created_at` (accepted; original timestamp
is stored separately), which is the second reason the cadence is hourly: a
daily cycle would drop a recovered row up to a day below its place in the
thread. The August audit behind the cadence change is recorded in the spec.

The completed one-time history importer and its shared writer lock have been
retired. `MessageHealService` now has no importer-only skip branch. A narrower
per-channel/platform/mid owner lock prevents concurrent healers from replaying
the same message. The independently useful Contact-avatar invariant is patch
17.

### 13. FB contact names via Conversations participants (John Doe fix)

Meta's `/PSID` User Profile API answers only for apps with the **Business
Asset User Profile Access** feature (App Review submitted 2026-07-23, was
never requested before) and denies pre-app-connection threads outright with
error 100/33 — upstream then names the contact "John Doe" forever. The same
names ride the page-inbox Conversations API (`?user_id=<psid>&fields=participants`,
the source Business Suite itself displays), which needs only permissions the
app already holds. `Umi::FacebookContactNameFallback` prepends
`process_contact_params_result` to use it before accepting a placeholder;
`Umi::Fbig::ParticipantNameService` does the lookup (nil on any failure →
stock behaviour, pinned by spec). Red→green: profile-denied sender named from
participants; lookup-also-fails path keeps John Doe. **Core-spec edit:** one
`get_connections` stub line added to
`spec/builders/messages/facebook/message_builder_spec.rb` (the new call the
fallback makes). One-off backfill run 2026-07-23: 12 existing John Does
renamed via the same data (console, not code).

### 16. Lazy Team validation localization

`Team` resolves its translated presence message through a validation-time
callable instead of at model class load. This avoids locale and reloader
coupling while preserving the upstream validation contract.

### 17. Contact avatar uniqueness invariant

The partial unique Active Storage index permits at most one `avatar`
attachment for each `Contact`. It applies to all attachment writers, not only
FB/IG reconciliation. The regression spec proves direct duplicate rows are
rejected while ordinary avatar replacement still succeeds and leaves one row.

### 20. Meta ad attribution capture

Four things here are load-bearing on rebase, not stylistic — change any of them
and the patch degrades silently rather than failing:

1. **`referral` is nested inside `message`.** Meta delivers
   `messaging[:message][:referral]`, *not* `messaging[:referral]`. Verified
   against a real production payload (Chatwoot logs the whole Instagram
   messaging entry at `instagram_events_job.rb:53`, so this needed no new code
   to establish). Reading the top-level key returns `nil`, which is
   indistinguishable from an organic conversation — the failure is invisible.
   The spec pins it: reverting the path fails 4 of 9 examples.
2. **Promotion runs after the builder transaction commits.** Both builders wrap
   everything in one transaction and swallow `StandardError`. A rescued
   *database* error inside that transaction leaves it aborted, so the customer's
   message dies at COMMIT anyway — the failure mode
   `Umi::MessengerAttachmentResilience` documents. Storing on the message
   happens inside (pure in-memory, safe); the conversation write happens after.
3. **Only `source == 'ADS'` promotes.** Meta reuses `message.referral` for
   Instagram Shops product taps, which carry a `product` object and no ad.
   Promoting those would label organic conversations as ad-driven.
4. **Conversation keys are cleared before writing, never merged.** A bare merge
   leaves a previous ad's `meta_ad_title` beside a new ad's `meta_ad_id`,
   producing a record describing an ad that never existed.

The migration seeds three `CustomAttributeDefinition` rows scoped to accounts
owning a Meta channel. They are not decoration: the sidebar maps over
definitions rather than stored values, and an automation rule referencing an
undefined key **cannot be saved at all**. Note it only seeds accounts that
already have a Meta inbox at migration time.

`ref` is set per-ad by whoever builds the campaign and is absent unless they set
it — current production ads carry `source`, `type`, `ad_id` and
`ads_context_data` only. The patch degrades to `ad_id` rather than capturing
nothing.

**Subscription finding, measured against the live page:** Meta's docs say ad
referrals require both `messages` and `messaging_referrals` subscribed. The live
field set is six fields with `messaging_referrals` **absent**, yet Instagram
referrals arrive with complete `ad_id`. So the documented requirement does not
bind on the Instagram surface. **Facebook is unverified** — if Messenger ad
threads log `stage=referral_absent` while Instagram ones don't, the subscription
is the difference; add it by reading the live set first and never via
`channel.subscribe`, which rescues `StandardError` and returns `true` so a
failed re-subscribe looks successful.

### 22. Ad context private note

Three things here will look like style choices on a rebase and are not:

1. **`api_version` is passed as a symbol key.** `Koala.config.api_version` is
   nil in this app and nothing sets it, so a string key falls back to nil and
   Koala sends an unversioned URL. Graph Page calls tolerate that; the Ads API
   rejects it outright with `(#2635)`. Every other Koala caller in this tree is
   a Page call, which is why this only bites here.
2. **The welcome message is found by scanning, not by path.** Meta documents
   `creative.page_welcome_message`; that field is empty and the real payload is
   a JSON-encoded string nested under `object_story_spec.<media>_data`. Reading
   the documented path returns nil, which is indistinguishable from "this ad has
   no welcome message" — the same silent-nil class as patch 20's nested
   `referral`.
3. **The note must never go through Liquid.** `Liquidable` runs `before_create`
   on outgoing messages including private notes, and Meta's greeting contains
   `{{user_full_name}}`, which is not a Chatwoot drop and renders to empty
   string. Escaping was tried and does not work: `liquidable.rb` rewrites
   backtick spans into raw blocks of its own, raw blocks do not nest, and the
   resulting `Liquid::SyntaxError` is rescued — leaving literal `{% raw %}`
   markers in the note. Not rendering at all also closes an injection route,
   since the text is chosen by whoever can edit the ad.

Reporting safety is proven by spec rather than argued: private notes satisfy
neither `human_response?` nor `valid_first_reply?`, so `waiting_since`,
`first_reply_created_at` and `ReportingEvent` are untouched and ad conversations
stay in Unattended. **`private: true` carries two of those three guards on its
own** — `update_waiting_since` skips the outgoing branch before
`human_response?` is consulted — so the counterfactual examples all clear
`private` and vary the second axis. Mutating only the sender proves nothing.

`messages.content_attributes` is double-encoded (a `json` column plus a `store`
coder), so `content_attributes::jsonb -> 'key'` matches **nothing, silently**.
Measured: `external_echo` returns 0 rows via SQL and 5029 via Ruby. Any predicate
on that column has to be evaluated in Ruby or double-decoded first.
**Patch 20's `purge_for` still carries this defect for its `referral`
predicate** — harmless only while no referrals are stored, which stopped being
true when `messaging_referrals` was subscribed on 2026-08-12. Needs its own fix.
### 19. LINE identity binding for Klaviyo marketing opt-in

The UMI overlay serves a LIFF handoff at `/line-connect`, mints signed
short-lived single-use claims from the Klaviyo form event, verifies raw LINE ID
tokens plus the same-provider OA follow, and queues the verified LINE identity
into Klaviyo profile properties. The storefront snippet and operator runbook
live under `docs/`; the snippet rewrites both the step-2 button and local QR.
Redis GETDEL single-use consumption, explicit consent, provider timeouts/retries, CORS,
and alertable `[UMI-LINE]` summaries keep the public handoff bounded.
Remove when Klaviyo ships a native LINE identity property or when the LINE Login channel is
retired; either condition makes this integration surface unnecessary.
Files: `config/initializers/zz_umi_line_identity_binding.rb`,
`umi/app/controllers/line_connect_controller.rb`, `umi/app/services/line/`,
`umi/app/jobs/line/`, `umi/app/views/line_connect/`,
`vitest.config.ts`, `docs/UMI-LINE-IDENTITY-BINDING-*`,
`spec/requests/umi_line_identity_binding_*.rb`, and `spec/services/umi/line/`.

## Completed one-time operations

The historical Facebook/Instagram archive and profile migration formerly
registered as patch 14 completed in production and its executable surface was
removed. The exact aggregate outcome, accepted writeful Instagram exception,
full imported-conversation read-state audit, release identity, and sealed
evidence checksums are recorded in
`docs/UMI-FBIG-HISTORY-MIGRATION-RECORD.md`.

The migration and schema history for the partial unique Contact-avatar index
remain as active patch 17 because the invariant still protects ordinary and
reconciliation-heal writes. The retired implementation remains available in
Git ancestry but is not a supported operator workflow.

| 64 | Staff Shopify product shares with conversation attribution | `umi/app/services/shopify/product_{card_service,source,delivery}.rb`, `umi/app/controllers/shopify/product_{shares_controller,retry}.rb`, `config/initializers/zz_umi_product_cards.rb`, focused service/request specs, `docs/UMI-PRODUCT-CARDS.md` | Stores verified product facts and attributed CTA on one normal service-principal outgoing row per private staff source. Default-off Facebook/Page-linked Instagram generic delivery records acceptance, rejection or uncertainty; Instagram sends structured template arrays as JSON; Retry preserves facts and blocks uncertain replay. A command source, for product shares, Retry, and draft and payment commands, counts only with the signed-in mark of its own sender (patch 77), so a note written with the shared access token is refused. Only the card row the shares endpoint recorded on that note is dispatched or retried, and Retry needs a signed-in session. This does not stop the shared token from posting public replies natively, and Chatwoot trusts the card facts the bridge posts. The Instagram and Messenger row summary tells staff only what the card shows (its price, or "No price shown"), and the template cuts a title or subtitle over Meta's 80-character limit with an ellipsis, never the link. | Native Chatwoot commerce messages preserve equivalent Shopify conversation attribution and staff-request provenance. |
| 65 | Cloud WhatsApp product shares and visible catalog enquiries | `umi/app/services/shopify/cloud_product_{provider,incoming}.rb`, `umi/app/services/shopify/commerce_cloud_inboxes.rb` (the Cloud commerce inbox set, also read by patch 66's draft commands), Cloud branches of product delivery/endpoint and initializer, focused Cloud specs, `docs/UMI-CLOUD-PRODUCT-SHARES.md` | Reuses the staff source and attributed PDP row for one default-off Cloud image/text share in a live session. Makes product enquiries and catalog-order IDs visible without inventing a Shopify order or mapping absent catalog data. More than one Cloud number can serve commerce: `UMI_COMMERCE_CLOUD_INBOX_IDS` (comma-separated positive integers, e.g. `3,10`) wins whenever it is present, and a present list that is empty or malformed admits no Cloud inbox rather than falling back; without it the single `UMI_COMMERCE_CLOUD_INBOX_ID` (default 3) applies exactly as before. | Native Chatwoot Cloud commerce supports equivalent attributed product shares and safe visible catalog enquiries. |

| 66 | Staff-created Shopify draft association | `umi/app/controllers/shopify/draft_commands_controller.rb`, `umi/app/services/shopify/draft_command.rb`, `config/initializers/zz_umi_draft_commands.rb`, `spec/requests/umi/draft_commands_spec.rb`, `docs/UMI-DRAFT-COMMANDS.md` | Verifies the staff source, current contact, exact Shopify basket and source marker before using existing unpaid-draft linkage; exposes exact linked-purchase identity for private QR preparation. No payment or invoice sending. | Native Chatwoot staff draft creation provides equivalent source-bound association and requester audit. |

| 67 | Assistance widget without "Powered by Chatwoot" | `app/javascript/widget/components/layouts/ViewWithHeader.vue` | The widget footer linked to chatwoot.com under UMI's Assistance drawer. The layout now always renders `Branding` with `disable-branding`, so only its 12 px bottom spacer remains. This edits MIT-licensed widget code; the `disable_branding` account feature flag (sold as an Enterprise plan feature) stays off. | Chatwoot offers a supported way to hide the link on this plan, or UMI moves the widget off Chatwoot. |

| 68 | Chat images without a duplicate file card | `app/javascript/widget/components/{AgentMessage,UserMessage}.vue`, `app/javascript/widget/components/specs/MessageAttachments.spec.js` | Upstream bug: `<FileBubble v-else>` paired with the video bubble's `v-if`, not the image's, so every photo in the widget also rendered a "Download" file card. The video bubble is now `v-else-if`, so the chain reads image → video → audio → file and a photo that fails to load still falls back to the file card. | Upstream chains the attachment bubbles with `v-else-if`. |
| 69 | CRM message-window evidence | `umi/app/services/funnel/{message_window,operator_queue,operational_report}.rb`, focused service/request specs, `docs/UMI-OPERATOR-REMINDERS-SPEC.md` | Adds queue list/detail capability and cutoff-based window evidence to retained unanswered report episodes. Separates native and trustworthy incoming chronology, keeps closed work unanswered, and treats unapproved human extensions as unknown. | Native operator queue and operational evidence expose equivalent cutoff-based reply deadlines and chronology uncertainty. |
| 70 | Quiet arguments for high-volume jobs | `config/initializers/zz_umi_job_log_arguments.rb`, `umi/app/jobs/funnel/{customer_projection_job,profile_sync_job}.rb`, `spec/jobs/umi/job_argument_logging_spec.rb` | `EventDispatcherJob`, `ActionCableBroadcastJob`, `Umi::Funnel::CustomerProjectionJob` and `Umi::Funnel::ProfileSyncJob` run ~7.5k (profile sync ~2.5k) times an hour. Active Job logged every enqueue and perform with full arguments, 2–3.5 KB per line, about 90 MB of Sidekiq journal an hour holding event payloads, customer attributes and ActionCable pubsub tokens. `log_arguments = false` keeps the job class, id, queue, timing and failures in the log and drops only the arguments. | Upstream stops logging these jobs' arguments, or the funnel stops re-projecting unchanged records so the volume no longer matters. |
| 71 | Funnel timestamp-only writes without fan-out | `umi/app/services/funnel/customer_mutation.rb`, `umi/app/jobs/funnel/{customer_projection_job,profile_sync_job,reconcile_job}.rb`, `spec/services/umi/funnel/freshness_writes_spec.rb`, `spec/jobs/umi/funnel/segment_refresh_job_spec.rb`, `docs/UMI-FUNNEL-WRITE-AMPLIFICATION-SPEC.md` | Segment refresh and profile sync rewrite every Klaviyo-linked contact every ~10 minutes with new bookkeeping timestamps. Each full save fired a CRM projection job, a `contact.updated` dispatch and an agent broadcast, about 22k jobs an hour, although ~16 real changes happen an hour. `CustomerMutation` now persists a write that moves only those timestamps with `update_columns`; any other change, a new or missing key, or a no-op write keeps `save!`. `ReconcileJob` re-projects linked customers with unresolved conversations each tick, so the time-relative service-reservation note line stays true. | The funnel's sync timestamps leave the contact row, or the funnel stops re-checking every linked customer on a fixed cadence. |
| 72 | One Shopify customer per contact | `umi/app/services/shopify/{customer_binding,manual_link_service,contact_sync_service}.rb`, `umi/app/controllers/shopify/{commerce_controller,persist_customer_link,contact_binding_guard,widget_contact_keys}.rb`, `umi/app/jobs/shopify/{draft_link_reconcile_job,customer_redaction_retry_job}.rb`, `umi/app/services/shopify/customer_redaction_service.rb`, `umi/app/controllers/webhooks/shopify_compliance.rb`, `config/initializers/zz_umi_shopify_single_binding.rb`, `app/javascript/dashboard/i18n/locale/en/conversation.json`, `spec/services/umi/shopify/{customer_binding_race,manual_link_service,contact_sync_service}_spec.rb`, `spec/requests/umi/{shopify_commerce,shopify_customer_binding}_spec.rb`, `spec/jobs/umi/shopify/draft_link_reconcile_job_spec.rb`, `spec/controllers/api/v1/accounts/integrations/shopify_persist_customer_link_spec.rb`, `spec/controllers/webhooks/shopify_compliance_spec.rb`, `docs/UMI-SHOPIFY-SINGLE-BINDING-SPEC.md` | Two contacts carrying one Shopify customer make every paid event of that customer `customer_ambiguous`: no contact, no attribution, and the Klaviyo delivery waits. The sync created such duplicates for chat customers whose bound contact has other identifiers, and the panel, the orders sidebar and sync `enrich` bound whichever contact they looked at. Every writer of `shopify_customer_id` (panel link and auto-link, orders sidebar, sync `enrich` and both creates, the agent contacts API) now refuses to bind a customer another contact carries, checking and writing under one per-(account, customer) advisory lock taken after the contact row lock. Writing the same customer again stays allowed, and the existing duplicate pairs are never unbound, merged or moved. Panel actions and the contacts API answer 422 `customer_bound_elsewhere` with nothing written; the panel `GET` shows no linked customer; sync counts `bound_elsewhere`. Widget visitors can no longer send sync-owned `shopify_*` keys. **Compliance-path change:** `customers/redact` now also erases an unbound exact-email contact when other contacts carry the id, restoring the reach erasure had before G kept such contacts unbound; a contact bound to another customer is never touched, and a failed step leaves the durable `CustomerRedactionRetryJob` (with `unbound_only: true`), whose erasure re-checks the contact under its own row lock and erases it, or reports a gap if it was bound meanwhile. | Upstream links contacts to one external commerce customer with a uniqueness guarantee, or UMI stops binding Shopify customers to contacts. |
| 73 | Waiting acknowledgements skip continuations and symbol-only bursts | `umi/app/services/customer_acknowledgement.rb`, `spec/services/umi/customer_acknowledgement{,_channels,_concurrency}_spec.rb`, `docs/UMI-CUSTOMER-ACK-CONTINUATION-SPEC.md`, `docs/UMI-CUSTOMER-AUTO-REPLIES-SPEC.md` | Patch 62 treated every customer message after a human-direction reply as a new wait, so thanks, closings, emoji and Instagram story reactions received "Sorry to keep you waiting" or the night hours notice (census: 39 of 106 sends answered no request). A burst is now not acknowledged when its first eligible message comes within 12 hours of a successful human-direction reply in the same conversation (measured from that message, never from job time, so a suppressed burst stays quiet until a reply, resolve or snooze), or when every public incoming row of the burst is symbols only (punctuation, emoji; any letter, digit, question mark, non-story attachment or deleted row keeps it). Copies, the five-minute delay, markers, lifecycle guards, transports, inbox scope and `started_at` are unchanged; customer messages, the operator queue and staff handling are untouched, only the automatic notice is withheld. Conversation-local by design: a message in a new conversation after a resolve is judged as new. | Native Chatwoot acknowledges only genuinely new unanswered waits, or UMI replaces automatic waiting notices with a request-aware reply. |
| 74 | First authenticated human reply claims an unassigned conversation | `umi/app/controllers/conversations/first_responder_claim.rb`, `umi/app/controllers/conversations/signed_in_session.rb` (the shared signed-in session check; keep it while any patch that includes it stays), `config/initializers/zz_umi_first_responder_claim.rb`, `spec/requests/umi/first_responder_claim{,_race}_spec.rb`, `spec/enterprise/requests/umi/first_responder_claim_captain_spec.rb`, `docs/UMI-FIRST-RESPONDER-CLAIM-SPEC.md` | While the team shares one unassigned queue with native auto-assignment off, ownership otherwise needs an explicit Assign to me. A public reply now assigns its sender, once, when the conversation is open with no human or bot owner and its inbox is listed in InstallationConfig `UMI_FIRST_RESPONDER_CLAIM` (absent means off). An agent account can also own the automation access tokens, so a reply claims only when the request is not token-authenticated and the client devise validated for it belongs to an interactive sign-in session row (impersonation and server-minted tokens have none): an authenticated session of that user, not proof of who is at the keyboard. The claim runs after the reply commits, under a row lock, with the native self-assignment activity; the first successful claim wins, a later failed delivery keeps the owner, and a claim error is logged without changing the reply. Existing assignments are never changed and nothing is replayed. | Native Chatwoot assigns the first replying agent with authenticated-human provenance, or the shared queue is no longer needed. |
| 75 | Unsent Shumabit drafts are not staff evidence in the operator queue | `umi/app/services/funnel/operator_queue.rb`, `spec/services/umi/funnel/operator_queue_spec.rb`, `spec/requests/umi/operator_queue_spec.rb` | The Shumabit bridge posts its unsent reply drafts as private notes from the same User account staff also write with, so the operator-queue export marked them `human: true`. The reminder consumers then accepted a draft as current, schedule and watermark evidence: an unsent suggested promise could become a scheduled staff commitment, and a draft changed the analysis revision. The export now omits a message only when it is a private outgoing note whose sender is the User `UMI_COMMERCE_BRIDGE_USER_ID` and whose `content_attributes` carry `shumabit_bridge: true` plus a `shumabit_draft` object (the bridge's draft-path marker). The query adds only the `shumabit_bridge` value and whether `shumabit_draft` is an object, never marker content. That user's marker-less notes, mention answers, command receipts and commerce notes, notes by other users, public messages, and everything when the env id is absent are unchanged; waiting, first response, `active_since` and the message window already ignored private notes. Deploying it changes the revision of every in-scope conversation holding such a draft, which the reminder side treats as a one-time re-analysis. | The bridge posts drafts through a sender native Chatwoot already treats as non-human (an agent bot), or the operator queue stops deriving human evidence from the message sender. |
| 76 | Suggest reply loads the Shumabit draft in configured inboxes | `umi/app/services/shumabit_reply/{configuration,evidence,status_client,loader}.rb`, `umi/app/controllers/shumabit_reply/{rendering,tasks_loader,completions_controller}.rb`, `umi/app/controllers/conversations/signed_in_session.rb` (the shared signed-in session check), `config/initializers/zz_umi_shumabit_reply.rb`, `spec/services/umi/shumabit_reply/{evidence,loader}_spec.rb`, `spec/fixtures/files/umi/shumabit_channel_parity.json` (byte-identical in the bridge's suite), `spec/requests/umi/shumabit_reply_spec.rb`, `spec/enterprise/requests/umi/shumabit_reply_spec.rb` | The Shumabit bridge already writes a private reply draft for each new customer message, but the native Suggest reply button on web and the upstream mobile app only knows Captain generation. For inboxes listed in InstallationConfig `UMI_SHUMABIT_REPLY` (absent means off; a present but invalid value answers `unavailable` everywhere and never falls back to Captain), the button now only loads: it serves the `reply` field of a trusted bridge note (exact bridge marker, bridge user `UMI_COMMERCE_BRIDGE_USER_ID`) whose recorded eligible-input digest equals the conversation's current one, after reading the contact fresh before any note and again before returning text; a redacted or missing contact gets a fixed 422. The reply must fit its channel profile's limit in UTF-16 units, the same as the bridge's: web widget 10000, Facebook Page 1000, WhatsApp Cloud 4096, Twilio SMS 320 and Twilio WhatsApp 1600 (by the Twilio channel's `medium`), LINE 2000, email 25000. Any other inbox type, Twilio medium or WhatsApp provider never loads (`invalid`). Otherwise it asks the bridge's metadata-only status (`UMI_SHUMABIT_BRIDGE_URL`, 2 s/3 s, no redirects, strict shape) and answers a fixed English reason. The caller must be an interactive sign-in session (as patch 74) that may open the conversation natively; refusals are 403, never 401. While the bridge is still working, the tap answers 422 with two Rails-built wait headers, and a new `GET .../umi/shumabit_reply/:display_id/completion` repeats every check for a proxy-held wait without offering another. Nothing admits, generates, retries, writes or posts; staff text, note text and credentials never reach responses or logs. | Native Chatwoot lets an external drafting service answer Suggest reply directly, or UMI stops serving Shumabit drafts behind the native button. |
| 77 | Private notes record a signed-in sender | `umi/app/models/signed_in_note_provenance.rb`, `umi/app/controllers/conversations/signed_in_note_provenance.rb`, `umi/app/controllers/conversations/signed_in_session.rb` (the shared signed-in session check, also used by patches 74, 76 and 64: keep it while any of them stays), `config/initializers/zz_umi_signed_in_note_provenance.rb`, `spec/requests/umi/signed_in_note_provenance_spec.rb`, `spec/models/umi/signed_in_note_provenance_spec.rb` | Shumabit follows a private `@shumabit` note as staff direction only when it was written from a signed-in session, but the automation can share a staff member's own account and write with its access token, so the sender alone proves nothing and Chatwoot stores nothing about how a message was authenticated. A messages request that is not token-authenticated and whose devise client belongs to one of the user's session rows (the first-responder claim's check) makes the server write `content_attributes['umi_signed_in_sender_id']` with the sender's id on the private outgoing note that user sends. Every other create (token requests, other actions, jobs, services, webhooks) drops any value a client supplied; an update can remove it (delete, retry) but never add or change it; and the scoped sender is cleared when the action ends however it ends. It proves a signed-in session of that user, not who is at the keyboard and not who wrote the text. Whoever can sign in as that user can write marked notes: the password holder, a mailbox that can recover the account, an administrator who creates or edits accounts, a Platform App login link, or anything holding that session's headers. Sessions signed in before upstream v4.15, or through signup, password reset, confirmation or an invitation, have no session row, so their notes stay unmarked until the next normal sign-in. Writes that skip callbacks are not guarded. Patches 64 and 66 read its key for commerce command sources: keep it while they stay. | Chatwoot records natively how a message was authenticated, or the automation stops sharing a staff member's account. |
| 78 | Access-token profile requests cannot change the login email | `umi/app/controllers/profile_email_guard.rb`, `config/initializers/zz_umi_profile_email_guard.rb`, `spec/requests/umi/profile_email_guard_spec.rb` | The login email decides who can recover the account, yet native `PATCH /api/v1/profile` lets an access-token request change it without the current password (only a password change asks for one), and reconfirmation then makes the new address the login. A token-authenticated profile request that would change the email, mixed with signed-in headers or not and including a blank value or the address of a pending confirmation, is now refused with 403 `email_change_requires_signed_in_session` before anything in the request is applied. An email equal to the current one as Devise normalises it (stripped, lower case) is not a change, every other supported profile field still updates with a token, and signed-in web and mobile email changes keep the native reconfirmation flow. This closes one way to turn an access token into a sign-in; it does not protect against whoever already controls the account's mailbox, administrators, Platform Apps or holders of a signed-in session. | Upstream requires the current password or an interactive session for an email change. |
| 79 | Staff commands typed as a public reply are refused | `umi/app/controllers/conversations/staff_command_reply_guard.rb`, `config/initializers/zz_umi_staff_command_reply_guard.rb`, `spec/requests/umi/staff_command_reply_guard_spec.rb` | Staff commerce commands (`/send-product`, `/draft-order`, `/payment-qr`) run only from a private note, but Reply is the default tab in the mobile app, so a command typed there reached the customer as text. A public message of any sending type (outgoing or template, by name or number) whose content, after leading Unicode or zero-width space and in any letter case, starts with one of them is refused with the native 422 error "Staff commands go in a private note. This reply was not sent." before anything is created or sent, for session and token requests alike. Private notes and replies that only mention a command elsewhere are unchanged. Conversation creation with a first message is not guarded. | Chatwoot recognises staff commands natively or staff commands move out of the composer. |
| 80 | Verified Meta ad-origin seven-day window | `umi/app/services/funnel/{meta_ad_origin_window,message_window,operator_queue,operational_report}.rb`, `umi/app/builders/fbig_ad_attribution.rb`, `config/initializers/zz_umi_meta_ad_origin_window.rb`, `spec/services/umi/funnel/{meta_ad_origin_window,operator_queue,operational_report}_spec.rb`, `spec/builders/umi/fbig_ad_attribution_spec.rb`, `spec/requests/umi/operator_queue_spec.rb` | Meta keeps the standard window open for up to seven days from the first message after a Click-to-Messenger/Direct ad tap, but exposes no eligibility field. Live FB/IG webhooks now record Meta's millisecond clock in `content_attributes['meta_source_timestamp']` (never `external_created_at`, which marks recovered history; echoes and heal replay are skipped; no backfill). One evaluator grants the extension only when the ADS/OPEN_THREAD referral sits on a clean, live earliest incoming of the whole contact thread (all conversations of the `contact_inbox`), no incoming carries an earlier Meta clock, the messaging channel is listed in `UMI_META_AD_ORIGIN_7D_VERIFIED_CHANNELS` (`messenger`/`instagram`, empty = off, unknown token fails boot) and that channel's HUMAN_AGENT flag is off. The same evaluator backs `Conversation#can_reply?` (reply composer, CSAT, auto-resolve), `MessageWindow`, the operator queue and the operational report, so they cannot disagree. Window policies are keyed by inbox and messaging channel, because the Facebook Page inbox also carries Page-linked Instagram. Additive `ad_origin_*` / `standard_window_source` fields and `capabilities.ad_origin_window_version: 1`; `message_window_version` stays 1. Spec: `shumabit-claude` `docs/CRM-META-AD-ORIGIN-WINDOW-SPEC.md`. | Meta exposes the standard-window deadline or ad-origin eligibility on webhooks or the Conversations API, or upstream `MessageWindowService` models the ad-origin window from a recorded source clock. |
| 81 | WhatsApp Cloud sends and calls name the Messaging account | `app/services/whatsapp/providers/whatsapp_cloud_service.rb` (`with_messaging_account_id`, used by text, attachment, interactive and template sends), `enterprise/app/services/enterprise/whatsapp/providers/whatsapp_cloud_service.rb` (call-permission request and every Calling API body: connect, pre_accept, accept, reject, terminate), `umi/app/services/shopify/cloud_product_provider.rb` (product share), their specs | Meta's account model lets one phone number serve several Messaging accounts. Once a second one (Klaviyo's) shares the number and the token can reach both, `POST /{phone_number_id}/messages` without `messaging_account_id` fails with error 10 / subcode 2593181 "Application does not have permission for this action", and `/calls` requests are scoped the same way. Every Cloud `/messages` and `/calls` body now carries `messaging_account_id` = the channel's `business_account_id` (omitted when blank). Only the `/settings` endpoint is unchanged. | Upstream Chatwoot sends `messaging_account_id` on Cloud API sends and Calling API requests. |

<!-- Add new patches here as commits, newest last. -->

## Notes / candidates (not yet patched)
- Instagram-via-Instagram-Login long-lived token exchange fails for Facebook-Page-linked
  accounts ("Unsupported request"). UMI uses the **Facebook-page IG path** instead
  (`Channel::FacebookPage.instagram_id`), so no patch needed — documented in
  `umi-vps-infra/docs/INFRA_SPEC.md`.
