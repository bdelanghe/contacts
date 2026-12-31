{ config, lib, pkgs, ... }:

# Contacts as a local vCard store, and a CardDAV server in front of it.
#
# An ingester (e.g. a knowledge-graph importer) reads a VDIR — a directory of `.vcf` files, RFC 6350. That
# is the whole requirement for ingestion: no server, no API, no credential.
# This creates the directory, so an ingester has something to read the moment
# a card lands there.
#
# THE SERVER IS FOR THE HUMAN, NOT FOR FACTO. Radicale is here because a
# directory nothing writes to stays empty, and the realistic writers are
# Contacts.app and a phone — both of which speak CardDAV and neither of which
# will drop files into a folder. Ingesters read the vdir underneath either way,
# so if Radicale is ever removed the ingester keeps working.
#
# ── Why a local server rather than Google Contacts ──
#
# Google is the obvious alternative. The reasons against it: an ingester that
# reads something on disk needs no OAuth dependency, and contacts would be the
# only source whose data leaves and returns.
# It would also put contacts — the most identifying corpus in the graph after
# login IPs — behind a token that expires, in a service whose export is a
# one-shot link. A vdir is a directory you can `rm`.
#
# ── What this does NOT do ──
#
# It does not seed the vdir. Contacts.app is TCC-protected, and exporting from
# Google needs a consent only the user can give. Bootstrapping
# is one export away and is deliberately left as a human act — the same line
# drawn at every OAuth flow in this tree.

let
  cfg = config.programs.contacts;
  # The vdir ingesters read (default ~/.local/share/contacts). Not under
  # xdg.stateHome: state is what a program regenerates, and an address book is
  # the opposite — it is the only copy, and it belongs where a human expects to
  # find and back up data.
  vdir = cfg.vdir;

  stateDir = "${config.xdg.stateHome}/radicale";

  # LOOPBACK ONLY, and unauthenticated because of it. Radicale's own auth is
  # a htpasswd file, which on a single-user machine is a password protecting
  # data from the person who already owns the filesystem. Binding to 127.0.0.1
  # is the real control: nothing off this machine can reach it, and adding a
  # password would suggest a boundary that the bind already enforces better.
  #
  # If this ever binds anything but loopback, it needs auth before it does.
  port = cfg.port;

  # history = true: the vdir is a git repository, so a deleted or overwritten card can be read back from any earlier change.
  # Radicale formats the hook with %, so the command must not contain a bare %. It quotes the user itself, so %(user)s stands outside quotes.
  git = "${pkgs.git}/bin/git";
  gitAs = "${git} -c user.name=Radicale -c user.email=radicale@localhost -c commit.gpgsign=false -c core.hooksPath=/dev/null";
  hook = ''${git} add -A && (${git} diff --cached --quiet || ${gitAs} commit -q -m "radicale: change by "%(user)s)'';
  gitignore = pkgs.writeText "contacts-vdir.gitignore" ''
    .Radicale.cache
    .Radicale.lock
    .Radicale.tmp-*
  '';

  config' = pkgs.writeText "radicale.conf" ''
    [server]
    hosts = 127.0.0.1:${toString port}

    [auth]
    # remoteUser: the user is the X-Remote-User header the reverse proxy in front sets from the tailnet identity (bdelanghe/darwin
    # proxy.nix maps Tailscale-User-Login to it), so the web page signs in by itself. Still loopback only: a process on this Mac can
    # send the header, which is no more than `none` already allows it.
    type = ${if cfg.remoteUser then "http_x_remote_user" else "none"}

    [storage]
    # PLAIN FILES, not a database. This is the whole point: the storage layer
    # IS the vdir that contacts-facto reads, so there is no export step and no
    # second copy to drift. Radicale writes `.vcf` here and facto reads the
    # same bytes.
    filesystem_folder = ${vdir}
    ${lib.optionalString cfg.history ''
    # history: every change Radicale writes becomes one git commit in the vdir (Radicale runs the hook there, after each write).
    # No user.name/email or signing from the user's global config: a server commit is not a person's signature.
    hook = ${hook}
    ''}
    [logging]
    # requestLog: info adds one line per request with the address the proxy forwarded for and the User-Agent (no headers, no
    # bodies; those are debug only), which contacts-syncs turns into device names.
    level = ${if cfg.requestLog then "info" else "warning"}
  '';

  logFile = "${stateDir}/radicale.log";
  radicaleCmd = [ "${pkgs.radicale}/bin/radicale" "--config" "${config'}" ];
  # requestLog: launchd's StandardErrorPath only grows, and at info Radicale writes a line for every sync poll of every device.
  # So Radicale's output runs through cap.awk, which keeps radicale.log under requestLogMaxBytes and the one before it as .1.
  cappedCmd = [ "/bin/sh" "-c" ''${lib.escapeShellArgs radicaleCmd} 2>&1 | LC_ALL=C ${pkgs.gawk}/bin/awk -v out=${lib.escapeShellArg logFile} -v max=${toString cfg.requestLogMaxBytes} -f ${./request-log/cap.awk}'' ];

  contactsSyncs = pkgs.writeShellApplication {
    name = "contacts-syncs";
    runtimeInputs = [ pkgs.jq pkgs.gawk pkgs.gnugrep pkgs.coreutils ];
    text = ''
      : "''${RADICALE_LOG:=${logFile}}"
      : "''${TAILSCALE:=${cfg.tailscale}}"
      export RADICALE_LOG TAILSCALE
    '' + builtins.readFile ./request-log/contacts-syncs.sh;
  };
