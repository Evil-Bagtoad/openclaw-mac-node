# ClawLink

Temporary Apple Silicon menu bar target for macOS 15+, using the fork's OpenClawKit. Not an official OpenClaw distribution. No operator login, session hosting, automatic startup or separate service. Only `system.which` in fixed executable directories is available. No command execution, desktop, chat or voice.

1. Quit any previous standalone node. Keep Tailscale connected.
2. Extract the ad-hoc signed ZIP, move ClawLink to Applications, open it and click the chain icon.
3. Paste a fresh one-time HTTPS Tailscale join URL from a trusted administrator. Verify the host and port before pairing. Never enter a shared token.
4. Use Node access to disconnect or reconnect. Quit closes the connection. Relaunch starts off.
5. Forget pairing removes the local association; ask the administrator to remove the paired device on the Gateway as well.

Build and test using the dedicated ClawLink workflow. This branch isolates that workflow from upstream CI. App state is separate from the official client. No automatic updates.
