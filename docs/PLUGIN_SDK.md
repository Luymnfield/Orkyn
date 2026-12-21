# Orkyn Plugin SDK 1

## Theme packs

Open **Bots → Plugin marketplace → Import theme** and choose [harbor.json](../Examples/Plugins/harbor.json). Review both previews, then choose **Install**. Apply the light, dark and terminal palettes separately. Disabled packs keep their settings. To update a pack, import a new file with the same ID and select **Update**. The app keeps the previous installation until the replacement passes validation.

Each pack is one UTF-8 JSON file up to 64 KiB. Set `format` to 1. Use a lowercase `publisher.name` identifier with up to 41 ASCII letters, digits or hyphens on each side. Each part starts with a letter. The app reserves `orkyn.*` for built-in designs. Supply a display name, version and license. Each of the two modes uses four opaque #RRGGBB colors. Choose readable foreground and accent colors against both background and surface.

The app derives UI and terminal colors from these fields and discards unknown fields. The displayed digest identifies the normalized data for updates. It does not certify the publisher. There is no network fetch or code execution for market themes.

## Trusted local workers

The [hello worker](../Examples/Plugins/hello) demonstrates a settings default, persistent storage, and a request handler. A worker runs with the local user's permissions. Only install code you have reviewed. The market never runs workers.

Use a Node.js release with `registerHooks` and `stripTypeScriptTypes`. Run these commands from the repository root with a debug build.

```sh
export TOOLULA_TEST_HOME="$(mktemp -d)"
.build/debug/toolula plugin install "$PWD/Examples/Plugins/hello"
.build/debug/toolula plugin call studio.hello hello --input '{"name":"Pilot"}'
.build/debug/toolula plugin call studio.hello hello
.build/debug/toolula plugin disable studio.hello
.build/debug/toolula plugin rm studio.hello
```

Name your manifest `orkyn-plugin.json`. Set `execution` to `trusted-worker` and `main` to your entry point. Export an activation function that calls `host.panels.handle(method, fn)`. Handlers receive JSON input and an object containing a cancellation signal. Return a JSON object or array. Each call starts a separate Node process. Use `host.storage.get/set/delete` for persistent JSON values, `host.settings.get/getAll` to read configuration and `host.log` for diagnostics. Settings change notifications and panel push events are not implemented. Disable prevents new calls. Removal preserves private plugin data.

Upgrading from 1.5 keeps installed palettes and registry records. Legacy workers can be removed but cannot be installed or invoked. To migrate a worker, review its code, port its imports to the Orkyn SDK and reinstall it with an orkyn-plugin.json manifest. The same check applies to manual and background calls. Built-in scanning works without Node.
