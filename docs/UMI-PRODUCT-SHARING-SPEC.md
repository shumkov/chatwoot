# Staff-reviewed product sharing on Instagram and WhatsApp

Status: research and specification for shumkov/chatwoot#127, written 2026-12-01, folded after the feasibility and
simplicity reviews. Revised for implementation with root's scope choices: per-command admission, no command notes
until mobile evidence requires them, no S0 change, and recommendation wording later in a separate post-release
delta. It is not implemented or activated
beyond what is listed under "What already exists". It is based on `umi` at `97dc9484` and the shumabit-claude bridge
`main`. Nothing here was run against production.

## 1. Requirement

Staff can share recommended products in the conversation as product cards. Instagram comes first, WhatsApp second. A
person chooses, reviews and sends every product: no staff command note written with the shared access token, and no
row it did not create for that note, becomes a product card. The mobile app stays unchanged. The shared access token
itself can still post any public reply natively (§5.1). A card claims no availability, compatibility, popularity or price that a fresh Shopify read does not
support. This builds on the shadow-copilot contract of #118: private outcome notes and the loader-only Suggest reply.

## 2. What already exists

Most of the transport is built. It is switched off by default.

| Piece | Where | What it does |
|---|---|---|
| `/send-product <variant ID or canonical UMI URL>` | Staff private note | One product per note. It is parsed by the bridge (`commerce.js`) and again by Chatwoot (`Umi::Shopify::ProductSource`) |
| Fresh Shopify facts | Bridge `product.js` | Reads the product `ACTIVE` status, the canonical `https://umi.store/products/<handle>` URL and the image (checked with a HEAD request). A variant must also be `availableForSale`. A price is included only for an explicit buyer market |
| Product row | Patch 64, `ProductCardService` | One normal outgoing Chatwoot row per staff source. It stores the facts, the attributed PDP URL (`umi_cw` token), the source and the requester. Staff see a text summary in web and mobile |
| Instagram and Messenger card | Patch 64, `ProductDelivery` | One Messenger Platform **generic template** with a single element: image, title, variant and price subtitle, and a "View product" button. It uses `messaging_type: RESPONSE` within 24 hours of the last customer message, with no HUMAN_AGENT tag, on the Page-linked Instagram and Facebook inbox |
| WhatsApp share | Patch 65, `CloudProductProvider` | One Cloud **image message** whose caption holds the summary and the URL, or a text message when no verified image exists. It is sent only while `conversation.can_reply?` |
| Delivery truth | Patches 64 and 65 | Intent is persisted before the provider call. The states are `held`, `rejected` (retryable), `accepted` (provider ID known) and `ambiguous` (never replayed). The bridge reads the receipt back and never reposts |
| Gates | ENV | `UMI_PRODUCT_CARDS_INSTAGRAM_ENABLED`, `UMI_PRODUCT_CARDS_FACEBOOK_ENABLED` and `UMI_PRODUCT_SHARES_CLOUD_ENABLED` in Chatwoot; `CHATWOOT_COMMERCE_INBOX_IDS` in the bridge. All are off by default and need an owner-recipient canary each |
| Inbound catalog events | Patch 65, `CloudProductIncoming` | WhatsApp product enquiries and catalog orders become visible incoming messages. The catalog and retailer IDs stay unmapped |
| Recommendation sources | shumabit-claude skills | `shopify-sets` (merchant-curated Sets, with colour tiers full set, goes with and cross-colour), `umi-bought-together` (order co-occurrence counts, cancelled and test orders excluded), `umi-bestsellers` (weekly sales ranking) |
| Agent rule | `shumabit-chatwoot.md` | On a staff request it returns one canonical URL plus a ready-to-copy `/send-product`. It proposes a command only where commerce is active, and never runs a command itself |
| Operator credential decision | `docs/UMI-PRODUCT-CARDS.md`, last paragraph | An unmarked note written with the shared operator credential "is trusted as an operator action". §5.1 reverses this |

What is missing for #127:
- the two staff-facing conditions in §5;
- the recommendation wording in Shumabit's notes (§6);
- the activation (§9).

No new retrieval service, catalog or transport is needed.

## 3. Channel capabilities (primary documentation)

