# Antigravity through Codex Proxy

Launch Antigravity from the **Codex Proxy** menu or **bin/launch-antigravity-proxied.sh**. Opening the original Antigravity icon does not inherit this process-scoped setup.

The launcher opens the installed app through macOS Launch Services. This lets macOS attribute file access to Antigravity, including requests from its child processes. After upgrading, quit Antigravity normally and relaunch it from the menu when your work is saved.

## Routing

- Chromium/Electron browser traffic uses the configured upstream proxy directly with **--proxy-server**.
- The **language_server** process handles OAuth token exchange. It and other background clients inherit **HTTP_PROXY**/**HTTPS_PROXY** pointing at the existing Codex Proxy relay. On a paired client with full TLS passthrough and a matching loopback link port, background clients also use the configured upstream directly. Node clients get **NODE_USE_ENV_PROXY=1**.
- Antigravity 2.40.0 merges an interactive login shell's environment into **language_server**. The launcher exports **CODEX_PROXY_APP_BUILD** with Antigravity's bundle version. If your shell sets terminal proxy defaults, put those exports inside `if [[ -z "${CODEX_PROXY_APP_BUILD:-}" ]]; then … fi` to preserve the managed environment.
- **NODE_EXTRA_CA_CERTS**, **SSL_CERT_FILE**, and **CODEX_CA_CERTIFICATE** use the existing Codex Proxy effective trust bundle. **NO_PROXY** is limited to loopback addresses.
- The launcher clears unrelated global proxy variables, checks the required listeners, and refuses to launch if Antigravity is already running. It does not modify the original app bundle, macOS system proxy, system trust store, or install a new daemon.

## Launch and status

Use the launch button next to Antigravity in the menu, or run the following command.

    /bin/zsh "$HOME/Library/Application Support/Codex Proxy/bin/launch-antigravity-proxied.sh"

Check prerequisites and app state:

    /bin/zsh "$HOME/Library/Application Support/Codex Proxy/bin/launch-antigravity-proxied.sh" --status

Quit Antigravity completely before relaunching. Do not use the original Dock/Finder icon for proxied sessions. Launcher logs are stored at **~/Library/Application Support/Codex Proxy/antigravity-launcher.log**.

Launch and `--status` check the Chromium proxy argument and the relay environment of both the main process and its **language_server** child. If only the child fails, check the proxy exports in your login shell. After an in-app update, quit the automatically reopened app and launch it from the **Codex Proxy** menu.

For sign-in failures, inspect the latest `[auth-login]` entries in **~/Library/Logs/Antigravity/language_server.log**. A TLS handshake timeout during token exchange indicates a transport failure. HTTP 403 with `access_denied` and `Account Restricted` indicates a refusal by Google. Check [Google Account service restrictions](https://myaccount.google.com/restrictions) for the account used to sign in. Keep full OAuth URLs private.

## Build and update

The native menu runs its bundled launcher. Use the project build and upgrade instructions in the README to update the app and runtime together. The standalone shortcut from `scripts/build-antigravity-app.sh` is optional for older installations.

## Verification

Check the foreground and background entries in the menu. A previously running session can still use the relay after a client profile is installed. Both paths can reach the same upstream. The next managed launch applies the new profile. Keep the current session open while it is processing an active task.

## Acceptance boundary

The browser opened for Google sign-in uses its own network settings. Launcher checks cover the local listeners and process configuration. To verify an actual request, observe the app's sockets during sign-in or an Agent request. An idle socket snapshot cannot establish the route of an earlier request.
