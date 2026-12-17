# Voetencomputer

[![CI](https://github.com/Sam-Apostel/voetencomputer/actions/workflows/ci.yml/badge.svg)](https://github.com/Sam-Apostel/voetencomputer/actions/workflows/ci.yml)

> *"voetencomputer"* — what my nephew called the scale at his grandparents' house. A computer you operate with your feet. He was right.

A minimal iOS app that syncs your **Medisana BS 650 connect** scale straight to **Apple Health** — no VitaDock, no Medisana account, no cloud.

**How it works:** the app talks to the scale directly over Bluetooth using the reverse-engineered Medisana/Transtek protocol ([openScale wiki](https://github.com/oliexdev/openScale/wiki/Medisana-BS444)). The scale stores every measurement internally and transmits *all* stored readings on each connection, so nothing is lost if your phone wasn't nearby when you weighed in. After the first pairing, iOS wakes the app in the background whenever the scale powers up — step on, done.

**Synced to Apple Health:** weight, body fat %, lean body mass, BMI (once you enter your height).
**Tracked and graphed in-app** (no HealthKit types exist for these): body water %, muscle %, bone mass, calorie requirement.

**Also speaks the open standard:** a DIY ESP32 scale on the Bluetooth Weight Scale Service (0x181D) pairs the same way. Build spec: [docs/esp32-scale-spec.md](docs/esp32-scale-spec.md).

---

## Requirements

- **Xcode 26** or newer
- An iPhone on **iOS 26.5** or newer
- An Apple ID. A free one works, but the app then has to be reinstalled from Xcode every 7 days; a paid Apple Developer account removes that limit.

## Building

1. Open `ScaleSync.xcodeproj`.
2. Target → *Signing & Capabilities*: choose your own **Team** and change the **Bundle Identifier** to one under your own name — the committed one belongs to the maintainer's developer account.
3. Select your iPhone as the run destination and press ⌘R. The first time, trust your developer certificate on the phone: Settings → General → VPN & Device Management.

Every push and pull request is built by [CI](.github/workflows/ci.yml).

## First sync

1. Open the app and tap **Allow** next to Apple Health (on the first screen, or later in **Household**), then allow all categories.
2. Put the scale into **Bluetooth mode** if it's currently wifi-only (see the BS 650 manual — connection mode is chosen during scale setup). Wifi uploads go only to Medisana's cloud; the app needs the Bluetooth side.
3. With the app open, **step on the scale**. The feet press in and the number settles. Every measurement stored on the scale comes over, and new ones land in Apple Health automatically; with the phone in a pocket, a quiet notification is the receipt. The app only mentions Apple Health when a reading *didn't* get there.
4. In **Household**, open the person with the profile number the scale assigned you (P1–P8) and tap **Make it mine**, so housemates' readings stay out of your screen and Apple Health. Give everyone a name, and enter your **height** to get BMI. With your **sex** as well (taken from Apple Health when it's set there), Body splits BMI into a fat mass index and a fat-free mass index, and shows the healthy band for the first. A weigh-in nobody matches can be kept as a **guest**; guests never go to Apple Health.
5. Optional: export your history from VitaDock (app → profile → export, or [VitaDock Online](https://cloud.vitadock.com) → Export data) and use **Household → shake the phone → Import VitaDock CSV export** to backfill.

6. A reading on the wrong person (the cat stepped on and the scale put it on your profile)? Tap the number on **Now**, or open the person in **Household** and tap the reading: move it to someone else or a guest, or delete it. The decision is remembered, so the scale's next re-send and the other linked phones follow it, and it comes out of Apple Health. A weigh-in that's far from a profile's usual weight is no longer put on that profile in the first place; the app asks who it was.

7. Two phones on one scale? The scale talks to whichever phone answers first, so a weigh-in sometimes lands on the wrong one. In **Household → Other phones**, start a household on one phone and type its code on the other. From then on the phones pass each other's readings on over Bluetooth whenever they're near each other (see [Two phones, one scale](#two-phones-one-scale)).

After the first pairing you shouldn't need to open the app at all: iOS relaunches it in the background when the scale wakes up. (iOS can be lazy about this right after a reboot — opening the app once re-arms it.)

## Troubleshooting

| Symptom | Fix |
|---|---|
| Scale never discovered | Scale is in wifi-only mode → switch it to Bluetooth mode. Also make sure the VitaDock+ app is fully closed (it may grab the connection first) — best to uninstall it once Voetencomputer works. |
| Readings have wrong dates (~40 years off) | Household → shake the phone → pick the other scale clock, then weigh again. |
| Connected but "service 0x78B2 not found" in the debug log | Your BS 650 firmware may deviate from the BS4xx family protocol. Open **Household → shake the phone → Bluetooth log**, tap share, and attach the log to an issue — the frames in it are enough to adapt the parser. |
| Duplicate-looking entries in Health | They're replaced, not duplicated — the app uses HealthKit sync identifiers. Delete old manual/VitaDock-written samples in the Health app if any linger. |
| Heart rate missing | The BS 650's pulse reading isn't part of the reverse-engineered protocol yet. A debug log from a weigh-in attached to an issue would help — it's likely in one of the unknown frame bytes. |

## Two phones, one scale

There is no server. Linked phones talk to each other directly over Bluetooth LE ([PeerSync.swift](ScaleSync/BLE/PeerSync.swift)):

- The 12-character household code is the only secret. Both phones derive a private Bluetooth service from it (so they only ever find each other) and an encryption key (ChaCha20-Poly1305) that seals everything they exchange.
- Every linked phone advertises that service, also from the background, and looks for it when it has something new: after a weigh-in, and when the app is opened. An exchange takes a second or two and carries the readings of the scale's profiles (P1–P8) both ways; guests stay on the phone that added them.
- Each phone still writes only its own person to Apple Health. Whether you *see* the others' numbers stays the **Show everyone's numbers** switch.
- It works with both apps in the background, but iOS decides how eagerly. If a reading hasn't come over, open the app on both phones near each other and tap **Household → Other phones → Exchange now**. That row says when the phones last exchanged and how many readings came over, or why the last attempt didn't finish.
- Moving or deleting a reading travels too, so a correction on one phone is a correction on all of them.

## Privacy

Everything stays on your iPhone: measurements are stored in a local database and written to Apple Health. The app makes no network requests at all. If you link phones, readings also travel, encrypted, straight to the phones that have your household code, and nowhere else.
