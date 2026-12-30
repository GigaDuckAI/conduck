<p align="center">
  <img src="https://conduck.com/conduck-icon-128.png" width="96" height="96" alt="Conduck app icon" />
</p>

<h1 align="center">Conduck</h1>

<p align="center">
  <strong>A native Apple client for your own AI.</strong><br />
  Connect your own AI agent or model server, or use a hosted model, from iPhone, iPad, Mac, Apple Watch and CarPlay.
</p>

<p align="center">
  <a href="https://apps.apple.com/app/id6773045286">
    <img src="https://developer.apple.com/assets/elements/badges/download-on-the-app-store.svg" height="40" alt="Download Conduck on the App Store" />
  </a>
</p>

<p align="center">
  <a href="https://conduck.com/#film">Watch the one-minute tour</a>
  ·
  <a href="https://conduck.com/setup/">Setup guide</a>
  ·
  <a href="CHANGELOG.md">Changelog</a>
  ·
  <a href="https://conduck.com/discord/">Discord</a>
</p>

[![Watch Conduck in action on Mac, iPad, iPhone, Apple Watch and CarPlay](https://conduck.com/media/conduck-film-poster-v2.jpg)](https://conduck.com/#film)

Your device connects directly to the server or provider you choose. You bring the model and any required keys. There's no Conduck account, relay server or tracking. The client is [open source](LICENSE).

## What's new in 2.1

**Every Conduck feature is free.** Connect as many gateways as you like and keep as many Work projects active as you need. Archived projects stay where you left them. Restore one whenever you want to work on it again. Your AI, routing, speech and hosting providers may charge separately.

- **One chat, several gateways.** [Set up Coordinator](#use-several-gateways-in-one-coordinator-chat) to suggest who should handle each message. Review the destination before sending or pick a task yourself to continue where you left off.
- **Simpler setup.** [Connect a server or use OpenRouter](#connect-your-ai), then manage your saved connections in one list. Setup and Work tutorials adapt to the space available.
- **Clearer controls across devices.** A failed setup check is easier to recover from, Work spells out what happens to files when you delete a project, and Watch recording controls adapt to the screen size.

These instructions cover [Conduck 2.1 build 27](https://github.com/GigaDuckAI/conduck/releases/tag/v2.1-27). Check the [App Store listing](https://apps.apple.com/app/id6773045286) for the version available on your device. If you subscribed to Conduck Pro in an earlier version, [check or cancel renewal with Apple](https://support.apple.com/en-us/118428). Installing 2.1 does not cancel an existing subscription.

### Highlights from 2.0

- **Read or listen sooner.** With a compatible server, follow an answer as it arrives in Chats and Work. Tap the speaker to listen. **Settings → Personal AI → Stream replies** is on by default in the Mac main window. It starts off on iPhone and iPad for more reliable background delivery.
- **Start listening on your wrist or in the car.** Turn on early speech separately for Apple Watch and CarPlay from your iPhone. Watch can also show live text.
- **Read equations, copy code and scroll tables.** Common LaTeX formulas render locally, even in older chats and on Apple Watch. On iPhone, iPad and Mac, copy a single code block or scroll a wide table sideways.
- **Send photos on a slow connection.** On iPhone and iPad, see upload progress, stop a stalled send and retry from the chat. Double-tap a photo to zoom in or out.

<details>
<summary><strong>Live reply settings by device</strong></summary>

| Where | Setting | Default |
|---|---|---|
| Mac main window | Settings → Personal AI → Stream replies | On |
| iPhone and iPad | Settings → Personal AI → Stream replies | Off |
| Apple Watch text | On iPhone, Settings → Apple Watch → Show text as it arrives | Off |
| Apple Watch voice | On iPhone, Settings → Apple Watch → Speak replies aloud, then Start speaking early | Off |
| CarPlay voice | On iPhone, Settings → Personal AI → CarPlay → Start speaking early | Off |

**In the background.** Switching apps or locking the screen can interrupt a live answer. Lowering your wrist or switching to Maps stops early speech. Conduck tries to save the answer while the system allows. The Mac menu bar always waits for a complete reply.

**Choose per connection.** Under **Personal AI → By gateway**, choose **Default**, **Always stream** or **Complete replies only**. The first two choices apply to Chats and Work. Choosing complete replies on iPhone also turns off live text and early speech for that gateway on the paired Watch and in CarPlay.

**Stop or retry.** Tap the speaker again to silence it. The composer's **Stop** button cancels the request locally. A server may already have acted, so check the conversation before retrying. If a server refuses streaming or a live reply is interrupted, **Send without streaming** makes a new attempt without changing your preference. Conduck never resends automatically.

</details>

## Connect your AI

On iPhone, iPad or Mac, open **Settings → Personal AI**. Choose **Guided Setup** (the wand) for your first connection or **Add connection** if you have one already. **My connections** shows saved connections, including ones still syncing. You can give each connection a name you recognize.

In **Connect your AI**, choose **Connect a server** for your own agent or model server.

- Choose **Use a setup code** to paste a code or scan its QR code on iPhone or iPad.
- Choose **Enter a server address** to enter a reachable OpenAI-compatible address and any credentials it requires.
- Open **Help me set up my server** for guided setup with [conduck-connect](https://github.com/GigaDuckAI/conduck-connect). The tool runs on the Mac or Linux machine hosting your AI, detects OpenClaw and Hermes, and checks other compatible servers before generating a setup code. Open **Manual presets** here for server-specific settings.

For a hosted model, choose **Use OpenRouter** from **Connect your AI**, then sign in or enter an API key and pick a model.

If your app shows **Where does your AI live?**, choose your server type, then **I already have a code**. To enter an address in that version, go to **Personal AI → Set up a custom server**.

Connect directly to an OpenAI-compatible server such as Ollama, LM Studio, LiteLLM or vLLM. An agent without a compatible HTTP API needs an [adapter](https://conduck.com/setup/adapter/v1/) that exposes the connection Conduck expects. The [setup guide](https://conduck.com/setup/) covers compatibility checks and troubleshooting.

Model servers and hosted models support chat and inline attachments that the selected model can read. Agent tools depend on the agent you connect. Two-way file exchange requires a separate file server that shares a folder the agent can read and write with its file tools.

Requires iOS, iPadOS, macOS or watchOS 26.5 or later. Mac requires Apple silicon. CarPlay runs through the iPhone app.

## Use several gateways in one Coordinator chat

Open **Settings → Personal AI → Coordinator**. Choose a routing model, give 2 to 24 gateways distinct roles, then turn on Coordinator. You can keep other gateways configured for direct chats. Select common tasks or add a description such as “Handles studio invoices and orders. No personal mail.” A role describes existing capabilities. It grants no permissions.

Under **Routing model**, choose the service that decides where to send each request. This setting is local to this device. Your answering models and default gateway stay the same.

- **OpenRouter Decisions** starts with Gemini Decision 2. Pick a different decision model or type its ID. Both OpenRouter options use the key from your OpenRouter connection in Personal AI.
- **OpenRouter Chat** offers chat models with structured outputs. You confirm each suggested destination.
- **Custom endpoint** works without OpenRouter. Enter an OpenAI-compatible model server URL, a model ID and a separate key, or explicitly turn off key authentication for a keyless server. Conduck uses the chat completions endpoint with a strict JSON schema. Use a model server without tools. An agent server could act on the routing question itself. Saving another provider removes the previous custom key. You confirm each suggestion.

Use **Test Coordinator** to try sample requests with the saved roles. Edit the examples and expected destinations before running. Conduck asks the chosen model once per nonblank example, compares its suggestions locally and never starts a chat from the results. Requests may incur provider charges. The test uses no existing conversation history.

Choose **Coordinator** in the top bar on iPhone, iPad or Mac. Type or dictate a message. The reply appears under the name of the gateway that answered. A follow-up can return to an earlier task even after another gateway has answered. Use the reply arrow on a message to choose that task yourself and skip the decision service. Open the source conversation for attachments, downloads and recovery.

- **Main chat** is your everyday conversation and the destination of the Coordinator shortcut. You can have it open on launch. Use New Chat inside Coordinator to start a separate topic. Expand a topic in the conversation list to see its individual tasks.
- **Review first** lets you change the proposed task or gateway before sending. This is the default.
- **Automatic** is available for Decisions models only. It can send clear matches immediately. Changing the routing model restores Review first. A provider score can be wrong. Use review for sensitive tasks or gateways that can take consequential actions. If the choice is unclear, Conduck asks.
- **Direct chat** bypasses routing. Switching destinations leaves each conversation with its own history. Clone and continue is a separate action.

When choosing a destination, the selected routing provider receives your message, the included roles, any routing clue and up to the first 96 characters of each of four recent task openings in this Coordinator chat. This also applies to local destinations. The decision request excludes gateway replies, audio, files and connection details. Your provider may charge for decisions. If a lookup fails, choose the gateway yourself. Conduck never tries a different routing provider. Only the selected gateway receives the message and its own task history. A new task starts with no other task’s history.

### Ask Coordinator with the Action Button

1. Give each included gateway a distinct spoken name like **Office** in Coordinator settings on iPhone.
2. In Shortcuts, put Apple’s **Dictate Text** before **Ask Coordinator** and use the dictated text as its input. Assign the shortcut to the Action Button on a supported iPhone or Apple Watch Ultra. Enable **Show on Apple Watch** for the Watch. GigaAction keeps its usual destination.
3. When asked, run the shortcut again **on the same device within two minutes**. Say **Send to Office** to confirm the original request once, or **Cancel** to discard it. A name alone can select a gateway. A clue like “the one in Boston” can trigger another decision. To change the task, cancel and start again.

Only the unanswered question expires. Sent messages remain in Main chat. Watch can also open Coordinator from Ask. Keep the paired iPhone reachable for routing and confirmation. Watch sends directly to the gateway. Recent tasks depend on the history available on the device.

**Speak shortcut prompts** reads the question and spoken names. On iPhone and iPad, **Speak short replies on this device** can read brief answers that arrive while the shortcut is running. Later replies remain available in chat and through normal notifications. Cloud voices receive the words they read. Watch uses Apple speech for custom voice endpoints.

## Everyday use

- **Ask from anywhere.** Dictate with the Action Button, Control Center or Shortcuts. On Mac, use a hotkey, the menu bar or Screenshot &amp; Ask.
- **Gather material in Work.** Collect notes, screenshots and files in a project. Review what to share before sending a brief to your AI.
- **Continue on another device.** Start a chat on your Mac and read the reply on your wrist with private iCloud sync. Only the completed answer syncs.
- **Check usage.** Compare reported token counts, speed and reliability by model and device. Usage records can sync through your private iCloud account when content sync is on.

## Private by design

Chats and projects live on your devices. Credentials stay in Keychain. Your chosen gateway, routing provider, model provider or cloud voice service may retain what you send under its own policies.

[![Conduck architecture: direct connections to your chosen AI, local storage, separate Apple sync services, and the voice-message flow.](docs/images/conduck-architecture.png)](docs/images/conduck-architecture.png)

<details>
<summary>Read the diagram as text</summary>

- **Connect.** Conduck sends context from local conversation history directly to your chosen agent gateway or model endpoint. Each chat stays bound to its connection. An agent gateway can run tools and jobs. A plain model endpoint provides chat and inline attachments. Gateway file exchange uses a separately configured file server. No Conduck-operated server sits in these paths.
- **Store.** Eligible Work files can sync, while large files stay on their original device.
- **Sync.** Content uses private CloudKit, selected settings use iCloud's key-value store, and credentials use end-to-end encrypted iCloud Keychain. These services synchronize independently and can take time. Turning content sync off keeps local and existing cloud copies. Settings and key sync continue separately. Watch chats use CloudKit, while setup and keys come from the paired iPhone. Work file bytes do not sync to Watch.
- **Speak.** On iPhone, iPad and Mac, Conduck records, transcribes, saves the text, assembles context, asks your AI and saves the reply. Apple speech is the default. Optional cloud speech receives audio for transcription or reply text for read-aloud. Early speech may send several passages to the voice provider before a reply finishes. Recordings stay out of chat history, though local retry and relay copies can remain. Work captures reach AI only through an explicit handoff.

The illustration shows direct chats. [Coordinator](#use-several-gateways-in-one-coordinator-chat) can also consult a routing model before you send.

</details>

[See exactly how your data moves](https://conduck.com/trust/) · [Privacy policy](https://conduck.com/privacy/)

## Official app or build it yourself

| | Official app | Your own build |
|---|---|---|
| **Get it** | [App Store](https://apps.apple.com/app/id6773045286) | Build from this repository |
| **Terms** | Individuals, including professional use. [Organizations need a separate agreement](https://conduck.com/terms/). | Apache-2.0, including commercial use |
| **Name and art** | Conduck | “Conduck Community” with placeholder art |
| **CarPlay** | Included | Not included (needs Apple's per-team entitlement) |

All app features are in this repository. The official build adds branding, signing, the CarPlay entitlement and the App Store listing ID.

### Build from source

1. Clone this repository.
2. Open `Conduck/Conduck.xcodeproj` in Xcode 26.5 or later.
3. Build and run. Simulator builds need no configuration.

An unsigned simulator build can't save keys, so a gateway added there won't persist — see [QA mode](docs/qa/qa-mode.md) or [building for your own devices](CONTRIBUTING.md#building-from-source). If you redistribute a build, pick your own name and icons as [TRADEMARKS.md](TRADEMARKS.md) requires.

Try the [sample conversations](docs/qa/qa-mode.md#reading-and-gallery-samples) without sending a request to an AI. They include equations, code, tables and a photo gallery. For your own math examples, try `\(x_1\)` inline or `\[\frac{1}{2}\]` on a separate line. Unsupported expressions keep their source text.

## Contributing

- Start with [CONTRIBUTING.md](CONTRIBUTING.md) — including the glossary, since *gateway* means something different here — then the [architecture document](docs/ai-context/spec.md) and the [project map](docs/ai-context/project-structure.md).
- In the App Store version, choose **Write a Review** in Settings or About to leave feedback on the App Store.
- Ask questions on [Discord](https://conduck.com/discord/) or [report a bug or request a feature](https://github.com/GigaDuckAI/conduck/issues).
- Sign off commits with `git commit -s` under the Developer Certificate of Origin.
- Report security issues privately via [SECURITY.md](SECURITY.md).

## License and trademarks

Conduck-authored code and neutral placeholder art are licensed under [Apache-2.0](LICENSE). For third-party licenses, see [NOTICE](NOTICE) and [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

The Conduck™ name and official duck-character artwork are excluded from that license. Their use is governed by [TRADEMARKS.md](TRADEMARKS.md).

Apple, the Apple logo, Apple Watch, App Store, CarPlay, iCloud, iPad, iPhone, Mac, macOS, watchOS, and Xcode are trademarks of Apple Inc., registered in the U.S. and other countries and regions.
