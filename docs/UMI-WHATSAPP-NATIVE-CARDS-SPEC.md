# UMI Chatwoot + Shumabit Bridge: Native WhatsApp Product Cards & Readable Carts

## 1. Problem

Currently on WhatsApp Cloud inboxes (`10` primary `+66 97 531 1301` and `3` legacy `+66 80 005 3593`, admitted via `UMI_COMMERCE_CLOUD_INBOX_IDS=3,10` on `origin/umi` `8012b133`):
1. Staff `/send-product` sends a plain WhatsApp image + text caption with a raw URL (`umi/app/services/shopify/cloud_product_provider.rb`). Customers cannot tap a native button or add items to their WhatsApp cart.
2. Incoming WhatsApp cart messages (`type: "order"`) and product enquiries (`context.referred_product`) are stored with raw numeric retailer IDs (`Product 43654771343407 × 1`) without product names, colors, sizes, or prices (`umi/app/services/shopify/cloud_product_incoming.rb`).

UMI wants both native WhatsApp commerce formats working together on WhatsApp Cloud:
- **Catalog cards (`interactive.type = "product"` and `"product_list"`)** so customers browse and add to cart directly inside WhatsApp.
- **Website link cards (`interactive.type = "cta_url"` with image header + "View product" button)** as both an automatic fallback when a catalog item cannot be sent and an explicit staff option when sending customers to `umi.store`.
- **Readable incoming carts & product enquiries** resolved against Shopify by `product_retailer_id` (= numeric Shopify `variant_id`).

## 2. Chosen Approach

### A. Per-Inbox Catalog Configuration (`Umi::Shopify::WhatsappCatalogs`)

Read `UMI_WHATSAPP_CATALOG_IDS` directly from `ENV` (never memoized across calls):
- Format: comma-separated `<inbox_id>:<catalog_id>` pairs (e.g. `10:987654321098765,3:123456789012345`), optional whitespace around commas/colons.
- Absent/empty = no catalog configured (all single WhatsApp product shares cleanly use `cta_url`; multi-item lists are held).
- Malformed entry (empty segments like `"10:123,"` or `",10:123"`, leading zeros like `"010:123"` or `"10:0"`, non-positive integers, duplicate inbox IDs) = fail closed (returns `{}` for all inboxes and logs a warning).
- `Umi::Shopify::WhatsappCatalogs.catalog_id_for(inbox_id)` returns the catalog ID string or `nil`.

### B. Staff Command Surface (`shumabit-claude` bridge + `chatwoot` `ProductSource` & `ProductSharesController`)

Keep existing single-product `/send-product` 100% backwards-compatible and add two simple forms (rejecting any newline/CR/`\u2028`/`\u2029`):

| Staff private note | Meaning | Delivery on WhatsApp Cloud | Delivery on FB/IG (inbox 2) |
|---|---|---|---|
| `/send-product <variant_id\|url>` | Single product (default) | Native catalog `product` card if inbox has `catalog_id` AND `variant_id` present; else native `cta_url` card | Unchanged Generic Template |
| `/send-product link <variant_id\|url>` | Explicit website card | Native `cta_url` card (skips catalog) | Unchanged Generic Template |
| `/send-product <ref1> <ref2> [...]` (2–30 refs) | Multi-product catalog selection | Native catalog `product_list` card (requires exact `variant_id` on every ref + configured `catalog_id`; held if no catalog) | Held (both in bridge and in `ProductDelivery#product_policy_hold`) |

Strict provenance & API contract:
- **`POST /product_shares` contract:** mutually exclusive:
  - Single item: `{ source_message_id, facts: { product_id, title, variant_id?, variant_title?, image_url?, canonical_url, snapshot_at, price? }, mode?: 'link' }`
  - Multi item: `{ source_message_id, items: [ { product_id, title, variant_id, variant_title?, canonical_url, snapshot_at }, ... ] }` (2–30 items; no `image_url`/`price` required because `product_list` does not send them)
  - Providing both `facts` and `items`, neither, or an unknown `mode` raises `ArgumentError` (`422 Unprocessable Entity`).
