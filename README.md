# Hey Zo

A voice companion for your Mac. Hold a shortcut, ask your question, let go. Zo looks at your screen, circles the right thing, then answers out loud.

Hey Zo is inspired by [HeyClicky](https://heyclicky.com) and rebuilds a lot of how it behaves. The cursor logic comes from [farzaa/clicky](https://github.com/farzaa/clicky) (MIT, see `LICENSES/`). It is a personal prototype, not a product.

Zo speaks French. The code comments are in French too.

## How it works

1. Hold `⌃⌥Space`, talk, release.
2. Zo captures the screen under your cursor. Claude reads it.
3. Zo draws on top of your screen while it answers.

It can also:

- read your calendar, list or create reminders, open apps
- drive your mouse and keyboard (Escape stops it)
- hand longer tasks to Claude Code in the background
- reach your apps through Composio or your own MCP servers

Writing through a connected app asks for your yes first.

## Run it

You need macOS 14.2 or later, Apple Silicon, the Xcode command line tools.

```bash
./scripts/build-app.sh && open "build/Hey Zo.app"
```

Then paste an Anthropic API key in Settings. It stays in your Keychain. API calls are billed to your account. Optional: Gemini or Azure for a nicer voice, Composio, Notion.

## Limits

- French only for now.
- The build is signed locally, so macOS asks for Keychain access again after each build.
- No demo video yet.

## Credits

- [HeyClicky](https://heyclicky.com) for the idea.
- [farzaa/clicky](https://github.com/farzaa/clicky), MIT.
- Patrick Hand font, OFL.
