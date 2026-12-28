# ClawLink

Temporary Apple Silicon menu bar target for macOS 15+, using the fork's OpenClawKit. Not an official OpenClaw distribution. No operator login, session hosting, automatic startup or separate service. Only `system.which` in fixed executable directories is available. No command execution, desktop, chat or voice.

1. Quit any previous standalone node. Keep Tailscale connected.
2. Extract the ad-hoc signed ZIP, move ClawLink to Applications, open it and click the chain icon.
3. Paste a fresh one-time HTTPS Tailscale join URL from a trusted administrator. Verify the host and port before pairing. Never enter a shared token.
4. Use Node access to disconnect or reconnect. Quit closes the connection. Relaunch starts off.
5. Forget pairing removes the local association; ask the administrator to remove the paired device on the Gateway as well.

## Local permissions

After pairing, choose Executable lookup. New and upgraded installations default to Never. The node still advertises `system.which`; the Mac decides every request locally. Rules apply to the paired gateway, not an individual chat user. They cannot change macOS privacy settings or control other running nodes.

- Ask every time displays the gateway and names. Deny, allow once, or allow just those names for 15 minutes. Unanswered requests time out in under 15 seconds. Concurrent requests are denied.
- Always allow persists for this pairing. A temporary menu grant replaces the saved setting with Never and allows all unblocked names for 5, 30 or 60 minutes or until disconnected. Disconnect ends every temporary grant. A new grant replaces the previous one.
- Blocked names are case insensitive and deny the entire batch. This filters requested names, not executable aliases. Editing the list ends temporary access.
- Revoke all sets Never without unpairing. Each filesystem check shares a lock with revocation. A check already running can finish before revocation takes effect. After that, no new checks may start under the old permission, even after re-enabling. Changes dismiss pending approvals and suppress unfinished results. Results already handed to OpenClawKit may still arrive. Node access off disconnects while retaining saved preferences. Forget pairing clears them.

## Activity and export

Activity shows the latest 10 decisions, newest first. **Export full log** saves the whole history as UTF-8 text, oldest first. Each line records UTC time, executable lookup, outcome and the number of distinct requested names. Invalid requests count as zero. Program names, paths, request payloads and credentials stay out of the log.

The local file `~/Library/Application Support/ClawLink/Logs/access.txt` grows until you delete it or storage fills. It survives restarts and forgetting a pairing. Choose **Show in Finder** (folder icon) and move `access.txt` to Trash to delete history. The next decision creates a fresh file. Exported copies are separate. A storage error appears in the menu.

The ClawLink workflow runs tests on an Intel Mac, then cross-compiles and verifies the Apple Silicon executable. This does not test launch or pairing on the destination Mac. App state is separate from the official client. No automatic updates.