| Channel and format | Rich card? | Needs | Multiple products | Limits and caveats | Status here |
|---|---|---|---|---|---|
| **Instagram**, Page-linked, generic template [IG-G] | Yes: image, title, subtitle, up to 3 buttons (`web_url` or `postback`) | Page token; the standard 24-hour window | Up to 10 elements in one horizontal carousel | Title and subtitle are 80 characters each. "This feature is currently not available in the web version" | **Built** (patch 64), single element, off |
| Instagram product template [IG-P] | Yes: image, title and price pulled from the Facebook catalog | Facebook catalog product IDs owned by the Page | Up to 10 | Needs a Shopify→Facebook catalog mapping, which is not verified here | Not built |
| Instagram text with a URL | No card | — | — | The API pages do not document link previews | Native Chatwoot text |
| **WhatsApp Cloud** image with caption [WA-S] | Image with a clickable URL | 24-hour customer service window | One per message | Works on every client | **Built** (patch 65), off |
| WhatsApp interactive CTA URL [WA-CTA] | Image, video, document or text header; body (1024 characters); one button (20-character label) | 24-hour window; no catalog | One | The URL is hidden behind the button | Not built |
| WhatsApp interactive media carousel [WA-MC] | 2–10 cards: image or video header, body (160 characters), one URL button each | 24-hour window; no catalog | 2–10 | Client support is not documented | Not built |
| WhatsApp single-product message (SPM) [WA-SPM] | Yes: catalog image, title and price; View button | `catalog_id` plus `product_retailer_id` linked to the number; only within an existing chat | One | iOS 2.21.210, Android 2.21.19, web supported; fails without a catalog match | Not built (needs a catalog) |
| WhatsApp multi-product message (MPM) [WA-MPM] | Catalog list | As for SPM; text header and body required | Up to 30 in sections | Unmatched items are dropped, and the message is not sent if none match | Not built (needs a catalog) |
| WhatsApp text with a URL [WA-T] | Clickable link only | — | — | Chatwoot sends without `preview_url`, so no preview is shown | Native Chatwoot text |

WhatsApp rules [WA-W] apply to every row: free-form messages, interactive ones included, are allowed only during the
24-hour customer service window. Outside it, only approved templates can be sent. Upstream Chatwoot has no catalog, CTA
URL or carousel sender: its WhatsApp Cloud provider sends text, media, `input_select` and templates. Its `cards`
content type renders only in the website widget.

## 4. Recommended approach

**Card per channel: keep the built transports.**
- Instagram: a one-element generic template.
- WhatsApp: an image with a caption.

They are rich enough, they need no catalog, and their failure states are already reconciled.

**Several products: several `/send-product` notes, one card each.** This needs no new transport, and every card keeps
its own source, receipt and retry. A multi-ref command or a carousel stays deferred (§10).

**Recommendations flow through the existing notes.**
1. Shumabit names the recommended products in its private staff text, each with an evidence class (§6).
2. Staff send a card by writing or copying one command into a private note of their own.
3. The customer reply in the composer (Suggest reply) may name a product. The `assist-v1` text check rejects any
   command mechanically. Leaving the evidence class out of the reply is a prompt rule, with no mechanical check.

**Catalog-native cards** (WhatsApp SPM/MPM, Instagram product template) stay out of scope until a Shopify-to-catalog
mapping is verified. That needs a catalog connected to the number or Page, retailer IDs equal to Shopify variant IDs
or SKUs, and a canary.

## 5. Changes before activation

