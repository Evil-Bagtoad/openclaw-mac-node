# ClawLink

Apple Silicon menu bar app for macOS 15+, using the fork's OpenClawKit. ClawLink starts disconnected. Open the chain icon to review the paired gateway, choose access and revoke individual grants.

1. Quit any previous standalone node. Keep Tailscale connected.
2. Extract the ad-hoc signed ZIP, move ClawLink to Applications, open it and click the chain icon.
3. Paste a fresh one-time HTTPS Tailscale join URL from a trusted administrator. Verify the host and port before pairing. Never enter a shared token.
4. Use Node access to disconnect or reconnect. Quit closes the connection. Relaunch starts off.
5. Forget pairing removes the local association; ask the administrator to remove the paired device on the Gateway as well.

## Help

Click the circled question mark in the top right to open a local guide, even before pairing. Pick a goal to see steps, annotated examples and the expected result. Open the glossary for menu terms. Examples use sample settings. Both lookup and action timers show minutes and seconds, rounded up to the next whole second (for example, `4m 05s remaining`).

## Local permissions

After pairing, open Commands. Each command has an independent Never, Ask every time, temporary or Always allow rule. The `which` row controls `system.which` path queries only. Rules apply to the paired gateway, not an individual chat user. Mac permissions and folders remain separate.

- Ask every time displays the gateway and names. Deny, allow once, or allow just those names for 15 minutes. Unanswered requests time out in under 15 seconds. Concurrent requests are denied.
- Always allow persists for this pairing. A temporary menu grant replaces the saved setting with Never and allows all unblocked names for 5, 30 or 60 minutes or until disconnected. Disconnect ends every temporary grant. A new grant replaces the previous one.
- Saved which exclusions from older versions are case insensitive and deny the entire lookup batch. Removing an exclusion ends temporary lookup access.
- Revoke all sets Never without unpairing. Revocation immediately blocks new filesystem checks under the old permission. An admitted check may finish while Stopping… is visible. Changes dismiss affected approvals and suppress unfinished results. Results already handed to the transport may still arrive. Node access off disconnects while retaining saved preferences. Forget pairing clears them.

## Runtime commands

The separately authorized `clawlink.command.run` route accepts structured `executable` (absolute path), `arguments` (array of strings) and `directory` (absolute working directory). The old `clawlink.terminal.fixed` grant retains its three-command restriction. Turn on **Ask about new commands** on the Mac for first-use decisions. A new pairing starts with prompts for new commands disabled. Saved choices match the exact path, argument bytes and folder for this pairing. Decisions include once, 15 minutes, until disconnect and persistent allow or deny. Forget rule restores the fallback. Saved command rules include arguments in local preferences; avoid secrets. The activity log records the action category instead.

**Allow all commands temporarily** requires local macOS authentication. For 5, 30 or 60 minutes it takes precedence over command and lookup rules, including explicit blocks. Saved settings stay intact. Stop now, disconnect or expiry restores them. Revoke all also clears permissions. Other Mac and folder controls still apply to their own requests. Programs run with the user's privileges and can affect files outside those folders or start independent processes. A timer limits ClawLink authorization, not the lifetime of those processes. Rules identify paths rather than executable contents; review programs and working folders you trust. Standard output is limited to 64 KiB. The request budget still applies.

Turning off **Ask about new commands** cancels pending first-use prompts and withholds the result of an in-flight first-use **Allow once** request. Saved rules and independent grants remain active. On cancellation ClawLink sends SIGTERM to the running command. The running app declines new requests, even across reconnects, until the direct child exits. A program that ignores SIGTERM can keep working and leave ClawLink waiting indefinitely. Other processes started by the command can survive the direct child. The wait is local to this app process.

## Capability controls

ClawLink rechecks the request deadline, grant cutoff, cancellation and permission revision after recording a completed action. Activity records action completion, not receipt by the Gateway. A result that expires during logging stays on the Mac.

ClawLink opts into the fork's OpenClawKit cancellation registry for every invocation. Requests are registered before the next frame is received, so a following cancellation also covers work waiting to start. Changing routes retires requests from the previous connection. Other clients retain the default command-specific behavior.

ClawLink attaches a local, revocable permit to successful results. OpenClawKit checks it at channel handoff and again after encoding, immediately before submitting the frame to the WebSocket. A revoked or expired result becomes a denial without payload. Revocation cannot recall a response already submitted to the socket or undo a completed action. Revocation immediately closes admission to the next probe or file operation. If an operation is already admitted, ClawLink shows Stopping… and declines requests until the worker returns, even after re-enabling access. The menu remains responsive. Closing handles and removing temporary files still run.

