<h1 align="center">Conduck</h1>

<p align="center">
  <strong>Talk to the things you build.</strong><br />
  Open-source voice and chat for AI agents, models and your own tools.<br />
  Native on iPhone, iPad, Mac, Apple Watch and CarPlay.
</p>

<p align="center">
  <strong><a href="https://conduck.com/#film">▶ 1-minute tour</a></strong>
  · <a href="https://apps.apple.com/app/id6773045286">App Store</a>
  · <a href="https://conduck.com/setup/">Setup</a>
</p>

[![Watch the Conduck tour. A conversation about meeting notes starts on Mac and continues on iPhone.](https://conduck.com/media/conduck-film-poster-v3.jpg)](https://conduck.com/#film)

Give your project a voice **without writing an Apple app**. It can run on a laptop, a Raspberry Pi or a cloud server.

| Ask Conduck | What could answer |
|---|---|
| “Which test failed?” | A coding agent on your Mac |
| “Is my print done?” | A script reading the 3D printer’s queue |
| “How cold did it get overnight?” | A service that reads your greenhouse sensors |
| “Look left.” | A little robot’s harness with a simulated camera |

## Choose what answers

Open **Settings → Personal AI** and choose **Guided Setup** or **Add connection**.

- **Connect a server.** Use an OpenAI-compatible server address or a [setup code](https://github.com/GigaDuckAI/conduck-connect).
- **Use OpenRouter.** Sign in or enter your key and pick a hosted model.
- **Bring your own code.** [Build an adapter](https://conduck.com/setup/adapter/build/) for a script, a service or an agent harness. Your code controls access and can answer without a language model.

## Switch tasks in one chat

Ask your coding agent “Did the tests pass?” Then check your printer with “Is the camera mount ready?” Ask “Which test failed?” to pick up the coding task again.

[Coordinator](docs/coordinator.md) suggests one connection for each message. Each task keeps its own history. You can review the suggestion or use the reply arrow to return directly to an earlier task.

Coordinator is optional. Your routing provider sees the message, roles, any routing clue and short excerpts from recent tasks before you review a suggestion. Direct chats skip routing.

**No Conduck account, relay or tracking.** Your device [connects directly to the services you choose](https://conduck.com/trust/).

**Conduck 2.2 is free for individuals.** Your providers may charge for usage. [Organizations need a separate agreement](https://conduck.com/terms/) for the App Store version.

Requires iOS, iPadOS, macOS or watchOS 26.5 or later. Macs need Apple silicon.

## Build from source

Open `Conduck/Conduck.xcodeproj` in Xcode 26.5+ and run **Conduck**. Unsigned simulator builds can’t save keys. [Run on your own device](CONTRIBUTING.md#building-from-source).

**Conduck Community** uses placeholder art and omits the CarPlay entitlement. [Apache 2.0](LICENSE) covers the code and placeholders. The [Conduck name and official artwork](TRADEMARKS.md) are excluded.

---

[Contributing](CONTRIBUTING.md) · [Architecture](docs/ai-context/spec.md) · [Changelog](CHANGELOG.md) · [Discord](https://conduck.com/discord/) · [Issues](https://github.com/GigaDuckAI/conduck/issues) · [Report a security issue](SECURITY.md)
