<p align="center">
  <img src="https://conduck.com/conduck-icon-128.png" width="96" height="96" alt="Conduck app icon" />
</p>

<h1 align="center">Conduck</h1>

<p align="center"><strong>Your AI. Every Apple device. No Conduck middleman.</strong></p>

<p align="center">
  The native Apple client for the AI you choose — your own server, a local model, or OpenRouter.<br />
  One conversation across iPhone, iPad, Mac, Apple Watch, and CarPlay.
</p>

<p align="center">
  <a href="https://apps.apple.com/app/id6773045286">
    <img src="https://conduck.com/download-on-app-store.svg" height="40" alt="Download Conduck on the App Store" />
  </a>
</p>

<p align="center">
  <a href="https://conduck.com/#film">Watch the 40-second film</a>
  ·
  <a href="https://conduck.com/setup/">Setup guide</a>
  ·
  <a href="https://conduck.com/discord/">Discord</a>
</p>

[![Conduck on Mac, iPad, iPhone, Apple Watch, and CarPlay. Watch the 40-second product demo.](https://conduck.com/media/conduck-film-poster-v1.jpg)](https://conduck.com/#film)

Conduck is the app, not the AI. There is no model inside it and no Conduck account to create: you connect the AI you already use, and your device talks to it directly under your own keys. The code is open source under Apache-2.0.

## Why Conduck

<table>
<tr>
<td width="33%" valign="top">
<h3>🎙️ Ask from anywhere</h3>
<p>Action Button, Control Center, Shortcuts, the Mac menu bar, a hotkey, your Watch, or CarPlay.</p>
</td>
<td width="33%" valign="top">
<h3>🔄 One chat, every device</h3>
<p>Start on the Mac, check the reply on your wrist. Synced through your own private iCloud.</p>
</td>
<td width="33%" valign="top">
<h3>📎 Talk, type, or share</h3>
<p>Dictate on-device, attach photos and files, or use Screenshot & Ask on Mac.</p>
</td>
</tr>
<tr>
<td width="33%" valign="top">
<h3>🗂️ A desk for your projects</h3>
<p>Collect notes, screenshots, and files. Hand a project to your AI when you're ready.</p>
</td>
<td width="33%" valign="top">
<h3>📊 See what you use</h3>
<p>Tokens, speed, and reliability per model and device, measured on your device only.</p>
</td>
<td width="33%" valign="top">
<h3>🔒 Nobody in the middle</h3>
<p>No Conduck server, no account, no analytics or tracking. Your keys, your AI.</p>
</td>
</tr>
</table>

<sub>Requires iOS, iPadOS, macOS, and watchOS 26.5 or later. The Mac app needs Apple silicon. CarPlay runs through the iPhone app.</sub>

## Get started

Free, with no account needed. Pick the one that sounds like you:

<table>
<tr>
<td width="33%" valign="top">
<h3>✨ “I just want to try it.”</h3>
<p>Tap <b>Sign in with OpenRouter</b> in the app. You're chatting in about a minute, no server needed.</p>
</td>
<td width="33%" valign="top">
<h3>🖥️ “I run models myself.”</h3>
<p>Add your Ollama, LM Studio, or any OpenAI-compatible server by its address.</p>
</td>
<td width="33%" valign="top">
<h3>🤖 “I run an AI agent.”</h3>
<p>Pair OpenClaw, Hermes, or your own agent with <a href="https://github.com/gigaduckai/conduck-connect"><code>conduck-connect</code></a> for tools, memory, and file sharing.</p>
</td>
</tr>
</table>

Step-by-step for each path: **[setup guide →](https://conduck.com/setup/)**

## Private by design

Your devices keep the library. Your chosen AI answers the requests. No Conduck-operated server sits anywhere in the path.

[![Conduck architecture: direct connections to your chosen AI, local storage, separate Apple sync services, and the voice-message flow.](docs/images/conduck-architecture.png)](docs/images/conduck-architecture.png)

<details>
<summary>Read the diagram as text</summary>

- **Connect.** Conduck sends context from local conversation history directly to your chosen agent gateway or model endpoint. Each chat stays bound to its connection. An agent gateway can run tools and jobs; a plain model endpoint provides chat and inline attachments. Gateway file exchange uses a separately configured file server. No Conduck-operated server sits in these paths.
- **Store.** Chats, projects and Work materials live on your devices; API keys and tokens live in Keychain. Eligible Work files can sync, while large files stay on their original device. Your chosen gateways and providers may retain the information you send under their own policies.
- **Sync.** Content uses private CloudKit, selected settings use iCloud's key-value store, and credentials use end-to-end encrypted iCloud Keychain. These services synchronize independently and can take time. Turning content sync off keeps local and existing cloud copies; settings and key sync continue separately. Watch chats use CloudKit, while setup and keys come from the paired iPhone; Work file bytes do not sync to Watch.
- **Speak.** On iPhone, iPad and Mac, Conduck records, transcribes, saves the text, assembles context, asks your AI and saves the reply. Apple speech is the default. Optional cloud speech receives audio for transcription or reply text for read-aloud. Recordings stay out of chat history, though local retry and relay copies can remain. Work captures reach AI only through an explicit handoff.

Architecture illustration based on source reviewed 22 September 2026.

</details>

[See exactly how your data moves](https://conduck.com/trust/) · [Privacy policy](https://conduck.com/privacy/)

## Official app or build it yourself

| | Official app | Your own build |
|---|---|---|
| **Get it** | [App Store](https://apps.apple.com/app/id6773045286) | Build from this repository |
| **Terms** | Individuals, including professional use; [organizations need a separate agreement](https://conduck.com/terms/) | Apache-2.0, including commercial use |
| **Name and art** | Conduck | “Conduck Community” with placeholder art |
| **CarPlay** | Included | Not included (needs Apple's per-team entitlement) |

The official app is built from this same source, plus branding, signing, and the CarPlay entitlement — no functional code is withheld.

### Build from source

1. Clone this repository.
2. Open `Conduck/Conduck.xcodeproj` in Xcode 26.5 or later.
3. Build and run. Simulator builds need no configuration.

An unsigned simulator build can't save keys, so a gateway added there won't persist — see [QA mode](docs/qa/qa-mode.md) or [building for your own devices](CONTRIBUTING.md#building-from-source). If you redistribute a build, pick your own name and icons as [TRADEMARKS.md](TRADEMARKS.md) requires.

### Live replies in the 2.0 source build

On compatible servers, you can start reading or listening while your AI is still answering.

| Where | How to turn it on | Default |
|---|---|---|
| Chats and Work on iPhone, iPad and Mac | **Settings → Personal AI → Stream replies** on each device | On in the Mac main window, off on iPhone and iPad |
| Apple Watch text | On iPhone, **Settings → Apple Watch → Show text as it arrives** | Off |
| Apple Watch voice questions | On iPhone, **Settings → Apple Watch**. Enable **Speak replies aloud**, then **Start speaking early**. | Off |
| CarPlay voice questions | On iPhone, **Settings → Personal AI → CarPlay → Start speaking early** | Off |

In Chats and Work, tap the speaker on a live reply to listen. Tap again to silence the voice or press **Stop** in the composer to end the request. Complex equations and code blocks get a short spoken cue. A cloud voice may need several synthesis requests. The Mac menu bar always waits for the full answer.

Under **Personal AI → By gateway**, **Default** follows the device switch. **Always stream** requests live text for Chats and Work. Watch and CarPlay still use their own switches. Choosing **Complete replies only** on iPhone also disables live replies for that gateway on the paired Watch and in CarPlay. Changes apply to the next send.

For reliable background delivery on mobile, choose complete replies. Switching apps or locking the screen can interrupt a live reply. Lowering your wrist or switching to Maps stops early speech. Conduck tries to save the answer silently while the system allows the request to run. Check the conversation if you heard only part of an answer.

A server can answer a streaming request with a complete reply. If it explicitly refuses streaming, **Send without streaming** makes one new attempt with the original message and attachments. It leaves your preferences unchanged. Conduck never resends automatically. After an interruption, check whether your AI has already acted before you try again.

- **Math.** On iPhone, iPad, Mac and Apple Watch, Conduck renders common LaTeX expressions locally, including in past replies. Ask your AI to use `\(x_1\)` for inline math and `\[\frac{1}{2}\]` for a separate equation. Unsupported expressions stay readable as source.
- **Code and tables.** On iPhone, iPad and Mac, tap or click the copy icon above a code block to copy just that example. Scroll sideways inside a wide table to read the remaining columns.
- **Photos.** On iPhone and iPad, follow the upload in the chat. Open an image and double-tap the detail you want to inspect. Double-tap again to fit the whole picture.

Try the [sample conversations](docs/qa/qa-mode.md#reading-and-gallery-samples) without sending a request to an AI.

## Contributing

- Start with [CONTRIBUTING.md](CONTRIBUTING.md) — including the glossary, since *gateway* means something different here — then the [architecture document](docs/ai-context/spec.md) and the [project map](docs/ai-context/project-structure.md).
- Questions and setup help: [Discord](https://conduck.com/discord/). Bugs and feature requests: GitHub issues.
- Contributions use the Developer Certificate of Origin (`git commit -s`), no CLA.
- Report security issues privately via [SECURITY.md](SECURITY.md).

## License and trademarks

Conduck-authored code and neutral placeholder art are licensed under [Apache-2.0](LICENSE). Bundled third-party code remains under its own licenses; see [NOTICE](NOTICE) and [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

The Conduck™ name and official duck-character artwork are excluded from that license. Their use is governed by [TRADEMARKS.md](TRADEMARKS.md).

Apple, the Apple logo, Apple Watch, App Store, CarPlay, iCloud, iPad, iPhone, Mac, macOS, watchOS, and Xcode are trademarks of Apple Inc., registered in the U.S. and other countries and regions.