0. **Per-command admission.** `CHATWOOT_COMMERCE_INBOX_IDS` admits all three commerce commands for an inbox, and the
   bridge has no per-command switch. Turning on product cards must not turn on `/draft-order` (a Shopify draft write)
   or `/payment-qr`.
   - **Setting.** A new bridge setting `CHATWOOT_COMMERCE_COMMANDS` is a comma list drawn from `send-product`,
     `draft-order` and `payment-qr`. Product-only activation is `CHATWOOT_COMMERCE_COMMANDS=send-product`.
   - **Startup.** Each name may appear once. An empty value or any other name refuses startup.
   - **Absent.** "Absent" means unset (`=== undefined`), as `CHATWOOT_DRAFT_INBOX_IDS` is read. Then all three stay
     enabled, so today's configurations keep their behaviour. The infra role leaves the line out rather than
     rendering it empty.
   - **Refusal.** A disabled command is still admitted, so staff get an answer.
     - `runCommerce` holds it after parsing and before the row becomes `dispatching`, so a crash can never be
       recovered as an ambiguous operation that never ran.
     - Receipt: `Command held: /<name> is not enabled. No operation was submitted.`
     - The hint for an unparseable command lists only the enabled commands.
   - **Prompt.** Both staff-request prompt sites (the mention prompt and the S9 staff-turn prompt) keep the "active /
     not active" wording that the unchanged agent rule reads, but per command. This changes `bridge.js`, which is part
     of the S2 fingerprint and rotates S2 sessions once.
   - **Chatwoot side.** Unchanged:
     - The draft endpoint only links a draft the bridge already created in Shopify. Payment QR is bridge-only.
     - Product shares keep their per-channel flags.
     - With the signed-in check (item 1), a direct call to the draft endpoint also needs a real staff source.
1. **Commerce commands need a signed-in staff session.** Today `ProductSource.staff_source?` (Chatwoot, also used by
   `DraftCommand`) and the bridge's `commerceCommand` accept any unmarked private note from a user sender. The
   automation's access token writes as that same user, so the model agent could post a command and trigger a public
   send or a Shopify draft write. Activating `CHATWOOT_COMMERCE_INBOX_IDS` for an inbox admits all three commands
   (`/send-product`, `/draft-order`, `/payment-qr`), so all three get the same check. It applies to Messenger
   conversations in the same Page inbox too.
   - **Bridge.** In `runCommerce`, after the enabled-command check and before `dispatching`, hold unless
     `source.content_attributes.umi_signed_in_sender_id === source.sender.id`. That is the strict REST and webhook
     shape, as `bridge.js` already compares sender ids. The check is not put in `commerceCommand`, because a failure
     there is silently ignored with no receipt.
   - **Chatwoot.** In `ProductSource.staff_source?`, also require
     `source.content_attributes['umi_signed_in_sender_id'] == source.sender_id`. This covers product shares, Retry
     re-verification and draft commands. It is the second layer: the bridge holds first, so a Chatwoot 422 only
     appears if the layers disagree, and the bridge then reports it as uncertain.
   - **Receipt** (a private bridge note; no row or draft is created): `Command held: this note was not sent from your
     own Chatwoot sign-in. If you wrote it, sign out and in again on this device, then send the command again.`
   - **Docs.** The last paragraph of `docs/UMI-PRODUCT-CARDS.md` and registry row 64 are updated in the same change.
   - **The card row the note created.** The shares endpoint records its row on the staff note
     (`umi_product_share_message_id`). Dispatch and Retry hold any other row that carries card attributes and points at
     that note, so a token caller cannot forge a second card from a real staff command.
   - **Retry** of a rejected card is accepted only from a signed-in session, never from the shared access token.
   - **Rows created before deploy** from unsigned notes are held at dispatch and refused on Retry. That fails safe.
   - **Residuals.**
     - Patch 77's: anyone who can sign in as that user. The token email guard (patch 78) is part of the boundary.
     - The mark stops a note written with the shared access token from becoming a commerce command. It does not stop
       that token from posting public replies natively (text, attachments, templates).
     - Chatwoot trusts the card facts the bridge token posts for a signed-in note. Online sellability (§5.2) is checked
       by the bridge only.
     - The per-command switch (§5.0) exists only in the bridge. Chatwoot would still link a draft for any signed-in
       `/draft-order` note.
2. **A share needs a variant that can be bought online.** UMI's own rule (`scripts/bestsellers.js`) is
   `availableForSale && sellableOnlineQuantity > 0`; `availableForSale` alone is true for partner or offline-only
   stock. The Admin `Product` object has no `availableForSale`.
   - **Product-level ref.** The bridge reads
     `variants(first: 250) { nodes { availableForSale sellableOnlineQuantity } }` and holds unless one variant passes.
   - **Variant ref.** For a product share, the same rule replaces the current `availableForSale`-only check.
     `/draft-order` keeps its current rule, because a staff draft can rightly include stock that is not sold online,
     for example for a fitting.
   - **Scoping.** `resolveProduct` gains an opt-in option `{ onlineSellable: true }`, passed only by the product-share
     wiring in `server.js`. Only with that option does it add `sellableOnlineQuantity` to the variant query, apply the
     rule and read variants for a product-level ref. The draft-order call and its query stay byte-identical.
   - **Receipts.**
     - Product ref: `Product card held: this product has no size available to buy online right now.`
     - Variant ref: `Product card held: this size or colour is not available to buy online right now.`
     - A failed Shopify read keeps today's "could not be verified" text.
