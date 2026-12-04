# Garnet Steam

Steamworks platform services provider implementing `Garnet::Services::Backend` via dynamic loading of Steamworks' stable flat C ABI (`libsteam_api.dylib` / `libsteam_api.so` / `steam_api64.dll`).

## Features

- **Zero proprietary SDK files in repo**: loads `steam_api` dynamically at runtime (via `GARNET_STEAMWORKS_LIB` or standard library search paths) using the cross-compiler flat C ABI (`steam_api_flat.h`).
- **Unified `Garnet::Services::Backend` (`provider_name == "steam"`)**:
  - Achievements & progress (`ISteamUserStats`), integer stats, and `StoreStats` flush.
  - Steam Cloud (`ISteamRemoteStorage` write/read/delete/list).
  - Rich Presence (`ISteamFriends::SetRichPresence` / `ClearRichPresence`).
  - DLC Entitlements (`ISteamApps::BIsDlcInstalled`).
  - Virtual keyboard & profanity filter (`ISteamUtils::ShowGamepadTextInput` / `FilterText`).
- **Steam-specific APIs**: `steam_id`, `app_id`, `steam_deck?`, `dlc_installed?(app_id)`, `restart_app_if_necessary?`.

## Usage

```crystal
require "garnet-steam"

backend = Garnet::Steam::Backend.connect(app_id: 480_u32)
client = Garnet::Services::Client.new(backend, manifest)
client.unlock_achievement("first_win")
```
