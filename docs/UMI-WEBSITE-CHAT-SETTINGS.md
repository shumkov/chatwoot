# UMI website chat settings

Settings of the website inbox that affect who a visitor is, and what has to be solved before they change.
The behaviour comes from patch 102 (`umi/app/controllers/widget_contact_policy.rb`).

## Current settings (December 2026)

| Setting | Value | Where |
|---|---|---|
| Email prompt in the chat (`enable_email_collect`) | off | inbox settings |
| Pre-chat form (`pre_chat_form_enabled`) | off | inbox settings |
| Messages after a chat is resolved (`allow_messages_after_resolved`) | on | inbox settings |
| Signed visitor identity (`setUser` with a hash) | not used | storefront theme |

A chat belongs to the contact of its browser session. Of the profile fields a visitor's browser can send, only
the storefront's `entry_source` is saved. Staff add an email or phone, link a Shopify customer and merge
contacts in the dashboard.

## Before turning on the email prompt

An address typed into the prompt is saved on that message only, as `submitted_email`. These features read the
contact's email and do not see it:

- Shopify erasure requests (`umi/app/controllers/webhooks/shopify_compliance.rb`)
- order credit for a chat (`umi/app/services/shopify/order_attribution_service.rb`)
- conversation search in the dashboard (`app/services/search_service.rb`)
- email answers to a visitor who has left the site

Decide for each one how it finds an address on a message, or how staff confirm the address on the contact.
Erasure has to be solved first.

## Before turning on the pre-chat form

The message and the form's chat fields are kept. The name, email, phone and contact fields are not saved.
Decide where they should go.

## Before using signed identity

The widget signs only the `setUser` call. Later `setCustomAttributes` and `deleteCustomAttribute` calls carry no
signature, so they are ignored, apart from `entry_source`. Before the storefront uses signed identity, also decide:

- how to treat an email or phone sent next to a valid signature, which covers the identifier only
- which name, attributes and avatar win when a session joins an existing contact
- how live updates follow a session that changes while the chat is open
- how a sign-in and a staff merge at the same moment are ordered

## Before turning off messages after a resolved chat

A closed chat would then show the "send transcript" button to visitors whose contact has an email. Visitor
transcripts are refused, so remove the button from `app/javascript/widget/components/ChatFooter.vue` in the same
change.
