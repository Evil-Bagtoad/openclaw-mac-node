import AppKit
import SwiftUI

@MainActor enum ClawLinkHelp {
    private static let window: NSWindow = {
        let window = NSWindow(contentViewController: NSHostingController(rootView: GuideView()))
        window.title = "ClawLink Help"
        window.isReleasedWhenClosed = false
        window.setContentSize(NSSize(width: 760, height: 620))
        window.center()
        return window
    }()

    static func show() {
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }
}

private struct GuideView: View {
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("What would you like to do?").font(.largeTitle.bold())
                Text("Open a topic for steps and examples. Use the chain icon in the menu bar to change settings.")
                ForEach(GuideTopic.all, id: \.goal) { topic in
                    Divider()
                    DisclosureGroup {
                        VStack(alignment: .leading, spacing: 14) {
                            ForEach(topic.steps.indices, id: \.self) { index in
                                HStack(alignment: .top, spacing: 10) {
                                    Image(systemName: "\(index + 1).circle.fill").foregroundStyle(.tint)
                                        .accessibilityLabel("Step \(index + 1)")
                                    Text(topic.steps[index]).fixedSize(horizontal: false, vertical: true)
                                }
                            }
                            if !topic.examples.isEmpty {
                                VStack(alignment: .leading, spacing: 10) {
                                    Text("Example").font(.caption.bold()).foregroundStyle(.secondary)
                                    ForEach(topic.examples, id: \.label) { example in
                                        HStack(spacing: 12) {
                                            Label(example.label, systemImage: example.symbol)
                                                .font(.callout.weight(.medium)).frame(width: 200, alignment: .leading)
                                                .padding(9).background(.background, in: RoundedRectangle(cornerRadius: 8))
                                            Image(systemName: "arrow.left").foregroundStyle(.tint).accessibilityHidden(true)
                                            Text(example.caption).fixedSize(horizontal: false, vertical: true)
                                        }.accessibilityElement(children: .combine)
                                    }
                                }.padding(12).background(.quaternary, in: RoundedRectangle(cornerRadius: 12))
                            }
                            Label(topic.result, systemImage: "checkmark.circle").font(.body.weight(.medium))
                        }.padding(.vertical, 12).frame(maxWidth: .infinity, alignment: .leading)
                    } label: { Text(topic.goal).font(.headline) }
                }
                Divider()
                DisclosureGroup {
                    VStack(alignment: .leading, spacing: 12) {
                        ForEach(GlossaryEntry.all, id: \.term) { entry in
                            VStack(alignment: .leading, spacing: 3) {
                                Text(entry.term).bold()
                                Text(entry.meaning).fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }.padding(.top, 10).frame(maxWidth: .infinity, alignment: .leading)
                } label: { Label("Glossary", systemImage: "book").font(.headline) }
            }.padding(26).textSelection(.enabled)
        }.frame(minWidth: 640, minHeight: 420)
    }
}

private struct Example {
    let symbol: String
    let label: String
    let caption: String
    init(_ symbol: String, _ label: String, _ caption: String) {
        self.symbol = symbol; self.label = label; self.caption = caption
    }
}

private struct GuideTopic {
    let goal: String
    let steps: [String]
    let examples: [Example]
    let result: String

