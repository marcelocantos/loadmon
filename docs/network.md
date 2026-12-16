# The home network

## What Orbi reports

The reader targets the Orbi SOAP 3.x family with login method 2.0.
The reference is [pyNetgear's router](https://github.com/matmaul/pynetgear/blob/main/pynetgear/router.py)
and its [service definitions](https://github.com/matmaul/pynetgear/blob/main/pynetgear/const.py).
The exact fields returned by a particular firmware need a signed-in check.
The reader makes only the first two calls in this table, via HTTPS on
port 443 at /soap/server_sa/. It never starts a configuration session.

| Service and method | Sign-in | Result |
| --- | --- | --- |
| DeviceConfig:1 SOAPLogin | Starts one | Username and Password in the encrypted SOAP body. Success must include Set-Cookie. The SOAP SessionID is a client identifier. The cookie authenticates subsequent requests, stays in memory and is renewed on expiry. |
| DeviceInfo:1 GetAttachDevice2 | Required | NewAttachDevice contains a Device element per attached client. |
| DeviceInfo:1 GetAttachDevice | Required | Legacy count and @-separated rows with index, IPv4, name, MAC and sometimes connection type, rate, signal and access. Less information for a mesh. |
| DeviceInfo:1 GetAllSatellites | Required | CurrentSatellites describes mesh nodes, not individual clients. |

Name is the router's label, MAC the observed interface address, IP the
current lease. ConnectionType may include a Wi-Fi band or say wired.
SSID identifies a network, ConnAPMAC the attachment point. Linkspeed
is a negotiated rate, not traffic. SignalStrength is a router reading,
with no portable unit assumed. AllowOrBlock describes access policy.
DeviceType is a classification code and DeviceModel an optional model.
These calls give neither per-device byte totals nor a trustworthy
physical identifier or join time. "Since" starts at the first consecutive
sample. History starts when Loadmon begins collecting.

## Setup and recovery

On the trusted home network, pipe one UTF-8 password to the installed,
signed `~/.local/bin/loadmon-api router login`. The command refuses
arguments, terminal input and regular files. It uses the current private
IPv4 gateway. The first successful login pins the leaf certificate and
gateway together with the password in a local Keychain item. That first
connection trusts the network. Later connections require the same pin.
There is no trust change outside this client. A changed certificate stops
collection. Verify a replacement independently before deliberately removing
the old Loadmon router item in Keychain Access and enrolling again.

The daemon checks for a local generation marker once a minute. A fresh
installation without that marker never queries Keychain. The command writes
only a random identifier to the marker. If the password changes, pipe the
replacement to the same command. A refused sign-in suspends further login
attempts until setup succeeds again. Development daemons never poll.

## Reading the list

GET /v1/network/devices returns the last successful sample (Unix seconds),
devices and attachment points. A problem means the sample is historical.
An address with a non-null since was present at that sample. Observation
history begins here, without importing old app entries. The baseline is
unmarked. New devices are marked for their first day. The list separates
the last seven days from older devices.

An address identifies one interface even if the name changes. Local
unicast addresses can rotate. Combine them only when the same distinctive
name is the only name recorded for each, known models and device types
agree, and no two appeared in the same sample. Location, band and IP can
change. One contradiction breaks the inference for the whole name. A
generic name or weaker match stays separate for review. Two indistinguishable
phones with the same distinctive name that are never seen together can
still look like one. The router cannot prove otherwise.

Open a row to name a device or Orbi unit, join devices or separate an
address. Explicit groups, separations and names take priority and live
in network-choices.json. Only the local app edits this file. The daemon
owns network-history.json, storing presence intervals, moves and the
latest reading per address. Both files live in the Loadmon data directory.
Neither the API nor corrections write to the router.
