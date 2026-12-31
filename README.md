# BetterVitals

A native macOS monitor for Wi-Fi, GlobalProtect, network interfaces, CPU, memory and disk, with system information, health checks, a shared event timeline and built-in troubleshooting tools. Requires macOS 15 or later.

## Install

1. Download `BetterVitals-1.2.dmg` from the [latest release](https://github.com/andymerritt07/BetterVitals/releases/latest).
2. Open it and drag BetterVitals to Applications.
3. Open BetterVitals. The app is not notarized by Apple, so macOS blocks it the first time. Go to System Settings > Privacy & Security, scroll down, and click **Open Anyway**.

The Wi-Fi screen asks for Location access the first time you open it. Allow it to see network names. macOS asks again after each update, because the app is not signed with a developer certificate.

It runs on Apple silicon and Intel Macs. Managed Macs may not allow step 3.

## Build from source

```bash
scripts/build-app.sh
```

This writes `build/BetterVitals.app`. The build is signed ad hoc, so macOS may ask for permissions again after a rebuild. Set `SIGN_ID` to a signing identity to avoid that.

`scripts/package.sh` builds the disk image for a release.

Run the tests with `swift test`. Several of them use the live network and take about 40 seconds.

## Permissions

| Permission | Needed for | Without it |
| --- | --- | --- |
| Location | SSID and BSSID, including nearby networks and roam addresses | Those fields read "Restricted"; everything else works |
| Notifications | Alerts, which are off by default | Events are still recorded |
| `access_bpf` group (set up by Wireshark) | Packet capture | The capture tool reports the error |

BetterVitals never asks for an administrator password and never changes VPN or network settings.

## What macOS does not expose

- **Wi-Fi receive rate, spatial streams, guard interval:** need root, so shown as "Not exposed". The MCS index comes from System Information and takes about 15 seconds to appear.
- **Channel use:** macOS does not measure it. BetterVitals shows what access points publish about themselves, and non-Wi-Fi interference is not visible.
- **Other users' processes:** disk I/O is "Restricted", and memory is resident size, shown in grey.
- **Temperatures:** there is no public API, so only the thermal state is shown.
- **GlobalProtect:** state comes from the system's network configuration and the client's readable logs. Tested with client 6.2.8.

## Data

Everything stays in `~/Library/Application Support/BetterVitals/`. By default it keeps full-resolution samples for 3 days, and one-minute averages and events for 90. That comes to an estimated 240 MB when full. Retention, intervals and probe targets are in Settings.

Outbound traffic is limited to the probe targets (your gateway, 1.1.1.1 and the first VPN resolver by default), DNS probes for apple.com, and tests and tools you run.

Exported reports can be redacted. Serial numbers, hardware IDs and the computer name are never exported. Redaction also leaves out attached and nearby devices, and masks addresses, MACs, network names, VPN hosts and domains, and your user name. Check a report before sharing it.

## Layout

- `Sources/VitalsCore`: collectors, storage, detection and correlation
- `Sources/BetterVitals`: the app
- `Tests`: parser, detection, storage, live, tool, report and lifecycle tests
