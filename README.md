# OneSound — Audio Sync

OneSound brings **[OpenWhispr](https://github.com/OpenWhispr/openwhispr) dictation effects to Omarchy** and gives you one volume control for all the computers at your desk.

Start dictating and the focused window glows with your voice. Music softens on every paired computer. When you finish, the music comes back and your master volume stays where you left it.

![A music meter drops as the focused window glows during OpenWhispr dictation. Playback returns when dictation ends, then the Devices tab shows three computers online.](preview.gif)

*The large music meter and “Yapping started” caption illustrate the demo. The panel on the right shows the actual controls.*

## Why OpenWhispr?

We chose OpenWhispr because it’s open source and lets us run **one speech recognition model for the whole network**. For example, a desktop with a GPU can run the model while a laptop and a Mac both use it. Point each OpenWhispr client at the same [self-hosted transcription server](https://github.com/OpenWhispr/openwhispr/blob/main/examples/custom-asr-shim/README.md) under **Settings → Speech to Text → Self-Hosted**.

The muffling effect comes from [Superwhisper’s Muffle option](https://superwhisper.com/changelog). We liked how it kept music playing quietly while we talked, so we recreated it for OpenWhispr with a low-pass filter and a volume fade on Linux. The Mac companion fades the volume.

OpenWhispr handles transcription and sends recordings to the server you choose in self-hosted mode. OneSound only shares audio controls and dictation status. It works with on-device transcription too.

## One desk, one volume

Mute your Mac and the whole group goes quiet. Turn down a Linux laptop and your other computers follow. Pair any mix of Linux computers and Macs, with no fixed device limit. Volume sync also works without OpenWhispr.

**Networking is off until you create or join a group.** OneSound works on a single Omarchy computer out of the box. Paired computers communicate directly, with no sync server or account.

| Feature | Omarchy | Other Linux | macOS |
| --- | --- | --- | --- |
| Volume and mute in both directions | Yes | Yes | Yes |
| Lower playback during OpenWhispr dictation | Low-pass filter and fade | Low-pass filter and fade | Volume fade |
| Voice-reactive focused window | Yes | — | — |
| Controls | Bar widget and system keys | System keys and settings file | System keys and settings file |

## Install on Omarchy

Use a current Omarchy release with the Quickshell plugin system, Hyprland, Python 3.9+, PipeWire, WirePlumber with smart filter support, PipeWire-Pulse, `pactl`, `pw-dump`, `pw-cli`, `setpriv` and `busctl`. Clipboard pairing uses `wl-copy` and `wl-paste` from a version of wl-clipboard supporting the `--sensitive` flag. For DNS-SD discovery on Linux, use Avahi with the avahi-daemon service, `avahi-browse` and `avahi-publish-service`. Without it, broadcast and manual addresses still work. The Python helper uses only the standard library. OpenWhispr is optional for volume sync. Its recording signal drives the dictation effects.

Review the repository before installing. Omarchy plugins run with your user's permissions.

```sh
omarchy plugin add https://github.com/Ilchikus/omarchy-onesound --enable
```

Click the OneSound speaker icon for controls, scroll to change volume, or right-click to mute. Enabled switches use the theme accent. Disabled switches have an outlined track with the knob at the opposite end.

While the popup is open, a small music meter shows recent PipeWire playback peaks scaled by the muffling gain. It illustrates the change in playback and does not measure loudness in decibels. The meter disconnects when the popup closes. The bar icon changes to a microphone for local dictation and a quiet speaker for remote muffling.

**Effects → Preview effects** briefly demonstrates your settings locally. Adjust the glow, microphone sensitivity, playback level, low-pass cutoff and fade independently. Lower cutoff values make playback sound more distant. The glow uses your active border color or a preset, and respects reduced motion.

Local dictation lights the focused window. Dictation on another computer only affects playback. OneSound watches OpenWhispr's recording state, so opening a microphone in an unrelated call does not trigger it. The preview uses a simulated voice level.

<details>
<summary>Optional · Hide the floating OpenWhispr recorder panel on Omarchy</summary>

If you prefer the glow alone, add this [window rule](https://wiki.hypr.land/configuring/core/rules/window-rules/) to your Omarchy Lua configuration in `~/.config/hypr/hyprland.lua` where the `o` helper is available. It sends the recorder panel to a special workspace. Restart OpenWhispr. Remove the line to undo the change.

```lua
o.window({ class = "^open-whispr$", title = "^Voice Recorder$" }, { workspace = "special silent" })
```

OneSound never edits Hyprland configuration.

</details>

## Pair computers

1. On one computer, open **Devices → Create group** and select **Copy group key**.
2. Transfer the key privately to another trusted computer. On Omarchy, copy the key and click **Devices → Join from clipboard**. For other systems, see below. Clear the key from clipboards and clipboard history after pairing.
3. Repeat with the same key on every computer. Each installation generates its own device ID. Copy only the key.
4. Select **Test connection**. The count shows other devices that replied. Move a volume slider once to set a common starting level.

**Sync volume and mute** and **Share dictation status** work independently, in both directions. Turn both off to pause networking. **Leave group** removes the local key. To revoke access for a lost device, create a fresh group on a trusted machine and rejoin the remaining devices.

If OneSound cannot remove the saved key, it stops syncing immediately and shows a warning. Fix the file permissions or free up disk space, then select **Devices → Retry leaving group** before restarting. Otherwise the saved key can reconnect you on the next launch.

The latest change wins separately for volume and mute. Machines announce their own latest changes periodically to recover from dropped packets. Pairing alone does not publish an untouched slider. Temporary dips stay local. Overlapping dictations keep playback lowered until the final recording ends. If a speaking device disconnects, its recording signal expires in about three seconds.

On Linux, changing the shared volume preserves the relative levels of the current output channels. A channel you silenced stays silent, even when you turn the master volume down to zero and back up during the same session.

Volume is a percentage of the default output, capped at 100% for sharing. Matching percentages can sound different on different speakers. A volume of zero and the mute switch are independent. Hardware with fixed output level or no mute control can only follow the controls it exposes.

## Other Linux desktops

Use the same Linux audio dependencies as above. The standalone helper needs no Omarchy, Hyprland or Quickshell. Log in to your normal graphical session and run the following commands as your user.

```sh
git clone https://github.com/Ilchikus/omarchy-onesound.git
cd omarchy-onesound
python3 -IB onesound.py --join
python3 -IB onesound.py --standalone
```

The join prompt hides the key. Run `--standalone` alone for local effects, or use `--create` instead of `--join` to start a new group. The generated key is in the private settings file. Stop the helper with Ctrl+C before using `--leave` or changing groups. To start on login, add the standalone command with the absolute script path to your desktop's startup applications. Run only one instance per user.

Linux settings live in `$XDG_CONFIG_HOME/onesound/settings.json` (normally `~/.config/onesound/settings.json`). Stop the helper or disable the plugin before editing the file. The UI supplies the common controls. For a custom glow color use `"color": "#67cdbf"`. For volume only set `"muffle": false`, `"glow": false` and `"syncTalk": false`. Protect the file like a password.

## Optional Mac companion

Requires macOS 14.2+ and the Xcode Command Line Tools (`xcode-select --install`). Run as the logged-in user on the Mac.

```sh
git clone https://github.com/Ilchikus/omarchy-onesound.git
cd omarchy-onesound
bash macos/install.sh
```

Paste the group key at the hidden prompt. The installer builds a native Swift app in `~/Applications/OneSound.app` and starts a per-user LaunchAgent at login. It signs the bundle locally by default. To use your own signing identity, set `ONESOUND_SIGN_IDENTITY` before installing. Allow **OneSound** under **System Settings → Privacy & Security → Local Network** when prompted. Check permission again after rebuilding, especially with a local ad hoc signature.

The companion reads Core Audio controls and OpenWhispr input activity. It briefly lowers the actual Mac slider, keeping the shared base level separate. A manual adjustment on the Mac overrides the temporary dip. A new level received from another device while ducked becomes the new restoration level.

If you switch outputs during dictation, OneSound restores the previous output and lowers the new one. After a crash or unplug, it restores a device only if its current slider still matches the level OneSound last applied. Older recovery files without that information are ignored.

Edit `~/.config/onesound/mac.env` for `SYNC_VOLUME`, `SYNC_TALK` and `DISCOVER` (1 or 0), `LEVEL` (percent retained, default 40, set 100 to skip local ducking), `FADE_MS` (0–1000), `PEERS` and `PORT`. Keep the existing ID. To rejoin another group, replace only the KEY value. Rerunning the installer preserves this file. Restart after edits while idle.

```sh
launchctl kickstart -k "gui/$(id -u)/io.github.ilchikus.onesound"
tail -n 10 ~/Library/Logs/OneSound.log
```

## Network and privacy

- The default is IPv4 UDP port 47812. Discovery sends a signed broadcast about every four seconds. It also advertises `_onesound._udp` via Bonjour on macOS and Avahi where available on Linux. Linux uses group-specific service names to send a direct hello even when a firewall blocks replies to broadcasts. A device appears only after an authenticated response. Peers learn reply addresses and exchange direct messages. Larger groups generate more traffic. All members need direct connectivity.
- When broadcast is unavailable, disable discovery and list the other reachable addresses on each member. For example, use `"discover": false, "peers": ["192.0.2.10", "192.0.2.11:47812"]` on Linux or `DISCOVER=0` and `PEERS=192.0.2.10,192.0.2.11:47812` on macOS. Substitute your own IPv4 addresses. Explicit addresses work across a private VPN. The broadcast destination always uses port 47812.
- Packets carry a random device ID, timestamps, discovery and test messages, and enabled control values. Dictation sends an on/off signal with a heartbeat. OneSound never sends voice audio, transcripts or window titles. DNS-SD may expose your system’s local hostname and address on the LAN. Switch off discovery and set manual peers to avoid service announcements and broadcasts. The group key authenticates packets with HMAC-SHA256. **Traffic is visible to network observers.** Use a trusted network. Anyone with the key can control the group.
- Allow incoming UDP 47812 only from trusted peers or your private subnet if needed. Avoid internet port forwarding. OneSound makes no firewall changes. Keep clocks synchronized, especially for the three-second recording timeout.

## Troubleshooting

- **No peers** — Check the key, independent device IDs, enabled switches, clock settings, firewall, wireless client isolation and Mac Local Network permission. On Omarchy with UFW, check that `systemctl is-active avahi-daemon` reports `active`. Otherwise try manual addresses, then test again. Offline devices leave the list after about 13 seconds.
- **No muffling** — Try the local preview. Check for `onesound_filter` in `pactl list short sinks`. Keep the physical speakers or headphones as the default output. A previous `ow_muffle` filter causes OneSound to skip its own filter. Disable an older sync service before pairing OneSound on the same machines.
- **No glow** — Check that OpenWhispr exposes its recording state over the session bus and uses a PipeWire capture stream. Only the Omarchy plugin draws the overlay. For active recording, `busctl --user call com.openwhispr.App /com/openwhispr/App com.openwhispr.App GetStatus` should report `recording`.
- **Offline helper** — Check that the Linux dependencies are installed and that another instance is not holding the settings lock. Disable and re-enable the plugin after correcting the problem.

## Remove

On Omarchy, leave the group first if you want to erase the local key. Then run the following commands.

```sh
omarchy plugin disable io.github.ilchikus.onesound
omarchy plugin remove io.github.ilchikus.onesound
```

On other Linux desktops stop the standalone process, remove any startup entry you added, and delete the clone. The Linux helper owns its filter and removes it on exit. Delete `~/.config/onesound/settings.json` if you no longer want the saved settings or key.

On macOS, stop the login agent before moving the app to the Trash.

```sh
launchctl bootout "gui/$(id -u)/io.github.ilchikus.onesound"
rm -f ~/Library/LaunchAgents/io.github.ilchikus.onesound.plist
mv ~/Applications/OneSound.app ~/.Trash/
```

Remove `~/.config/onesound/mac.env` to forget the Mac's key and settings. The log is at `~/Library/Logs/OneSound.log`.

## Development

```sh
python3 -B -m unittest discover -s tests -v
omarchy plugin validate .
```

To rebuild the animated preview on Omarchy, run `bash tools/render-preview.sh` with FFmpeg installed. It renders the plugin’s panel and window glow offscreen with simulated playback, speech and device data.

The tests use loopback sockets and simulated mixer events. They do not change desktop audio. On macOS, run the mixer tests and verify the app without installing or starting it.

```sh
work=$(mktemp -d)
swiftc -warnings-as-errors macos/Output.swift tests/macos/main.swift -o "$work/output-tests"
"$work/output-tests"
bash macos/install.sh --build-only "$work"
```

[MIT license](LICENSE) © 2026 Ilchikus
