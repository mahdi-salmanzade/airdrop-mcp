# airdrop-mcp

An [MCP](https://modelcontextprotocol.io) server for macOS that lets AI agents use AirDrop: list nearby devices, send files and links to one of them, and enter the one-time AirDrop code when the receiving device asks for it.

```
You:    AirDrop the build log to my iPhone
Agent:  airdrop_list_devices  → "Sam’s iPhone", "Studio Mac"
        airdrop_send          → completed
```

> **Status: early.** The server, the AirDrop panel lifecycle and the MCP surface work on macOS 27.2. Reading the device list, picking a device and entering a code go through Accessibility and have not yet been verified end to end against real devices. Expect rough edges and please open issues with `airdrop_dump_ui` output.

## How it works

AirDrop has no public API for discovery or for sending to a chosen device. This server uses the pieces that are public:

1. It opens the system AirDrop panel with `NSSharingService` (the same panel as Share > AirDrop).
2. It reads the panel through the macOS Accessibility API to find devices, presses the one you named, and watches the transfer.
3. If a code prompt appears, it types the code you give it.

Because the real system AirDrop does the transfer, your Mac sends as *you*: your own devices accept automatically, and people who have you in their contacts see you under "Contacts Only".

The trade-offs are that the AirDrop panel is visible on screen while a tool runs, and the app hosting the server needs Accessibility permission.

### Why not talk to AirDrop directly?

Two other routes were tried and rejected:

- **Apple's private `Sharing.framework`** can browse and send without any UI, but `sharingd` refuses clients that lack the Apple-only `com.apple.private.airdrop.discovery` entitlement.
- **Open reimplementations of the AirDrop protocol** ([OpenDrop](https://github.com/seemoo-lab/opendrop), [AirDrop-for-Everything](https://github.com/BenItBuhner/AirDrop-for-Everything), and the Android interop projects) work without UI, but they send under a self-signed identity. Receivers then treat the Mac as a stranger: it is invisible in "Contacts Only" mode, never auto-accepted, and none of these projects implement the one-time code exchange. A protocol backend may still be worth adding later for headless Macs.

## Requirements

- macOS 13 or later, with Wi-Fi and Bluetooth on
- Xcode command line tools (Swift 5.9+) to build
- Accessibility permission for the app that launches the server

## Install

```sh
git clone <this repository> airdrop-mcp
cd airdrop-mcp
swift build -c release
```

The binary is `.build/release/airdrop-mcp`. Copy it somewhere stable if you like, for example `/usr/local/bin`.

### Claude Code

```sh
claude mcp add airdrop -- /absolute/path/to/airdrop-mcp
```

### Claude Desktop, Cursor and other clients

```json
{
  "mcpServers": {
    "airdrop": { "command": "/absolute/path/to/airdrop-mcp" }
  }
}
```

### Grant Accessibility

Open **System Settings > Privacy & Security > Accessibility** and enable the app that runs the server: Claude, Cursor, Terminal, iTerm, or whichever one launches it. Restart that app afterwards. `airdrop_status` reports whether access is in place and raises the system prompt if it is not.

## Tools

| Tool | What it does |
| --- | --- |
| `airdrop_status` | Reports Accessibility permission, AirDrop availability and the current transfer. |
| `airdrop_list_devices` | Opens the panel briefly, returns the devices it shows, closes it. Nothing is sent. |
| `airdrop_send` | Sends `paths` and/or `urls` to `device`. Returns `completed`, `failed`, `cancelled`, `sending` or `code_required`. |
| `airdrop_submit_code` | Types the one-time code shown on the receiving device, then keeps watching the transfer. |
| `airdrop_transfer_status` | Returns the transfer state, optionally waiting up to `wait_seconds` for it to change. |
| `airdrop_cancel` | Cancels the transfer and closes the panel. |
| `airdrop_dump_ui` | Returns the panel's accessibility tree, for debugging and bug reports. |

Device names are matched case-insensitively; a partial name works when it is unambiguous.

### AirDrop codes

When you send to someone who does not have you in their contacts, their device can show a one-time code that the sender has to enter. `airdrop_send` then returns `code_required`. The agent asks you for the code and passes it to `airdrop_submit_code`. If the same state comes back, the code was wrong.

## Limitations

- Send only. Receiving is handled by macOS as usual.
- The AirDrop panel takes over the screen while a tool runs, so this is for a Mac you are sitting at (or one with a logged-in GUI session), not a headless server.
- The receiving device must be unlocked and discoverable; the recipient may still have to tap Accept.
- Final states are read from the sharing callbacks first and from the panel's English status text second. On other system languages a transfer that finished may report `sending` until the panel closes.
- macOS can change the panel's layout between releases. If devices stop being found, `airdrop_dump_ui` shows what the server sees.

## Development

```sh
swift build
./scripts/smoke.sh .build/debug/airdrop-mcp   # MCP handshake, tool list, status; sends nothing
```

Source layout:

- `MCPServer.swift`: JSON-RPC over stdio
- `Accessibility.swift`: accessibility tree capture and input
- `AirDropController.swift`: panel lifecycle, device matching, transfer and code handling
- `main.swift`: tool definitions and startup

## License

MIT
