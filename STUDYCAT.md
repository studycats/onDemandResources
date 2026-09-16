# Studycat fork — `plugin.onDemandResources`

Local Solar2D plugin for funbox (`plugins/plugin-onDemandResources`).

## One plugin identity

| Item | Value |
|------|--------|
| Lua module | `plugin.onDemandResources` |
| publisherId | `com.studycat.onDemandResources` |
| Install path | `~/Solar2DPlugins/com.studycat.onDemandResources/plugin.onDemandResources/` |
| fun build | `./fun plugins build onDemandResources ios` |

App `build.settings`:

```lua
["plugin.onDemandResources"] = {
    publisherId = "com.studycat.onDemandResources"
}
```

iOS only. Android DAB uses `plugin.playAssetDelivery`, not this plugin.

## Layout (vs official Corona)

| Studycat (this repo) | Official coronalabs |
|----------------------|---------------------|
| `ios/`, `shared/` | `src/ios/`, `src/shared/` |
| `plugin/com.studycat.onDemandResources/plugin.onDemandResources/` | `plugins/2016.2841/` prebuilt only |
| `plugin/plugin_onDemandResources.lua` | marketplace sim stubs |

Removed from this fork (do not restore): official `plugins/2016.2841/` binaries, Android PAD prototype, tvOS target.

## Native behaviour (Studycat)

- `odr.request(tag, true)` always calls `beginAccessingResources`.
- `odr.request(tag, false)` skips Apple if this wrapper already has `requestSucceeded` (calling `conditionallyBeginAccessingResources` on an in-access request often never completes). Otherwise it asks Apple.
- `odr.release()` calls `endAccessingResources`, clears `requestSucceeded`, and drops the cached `NSBundleResourceRequest` so the next request creates a new one.

## Prefetch / install tags

The plugin does **not** read `type` from `build.settings`. Apple Initial Install / Prefetch categories are packaging (`iPhonePackageApp.lua` pack `Priority` only). See [do#14678](https://github.com/studycats/do/issues/14678) and [do#14690](https://github.com/studycats/do/issues/14690) (Background Assets research).

## Upstream (policy C)

`upstream` → [coronalabs/com.coronalabs-plugin.onDemandResources](https://github.com/coronalabs/com.coronalabs-plugin.onDemandResources). No routine merges; port fixes manually from `upstream/master`.

## Build

Xcode uses `ios/CoronaNative.xcconfig` (`CORONA_ROOT=$HOME/Library/Application Support/Corona/Native`). `IPHONEOS_DEPLOYMENT_TARGET` is 12.0.

```bash
./fun plugins build onDemandResources ios
./fun plugins install
```

Manual iOS: `ios/build.sh` (target `plugin_onDemandResources`).
