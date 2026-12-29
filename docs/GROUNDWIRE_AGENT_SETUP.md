# Taking Work Calls on Your Phone — Groundwire Setup

Set up **Groundwire**, Acrobits' SIP calling app, to answer work calls on your phone and call customers back from Chatwoot. Calls can ring while your phone is locked, and your personal number stays private.

> **Never toggle Voice in Chatwoot inbox 5 Settings.** Turning it off runs `VoiceTeardownService`, which clears the number's Voice URL and status callback. Turning it on runs `VoiceWebhookSetupService`, which replaces UMI's webhooks with the upstream `/twilio/voice/...` endpoints.
>
> **Do not click Join or Decline in the Chatwoot browser dashboard.** Join fails because the inbox has no TwiML app. Decline marks the call as rejected while the SIP phones keep ringing. Use Groundwire to answer or end calls.

The inbox API's `voice_configured: false` is expected. It describes upstream browser WebRTC setup. Groundwire SIP calling works independently of that flag.

---

## What your admin gives you

Ask your admin to set up your SIP login and confirm your Voice inbox membership.

| Field | What it is | Value |
|---|---|---|
| **Domain** (SIP server) | the phone system address | `umi-spike-2c9dbf.sip.singapore.twilio.com` |
| **Username** | your agent SIP user (links answered calls to you in Chatwoot) | `agent-<your Chatwoot user id>` |
| **Password** | your SIP password | *(delivered separately)* |

Your admin arranges private password delivery out of band, for example through a verified private DM with your personal Shumabit assistant. Keep the password out of group topics, agent mail, logs, and reports.

---

## 1. Install Groundwire

Buy and install **Groundwire** by Acrobits yourself from the App Store (iPhone) or Google Play (Android). It costs about US$10 as a one-time purchase. [Acrobits pricing](https://acrobits.net/resources/knowledge-base/topic/pricing/)

## 2. Add your SIP account

1. **iPhone:** Open **Keypad → gear → SIP Accounts** (or **Accounts**). **Android:** Open **Menu → Settings → Accounts**.
2. Tap **+**, choose **New SIP Account** (or **Generic SIP Account**), and enter your account details. [Acrobits account setup](https://faq.acrobits.net/set-up-your-sip-account)
   - **Title** — `UMI`
   - **Username** — your `agent-<id>` username
   - **Password** — the case-sensitive password you received separately
   - **Domain** — `umi-spike-2c9dbf.sip.singapore.twilio.com`
3. Set **Incoming Calls → Push Notifications** so your phone rings while locked or with Groundwire in the background. On Android, find **Incoming Calls** under **Advanced Settings**. [Acrobits incoming call settings](https://faq.acrobits.net/configuring-incoming-calls)
4. In **Advanced Settings → Incoming Caller ID**, drag **`Remote-Party-ID`** to the top of the list so Groundwire shows the customer's name when available.

## 3. Set the transport to TCP

1. In the SIP account, open **Advanced Settings → Transport Protocol** and select **`tcp`**.
2. Save with **Save** or **Done** on iPhone or the checkmark on Android.

## 4. Allow permissions

Allow **Microphone** and **Notifications** when prompted.

- **iPhone:** In Groundwire's notification settings, enable **Lock Screen** and **Sounds**.
- **Android:** Allow **Phone** and full-screen incoming calls if prompted, and exempt Groundwire from battery optimization.

## 5. Confirm it's connected

Confirm that the UMI account shows **Registered**. The account icon on the keypad should be green. If the account is offline, see **Troubleshooting** below.

---

## Using it day to day

**Receiving a call.** Twilio rings the registered Groundwire phones of Voice inbox members. The first person to answer takes the call. Tap **Answer** on your phone and open Chatwoot for the conversation history.

**Making a call.** Click **Call** from the contact or conversation in Chatwoot on the web. Twilio rings your Groundwire phone over SIP first. Answer the incoming call in Groundwire. Twilio then dials the customer and connects you.

**Groundwire keypad.** Dialing out from the keypad fails because the UMI SIP domain (`umi-spike-2c9dbf.sip.twilio.com`) has no outbound Voice URL. Use Chatwoot's web **Call** button to start work calls.

**Ending or muting a call.** Use the call controls on your phone.

---

## Troubleshooting

| Problem | Fix |
|---|---|
| **Not "Registered"** | Re-check **Domain**, **Username**, **Password** are exactly as given (password is case-sensitive). Make sure you're on internet (Wi-Fi/cellular). Confirm **Transport = tcp**. |
| **Doesn't ring when locked / app closed** | **Incoming Calls** must be set to **Push Notifications** (Step 2.3). In iOS **Settings → Groundwire → Notifications**, allow notifications. Turn off aggressive Low Power Mode. |
| **No audio after answering** | Allow **Microphone** permission (iOS Settings → Groundwire). If still silent, tell admin (may be a transport/firewall issue). |
| **Rings but someone else answers first** | The first person to answer takes the call. |
| **Calls not arriving at all** | Confirm with admin that your account is active/registered on the server side. |

---

## Good to know

- Calls travel over the internet (VoIP). Your normal cellular calls/texts are unaffected.
- Keep Groundwire **installed and signed in** — you don't have to keep it open (push wakes it), but don't delete it.
- If you get a new phone, set it up again with the same details (your admin can reset your password if needed).
- **This is a pilot setup** — report anything flaky (no ring, dropped audio, wrong caller name) to your admin so we can tune it.

---

## Appendix — Private onboarding message

Replace `<USERNAME>` with the agent's `agent-<user_id>` and send in their verified private DM. Arrange password delivery separately.

> Hi! 👋 We're setting up work calls on your phone. Customers who call our shop number will ring on your phone like a normal call — even when it's locked. Takes about 5 minutes to set up:
>
> **1. Install the app**
> Buy and install **Groundwire** by Acrobits from the App Store or Google Play (about US$10 once).
>
> **2. Add the account**
> On iPhone, open **Keypad → gear → SIP Accounts** (or **Accounts**). On Android, open **Menu → Settings → Accounts**. Tap **+**, choose **New SIP Account** (or **Generic SIP Account**), and enter the following details.
>
> - Title — `UMI`
> - Username — `<USERNAME>`
> - Password — use the case-sensitive password you receive separately
> - Domain — `umi-spike-2c9dbf.sip.singapore.twilio.com`
>
> **3. Account settings**
>
> - Set **Incoming Calls → Push Notifications** so your phone rings while locked. On Android, find it under **Advanced Settings**.
> - In **Advanced Settings → Incoming Caller ID**, drag **Remote-Party-ID** to the top so you see customer names when available.
> - Set **Advanced Settings → Transport Protocol → tcp**, then save.
>
> **4. Allow permissions**
> When the app asks, allow **Microphone** and **Notifications** (both are required — no mic = no sound, no notifications = no ring).
>
> **5. Check it works**
> Tell me when your UMI account shows **Registered**.
>
> **Taking calls**
>
> Answer incoming work calls on your phone. To call a customer back, click **Call** in Chatwoot on the web and answer the ring in Groundwire. Keep Groundwire installed and signed in so it can ring in the background.
>
> If you need help, tell me which step you're on and what you see. Keep your password out of messages and screenshots.
