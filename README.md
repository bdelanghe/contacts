# contacts

A local vCard store and a CardDAV server in front of it, as a Home Manager module (launchd, macOS).

- **The vdir** (`programs.contacts.vdir`, default `~/.local/share/contacts`): a directory of `.vcf` files (RFC 6350).
  Anything that ingests contacts reads it directly, subfolders included: no server, API or credential.
- **Radicale** on `127.0.0.1:<port>` (default 5232), storing into that same directory (its cards are under
  `collection-root/`), so Contacts.app or a phone can write cards over CardDAV. Loopback only, so no auth; if it ever binds anything else it needs auth first.
- `vdirsyncer` is installed, not wired: pulling an existing address book in is left to you.
- **Which device synced** (`programs.contacts.requestLog`, default off): Radicale logs each request with the address the proxy
  forwarded for and the User-Agent, capped at `requestLogMaxBytes` (10 MiB) plus one older file. `contacts-syncs [N]` prints the
  last N requests with each address turned into its tailnet device name (`tailscale status --json`).

```nix
inputs.contacts = { url = "github:bdelanghe/contacts"; inputs.nixpkgs.follows = "nixpkgs"; inputs.home-manager.follows = "home-manager"; };
# modules = [ contacts.homeManagerModules.default ];
programs.contacts.enable = true;
```

## Checks

`nix flake check`: Radicale serves on loopback with the module's config shape; with `history` each change names the user
who made it; on macOS the module under Home Manager, and with `history` a made-up card written, deleted and brought back from git;
`contacts-syncs` and the log cap on saved fixtures (`nix/request-log/test`).