3. **Copying a command on the phone is checked, not built.** A multi-line note can never parse as a command. The
   rehearsal (§9) shows whether staff can copy one line out of a longer note on iOS and Android, and whether
   Return before Send breaks a command. Any fix waits for that evidence (§10).
4. **A command typed as a public reply is refused.** Reply is the default tab on mobile, so `/send-product …` sent
   there would reach the customer as text. The messages create action refuses a public outgoing message whose content,
   after leading whitespace, starts with `/send-product`, `/draft-order` or `/payment-qr`, with a fixed 422. That is a small prepend with its own
   registry row; private notes are unaffected.
5. **Staff-facing text.**
   - **Instagram and Messenger row summary.** It replaces the misleading "availability and price snapshot".
     - With a price: `Card: <title> · <variant> · <amount> <currency> (<market>). View product.`
     - Without a price: `Card: <title> · <variant> · View product. No price shown.`
     - A product-level ref has no variant, so that segment is left out.
     - The WhatsApp row keeps the caption it sends.
   - **Bridge receipts.**
     - `queued` reads `Card created (message N); its delivery status shows on that message.`
     - `ambiguous` reads `Card outcome unknown. Do not send it again; ask the owner to check this command's product
       share.`
     - Accepted, held and rejected keep their current texts.
6. **Provider limits.**
   - Instagram: title and subtitle are cut to 80 characters, ending with an ellipsis so the cut is visible. The PDP URL
     and button are never shortened.
   - WhatsApp images: the bridge requests a resized Shopify image (`url(transform: {maxWidth: 2048, maxHeight:
     2048})`). WhatsApp rejects images over 5 MB or with an edge over 4096 px, and Retry resends the same URL.

These changes do not touch the loader or the mobile app.

## 6. Composer versus private note

| Field | Content | Reaches the customer |
|---|---|---|
| Composer (`marker.reply`, loaded by Suggest reply) | The customer-language reply. It may name the product. It never contains a command, evidence class or translation, and it does not promise a card or link, which may be held or invisible on Instagram web | Only when staff send it |
| Private outcome note, `staff` text | Per recommended product: the title, the variant when sizes and colours are evidenced, the canonical URL, the evidence class and "card shows no price". For Instagram it adds: "If the customer says nothing arrived, paste the link." | Never |
| Staff command note | The copied command, written from a signed-in session | Never; it creates the product row |
| Product row | The text summary in Chatwoot; the card on the channel | Yes, as the card |

The evidence classes come from the existing tools and are worded as such:

| Class | Wording | Rule |
|---|---|---|
| Set | "merchant-curated set (full set)" or "(goes with)" | `shopify-sets`. Use "goes with" only when the colour pairs were read. When they are unknown, only "full set" may be said. Cross-colour is never offered |
| Bought together | "ordered together in N orders" | `umi-bought-together`: all-time order counts (minimum 3), not verified purchases. Never "often" or "popular" |
| Bestseller | "best seller in this colour" | Only for a variant ref whose fresh read shows `custom.is_bestseller` on that colour's variant (`shumabit-chatwoot.md`). Collection membership and the run receipt are only hints. A product-level ref never carries it |
| Staff request | No class | The staff member named the product |

Availability is stated only from a fresh variant read (§5.2), and a size or colour only with evidence. This spec adds
no new tool.

**Timing.** This implementation does not change the agent file or the `assist-v1` contract text. All new note and
composer wording in this section ships later, as its own post-release delta on top of the accepted agent:
- the evidence classes;
- "card shows no price";
- the Instagram "paste the link" line;
- the composer's "no card or link promise". It is not part of, and does not
rewrite, the pending sales foundation (S6). Until then Shumabit keeps today's rule: one canonical URL and a
ready-to-copy `/send-product`, proposed only for enabled commands (§5.0).