    static let all: [GuideTopic] = [
        .init(goal: "Connect my Mac for the first time", steps: [
            "Connect Tailscale. Ask your administrator for a private, one-time join link. Keep the link private.",
            "Open ClawLink and click the chain in the menu bar. Paste the link into Private Tailscale join URL. Check the server name and port with your administrator.",
            "Choose Pair and turn on. Ask your administrator to approve the Mac and the actions you need. Your settings apply to everyone who can send requests through this server."
        ], examples: [
            .init("link.circle.fill", "Connected", "Check the server name below the status before granting access.")
        ], result: "Once connected, each permission starts at Never for a new pairing."),
        .init(goal: "Decide what to share when a request arrives", steps: [
            "Scroll below Node access. Choose Ask every time beside the task you want to allow.",
            "Read the server name and the full request. Scroll for details. Choose Allow once to approve this request, or Deny to decline it.",
            "You have up to about 14 seconds to answer, or 11 for a microphone clip. If the prompt closes, ask the sender to try again. ClawLink handles one request at a time."
        ], examples: [], result: "Activity shows the decision and how the request ended."),
        .init(goal: "Share Mac details for a few minutes", steps: [
            "Turn on Node access. Choose System information to share your macOS version and processor count.",
            "Choose 5, 30 or 60 minutes, or Until disconnect. This replaces the previous setting. Choose Revoke to end access early. A lost connection ends all temporary permissions."
        ], examples: [
            .init("timer", "4m 05s remaining", "Access ends in four minutes and five seconds."),
            .init("stop.circle", "Revoke", "End this permission now and keep the others.")
        ], result: "When temporary access ends, System information returns to Never."),
        .init(goal: "Find an installed program", steps: [
            "Under Commands, set which to Ask every time. Review the requested program names. Allow once shares the locations ClawLink finds. These names for 15 min remembers just the listed names.",
            "Choose a duration from the which menu to allow lookups for all eligible names. Revoke ends that timer and returns to Never. A grant for selected names returns to Ask every time.",
            "If Saved which exclusions appears, ClawLink kept your old lookup restrictions. A match declines the whole request. Unblock removes an entry and ends temporary lookup access."
        ], examples: [
            .init("terminal", "which git", "Share the location of the git program.")
        ], result: "Running a command requires its own rule."),
        .init(goal: "Share a text file or approve a change", steps: [
            "Under Folders, choose Add folder… and select a folder such as Documents/Projects. Turn on Include subfolders to apply its rules to existing and future subfolders. Remove separate child shares before enabling this option.",
            "Browse folders shares names and types one level at a time. Choose Read file separately for contents. Your Gateway administrator approves each action separately.",
            "Choose a visible subfolder in Documents. Use English letters, digits, spaces and _ + . - in file names. Start with a letter or digit for a simple name like notes.txt.",
            "Choose Read file to share text up to 64 KiB. Allow while open keeps read access for this app session. You can also choose a timer or Ask every time.",
            "Set Write file or Delete file to Ask every time. Check the full path. A write creates a file or replaces its contents with the displayed text. Deletion is permanent.",
            "Choose Remove to stop sharing this folder. Select it again after quitting and reopening ClawLink."
        ], examples: [
            .init("folder", "Shared", "Choose the folder that contains your file."),
            .init("doc.text", "Shared/notes.txt", "Check the destination before approving a change.")
        ], result: "Each folder has separate choices for browsing, reading, writing and deleting."),
        .init(goal: "Exclude a folder or allow one matching file", steps: [
            "Expand Exclusions and exceptions under your shared folder. Checked protections block matching names at every depth. Turn one off and confirm to change it for this share.",
            "Enter a relative path like de-learn/private and choose Exclude to block that whole branch. Use *.pem for a suffix at every level. Restrict… blocks just one action there. Remove restores inheritance.",
            "Enter de-learn/.env.example and choose Except file… to let that file through name filters. Explicit path blocks and parent restrictions take priority. Normal approval rules still apply.",
            "Restore defaults switches protections on and clears exceptions. Folder rules last for this share. Programs you run have separate access under your Mac account."
        ], examples: [.init("folder", "Include subfolders", "Share current and future descendants under the same rules.")], result: "ClawLink filters folder listings and file requests using your rules."),
        .init(goal: "Share my screen, a photo or a voice clip", steps: [
            "Choose Screen viewing for a snapshot of the main display, Camera photo for one picture, or Microphone clip for three seconds of sound.",
            "Click the shield beside that action and follow the macOS prompt. Choose Ask every time in ClawLink.",
            "Prepare the screen, camera or room before clicking Allow once. The microphone prompt closes early to leave time to record."
        ], examples: [
            .init("lock.shield", "Camera photo", "The shield opens macOS permission setup."),
            .init("chevron.up.chevron.down", "Ask every time", "This menu controls approval in ClawLink.")
        ], result: "Each approval shares one capture with the paired server."),
        .init(goal: "Approve a click, an arrow key or clipboard sharing", steps: [
            "For Mouse and keyboard, use the shield to set up Accessibility. Choose Ask every time. Bring the target app to the front before approving a click or arrow key. For a click, check the position on the main display, below the top 40 points.",
            "To share clipboard text, copy up to 64 KiB of text and set Read clipboard to Ask every time. Check what you last copied before approving.",
            "Choose Allow once for the request you expect."
        ], examples: [], result: "Each approval covers one click, one arrow key or the current clipboard text."),
        .init(goal: "Choose which commands can run", steps: [
            "Turn on Ask about new commands. Your administrator also needs to approve runtime commands on the Gateway. Check the server, program, arguments and working folder in each prompt.",
            "Choose Allow once or Deny once for this request. For repeated requests, choose Allow for 15 min, Until disconnect, Always allow or Always deny. Saved rules store the command and folder on this Mac. Use one-time decisions for private text.",
            "Find saved choices under Commands. Choose Never to block a command, Ask every time to review it again, or Forget rule to use the new-command setting. Use Revoke to stop a timer early.",
            "Turning off Ask about new commands dismisses pending requests for new commands. It also asks any new command running under Allow once to stop. Programs can keep running if they ignore the stop request.",
            "Approval and execution share up to 14.5 seconds. Successful commands share up to 64 KiB of standard output. A nonzero exit status or larger output counts as a failure.",
            "The three built-in checks below also have individual rules. A program can access files and start other programs with your account permissions. Review the command and trust its working folder before approving it."
        ], examples: [
            .init("terminal", "/usr/bin/sw_vers", "Share your macOS version and build."),
            .init("terminal", "/usr/bin/uptime", "Share running time, user count and system load."),
            .init("terminal", "/usr/bin/uname -m", "Share the processor architecture, such as arm64.")
        ], result: "Changing an argument or the working folder creates a different request."),
        .init(goal: "Allow every command for a short time", steps: [
            "Check the paired server. Everyone who can send command requests through it shares this access. Commands can read or change files outside your selected folders.",
            "Choose Allow all commands temporarily… and select 5, 30 or 60 minutes. Confirm on this Mac. This pauses command prompts and blocks, including which exclusions.",
            "Choose Stop now to restore your rules early. Disconnecting also ends this access. Existing timers keep counting down."
        ], examples: [
            .init("timer", "4m 05s remaining", "Check how long the override will last."),
            .init("stop.circle", "Stop now", "Return to your saved command rules.")
        ], result: "Your saved rules resume when time runs out. Changes already made and programs started by commands can persist."),
        .init(goal: "Receive a notification", steps: [
            "Under Mac permissions, use the shield beside Notifications to set up alerts.",
            "Choose Ask every time to review the title and message, a temporary option for a short session, or Always allow for future alerts."
        ], examples: [], result: "macOS delivers approved alerts using your notification settings."),
        .init(goal: "Stop access or remove the pairing", steps: [
            "Stopping… means a file operation is finishing or ClawLink is waiting for the program it launched to exit. ClawLink pauses new requests and discards the old result. You can still edit your settings. Other programs started by that command can keep running.",
            "For one action, choose Never or use Revoke on its timer. For a pause, switch Node access off. This disconnects ClawLink and ends temporary grants. Turn it on again to reuse saved settings.",
            "To reset access, click Revoke all permissions. ClawLink sets the actions to Never, clears selected folders and keeps the pairing and saved exclusions.",
            "To unlink this Mac, choose Forget pairing. This clears saved rules and brings back the join field. Ask your administrator to remove the device on the server too. Use a fresh link to pair again."
        ], examples: [
            .init("link.circle", "Off", "ClawLink starts off. The outline also appears while connecting or disconnected."),
            .init("power", "Quit", "Close ClawLink and end the app session.")
        ], result: "Revoking stops future access. An action already underway can finish, and a result already sent can arrive."),
        .init(goal: "Check, export or clear my history", steps: [
            "Open Activity · Latest 10 for recent decisions, newest first. Choose Export full log… and save the text file for the full history, oldest first.",
            "Choose Show in Finder and move access.txt to the Trash to clear local history. Manage exported copies separately."
        ], examples: [], result: "History survives quitting and forgetting a pairing. After deletion, the next decision starts a fresh log."),
        .init(goal: "Get connected again or fix a denied request", steps: [
            "Check Tailscale, then turn Node access off and back on. For a pairing error, ask for a fresh link and confirm the server address.",
            "Check Activity and the rule for the exact command or action. For a shielded action, review ClawLink in System Settings under Privacy & Security or Notifications.",
            "Ask your administrator to check device and action approvals on the server. Retry one request and respond promptly.",
            "For storage or log errors, check free disk space and folder permissions, then reopen ClawLink. For an export error, try saving to Documents."
        ], examples: [], result: "Look for Connected and a new decision in Activity.")
    ]
}

