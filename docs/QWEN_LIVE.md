# Qwen Live: an independent direct voice provider

Qwen Live and Gemini Live are separate entries in the phone, Watch and
CarPlay voice pickers. Both can be configured on the same Hermes host.
Switching providers in the app does not change server configuration or
require a gateway restart. Audio, tools and transcript code are shared;
credentials, preferences, consent and saved-call identity are separate.

## Host setup

Install the modified notifier and app. Set the following in the Hermes
profile's `.env`:

```dotenv
DASHSCOPE_API_KEY=your-permanent-bailian-key
CONDUIT_QWEN_LIVE_WORKSPACE=your-workspace-id
CONDUIT_QWEN_LIVE_REGION=cn-beijing
CONDUIT_QWEN_LIVE_MODEL=qwen3.8-omni-flash-realtime
CONDUIT_QWEN_LIVE_VOICE=Tina
```

### On a Bailian (百炼) Token Plan

One Token Plan key can serve Hermes' main model and Qwen Live. Put the plan's
key (`sk-sp-`, or a team seat's `sk-spd-`) in `DASHSCOPE_API_KEY` (the key Hermes' `alibaba` provider reads,
with `DASHSCOPE_BASE_URL` set to the plan's `/compatible-mode/v1` address). No
workspace or region is needed, and `CONDUIT_QWEN_LIVE_MODEL` and
`CONDUIT_QWEN_LIVE_VOICE` are best left unset (an omni model such as the one
above is refused on a plan, and an omni voice such as Tina isn't one the plan
speaks). Calls go to
`wss://token-plan.cn-beijing.maas.aliyuncs.com/api-ws/v1/realtime` on
`qwen-audio-3.0-realtime-plus` (`CONDUIT_QWEN_LIVE_MODEL` may name another
`qwen-audio` realtime model). That model speaks the plan's own voices
(`longanqian` by default; `longanlingxin`, `longanlingxi`, `longanxiaoxin`,
`longanlufeng`, or a cloned voice id in `CONDUIT_QWEN_LIVE_VOICE`), so a voice
typed in Conduit that isn't a `longan` one gives way to the host's. It takes
voice only: the call screen shows no Camera.

The host asks the plan for a temporary key first. Alibaba documents those for
pay-as-you-go keys only, so when the plan refuses, the device gets the plan
key for the call, for the plan's host alone (Eric's ruling, 2026-12-16).

Use the same region for the workspace and key; Singapore is
`ap-southeast-1`. The host voice is a default. In Conduit's Qwen Live
settings, enter another supported voice to override it on this device.
Gemini voice, memory and personality preferences are unaffected.
`GEMINI_API_KEY` / `GOOGLE_API_KEY` continue to configure Gemini normally.
There is no server-side provider selector.

## Network and authorization

- Gemini uses `/gemini-live/status` and `/gemini-live/token`.
- Qwen uses `/qwen-live/status` and `/qwen-live/token`.
- The host returns a temporary Qwen credential, never a pay-as-you-go key.
  On a Bailian Token Plan that can't mint one, it returns the plan key for
  the plan's host alone (see On a Bailian Token Plan above).
- Phone and Watch connect directly to Alibaba Cloud for audio. Credentials
  and tools can use the existing encrypted Watch grant; audio does not.
- Watch reconnects request `qwen_live_token` for Qwen and `live_token` for
  Gemini. A grant for one does not authorize minting the other's token.
- The Watch start message explicitly identifies the selected provider.
  Update both apps together (Watch voice protocol version 4).

Qwen asks for its own Alibaba Cloud consent. Existing Google consent is
preserved and cannot authorize Qwen. Phone-data permissions, memory and
personality sharing also use Qwen's own provider identity, off by default.
Saved calls use `qwen-live`; Gemini calls keep `gemini-live`.

Qwen native search is incompatible with function tools, so it uses Hermes
web search or Hermes jobs. Input is 16 kHz mono PCM; output is 24 kHz PCM.
Qwen reconnects start a new provider session and restore available context.
DashScope ends a session after 300 s with no reply or settings update, and
microphone audio, silent or not, doesn't count. So a quiet call (a quiet
user, a muted microphone or a long Hermes job) sends its settings again
after two quiet minutes, and an idle close that still comes reconnects like
a dropped connection.

Incoming-call signaling still uses relay/APNs. Once answered, audio uses
the selected provider's direct connection. CarPlay and Watch reuse the
existing direct-call machinery with the selected provider's credentials.

## Validation limits

Mocked credential and protocol tests do not establish real model access,
latency or background behavior. Build iOS/watchOS and run XCTest on macOS;
then test temporary-key acceptance/expiry, voice selection, interruptions,
tools, reconnects, incoming calls and Watch operation with the wrist down,
on Wi-Fi/cellular and without the phone.

The Token Plan path is built from Alibaba's documentation
([Token Plan realtime voice](https://help.aliyun.com/zh/model-studio/token-plan-realtime-voice),
[Qwen-Audio realtime](https://help.aliyun.com/zh/model-studio/qwen-audio-realtime-user-guides))
and tested against mock sockets; a plan holder's call is its first live test.

References: [Realtime](https://help.aliyun.com/zh/model-studio/realtime),
[events](https://help.aliyun.com/zh/model-studio/client-events),
[temporary keys](https://help.aliyun.com/zh/model-studio/generate-temporary-api-key).

Input transcription uses `qwen3-asr-flash-realtime`: Alibaba Cloud's
[client-events contract](https://help.aliyun.com/en/model-studio/client-events)
fixes that model value. It is not an independently selectable ASR model.
The adapter requests it so saved calls retain the user's spoken turns.