## 7. Truth rules

- **Identity.** The ref must resolve to an `ACTIVE` product published to the Online Store at
  `https://umi.store/products/<handle>`. A variant ref must be that product's variant. Chatwoot re-checks that the URL
  and variant match the command.
- **Link.** The card carries the canonical PDP plus `variant` and one conversation-bound `umi_cw` attribution token.
  Chatwoot re-checks it before dispatch. On WhatsApp the full attributed URL is visible in the caption; the canary
  records how it looks.
- **Availability.** At least one variant, or the named variant, can be bought online (§5.2). The card itself makes no
  stock claim; the PDP and checkout show the current state.
- **Price.** It appears only when the facts carry an explicit market price. `/send-product` passes no market, so
  cards show no price and the PDP shows the customer's market price. Staff state the price in text when asked.
- **Image.** The resized variant or featured image is used only when it is HTTPS and a HEAD check passes. Otherwise
  Instagram gets no image and WhatsApp gets text.

## 8. Native web and mobile constraints

- **Staff, on Chatwoot web and the unmodified mobile app.**
  - Commands are ordinary private notes.
  - A product row shows its text summary. A held or rejected share on the row shows as a failed message with its
    reason; whether the mobile app shows that reason is checked in the rehearsal.
  - A bridge-side hold (disabled, unsigned, not sellable) creates no row; it appears as a private bridge note. A
    malformed command gets the existing rejection note.
  - Retry exists only for a definite provider rejection.
  - No client change is needed.
- **Customer on Instagram.** Meta documents the generic template as "not available in the web version". A customer on
  instagram.com may not see the card, and Chatwoot cannot tell which client the customer uses. The canary records
  what the web shows. Staff can still paste the canonical URL as text.
- **Customer on WhatsApp.** The image with caption renders in every client. No catalog or minimum version applies.
- **Windows.**
  - Instagram: 24 hours from the last customer message, `RESPONSE` only, no HUMAN_AGENT tag.
  - WhatsApp: a live customer service window (`can_reply?`).
  - Outside the window the share is held. A template is never substituted.

## 9. Failure behaviour and activation

- **Bridge receipt states:** `held`, `rejected`, `done` (queued or accepted), `ambiguous`.
- **Row delivery states:** held, `dispatching` (shown as accepted when a provider ID exists, otherwise ambiguous),
  rejected (retryable), accepted (provider ID, not proof of receipt), ambiguous (never replayed).
- **Activation, per channel, owned by root:**
  0. **Prepare.**
     - Deploy patches 77 and 78 and §5.
     - Read back that `UMI_COMMERCE_BRIDGE_USER_ID` is set and equals the bridge token's user.
     - Every staff member signs out and in on web and on each phone, and a test note per device is read back with its
        signed-in mark.
     - Set `CHATWOOT_COMMERCE_COMMANDS=send-product`, so `/draft-order` and `/payment-qr` stay off (§5.0).
  1. **Rehearse with admission on and the delivery flags off.** Add the inbox to `CHATWOOT_COMMERCE_INBOX_IDS` while
     the Chatwoot product flags stay off. In the owner's own conversation, on iOS and Android:
     - copy a command, including one line out of a longer Shumabit note;
     - send it as a private note;
     - see the held row and its reason;
     - send it twice and get two rows;
     - an unsigned command and a disabled `/draft-order` get their receipts;
     - a command followed by a line break (Return before Send) is checked. If it is silently ignored, both sides trim
       trailing line breaks the same way before matching: the bridge in `commerceCommand` and `parseCommerceCommand`,
       Chatwoot in `ProductSource` and `DraftCommand`;
     - a command typed as a public reply is refused.

     If copying one line or Return before Send fails, step 2 waits until §10.6 is built and rehearsed again, unless
     root records that staff will type commands instead.
  2. **Instagram.** Set `UMI_PRODUCT_CARDS_INSTAGRAM_ENABLED`. Run an owner-recipient canary on the Instagram app and on instagram.com, with the
     provider ID and the Chatwoot readback.
  3. **WhatsApp.** The same with `UMI_PRODUCT_SHARES_CLOUD_ENABLED`, on a phone and on WhatsApp Web.
- **Rollback.** Turn the flag off. Rows and receipts stay, and uncertain shares stay held.