- **`ProductSource.verify!(source, payload)`** (enforced at create, dispatch, and `ProductRetry`) checks strict **bidirectional** equivalence:
  - `/send-product <ref>` ↔ single-item (`!payload.key?('items')`, `payload['mode'].blank?`, ref matches `variant_id`/URL).
  - `/send-product link <ref>` ↔ single-item (`!payload.key?('items')`, `payload['mode'] == 'link'`, ref matches `variant_id`/URL). Rejects `/send-product link` (0 refs) and `/send-product link <ref1> <ref2>`.
  - `/send-product <ref1> <ref2> [...]` (2–30 refs) ↔ multi-item (`payload['items']` array of exact same length/order, `payload['mode'].blank?`, `payload['url'].blank?`; every ref must carry an exact numeric `variant_id` — either plain ID or canonical `umi.store` URL with `?variant=<id>` — with zero duplicate `variant_id`s even across mixed numeric/URL refs; each item's `variant_id` and `canonical_url` handle match the corresponding ref).
- **`ProductCardService`:**
  - Single item: keeps existing attribution token minting + `url` generation, persists `'mode' => 'link'` inside `umi_product_card` when present. Keeps the **existing newline-joined WhatsApp single-item `message.content`** so existing `product_card_service_spec.rb` assertions stay green.
  - Multi item: validates 2–30 items, unique exact numeric `variant_id`s, non-blank `title`s, valid canonical `umi.store/products/...` `canonical_url`s; **preserves** `'canonical_url'` on each persisted item in `umi_product_card['items']` (so `ProductDelivery` and `ProductRetry` can re-verify `ProductSource.verify!` without losing URL handles); mints no attribution token and writes a concise `message.content` summary (`"Catalog selection (N items):\n• Title — Variant\n..."`, omitting `'Default Title'`).
- **`ProductDelivery`:**
  - `product_hold_reason`: skips `product_attribution_valid?(card)` **only** when `card['items'].is_a?(Array) && card['items'].length.between?(2, 30) && card['url'].blank?`. Every single-item card still requires a valid attributed `umi_cw` URL.
  - Base `ProductDelivery#product_policy_hold` (FB/IG): returns `'Multi-product catalog lists are only supported on WhatsApp Cloud.'` if `card['items'].present?` (preventing FB/IG from crashing into `ambiguous`).
  - `CloudProductDelivery#product_policy_hold`: returns `'WhatsApp catalog is not configured for this inbox.'` if `card['items'].present? && Umi::Shopify::WhatsappCatalogs.catalog_id_for(conversation.inbox_id).blank?`.
  - `record_product_response` & `product_state(state, error = nil, meta = {})`:
    - Formats Meta errors including `error_data.details` (`[err['message'], err.dig('error_data', 'details')].compact_blank.uniq.join(' — ')`) so staff see actionable Meta reasons.
    - Persists compact delivery metadata (`'format'` ∈ `product | product_list | cta_url | cta_url_fallback` and optional `'fallback_code' => 131009`) inside `content_attributes['umi_product_delivery']` (never raw error blobs, since `assist.js` passes `content_attributes` to `@shumabit`).

### C. Outbound WhatsApp Cloud Payloads (`Umi::Shopify::CloudProductProvider`)

All sends include `with_messaging_account_id(body)` and hit `#{phone_id_path('v24.0')}/messages`.
All interactive `body.text` values are built from `card` fields (omitting `'Default Title'`, omitting `price` when absent — the bridge does not pass a market price — omitting the raw `?umi_cw=` URL, guaranteed non-empty via `title` fallback, and truncated to 1,024 chars).

#### 1. Native Single-Product Catalog Card (`interactive.type = "product"`)
Used when `card['items'].blank?`, `card['mode'] != 'link'`, `card['variant_id'].present?`, and `catalog_id = Umi::Shopify::WhatsappCatalogs.catalog_id_for(message.inbox_id)` is present:
```json
{
  "messaging_product": "whatsapp",
  "recipient_type": "individual",
  "to": "<phone_number>",
  "messaging_account_id": "<waba_id>",
  "type": "interactive",
  "interactive": {
    "type": "product",
    "body": { "text": "<title · variant_title · optional price (1..1024 chars)>" },
    "footer": { "text": "UMI" },
    "action": {
      "catalog_id": "<catalog_id>",
      "product_retailer_id": "<variant_id>"
    }
  }
}
```
*(No `header` — forbidden by Meta on `product` messages.)*

**Automatic `cta_url` fallback on catalog item rejection:**
- Triggers **ONLY** when `!response.success? && response.code.to_i.between?(400, 499) && parsed.is_a?(Hash) && parsed.dig('messages', 0, 'id').blank? && parsed.dig('error', 'code').to_i == 131009`.
- Emits `Rails.logger.warn` with `inbox_id`, `catalog_id`, `variant_id`, and `error_data.details` (so a misconfigured catalog ID is immediately visible in logs).
- Immediately sends the `cta_url` payload in the same delivery attempt:
  - If `cta_url` succeeds: returns `{ 'message_id' => ..., 'format' => 'cta_url_fallback', 'fallback_code' => 131009 }`.
  - If `cta_url` returns a Meta error: returns `{ 'error' => fallback_error, 'format' => 'cta_url_fallback', 'fallback_code' => 131009 }`.
  - If `cta_url` times out / 5xx / returns no message ID or error: returns `{}` (records **`ambiguous`**, never re-uses the first call's `131009` as `rejected`).
- **Never** falls back on 5xx, timeouts, empty bodies, auth/window/rate errors (`190`, `10`, `131047`, `130429`, etc.).

#### 2. Native Multi-Product Catalog List (`interactive.type = "product_list"`)
Used when `card['items'].is_a?(Array)`:
- Defense-in-depth guard: if `catalog_id.blank?`, return `{ 'error' => { 'message' => 'WhatsApp catalog is not configured for this inbox.' }, 'format' => 'product_list' }` (never falls through to `cta_url`).
- Payload:
```json
{
  "messaging_product": "whatsapp",
  "recipient_type": "individual",
  "to": "<phone_number>",
  "messaging_account_id": "<waba_id>",
  "type": "interactive",
  "interactive": {
    "type": "product_list",
    "header": { "type": "text", "text": "UMI Selection" },
    "body": { "text": "<concise list of titles/variants, 1..1024 chars>" },
    "footer": { "text": "UMI" },
    "action": {
      "catalog_id": "<catalog_id>",
      "sections": [
        {
          "title": "Recommended for you",
          "product_items": [
            { "product_retailer_id": "<variant_id_1>" },
            { "product_retailer_id": "<variant_id_2>" }
          ]
        }
      ]
    }
  }
}
```
*(Limits: `header.text` ≤ 60 chars, `body.text` ≤ 1024 chars, `footer.text` ≤ 60 chars, section `title` ≤ 24 chars, 2–30 unique `product_retailer_id`s. Note: per Meta MPM behavior, if a subset of items in a list is missing from the catalog, Meta may silently omit those items and still return `200 OK`; if none match, Meta returns `131009` with `error_data.details`, which is surfaced on the failed message with no `cta_url` fallback.)*

#### 3. Native Website Link Card (`interactive.type = "cta_url"`)
Used when `card['items'].blank?` and (no `catalog_id` configured for the inbox, or `variant_id` blank, or `mode == 'link'`, or as `131009` fallback):
```json
{
  "messaging_product": "whatsapp",
  "recipient_type": "individual",
  "to": "<phone_number>",
  "messaging_account_id": "<waba_id>",
  "type": "interactive",
  "interactive": {
    "type": "cta_url",
    "header": { "type": "image", "image": { "link": "<image_url>" } },
    "body": { "text": "<title · variant_title · optional price (1..1024 chars)>" },
    "footer": { "text": "umi.store" },
    "action": {
      "name": "cta_url",
      "parameters": {
        "display_text": "View product",
        "url": "<attributed https://umi.store/products/...?umi_cw=...>"
      }
    }
  }
}
```
- `header` omitted when `image_url` is blank. `display_text` = `"View product"` (12 chars ≤ 20). Returns `'format' => 'cta_url'`.

### D. Inbound Cart (`order`) & Product Enquiry (`referred_product`) Enrichment (`Umi::Shopify::CloudProductIncoming`)

Add `Umi::Shopify::VariantLookup`:
- **Transaction & timeout safety:** `CloudProductIncoming#create_regular_message` runs inside `ActiveRecord::Base.transaction` under `WhatsappEventsJob`'s 30s Redis mutex. Therefore:
  - Query `hook = Integrations::Hook.enabled.find_by(account_id: account_id, app_id: 'shopify')` **outside** any `rescue StandardError` (never swallow PG errors inside an open transaction).
  - Return `{}` immediately unless `hook&.access_token.present?` and `hook.reference_id.to_s.match?(/\A[a-z0-9-]+\.myshopify\.com\z/)` (SSRF guard).
  - Filter input `retailer_ids` to unique values matching `/\A[1-9]\d{0,19}\z/`, capped at 50; return `{}` if empty (never pass non-numeric IDs into Shopify `nodes(ids:)`, which would reject the entire batch).
  - Call Shopify Admin GraphQL directly via `HTTParty.post("https://#{hook.reference_id}/admin/api/#{Umi::Shopify::ClientFactory::API_VERSION}/graphql.json", ...)` with **`open_timeout: 2, read_timeout: 3`** (never calls `ClientFactory.graphql_client_for`, avoiding 60s default Net::HTTP timeout and global `CONTEXT_SETUP_MUTEX` Zeitwerk reload!). Zero AR calls inside the `rescue`.
  - Single GraphQL batch query:
    ```graphql
    query($ids: [ID!]!) {
      shop { currencyCode }
      nodes(ids: $ids) {
        ... on ProductVariant {
          id
          title
          price
          product { id title handle onlineStoreUrl }
        }
      }
    }
    ```
  - Check `response.success?`, valid JSON Hash, `body['errors'].blank?`, compact non-nil nodes, verify returned `node['id']` matches a requested GID, validate `onlineStoreUrl` starts with `https://umi.store/` before storing, and return `{ numeric_variant_id => { 'product_id', 'title', 'variant_title', 'price', 'currency', 'url' } }`.
  - Any HTTP/timeout/parse failure logs a warning and returns `{}` — incoming customer carts and enquiries are **never** dropped or delayed beyond ~5s.

- **Order (`type: "order"`) formatting in `CloudProductIncoming`:**
  - Normalize `order` and each `product_item` with `.with_indifferent_access`; cap rendered items at 50.
  - Extract `product_retailer_id`, `quantity` (positive int parsed safely), `item_price` (parsed via `BigDecimal(val.to_s, exception: false)`), `currency`.
  - Keep the safety line `'WhatsApp catalog order received. No Shopify order or payment was created.'` (preserving existing spec invariant).
  - For each item:
    - Resolved: `"• #{title}#{variant_suffix} × #{qty}#{price_suffix} (variant #{retailer_id})"` (omit `variant_suffix` when `variant_title == 'Default Title'`).
    - Unresolved: `"• Product #{retailer_id} × #{qty}#{price_suffix}"`.
  - When all items have valid numeric `item_price`, valid integer `quantity`, and the same non-empty `currency`, compute and append `"Total: #{formatted_total} #{currency}"` using `BigDecimal`.
  - Append `order[:text]` if present.
  - Persist enriched items and `'mapped' => resolved_any` in `content_attributes['umi_whatsapp_catalog']`.

- **Product enquiry (`context.referred_product`) formatting:**
  - Resolve the single `product_retailer_id` via `VariantLookup`.
  - If resolved: append `"[Catalog item: #{title}#{variant_suffix}#{price_suffix} (variant #{retailer_id})]"` and set `'mapped' => true` + `'title'`, `'variant_title'`, `'url'` in `umi_whatsapp_catalog`.
  - If unresolved: preserve existing `"Product enquiry: catalog ..., product ..."` line with `'mapped' => false`.

### E. Shumabit Bridge (`shumabit-claude/tools/chatwoot-bridge/`)

Minimal, backwards-compatible updates in `commerce.js`, `product.js`, `product-share.js`, `chatwoot.js`:
- `commerce.js`:
  - Export `WHATSAPP_CLOUD_INBOX_IDS = Object.freeze([3, 10])` (explicit allowlist, not `inboxId !== 2`).
  - `parseCommerceCommand` parses:
    - `/send-product <ref>` → `{ type: 'send-product', ...ref }`
    - `/send-product link <ref>` → `{ type: 'send-product', mode: 'link', ...ref }`
    - `/send-product <ref1> <ref2> [...]` (2–30 refs, every ref must yield an exact `variantId`, no duplicate `variantId`s) → `{ type: 'send-product', items: [...] }`
  - Rejects `/send-product link`, `/send-product link <ref1> <ref2>`, >30 refs, duplicate `variantId`s across mixed numeric/URL refs, or non-variant URLs in multi-item mode.
  - Updates `USAGE['send-product']`.
- `product.js`:
  - Accept optional `verifyImage: null` (or `includeImage = true`) so multi-item resolution skips 10s HTTP `HEAD` image checks for images `product_list` never sends.
- `product-share.js`:
  - Single item: unchanged flow; calls `api.productShare(conversationId, sourceMessageId, facts)` for default mode (preserving existing 3-arg test assertions) and `api.productShare(conversationId, sourceMessageId, facts, { mode: 'link' })` for `link` mode.
  - Multi item: first checks `WHATSAPP_CLOUD_INBOX_IDS.includes(inboxId)` (holding immediately before calling Shopify on inbox 2); resolves items with `includeImage: false` and bounded concurrency (5); if any variant fails/is not sellable online, holds the whole command naming the failing `variantId`; strips `image_url`/`price` and submits `api.productShare(conversationId, sourceMessageId, null, { items })`.
- `chatwoot.js`:
  - `productShare(conversationId, sourceMessageId, facts, options)`: sends `{ source_message_id, items: options.items }` when `options?.items` is present, else `{ source_message_id, facts, ...(options?.mode && { mode: options.mode }) }`.

### F. Documentation & Fork Registry
- Update `UMI-PATCHES.md` (patch row 65 / new row per `CONTRIBUTING-UMI.md`) and `docs/UMI-CLOUD-PRODUCT-SHARES.md`.
- Zero edits to core `app/` or `enterprise/`.

## 3. Test & Verification Plan

### Chatwoot RSpec
1. `Umi::Shopify::WhatsappCatalogs`: valid pairs, whitespace, absent/empty, malformed segments (`"10:123,"`, `",10:123"`, `"010:123"`, `"10:0"`), duplicate inbox IDs fail closed, unmemoized across ENV changes.
2. `Umi::Shopify::CloudProductProvider`:
   - `product` card with `catalog_id`, `product_retailer_id`, `messaging_account_id`, non-empty body (omitting `'Default Title'` and nil price), no `header`.
   - Automatic fallback to `cta_url` ONLY on 4xx + `messages[0].id` blank + code `131009`, logging warning + returning `format: 'cta_url_fallback', fallback_code: 131009`; ambiguous fallback returns `{}`.
   - No fallback on `190`, `131047`, 5xx, timeout, or 200-with-error.
   - `cta_url` (with/without image header) when no catalog, `variant_id` absent, or `mode: 'link'`.
   - `product_list` for 2–30 items; defense-in-depth error if `catalog_id` blank.
3. `ProductSource`, `ProductCardService`, `ProductSharesController`, `ProductDelivery`, `CloudProductDelivery`, `ProductRetry`:
   - Bidirectional `mode: 'link'` provenance; multi-item create/dispatch/retry preserving per-item `canonical_url`; rejects mixed `facts`+`items`, `/send-product link <ref1> <ref2>`, duplicate `variant_id`s across numeric+URL refs, >30 items; holds multi-item on FB/IG (inbox 2) and non-catalog WA inboxes; existing single-item specs green (updating only the two `cloud_product_delivery_spec.rb` payload assertions from legacy `image`/`text` to `cta_url`).
4. `Umi::Shopify::VariantLookup` & `CloudProductIncoming`:
   - Batched GraphQL lookup with `open_timeout`/`read_timeout`, SSRF host validation, non-numeric ID filtering, `shop.currencyCode`, `BigDecimal` total, `Default Title` omission, `mapped: true`.
   - Graceful fallback on Shopify error/timeout/GraphQL errors/unknown variant without raising or poisoning the AR transaction (`mapped: false`), preserving `'No Shopify order or payment was created.'`.
5. RuboCop clean (`bundle exec rubocop`).

### Shumabit Bridge Node Tests
- `commerce.test.js`, `product.test.js`, `product-share.test.js`, `chatwoot.test.js`: single, `link`, multi-item parsing/resolution/submission, inbox 2 hold before Shopify, failing `variantId` in hold message, backwards-compatible 3-arg `api.productShare`.

### Live End-to-End Verification (Post-Deploy)
- Owner-recipient canary on Inbox 10 (`+66 97 531 1301`) and Inbox 3 (`+66 80 005 3593`): single catalog `product`, explicit `link` `cta_url`, multi-item `product_list`, and incoming WhatsApp `order` cart decoded with real Shopify product/variant names and total.

## 4. Implementation Notes (Chatwoot side)

Choices the spec left open, as implemented:
- Interactive `body.text` joins title, variant and price with ` · `; the price keeps the existing caption form `<amount> <currency> (<market>)`.
- When the `cta_url` fallback request raises (timeout, connection error), the exception reaches `ProductDelivery`'s existing `rescue StandardError` and the row is recorded `ambiguous`, the same outcome as a `{}` result, with the exception class in the failed status.
- `Umi::Shopify::VariantLookup` reads the hook before the request and rescues `StandardError` only around the HTTP call and response parsing, which make no database calls.
- An incoming cart with more than 50 items lists the first 50, adds `"<N> more items not shown."` and omits the total, so a total is never partial.
- A whitespace-only `UMI_WHATSAPP_CATALOG_IDS` counts as malformed: it logs the warning and configures no catalog (the same result as empty).
- The Shumabit bridge changes (section E) live in `shumabit-claude` and are not part of this Chatwoot patch.