Each action starts at Never. The Gateway checks its command policy and the node's effective commands before routing a request. `system.which` requires desktop approval; `system.notify` is in the macOS defaults, subject to Gateway policy. The eleven `clawlink.*` commands are custom and absent from those defaults. Advertising a command does not grant access. The loopback fixture tests node behavior, not live Gateway authorization. macOS separately controls access to devices, screen recording, accessibility and notifications.

- System information (`clawlink.system.info`) shares macOS version and processor count. Notifications (`system.notify`) accept a title and body. Choose Ask, a timed grant, until disconnect, or Always.
- Add folder selects a directory for this app session. **Include subfolders** starts off. Confirm it to extend browse/read/write/delete decisions, timers and revocations to current and future descendants. Remove overlapping child shares first. Each action requires separate Gateway and Mac-side approval. Write and delete always require confirmation. Folder rules end on removal, reset or quit.
- `clawlink.file.read`, `.write` and `.delete` take `folder` (exact selected root) and `name` (relative path, e.g. `de-learn/src/main.py`). Read supports UTF-8 text up to 64 KiB. Write creates or replaces one file with `text`. Delete permanently removes one file. `clawlink.folder.list` uses the same fields with `name` set to a directory or `""` for the root. It returns `{"entries":[{"name":"src","type":"folder"}]}` with sorted file/folder names, one level at a time. Limits: 256 visible results, 4096 scanned entries, 32 components, 768 path bytes, 160 characters per component. Use ASCII letters, digits, internal spaces, `_ + . -`. Directory traversal uses open descriptors, same-device checks and no-follow opens. Avoid sharing trees being reorganized by other processes: checks and filesystem changes are separate operations.
- **Exclusions and exceptions**: block root-relative paths (including descendants), `*.suffix` at any level, or a single action under a path. Filters ignore ASCII case. Confirm to disable individual recommended protections (`.env` and `.env.*`, `.git`, `.ssh`, common key and credential names) or except one exact file from built-in and suffix filters. Explicit path blocks and excluded ancestors win. Other hidden names stay private. Restore defaults re-enables protections and removes exceptions while preserving custom restrictions. These are name filters, not content inspection or a sandbox for terminal programs.
- `clawlink.terminal.fixed` matches the entire `command` against `/usr/bin/uptime`, `/usr/bin/sw_vers` or `/usr/bin/uname -m`. Each exact invocation starts at Never, including on upgrade from the old shared terminal setting. Extra arguments and other commands are rejected. Choosing a timer replaces that command's saved rule with Never.
- Use the shield beside a capability to request the corresponding macOS permission locally. Each screen snapshot (`clawlink.screen.snapshot`), camera photo (`clawlink.camera.snap`), three-second microphone clip (`clawlink.microphone.clip`) and clipboard text read (`clawlink.clipboard.read`) requires a fresh confirmation. Mouse and keyboard (`clawlink.input`) separately accepts a single click at main-display `x`, `y` or a single arrow `key` after confirmation. All parameters are strings. Use `{}` for actions without parameters.
- Clicks must be inside the main display with `y` greater than 40. Microphone prompts close 3.25 seconds before the action deadline to leave time to record.
- Review the full destination and contents before approving changes. Revoking stops further access; completed actions persist.

## Activity and export

Activity shows the latest 10 decisions, newest first. **Export full log** saves the whole history as UTF-8 text, oldest first. Each line records UTC time, action, decision, outcome and the number of distinct executable names. Approved requests distinguish completion, failure, cancellation and completed actions with withheld results. Other actions count as zero. Program names, paths, request payloads and credentials stay out of the log.

The local file `~/Library/Application Support/ClawLink/Logs/access.txt` grows until you delete it or storage fills. It survives restarts and forgetting a pairing. Choose **Show in Finder** (folder icon) and move `access.txt` to Trash to delete history. The next decision creates a fresh file. Exported copies are separate. A storage error appears in the menu.

The ClawLink workflow runs regression tests, an app launch check and a loopback fixture on a hosted Apple Silicon Mac. The fixture waits for the real executable lookup panel to appear before sending `node.invoke.cancel`. It checks the cancellation ID, panel dismissal, absence of a grant and a denied result with no payload. Native action confirmations are scripted in the fixture. The workflow builds and verifies the release executable in a separate build directory. After upload, it downloads the package, compares the ZIP byte for byte, and checks the restored app's signature, identifier, executable permissions, ARM64 architecture and signed binary. Launch and pairing on the destination Mac require separate verification. App state is separate from the official client. No automatic updates.
