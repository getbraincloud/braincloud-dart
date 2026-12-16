
# brainCloud Dart Client Library

Thanks for checking out [brainCloud](https://getbraincloud.com/)! This repository contains the client library for brainCloud projects that make use of the Flutter framework.

Here are a few handy links to get you started:

- You can learn all about brainCloud and find a few tutorials here:
    - https://docs.braincloudservers.com/learn/introduction/
- The brainCloud API Reference can be found here:
    - https://docs.braincloudservers.com/api/introduction
## Installation

Install the plugin by adding it to your project's pubspec.yaml, under the dependencies section.

```bash
dependencies:
  braincloud: ^6.1.1
  braincloud_data_persistence: ^6.1.0
```

NOTE: The package `braincloud_data_persistence` provides persistence support for the brainCloud Dart SDK by integrating platform preferences using SharedPreferencesAsync. 
It is optional and you can create your own if you desire.

## App Setup

There are two ways to give the client your app's credentials. The setup tool is recommended; manual init still works if you'd rather manage the values yourself.

### Option 1: Setup tool (recommended)

Requires Dart 3.10+ (Flutter 3.38+). From your project root, run:

```bash
dart run braincloud:setup
```

This opens the brainCloud setup page in your browser. Log in, pick (or create) your app, and it writes `bc_config.json` and `lib/braincloud_tuning.dart` to your project (both are added to `.gitignore`).

Build or run with the config:

```bash
flutter run --dart-define-from-file=bc_config.json
flutter build <platform> --dart-define-from-file=bc_config.json
```

Call `braincloudBootstrap()` from the generated file once at the start of `main()`, then initialize with no parameters:

```dart
import 'braincloud_tuning.dart';

void main() {
  braincloudBootstrap();
  runApp(const MyApp());
}

// later
await _bcWrapper.init();
```

Child apps picked in the setup page are registered automatically (same as `initWithApps`). `init()` takes an optional `updateTick` (default 50ms), or a `config:` you loaded yourself instead of reading the dart-defines.

Setup options:

| Option | Description |
|---|---|
| `--out <path>` | Where to write the config (default `bc_config.json`) |
| `--server <url>` | Use a private brainCloud server |
| `--no-browser` | Print the setup URL instead of opening a browser |
| `--timeout <minutes>` | How long to wait for the browser flow (default 30) |
| `--refresh` | Rewrite the config without the browser. For CI, set `BRAINCLOUD_APP_ID`, `BRAINCLOUD_BUILDER_EMAIL`, `BRAINCLOUD_BUILDER_API_KEY` and `BRAINCLOUD_TEAM_ID` |

### Option 2: Manual init

Pass your app id, secret and version directly. You can find them in the brainCloud portal under **Design > Core App Info > Application IDs**.

```dart
await _bcWrapper.init(
    secretKey: "<Your_App_Secret>",
    appId: "<Your_App_Id>",
    version: "1.0.0",
    url: "https://api.braincloudservers.com/dispatcherv2", // optional, defaults to the public server
    updateTick: 50); // ms; 0 = call _bcWrapper.update() yourself
```

For an app with child apps, use `initWithApps` and pass every app's secret:

```dart
await _bcWrapper.initWithApps(
    url: "https://api.braincloudservers.com/dispatcherv2",
    defaultAppId: "<Your_App_Id>",
    appIdSecretMap: {
      "<Your_App_Id>": "<Your_App_Secret>",
      "<Child_App_Id>": "<Child_App_Secret>",
    },
    version: "1.0.0",
    updateTick: 50);
```

No `--dart-define-from-file` flag is needed with manual init. Keep secrets out of source control.

`init` and `initWithApps` also take an `AppProfile` (`appProfile:` / `appProfiles:`) in place of the secret, e.g. `AppProfile.fromValue(secret)`, or `AppProfile((payload) => ...)` for your own signer.

## Usage/Examples

Here's an example on how to initiate the client wrapper and start an update timer. The example also shows how to restore session and update the route accordingly. 

```dart
import 'dart:async';

import 'package:braincloud_data_persistence/braincloud_data_persistence.dart';
import 'package:braincloud/braincloud.dart';
import 'package:flutter/material.dart';

final _bcWrapper =
    BrainCloudWrapper(wrapperName: "<Your_Project_Wrapper_Name>",persistence: DataPersistence());

const routeHome = '/home';
const routeSignIn = '/signIn';

void main() => runApp(const MyApp());

///Main App
class MyApp extends StatelessWidget {
  const MyApp({super.key});

  

  /// Future to init the BrainCloud Client
  Future<String> _initAndUpdateRoute() async {
    // Reads bc_config.json (App Setup, Option 1). For manual init, see Option 2.
    await _bcWrapper.init();

    /// Check if there was a session
    bool hasSession = false;
    if (_bcWrapper.canReconnect()) {
      ServerResponse response = await _bcWrapper.reconnect();
      hasSession = (response.statusCode == 200);
    }

    ///return the route name base on existing session
    return Future<String>.delayed(
        Duration.zero, () => hasSession ? routeHome : routeSignIn);
  }

  @override
  Widget build(BuildContext context) {
    return FutureBuilder(
        future: _initAndUpdateRoute(),
        builder: (BuildContext context, AsyncSnapshot<String> snapshot) {
          Widget page = Container();
          if (snapshot.hasData) {
            page = MaterialApp(

                /// build your app here
                );
          } else if (snapshot.connectionState == ConnectionState.done &&
              snapshot.hasError) {
            /// Display error
            page = Text(snapshot.error.toString());
          }

          return page;
        });
  }
}

```

## Direct Connect

With lobby **direct connect**, the players in a small lobby connect to each other peer to peer instead of through a relay server. Game code doesn't change: `send`, `sendToPlayers` and `sendToAll`, reliable and ordered sends, channels 0–3, and the `CONNECT`, `DISCONNECT`, `MIGRATE_OWNER` and `END_MATCH` system messages all work as they do through a relay.

Direct connect works on Android, iOS, macOS, Windows and Linux. It is never used on the web, which has no UDP: a web player always uses the relay.

```dart
// Once, after init. Off by default; lasts through RTT reconnects and logins.
_bcWrapper.relayService.enableDirectConnect(true);

// When the lobby callback receives ROOM_READY, connect from it. A direct lobby connects
// peer to peer; any other connects to its relay server with the type you prefer.
_bcWrapper.relayService.connectFromRoomReady(
    preferredType: RelayConnectionType.udp,
    useSsl: false,
    roomReady: roomReadyEvent,
    onSuccess: (response) {},
    onFailure: (status, reasonCode, error) {});
```

- While direct connect is on, each RTT connection tests the player's network and reports the result (never an address) to brainCloud. A lobby tries direct connect only when every member can; if any attempt fails, the lobby falls back to its relay server on its own. Direct connect shares IP addresses within the lobby, so you may want to tie it to a player setting.
- `relayService.isDirect()` and `relayService.connectionType` tell you which transport a match is using.
- `relayService.resumeDirect()` retries peers lost to silence, for example behind a **Reconnect** button. A player who left a direct match can connect to the same lobby again within 60 seconds, unless the match has ended.
- `relayService.enableDirectStatus(true)` sends `DIRECT_STATUS` system messages with the connection's progress and each peer's state, round trip and silence, for a loading screen or HUD.
- `relayService.setDirectConnectLocalAddresses(bool)` controls whether players behind the same router can connect over their local network. It is on by default except on iOS, where it can trigger the local network permission prompt: turn it on there only if your app declares `NSLocalNetworkUsageDescription`.

## Direct Connect: Encryption and Export Compliance

Direct connect traffic is always protected, in one of two ways:

| Mode | What it protects against | Included in the library |
| --- | --- | --- |
| **Authenticated** (`hmac-sha256`) | No one can forge, change or replay a player's packets, but anyone on the network path can read them, as they can with relay traffic sent over plain UDP | Always |
| **Encrypted** (`chacha20-poly1305`) | The same, and the packets cannot be read | Only if you turn it on (below) |

brainCloud uses encryption when every member of the lobby can, and authentication otherwise. A lobby type can require encryption: under **Design > Multiplayer > Lobbies**, open the lobby type, go to its **Direct Connect** tab and tick **Require encryption**. A lobby of that type whose members cannot all encrypt then uses its relay server instead of connecting directly.

### Turning encryption on

Encryption is compiled into your app only when you build with the define `BRAINCLOUD_DIRECT_CONNECT_ENCRYPTION`:

```bash
flutter build <platform> --dart-define=BRAINCLOUD_DIRECT_CONNECT_ENCRYPTION=true
dart compile exe --define=BRAINCLOUD_DIRECT_CONNECT_ENCRYPTION=true bin/main.dart
```

Pass it to every build, alongside `--dart-define-from-file=bc_config.json` if you use the setup tool. Without it, release builds contain no encryption code: the compiler removes the cipher, leaving only authentication. Debug builds run from source, so the code is present there but unused.

Dart has no built-in ChaCha20-Poly1305, so with the define the library uses its own implementation (RFC 8439) on every platform. If you build some platforms with the define and some without, a lobby that mixes their players uses authentication only, unless its lobby type requires encryption.

### App store export compliance

App stores ask whether your app uses encryption. Apple, for example, asks whether your app implements standard encryption algorithms "instead of, or in addition to" the operating system's own, and uses the answer to decide what export compliance documentation you must provide. Your answer depends on what your app includes, and whether the define above is set is part of that:

- **Without `BRAINCLOUD_DIRECT_CONNECT_ENCRYPTION`**, direct connect uses cryptography only to authenticate packets and to derive the keys for that (HMAC-SHA256 and HKDF-SHA256). Under US and EU export rules, cryptography limited to authentication and data integrity is generally not treated as encryption, and Apple's questionnaire lists encryption "limited to authentication" among its exemptions.
- **With `BRAINCLOUD_DIRECT_CONNECT_ENCRYPTION`**, your app contains a standard encryption algorithm (ChaCha20-Poly1305) implemented in the library rather than taken from the operating system. Check what the stores you publish in ask about that.

The rest of your app matters too: other features, plugins and packages can each change the answer.

**This is not legal advice.** You are responsible for your app's export compliance answers. Check Apple's [Complying with Encryption Export Regulations](https://developer.apple.com/documentation/security/complying-with-encryption-export-regulations) and [Overview of export compliance](https://developer.apple.com/help/app-store-connect/manage-app-information/overview-of-export-compliance), and other stores' requirements for the stores you publish in, and ask your own advisers if you are unsure.

## Custom Data Persistence

 Here's an example of a simple data persistacen implementation that just saves to memory.

 ```dart
 import 'package:braincloud/data_persistence.dart';

class DataPersistence implements DataPersistenceBase {

  Map<String, String> playerPrefs = {};

  /// Set a String value
  Future setString(String key, String value) async {
    playerPrefs[key] = value;
  }

  /// Get a String value
  Future<String?> getString(String key) {
    return Future.value(playerPrefs[key]);
  }
}
```