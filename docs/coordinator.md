# Use several AIs in one chat

**Coordinator** suggests a single connection for each message. Ask “Did last night’s backup finish?” and review the suggested backup service. Then ask your coding agent which tests failed. To return to the backup, use the reply arrow on the earlier message and ask “Which folders did it miss?” Each task keeps its own history. You can also choose a connection directly and skip routing.

## Set up Coordinator

1. [Connect your AIs](https://conduck.com/setup/) on iPhone, iPad or Mac. Open **Settings → Personal AI → Coordinator**.
2. Give 2 to 24 connections distinct roles. For example, “Handles studio invoices and orders. No personal mail.” A role describes what an agent can already do. It grants no permissions.
3. Choose a **Routing model** on this device. It suggests where to send messages, leaving your default connection and answering models unchanged.
4. Turn on **Use Coordinator**. If you see **Sending mode**, leave it on **Review first** while you try it out.
5. Choose **Test Coordinator** to try sample requests. Each nonblank example makes one routing request and may incur a charge. Tests use no chat history and start no conversations.

### Choose a routing model

- **OpenRouter Decisions** uses your OpenRouter key and supports optional automatic sending.
- **OpenRouter Chat** uses the same key with a chat model that supports structured outputs. You confirm each suggestion.
- **Custom endpoint** works without OpenRouter. Enter an OpenAI-compatible server URL, a model ID and a separate key, or explicitly turn off key authentication for a keyless server. Use a model that supports a strict JSON schema over chat completions. Choose a server without tools, since an agent could act on the routing question itself. You confirm each suggestion. Saving a different provider removes the previous custom key.

## What the routing provider sees

**Before you review a suggestion**, the routing provider receives your message, the roles you included, any routing clue and up to the first 96 characters of each of four recent task openings in this chat. This applies even when the destination runs locally. The routing request excludes replies, audio, files and connection details. Your provider may charge for it.

**Review first** is the default. Change the task or destination before sending. With **Automatic**, a Decisions model can send clear matches immediately. Keep review on for sensitive messages or agents that can take consequential actions. Changing the routing model restores review. If routing fails, choose the destination yourself. Conduck never tries a different routing provider.

## Follow up on a task

Choose **Coordinator** in the top bar and type or dictate a message. The reply shows which connection answered. The selected connection receives your message and the history of that task alone. New tasks start with an empty history.

- Use the **reply arrow** on an earlier message to choose that task and skip routing. Direct chats also bypass the routing model.
- Use **Main chat** for everyday questions or **New Chat** for a separate topic. Expand a topic to see its tasks. Open the source conversation for attachments, downloads and recovery.

## Ask Coordinator with the Action Button

1. Give each connection a distinct spoken name, such as **Office**, in Coordinator settings on iPhone.
2. In Shortcuts, put Apple’s **Dictate Text** before **Ask Coordinator** and pass in the dictated text. Assign the shortcut to the Action Button on a supported iPhone or Apple Watch Ultra. For Watch, enable **Show on Apple Watch** and keep the paired iPhone reachable for routing and confirmation.
3. If asked, run the shortcut again **on the same device within two minutes**. Say “Send to Office” to confirm the original request once, or “Cancel” to discard it. A name alone can select a destination. A clue like “the one in Boston” can trigger another decision. To change the task, cancel and start again.

Only the unanswered question expires. Sent messages stay in **Main chat**. Watch sends directly to the selected connection. Recent tasks depend on the history available on the device.

**Speak shortcut prompts** reads the question and spoken names. On iPhone and iPad, **Speak short replies on this device** can read answers that arrive while the shortcut runs. Later replies remain in chat. Cloud voices receive the words they read.
