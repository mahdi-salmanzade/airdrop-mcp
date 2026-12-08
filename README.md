# airdrop-mcp

![airdrop-mcp](airdrop-mcp.png)

An [MCP](https://modelcontextprotocol.io) server for macOS that lets AI agents use AirDrop: list nearby devices, send files to one of them, and enter the one-time AirDrop code when the receiving device asks for it.

```
You:    AirDrop the build log to my iPhone
Agent:  airdrop_list_devices  → "Sam’s iPhone", "Studio Mac"
        airdrop_send          → completed
```

> **Status: early.** Listing devices is verified on macOS 27.2 with the invisible panel; sending was verified with the panel visible and has not yet been re-run since it became invisible (set `AIRDROP_MCP_SHOW_PANEL=1` if a send misbehaves). Entering a one-time code is implemented but has not yet been exercised against a real code prompt; if it misbehaves, please open an issue with `airdrop_dump_ui` output.

## Install

```sh
curl -fsSL https://raw.githubusercontent.com/mahdi-salmanzade/airdrop-mcp/main/install.sh | sh
```

That downloads the binary to `~/.local/bin/airdrop-mcp` and, if you use Claude Code, registers it. Then do one thing by hand:

**Grant Accessibility.** Open **System Settings > Privacy & Security > Accessibility**, enable the app you run your agent from (Claude, Cursor, Terminal, iTerm, ...) and restart that app.

Now ask your agent: *"List the devices I can AirDrop to."*

Requires macOS 13 or later with Wi-Fi and Bluetooth on.

<details>
<summary>Other MCP clients (Claude Desktop, Cursor, ...)</summary>

Add this to the client's MCP configuration, using your own home directory:

```json
{
  "mcpServers": {
    "airdrop": { "command": "/Users/you/.local/bin/airdrop-mcp" }
  }
}
```

</details>

<details>
<summary>Build from source</summary>

Needs the Xcode command line tools (`xcode-select --install`).

```sh
git clone https://github.com/mahdi-salmanzade/airdrop-mcp.git
cd airdrop-mcp
swift build -c release
claude mcp add --scope user airdrop -- "$PWD/.build/release/airdrop-mcp"
```

</details>

<details>
<summary>Uninstall</summary>

```sh
rm ~/.local/bin/airdrop-mcp
claude mcp remove --scope user airdrop
```

</details>

## How it works

AirDrop has no public API for discovery or for sending to a chosen device. This server uses the pieces that are public:

1. It opens the system AirDrop panel with `NSSharingService` (the same panel as Share > AirDrop), but keeps it invisible: the panel's windows are fully transparent, let clicks through and never take keyboard focus, so nothing appears on screen and you can keep working.
2. It reads the panel through the macOS Accessibility API to find devices, presses the one you named, and watches the transfer.
3. If a code prompt appears, it types the code you give it.

Because the real system AirDrop does the transfer, your Mac sends as *you*: your own devices accept automatically, and people who have you in their contacts see you under "Contacts Only".

The trade-off is that the app hosting the server needs Accessibility permission, because the panel's contents are drawn by a separate system process and Accessibility is the only way to read or press them. Set `AIRDROP_MCP_SHOW_PANEL=1` in the server's environment to see the panel while it works.

### Why not talk to AirDrop directly?

Two other routes, which would need neither the panel nor Accessibility, were tried and rejected:

- **Apple's private `Sharing.framework`** can browse and send without any UI, but `sharingd` refuses clients that lack the Apple-only `com.apple.private.airdrop.discovery` entitlement (re-checked on macOS 27.2: it logs "not entitled to do AirDrop discovery" and returns no devices). Only Apple-signed binaries can carry that entitlement while System Integrity Protection is on.
- **Open reimplementations of the AirDrop protocol** ([OpenDrop](https://github.com/seemoo-lab/opendrop), [AirDrop-for-Everything](https://github.com/BenItBuhner/AirDrop-for-Everything), and the Android interop projects) work without UI, but they send under a self-signed identity. Receivers then treat the Mac as a stranger: it is invisible in "Contacts Only" mode, never auto-accepted, and none of these projects implement the one-time code exchange. A protocol backend may still be worth adding later for headless Macs.

## Tools

| Tool | What it does |
| --- | --- |
| `airdrop_status` | Reports Accessibility permission, AirDrop availability and the current transfer. |
| `airdrop_list_devices` | Returns the nearby devices AirDrop can see. Nothing is sent. |
| `airdrop_send` | Sends the files or folders in `paths` to `device`. Returns `completed`, `failed`, `cancelled`, `sending` or `code_required`. |
| `airdrop_submit_code` | Types the one-time code shown on the receiving device, then keeps watching the transfer. |
| `airdrop_transfer_status` | Returns the transfer state, optionally waiting up to `wait_seconds` for it to change. |
| `airdrop_cancel` | Cancels the transfer. |
| `airdrop_dump_ui` | Returns the panel's accessibility tree, for debugging and bug reports. |

Device names are matched case-insensitively; a partial name works when it is unambiguous.

### AirDrop codes

When you send to someone who does not have you in their contacts, their device can show a one-time code that the sender has to enter. `airdrop_send` then returns `code_required`. The agent asks you for the code and passes it to `airdrop_submit_code`. If the same state comes back, the code was wrong.

## Limitations

- Sending only. Receiving is handled by macOS as usual.
- The panel is invisible but still needs a logged-in GUI session, so this does not work on a headless server.
- The receiving device must be unlocked and discoverable; the recipient may still have to tap Accept.
- Send files and folders only; links and text are not supported yet.
- The result is read from the status the panel shows next to the recipient ("Waiting…", "Sent", "Declined"). Only the English words are recognised, so on other system languages a finished transfer reports `sending` with the raw text in `status_shown`.
- macOS can change the panel's layout between releases. If devices stop being found, `airdrop_dump_ui` shows what the server sees.

## Development

```sh
swift build
./scripts/smoke.sh .build/debug/airdrop-mcp   # MCP handshake, tool list, status; sends nothing
```

Set `AIRDROP_MCP_DEBUG=1` to log to stderr what the panel shows as a transfer progresses.

Source layout:

- `MCPServer.swift`: JSON-RPC over stdio
- `Accessibility.swift`: accessibility tree capture and input
- `PanelHiding.swift`: keeps the panel's windows transparent and click-through
- `AirDropController.swift`: panel lifecycle, device matching, transfer and code handling
- `main.swift`: tool definitions and startup

## License

MIT