private struct GlossaryEntry {
    let term: String
    let meaning: String
    init(_ term: String, _ meaning: String) { self.term = term; self.meaning = meaning }

    static let all: [GlossaryEntry] = [
        .init("Inheritance", "Subfolders follow the selected folder’s permissions, timers and revocations."),
        .init("Exclusion", "A local rule that blocks a path or matching names within a share."),
        .init("File exception", "One exact file can pass a name filter, subject to your other rules."),
        .init("Accessibility", "A macOS permission that lets an app send clicks and keystrokes."),
        .init("Allowed", "You or a saved rule approved the request. Older entries show just this decision."),
        .init("Allowed: cancelled", "An approved request stopped early."),
        .init("Allowed: completed", "The approved action finished."),
        .init("Allowed: completed, result withheld", "The action finished, but ClawLink kept the result on this Mac. Check any file changes before trying again."),
        .init("Allowed: failed", "The action ran into an error. Check the message in ClawLink before retrying."),
        .init("Always allow", "ClawLink remembers this choice for the pairing, including after you quit."),
        .init("Always deny", "Save Never for this command and folder."),
        .init("Ask every time", "Review each matching request on your Mac."),
        .init("Forget rule", "Use the Ask about new commands setting for this request next time."),
        .init("Revoke", "End a temporary grant now. A command approved in a prompt returns to Ask every time. A timer set from its menu returns to Never."),
        .init("Until disconnect", "Allow matching requests for the current connection."),
        .init("Arguments", "Extra instructions after a program name. For example, -m tells uname to report the processor architecture."),
        .init("Denied", "ClawLink declined the request. Reasons include your choice, a rule, a timeout, a busy app or invalid details."),
        .init("Executable", "A program such as git. Its path is the location of the program on your Mac."),
        .init("Front application", "The app currently receiving your keystrokes."),
        .init("Gateway", "The server that sends requests to your Mac. ClawLink shows its name below the connection status."),
        .init("KiB", "A unit of file size. 64 KiB equals 65,536 bytes."),
        .init("Names: n", "The count of distinct program names in a lookup. Export times use UTC, the international time standard."),
        .init("Never", "ClawLink declines requests for this action automatically."),
        .init("Node access", "The switch that connects this Mac to the Gateway through ClawLink."),
        .init("Pairing and join URL", "Pairing links this Mac to a Gateway. The join URL is the private web address you use to set it up."),
        .init("Session", "A grant until the connection ends. Allow while open lasts for the current run of the app."),
        .init("Tailscale", "The private network connecting your Mac to the Gateway."),
        .init("Unknown request", "The sender used an unfamiliar action name. Ask them to check it.")
    ]
}