in
{
  options.programs.contacts = {
    enable = lib.mkEnableOption "a local vCard store (vdir) and a loopback-only Radicale CardDAV server in front of it";
    vdir = lib.mkOption {
      # Absolute only: Radicale expands `~` and resolves a relative path against its own cwd, but the activation's
      # quoted `mkdir -p` does neither, so anything else stores cards somewhere other than the directory created.
      type = lib.types.strMatching "/.*";
      default = "${config.home.homeDirectory}/.local/share/contacts";
      defaultText = lib.literalExpression ''"''${config.home.homeDirectory}/.local/share/contacts"'';
      description = "The directory of .vcf files (RFC 6350 vdir) Radicale stores into and ingesters read. An absolute path (no `~`).";
    };
    remoteUser = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Take the user from the X-Remote-User header a reverse proxy sets (Radicale's http_x_remote_user), so the web page signs in without a form. Only behind a proxy that sets or strips that header on every request.";
    };
    requestLog = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Log every request at info: the address the proxy forwarded for and the User-Agent. `contacts-syncs` then names the device each request came from (its tailnet name). The log is capped at requestLogMaxBytes, plus the one before it.";
    };
    requestLogMaxBytes = lib.mkOption { type = lib.types.ints.positive; default = 10 * 1024 * 1024; description = "With requestLog: radicale.log is moved to radicale.log.1 once it passes this many bytes."; };
    tailscale = lib.mkOption { type = lib.types.str; default = "tailscale"; description = "The tailscale CLI contacts-syncs runs for `tailscale status --json`."; };
    port = lib.mkOption { type = lib.types.port; default = 5232; description = "Loopback port Radicale listens on (127.0.0.1 only; no auth, see the module header)."; };
    history = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Keep the vdir as a git repository: Radicale's storage hook commits every change, and activation creates the repository (and a first commit of what is already there) if it is missing. The history stays local; back up the vdir, .git included, to keep it off the machine.";
    };
  };

  config = lib.mkIf cfg.enable {
    # The vdir exists whether or not Radicale ever runs. An ingester
    # depends on the DIRECTORY, not the server, and creating it here is what
    # turns its skip from "no vdir" into "no .vcf files" — a different and more
    # honest report of the same emptiness.
    home.activation.contactsVdir =
      lib.hm.dag.entryAfter [ "writeBoundary" ] (''
        $DRY_RUN_CMD mkdir -p ${lib.escapeShellArg vdir}
        $DRY_RUN_CMD mkdir -p ${lib.escapeShellArg stateDir}
      '' + lib.optionalString cfg.history ''
        $DRY_RUN_CMD ${pkgs.coreutils}/bin/install -m 644 ${gitignore} ${lib.escapeShellArg "${vdir}/.gitignore"}
        if [ ! -d ${lib.escapeShellArg "${vdir}/.git"} ]; then
          $DRY_RUN_CMD ${git} -C ${lib.escapeShellArg vdir} init -q
          $DRY_RUN_CMD ${git} -C ${lib.escapeShellArg vdir} add -A
          $DRY_RUN_CMD ${gitAs} -C ${lib.escapeShellArg vdir} commit -q --allow-empty -m "contacts: history starts here"
        fi
      '');

    launchd.agents.radicale = {
      enable = true;
      # Safe: KeepAlive brings it back if a boot race loses the first start, so
      # the wait4path guard buys nothing and costs a Login Items row reading `sh`.
      waitForNixStore = false;
      config = {
        ProgramArguments = if cfg.requestLog then cappedCmd else radicaleCmd;
        # Resident: a CardDAV server that is not listening is not a server.
        RunAtLoad = true;
        KeepAlive = true;
        # Bounds a crash loop — a bad config would otherwise respawn as fast as
        # launchd can fork.
        ThrottleInterval = 30;
        # With requestLog, cap.awk owns radicale.log; launchd's file then only catches what the pipe itself prints.
        StandardOutPath = if cfg.requestLog then "${stateDir}/launchd.log" else logFile;
        StandardErrorPath = if cfg.requestLog then "${stateDir}/launchd.log" else logFile;
      };
    };

    # `vdirsyncer` is NOT wired to anything, and is here as the tool for the one
    # job this module deliberately leaves undone: pulling an existing address
    # book in. Declaring a sync target would mean choosing a remote and storing
    # its credential, which is the decision this module exists to avoid making
    # on the user's behalf.
    home.packages = [ pkgs.vdirsyncer ] ++ lib.optional cfg.requestLog contactsSyncs;
  };
}