## 10. Deferred, with the reason

1. **One carousel for several products.** On Instagram this is a generic template with up to 10 elements; on WhatsApp
   an interactive media carousel with 2–10 cards. It needs a multi-ref command, a multi-fact row and new payloads, and
   the WhatsApp carousel's client support is undocumented. Several single cards cover the need now.
2. **WhatsApp CTA URL message.** It is nicer than a raw link but changes a built and gated path for no new capability.
3. **Catalog-native cards.** They need a verified catalog mapping (§4).
4. **A price on the card.** It needs an optional `market=XX` in both command parsers and a staff-confirmed destination.
5. **Extending the S0 exclusion to all bridge notes.** Mention answers already count as staff evidence; S0 stays as
   it is.
6. **One-line command notes for the phone.** Only if the rehearsal shows that staff cannot copy a single line. Then
   the bridge would post each proposed command as its own bridge-marked note, only after an `answer` outcome, and both
   sides would trim trailing line breaks the same way if Return before Send proves to break commands.
7. **Note and composer wording** (§6). All of it ships as a separate post-release delta on the accepted agent.

## 11. Acceptance

- **Bridge tests:**
  - a signed-in command is handled;
  - a token command and an unmarked note are held with the §5.1 receipt and no Chatwoot write;
  - a bridge-marked command note produces no receipt and no row;
  - `CHATWOOT_COMMERCE_COMMANDS`: absent enables all three; `send-product` holds `/draft-order` and `/payment-qr`
    with the disabled receipt and no Shopify or Chatwoot call; empty, duplicate or unknown names refuse startup; the
    staff-request prompt lists only enabled commands;
  - a product with no variant that can be bought online is held; one with a sellable variant is shared; a variant
    with `availableForSale` and no online quantity is held, with the variant receipt;
- **Chatwoot tests:**
  - `staff_source?` refuses an unmarked source for product shares, Retry and draft commands;
  - a public outgoing message starting with a staff command is refused, and a private one is not;
  - the Instagram title is cut to 80 characters;
  - existing behaviour is unchanged: the window, gate, attribution, retry and ambiguous paths.
- **Loader.** Suggest reply never returns a command; this is already pinned by the text check and the patch 76
  specs. Evidence-class wording in the reply is a prompt rule and is checked in fixtures, not mechanically.
- **Rehearsal and canaries** (§9): every step passes, or the observed Instagram web behaviour is recorded. The provider
  ID is read back. No product card reaches a customer without a staff member's signed-in command (the token's native
  replies are the §5.1 residual).

## 12. Alternatives rejected

- **Product links in prompts or replies only.** They give no card, and #127 says links in prompts are not enough.
- **New catalog sync or retrieval service.** The existing Shopify reads and skills already carry the facts.
- **Bot-initiated sends.** They contradict human review. Public auto-replies are deferred (#128).
- **Composer insertion of cards.** The native composer sends text and attachments only, and the mobile app would need
  changes.

## Sources

- [IG-G] Instagram generic template: https://developers.facebook.com/docs/messenger-platform/instagram/features/generic-template
- [IG-P] Instagram product template: https://developers.facebook.com/docs/messenger-platform/instagram/features/product-template
- [WA-S] WhatsApp service messages and window: https://developers.facebook.com/documentation/business-messaging/whatsapp/messages/send-messages
- [WA-W] Same page: "When the window closes, you can only send pre-approved template messages."
- [WA-CTA] Interactive CTA URL messages: https://developers.facebook.com/documentation/business-messaging/whatsapp/messages/interactive-cta-url-messages
- [WA-MC] Interactive media carousel: https://developers.facebook.com/documentation/business-messaging/whatsapp/messages/interactive-media-carousel-messages
- [WA-SPM] Single-product messages: https://developers.facebook.com/documentation/business-messaging/whatsapp/catalogs/single-product-messages
- [WA-MPM] Multi-product messages: https://developers.facebook.com/documentation/business-messaging/whatsapp/catalogs/multi-product-messages
- [WA-T] Text messages (`preview_url`): https://developers.facebook.com/documentation/business-messaging/whatsapp/messages/text-messages
- Commerce settings: https://developers.facebook.com/documentation/business-messaging/whatsapp/catalogs/set-commerce-settings
