{
  description = "contacts: a local vCard store (vdir) and a loopback-only Radicale CardDAV server in front of it, as a Home Manager module";

  inputs = {
    nixpkgs.url = "github:nixos/nixpkgs/nixpkgs-unstable";
    # Only for the module-eval check; consumers already carry home-manager and should `follows` it.
    home-manager = {
      url = "github:nix-community/home-manager";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs = { self, nixpkgs, home-manager }:
    let
      lib = nixpkgs.lib;
      systems = [ "aarch64-darwin" "x86_64-darwin" "x86_64-linux" "aarch64-linux" ];
      forAll = f: lib.genAttrs systems (system: f nixpkgs.legacyPackages.${system});
    in
    {
      homeManagerModules.default = import ./nix/module.nix;

      checks = forAll (pkgs: let
        hm = extra: (home-manager.lib.homeManagerConfiguration {
          inherit pkgs;
          modules = [ self.homeManagerModules.default { home = { username = "t"; homeDirectory = "/Users/t"; stateVersion = "24.11"; }; } extra ];
        }).config;
      in lib.optionalAttrs pkgs.stdenv.hostPlatform.isDarwin {
        # Under Home Manager: nothing by default; on, Radicale bound to loopback only, storing into the vdir, and the vdir created at activation.
        module-eval =
          let
            on = hm { programs.contacts = { enable = true; port = 5299; }; };
            off = hm { };
            args = on.launchd.agents.radicale.config.ProgramArguments;
            logged = (hm { programs.contacts = { enable = true; requestLog = true; requestLogMaxBytes = 4096; }; }).launchd.agents.radicale.config;
            loggedSh = builtins.elemAt logged.ProgramArguments 2;
          in
          assert !(off.launchd.agents ? radicale && off.launchd.agents.radicale.enable) && !(off.home.activation ? contactsVdir);
          assert on.launchd.agents.radicale.config.KeepAlive == true;
          assert lib.hasInfix "/Users/t/.local/share/contacts" on.home.activation.contactsVdir.data;
          # requestLog: Radicale's output goes through cap.awk into radicale.log (capped), and launchd's own file is elsewhere.
          assert builtins.head logged.ProgramArguments == "/bin/sh" && lib.hasInfix "cap.awk" loggedSh && lib.hasInfix "-v max=4096" loggedSh;
          assert lib.hasInfix "out=/Users/t/.local/state/radicale/radicale.log" loggedSh && logged.StandardErrorPath == "/Users/t/.local/state/radicale/launchd.log";
          assert on.launchd.agents.radicale.config.StandardErrorPath == "/Users/t/.local/state/radicale/radicale.log";
          # history adds the git init to the same activation entry, and only when on.
          assert !(lib.hasInfix " init -q" on.home.activation.contactsVdir.data);
          assert lib.hasInfix " init -q" (hm { programs.contacts = { enable = true; history = true; }; }).home.activation.contactsVdir.data;
          # vdir must be absolute: Radicale expands `~` and resolves relative paths itself, while the activation's quoted
          # `mkdir -p` does neither, so a `~` or relative vdir would split the store from the directory that gets created.
          assert lib.all (v: !(builtins.tryEval (hm { programs.contacts = { enable = true; vdir = v; }; }).programs.contacts.vdir).success) [ "~/Contacts" "Contacts" ];
          pkgs.runCommand "contacts-module-eval" { } ''
            grep -qx 'hosts = 127.0.0.1:5299' ${builtins.elemAt args 2}
            grep -qx 'filesystem_folder = /Users/t/.local/share/contacts' ${builtins.elemAt args 2}
            grep -qx 'type = none' ${builtins.elemAt args 2}
            grep -qx 'level = warning' ${builtins.elemAt args 2}
            # the radicale command inside the requestLog pipe carries a config at level info
            conf=$(printf '%s' ${lib.escapeShellArg loggedSh} | grep -o '/nix/store/[^ ]*-radicale.conf')
            grep -qx 'level = info' "$conf"
            [ "$(grep -c '^hosts = ' ${builtins.elemAt args 2})" = 1 ]
            if grep -q '0\.0\.0\.0\|::' ${builtins.elemAt args 2}; then echo "Radicale is not on loopback only" >&2; exit 1; fi
            touch $out
          '';
        # history: the module's own activation, config and Radicale (only the home folder is replaced) write, delete and bring back
        # a made-up card. Radicale only logs a hook that fails, so the check asks git, not Radicale, whether each change was kept.
        history-brings-back =
          let
            on = hm { programs.contacts = { enable = true; history = true; port = 5234; }; };
            args = on.launchd.agents.radicale.config.ProgramArguments;
          in
          pkgs.runCommand "contacts-history-brings-back" { nativeBuildInputs = [ pkgs.curl pkgs.git ]; } ''
            fail() { echo "history-brings-back: $1" >&2; exit 1; }
            export HOME=$PWD/home
            substitute ${pkgs.writeText "contacts-activation" on.home.activation.contactsVdir.data} activation --replace-fail /Users/t "$HOME"
            substitute ${builtins.elemAt args 2} conf --replace-fail /Users/t "$HOME"
            DRY_RUN_CMD= bash -eu activation
            vdir=$HOME/.local/share/contacts
            ${builtins.head args} --config conf & pid=$!
            # also when a step fails: a server left running would keep the build from ending
            trap 'kill $pid' EXIT
            for i in $(seq 1 50); do curl -sf -o /dev/null http://127.0.0.1:5234/.web/ && break; sleep 0.2; done

            book=http://127.0.0.1:5234/t/contacts
            card=collection-root/t/contacts/made-up.vcf
            dav() { curl -sS --fail --max-time 20 -u t:none "$@"; }
            dav -X MKCOL -H 'Content-Type: application/xml' --data '<mkcol xmlns="DAV:" xmlns:C="urn:ietf:params:xml:ns:carddav"><set><prop><resourcetype><collection/><C:addressbook/></resourcetype></prop></set></mkcol>' $book/
            printf 'BEGIN:VCARD\r\nVERSION:3.0\r\nUID:made-up\r\nFN:Made Up\r\nN:Up;Made;;;\r\nEMAIL:made.up@example.com\r\nEND:VCARD\r\n' > new.vcf
            dav -T new.vcf -H 'Content-Type: text/vcard' $book/made-up.vcf
            dav $book/made-up.vcf > before.vcf
            grep -q 'made.up@example.com' before.vcf || fail "the card was not stored"
            git -C "$vdir" cat-file -e "HEAD:$card" || fail "the card was written, but history does not have it"

            dav -o /dev/null -X DELETE $book/made-up.vcf
            [ ! -e "$vdir/$card" ] || fail "the card was not deleted"
            gone=$(git -C "$vdir" log -1 --diff-filter=D --format=%H -- "$card")
            [ -n "$gone" ] || fail "the card was deleted, but history does not say so"

            git -C "$vdir" show "$gone^:$card" > back.vcf
            dav -T back.vcf -H 'Content-Type: text/vcard' $book/made-up.vcf
            dav $book/made-up.vcf | diff before.vcf - || fail "the card that came back is not the card that was deleted"
            [ -z "$(git -C "$vdir" status --porcelain)" ] || fail "history does not have the card that came back"
            touch $out
          '';
      } // {
        # history: each commit names the user exactly as they signed in, here one with a space. The module's own activation, config
        # and Radicale, with only the home folder replaced; no launchd is needed, so this runs on Linux too.
        history-names-the-user =
          let
            on = hm { programs.contacts = { enable = true; history = true; port = 5235; }; };
            args = on.launchd.agents.radicale.config.ProgramArguments;
          in
          pkgs.runCommand "contacts-history-names-the-user" { nativeBuildInputs = [ pkgs.curl pkgs.git ]; } ''
            export HOME=$PWD/home
            substitute ${pkgs.writeText "contacts-activation" on.home.activation.contactsVdir.data} activation --replace-fail /Users/t "$HOME"
            substitute ${builtins.elemAt args 2} conf --replace-fail /Users/t "$HOME"
            DRY_RUN_CMD= bash -eu activation
            ${builtins.head args} --config conf & pid=$!
            trap 'kill $pid' EXIT
            for i in $(seq 1 50); do curl -sf -o /dev/null http://127.0.0.1:5235/.web/ && break; sleep 0.2; done

            curl -sS --fail --max-time 20 -u 'Made Up:none' -X MKCOL -H 'Content-Type: application/xml' --data '<mkcol xmlns="DAV:" xmlns:C="urn:ietf:params:xml:ns:carddav"><set><prop><resourcetype><collection/><C:addressbook/></resourcetype></prop></set></mkcol>' http://127.0.0.1:5235/Made%20Up/contacts/
            got=$(git -C "$HOME/.local/share/contacts" log -1 --format=%s)
            [ "$got" = "radicale: change by Made Up" ] || { echo "history-names-the-user: the last commit says: $got" >&2; exit 1; }
            touch $out
          '';
        # contacts-syncs names each request's device from a saved Radicale log and `tailscale status --json` (nix/request-log/test),
        # and cap.awk keeps a log under its cap, moving the full one to .1 and counting what is already on disk after a restart.
        request-log = pkgs.runCommand "contacts-request-log" { nativeBuildInputs = [ pkgs.jq pkgs.gawk pkgs.bash ]; } ''
          t=${./nix/request-log/test}
          RADICALE_LOG=$t/radicale.log CONTACTS_SYNCS_STATUS=$t/status.json bash ${./nix/request-log/contacts-syncs.sh} > got
          diff $t/expected.txt got
          [ "$(RADICALE_LOG=$t/radicale.log CONTACTS_SYNCS_STATUS=$t/status.json bash ${./nix/request-log/contacts-syncs.sh} 2 | wc -l)" = 2 ]
          # with no request in the log, or no log at all, it says so and ends well
          grep -v ' request for ' $t/radicale.log > quiet.log
          for l in quiet.log no-such.log; do
            echo "contacts-syncs on $l"
            RADICALE_LOG=$l CONTACTS_SYNCS_STATUS=$t/status.json bash ${./nix/request-log/contacts-syncs.sh} > got
            echo "No sync was seen" | diff - got
          done
          # tailscale gives no addresses: the request still prints, with its address as it is
          echo '{"Self":{"HostName":"made-up","TailscaleIPs":null}}' > no-addresses.json
          echo "[2026-01-02 03:04:05 +0000] [1/Thread-1] [INFO] GET request for '/made-up/' received from 127.0.0.1 (forwarded for '192.0.2.7') using 'made-up/1.0'" > one.log
          RADICALE_LOG=one.log CONTACTS_SYNCS_STATUS=no-addresses.json bash ${./nix/request-log/contacts-syncs.sh} > got
          echo "2026-01-02 03:04:05  192.0.2.7  GET  /made-up/  made-up/1.0" | diff - got
          for i in $(seq 1 10); do echo "line $i 0123456789"; done | LC_ALL=C awk -v out=log -v max=100 -f ${./nix/request-log/cap.awk}
          # one test per line: inside an `&&` chain only the last one can stop the build
          [ "$(tail -n 1 log.1)" = "line 6 0123456789" ]
          [ "$(wc -c < log)" = 73 ]
          [ "$(tail -n 1 log)" = "line 10 0123456789" ]
          # a restart counts the 73 bytes already in log: two more lines (38) cross 100 and rotate; counting from 0 would not
          printf 'line 11 0123456789\nline 12 0123456789\n' | LC_ALL=C awk -v out=log -v max=100 -f ${./nix/request-log/cap.awk}
          [ ! -e log ]
          [ "$(tail -n 1 log.1)" = "line 12 0123456789" ]
          touch $out
        '';
        # Radicale starts on the rendered config shape and answers on loopback (any system with radicale).
        radicale-serves = pkgs.runCommand "contacts-radicale-serves" { nativeBuildInputs = [ pkgs.radicale pkgs.curl ]; } ''
          mkdir -p vdir
          printf '[server]\nhosts = 127.0.0.1:5233\n[auth]\ntype = none\n[storage]\nfilesystem_folder = %s\n[logging]\nlevel = warning\n' "$PWD/vdir" > conf
          radicale --config conf & pid=$!
          for i in $(seq 1 50); do curl -sf -o /dev/null http://127.0.0.1:5233/.web/ && break; sleep 0.2; done
          curl -sf -o /dev/null http://127.0.0.1:5233/.web/
          kill $pid
          touch $out
        '';
      });
    };
}
