## 6.2.0

* Added lobby **Direct Connect**: players in a small lobby connect peer to peer instead of through a relay server, with the same relay API (see the README's Direct Connect sections)
  * Added `enableDirectConnect`, `isDirectConnectEnabled`, `setDirectConnectLocalAddresses`, `getDirectConnectLocalAddresses`, `resumeDirect`, `enableDirectStatus` and `isDirectStatusEnabled` to the Relay service
  * Added `connectFromRoomReady` and `tryGetConnectOptionsFromRoomReady`, which connect from a lobby's `ROOM_READY` to whichever server it launched, or peer to peer
  * Added `RelayConnectionType.direct`, `isDirect()` and `connectionType`, and the `DIRECT_STATUS` system message
  * Encryption (chacha20-poly1305) is compiled in only with `--dart-define=BRAINCLOUD_DIRECT_CONNECT_ENCRYPTION=true`; otherwise traffic is authenticated (hmac-sha256)
* Fixed the RTT connection id being replaced by another player's `cxId` from RTT messages other than `CONNECT`

## 6.1.1

* `dart run braincloud:setup` also writes `lib/braincloud_tuning.dart`. Call `braincloudBootstrap()` from it once in `main()` before `init()`

## 6.1.0

* **Breaking:** Minimum Dart SDK raised from 3.5 to 3.10 (Flutter 3.38), required by the build hooks that bundle the native config decoder. Upgrade Flutter before updating to this version.
* Added `dart run braincloud:setup`: log in to brainCloud in the browser, pick or create an app, and write an encoded `bc_config.json` to your project
* `BrainCloudWrapper.init()` with no parameters now initializes from `bc_config.json` (via `--dart-define-from-file`), including child apps; `init(config:)` takes a `BrainCloudAppConfig` you loaded yourself
* Added `AppProfile` and `init(appProfile:)` / `initWithApps(appProfiles:)` to initialize with a request signer instead of a secret; `AppProfile.fromValue(secretKey)` wraps a secret
* `reauthenticate()` now keeps child apps registered with `initWithApps`
* Updated client config optimizations
* New EpicGames APIs:
  * Added `authenticateEpicGames` to the Authentication service
  * Added `attachEpicGamesIdentity`, `mergeEpicGamesIdentity`, and `detachEpicGamesIdentity` to Identity service
  * Added `authenticateEpicGames` and `smartSwitchAuthenticateEpicGames` to the brainCloud Wrapper
* `epicGames` and `xsolla` are now accepted as a `storeId` in various AppStore service operations

## 6.0.0

* Added Campaign service with `getMyCampaigns`
* Added `createLobbyWithConfig` and `createLobbyWithConfigAndPingData` to BrainCloudLobby
* Updated `authenticateGameCenter` to support modern Game Center identity verification signature (timestamp, publicKeyUrl, signature, salt, teamPlayerId)
* Updated `attachGameCenterIdentity` and `mergeGameCenterIdentity` to support Game Center identity verification signature
* brainCloud updates & release notes - [updates.braincloudservers.com](https://updates.braincloudservers.com/)

## 5.9.0

* brainCloud updates & release notes - [updates.braincloudservers.com](https://updates.braincloudservers.com/)
