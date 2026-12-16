# The home network

## What Orbi reports

The reader targets the Orbi SOAP 3.x family with login method 2.0.
The reference is [pyNetgear's router](https://github.com/matmaul/pynetgear/blob/main/pynetgear/router.py)
and its [service definitions](https://github.com/matmaul/pynetgear/blob/main/pynetgear/const.py).
The reader makes the following calls via HTTPS on port 443 at
/soap/server_sa/. It never starts a configuration session.

| Service and method | Sign-in | Result |
| --- | --- | --- |
| DeviceConfig:1 SOAPLogin | Starts one | Username and Password in the encrypted SOAP body. Success must include Set-Cookie. The SOAP SessionID is a client identifier. The cookie authenticates subsequent requests, stays in memory and is renewed on expiry. |
| DeviceInfo:1 GetAttachDevice2 | Required | NewAttachDevice contains a Device element per attached client. |
| DeviceInfo:1 GetAllSatellites | Required | CurrentSatellites gives satellite names, addresses and parents. |
| DeviceInfo:1 GetInfo | Same session | DeviceName or model identifies the base. |
| LANConfigSecurity:1 GetInfo | Same session | NewLANMACAddress identifies the base on the LAN. |

Name is the router's label, MAC the observed interface address, IP the
current lease. ConnectionType may include a Wi-Fi band or say wired.
SSID identifies a network, ConnAPMAC the attachment point. Linkspeed
is a negotiated rate, not traffic. SignalStrength is a router reading,
with no portable unit assumed. AllowOrBlock describes access policy.
DeviceType is a classification code and DeviceModel an optional model.
These calls give neither per-device byte totals nor a trustworthy
physical identifier or join time. "Since" starts at the first consecutive
sample. History starts when Loadmon begins collecting.

### Nodes, flavours and corrections

The attachment address (ConnAPMAC) is independent of the list of client
addresses. Loadmon matches it to the satellite directory and the base
LAN address. The reader also accepts the single upstream parent outside
the satellite set when no LAN address is available. It never assumes
that every unknown address is the base. The directory refreshes every
five minutes in the existing session. An unavailable directory leaves
the inventory readable, with previous names or address endings and a
warning. Open a device to see the last four connections. A change of
node starts a new visit.

Use **Group by** to choose Mesh node, Flavour or None. This preference
stays in the app on this Mac. Expand a row and use **Name unit** to
override a router label for every device on that node. Clear the field
and save to restore the router label. The base retains its role marker.

**Save details** stores the selected flavour, manufacturer, model and
notes against the observed addresses of the device. Automatic restores
flavour inference. Empty manufacturer and model fields restore automatic
values. The original reported model remains visible. The first sighting
and the connection are observations. Edits never change the router.

Flavour rules use model, descriptive type and whole words from the
device name, including words separated by case changes or digits. Brother's
default BRW and BRN names require exactly twelve hexadecimal digits after
the prefix. Numeric icon IDs vary by firmware and are ignored. For
globally assigned addresses, a bundled subset of the
[IEEE MA-L registry](https://standards-oui.ieee.org/oui/oui.csv) supplies
interface manufacturers. Private addresses never get a prefix lookup.
Product names can still suggest a maker. Only specialised manufacturers
suggest a flavour on their own. Solar, energy and smart-home equipment
belong to IoT. Unrecognised devices stay in Other. The icon beside a name
shows the flavour in every grouping. A subdued icon indicates an automatic
classification. A checkmark indicates a flavour you chose, including Other.
Hover over the icon or expand the row to read the flavour and its source.

To replace a symbol, expand a device and drop a PNG, JPEG or HEIC file
on the icon row, or copy the file in Finder and click **Paste**. Choose
**Save details**. **Use flavour icon** followed by **Save details** restores
the symbol. The image follows the same address group as the other edits.
The flavour still determines the group and the accessible label.

The app accepts a local image up to 16 MiB and stores an owner-only PNG
up to 512 pixels on its longest side in Loadmon’s data folder. The original
can move or be deleted. Only an opaque identifier travels with the device
metadata. Peer views and unavailable images fall back to the flavour symbol.
No address, name or lookup leaves the Mac.

To regenerate the compiled prefix table from the public registry, run

```sh
uv run --no-project scripts/generate-network-vendors.py < oui.csv > Sources/LoadmonKit/NetworkVendors.swift
```

## Setup and recovery

Only the user LaunchAgent collects. The installed daemon and the login
command are the same standalone Developer ID executable. No provisioning
profile is needed. Development daemons never connect to the router or
open the keychain.

### What protects the password

Loadmon stores the password in the user's local, file-based login keychain
with synchronisation disabled. The item's access list grants prompt-free
access only to its creator. The Developer ID team and executable identifier
give that creator a stable signing identity across rebuilds. Loadmon checks
its signature and hardened runtime before opening the login keychain.
It disables keychain prompts and fails if the login keychain is locked.
See [Apple TN3137](https://developer.apple.com/documentation/technotes/tn3137-on-mac-keychains).

The login keychain can stay unlocked when the screen locks. The item has
no device-only restriction on backup or migration. Another program running
as you could read it if the keychain is unlocked and you approve its access
prompt. The hardened runtime helps keep other code out of Loadmon, but the
item's access list cannot require that runtime. This leaves a risk from
any past or future build with the same signing identity and no hardened runtime.
Earlier releases of loadmon-api are such builds. Someone already running
code as you could bring an old copy back. Keeping the signing identity
avoids prompting again for the Mac permissions Loadmon already has.

The installer, release packager and gate reject a missing runtime flag.
The installer also discards unhardened backups. The gate signs a copy
of the built daemon ad hoc and verifies its signature and runtime flag.
It does not exercise the production signing identity or the keychain.

### Establishing trust

From startup the daemon observes the current private IPv4 gateway's
leaf certificate once a minute, cancelling the TLS challenge without
sending HTTP data. Before sign-in it needs the same address and SHA-256
digest for at least ten minutes, at least six readings, no gaps over
two minutes and a reading within two minutes. A different observation
starts the period over. **A different device answering continuously
since installation could still be trusted.** Consistency alone cannot
establish physical ownership. Enrol only on the trusted home network.

Pipe one UTF-8 password (at most 1,024 bytes including any final newline)
to the installed `~/.local/bin/loadmon-api router login`. The command
refuses arguments, terminals and regular files. It checks the current
gateway and a fresh credential-free handshake, prints the address and
fingerprint locally, then requires that exact certificate on the login
connection. Subsequent requests check the gateway and pin again.
No system trust setting changes. The enrollment file contains a generation
identifier, address and digest. Only Keychain holds the password.
Verify any replacement independently before removing the old Loadmon
router item in Keychain Access and enrolling again. If the gateway address
also changed, move router-generation out of the Loadmon data directory
under Library/Application Support after verification. This returns the
daemon to signed-out observation for the new gateway.

The daemon reads the password only for a login. Success leaves a cookie
in memory. The command and daemon share a rolling three-attempt hourly
limit across restarts, including successful logins. Failures delay another
attempt for 5, 15, 30 and then 60 minutes. A refusal stops automatic attempts
for that enrollment in the current daemon. Supply the corrected password
through the same pipe. Router-specific lockout policies and attempts by
other clients remain outside Loadmon's control.

After enrollment, a different gateway pauses collection and shows
“Not on the home network”. Loadmon checks again every minute and resumes
automatically. A different certificate at the enrolled gateway stops
authenticated requests until the pinned certificate returns or you
verify and enroll a replacement. Loadmon never accepts a new pin by itself.

### Rolling back the first deployment

The first install discards the old, unhardened executable. To roll back
this change from the clean landing checkout, rebuild the previous commit's
sources with the current hardened installer and signing scripts. The
subshell restores the checkout on exit. Use the same login account.

```sh
(
  set -eu
  cd ~/work/github.com/marcelocantos/loadmon
  test -z "$(git status --porcelain -- Sources Tests)"
  trap 'git restore --source=HEAD --worktree -- Sources Tests' EXIT
  git restore --source=d4ecb4b --worktree -- Sources Tests
  timeout 120 make supervise
  timeout 120 make run
)
```

Check `svc status loadmon` and `curl -fsS http://127.0.0.1:18746/health`.
The running binaries stay on the previous sources until the next install.

## Reading the list

GET /v1/network/devices returns a summary per device. Add ?detail= with
the row id to expand that device's addresses and recent sightings. Times
are Unix seconds. A problem means the sample is historical. During startup
an enrolled monitor shows “Connecting to the router…” with its saved
reading until the first poll finishes. A non-null
since means present at the last good sample. “Since” marks the first poll
after an observed absence within two polling intervals. “Online by” means
the start is unknown, including for older checkpoints. Presence survives
restarts until a poll sees the address absent. Loadmon cannot detect a
disconnect and reconnect between polls or while stopped. The baseline is unmarked.
Later arrivals and newly inferred addresses are marked for 24 hours.

The reader accepts at most 512 devices and 4 MiB per response. It limits
names to 128 Unicode scalars and other fields to 64, removes control and
format characters, collapses whitespace and validates addresses. An
invalid inventory leaves the previous successful reading in place.

A stable address survives renaming. Local unicast addresses can rotate.
Matching current names with a distinctive word, compatible known models
and types, and no concurrent sightings can form one inferred row. The
detail explains that rule. Generic names and weaker matches stay separate.
Two indistinguishable phones that never appear together can still look
like one. Use Separate to correct the inference. An owner-made group
never grows automatically. Join, separation and naming decisions are
independent local facts in network-choices.json.

The history retains first and last sighting, four recent visits per
address, and a 64-bit window of changes. A concurrent same-name sighting
also stays recorded beyond the window while the name remains unchanged.
Offline addresses without names, joins or owner metadata expire after 30 days. The inventory
holds at most 2,048 addresses, evicting the oldest unprotected offline
entries first. If only protected or active entries remain, storage fails
visibly. Signal, rate, ordering and elapsed time alone do not cause a
history rewrite. Those live updates are in memory until a material change,
so the first reading after restart can initially show an older checkpoint.
Certificate observations and the sign-in budget are separate small files.
All network state files are created owner-only. The API is read-only and
corrections never change router settings.
