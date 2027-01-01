# NixOS module: rp-bot instances as hardened systemd services.
#
# Multiple bots share one machine: each `services.rp-bots.instances.<name>`
# becomes its own `rp-bot-<name>` unit with its own rp.toml, credentials and
# state directories. The toml is rendered from module options — it holds no
# secrets and lands in the world-readable store. Secrets are passed as systemd
# credentials (`instances.<name>.credentials`, feed it
# `config.age.secrets.*.path`, `config.sops.secrets.*.path` or plain files);
# the unit mounts them via LoadCredential and the bot reads them from
# $CREDENTIALS_DIRECTORY (names: `telegram_bot_token`, `zai_api_key`,
# optionally `gocryptfs_passphrase`).
{ config, lib, pkgs, ... }:
let
  cfg = config.services.rp-bots;
  tomlFormat = pkgs.formats.toml { };

  dropNull = lib.filterAttrs (_: v: v != null);

  # Parent directory of the workspace as a systemd StateDirectory value:
  # systemd creates/chowns /var/lib/<this> before the unit starts. null when
  # the workspace lives outside /var/lib — then no StateDirectory is set and
  # the directories must be provisioned some other way.
  stateDirectoryOf = workspaceDir:
    let parent = dirOf workspaceDir; in
    if lib.hasPrefix "/var/lib/" parent
    then lib.removePrefix "/var/lib/" parent
    else null;

  # Runtime paths for encrypted instances deliberately carry no bot name:
  # the mountpoint is a random subdirectory of an opaque per-instance dir.
  opaqueRuntime = name: "/run/.${builtins.substring 0 20 (builtins.hashString "sha256" "rp-bot:${name}")}";

  instanceOptions = { name, config, ... }: {
    options = {
      configFile = lib.mkOption {
        type = lib.types.path;
        readOnly = true;
        description = "The rp.toml generated from this instance's options (secret-free). With encryptedStorage it is a template containing @RP_DATA_ROOT@, rendered into the runtime directory at startup.";
      };

      credentials = lib.mkOption {
        type = lib.types.attrsOf lib.types.path;
        default = { };
        example = {
          telegram_bot_token = "/run/secrets/telegram_bot_token";
          zai_api_key = "/run/secrets/zai_api_key";
        };
        description = ''
          Credential files exposed to this instance's service via
          LoadCredential. Expected attribute names: `telegram_bot_token`,
          `zai_api_key`, and `gocryptfs_passphrase` when encryptedStorage is
          enabled. Use `systemd-creds encrypt` / agenix / sops outputs here.
          Distinct bots need distinct token files.
        '';
      };

      telegram = {
        apiUrl = lib.mkOption {
          type = lib.types.str;
          default = "https://api.telegram.org";
          description = "Bot API base URL (override for a local Bot API server).";
        };
        botUsername = lib.mkOption {
          type = lib.types.nullOr lib.types.str;
          default = null;
          description = "Bot username for @mention wake-ups; auto-detected from getMe when null.";
        };
        allowedUsers = lib.mkOption {
          type = lib.types.listOf (lib.types.submodule {
            options = {
              id = lib.mkOption { type = lib.types.int; description = "Telegram user id."; };
              name = lib.mkOption {
                type = lib.types.nullOr lib.types.str;
                default = null;
                description = "Display name, used in logs only.";
              };
            };
          });
          default = [ ];
          description = "Strict ingress allowlist: messages from anyone else are dropped unseen.";
        };
        subscribedTopics = lib.mkOption {
          type = lib.types.listOf (lib.types.submodule {
            options = {
              chatId = lib.mkOption { type = lib.types.int; description = "Supergroup id."; };
              threadId = lib.mkOption { type = lib.types.int; description = "Forum topic (message_thread_id)."; };
            };
          });
          default = [ ];
          description = "Topics the bot listens to and wakes on.";
        };
        subscribedGroups = lib.mkOption {
          type = lib.types.listOf lib.types.int;
          default = [ ];
          example = [ (-1001234567890) ];
          description = "Whole groups (chat ids) the bot listens to and wakes on — every topic of each group, including newly created ones.";
        };
      };

      llm = {
        baseUrl = lib.mkOption {
          type = lib.types.str;
          default = "https://api.z.ai/api/paas/v4";
        };
        model = lib.mkOption {
          type = lib.types.str;
          default = "glm-5.3-flash";
          description = "Initial model; switchable at runtime via /model.";
        };
        maxOutputTokens = lib.mkOption {
          type = lib.types.int;
          default = 8192;
        };
        temperature = lib.mkOption {
          type = lib.types.nullOr lib.types.float;
          default = null;
        };
        reasoningEffort = lib.mkOption {
          type = lib.types.nullOr (lib.types.enum [
            "max"
            "xhigh"
            "high"
            "medium"
            "low"
            "minimal"
            "none"
          ]);
          default = null;
          description = "Z.ai reasoning effort; null keeps the provider default.";
        };
        preserveThinking = lib.mkOption {
          type = lib.types.bool;
          default = true;
        };
        compactionThresholdTokens = lib.mkOption {
          type = lib.types.int;
          default = 48000;
        };
        compactionRetainTokens = lib.mkOption {
          type = lib.types.int;
          default = 8000;
        };
      };

      agent = {
        systemPrompt = lib.mkOption {
          type = lib.types.nullOr lib.types.str;
          default = null;
          description = "Roleplay system prompt (inline). Required unless promptFile is set.";
        };
        promptFile = lib.mkOption {
          type = lib.types.nullOr lib.types.path;
          default = null;
          description = "File with the system prompt, read by the bot at startup.";
        };
        workspaceDir = lib.mkOption {
          type = lib.types.str;
          default = "/var/lib/rp-bot/${name}/workspace";
          description = "Agent workspace directory (notes, chat logs, downloads).";
        };
        stateDir = lib.mkOption {
          type = lib.types.str;
          default = "/var/lib/rp-bot/${name}/state";
          description = "Agent state directory (sessions, channels.json, tg_offset).";
        };
        idleWakeSecs = lib.mkOption {
          type = lib.types.int;
          default = 600;
        };
        heartbeat = lib.mkOption {
          type = lib.types.bool;
          default = true;
        };
        notifyOnRestart = lib.mkOption {
          type = lib.types.bool;
          default = true;
          description = "On service start, send the model the timers session-start notification and run a turn. Set false on machines that restart often; overdue timers still fire normally.";
        };
        obfuscateSessions = lib.mkOption {
          type = lib.types.bool;
          default = false;
          description = "Deprecated no-op: new session records are always plain JSONL inside the (optionally) encrypted data root. Old `rps1:` records are still read.";
        };
        encryptedStorage = {
          enable = lib.mkOption {
            type = lib.types.bool;
            default = false;
            description = "Encrypt the whole bot data root with gocryptfs. Requires the passphrase credential.";
          };
          cipherDir = lib.mkOption {
            type = lib.types.nullOr lib.types.str;
            default = null;
            description = "Persistent ciphertext directory. Defaults to the parent of workspaceDir/stateDir.";
          };
          backupDir = lib.mkOption {
            type = lib.types.str;
            default = "/var/lib/rp-bot-backup";
            description = "Root-only directory for one-time plaintext backups made during first-start migration.";
          };
          passphraseCredential = lib.mkOption {
            type = lib.types.str;
            default = "gocryptfs_passphrase";
            description = "Credential name holding the gocryptfs passphrase.";
          };
          owner = lib.mkOption {
            type = lib.types.nullOr lib.types.str;
            default = null;
            example = "988:988";
            description = "uid:gid the encrypted mount is presented as (gocryptfs -force_owner). Must match the service user; required because the storage helper runs as root.";
          };
        };
      };

      transcribe = {
        url = lib.mkOption {
          type = lib.types.nullOr lib.types.str;
          default = null;
          example = "http://10.200.0.1:8129";
          description = "Base URL of the rp-asr HTTP transcription service. When set, voice/audio attachments are transcribed automatically (the audio file is still saved) and a transcribe tool is exposed. Null disables transcription.";
        };
      };
    };

    config =
      let
        enc = config.agent.encryptedStorage;
        workspaceName = baseNameOf config.agent.workspaceDir;
        stateName = baseNameOf config.agent.stateDir;
      in
      {
        configFile = tomlFormat.generate "rp-bot-${name}.toml" {
          telegram = dropNull {
            api_url = config.telegram.apiUrl;
            bot_username = config.telegram.botUsername;
            allowed_users = map (u: dropNull { id = u.id; name = u.name; }) config.telegram.allowedUsers;
            subscribed_topics = map (t: {
              chat_id = t.chatId;
              thread_id = t.threadId;
            }) config.telegram.subscribedTopics;
            subscribed_groups = config.telegram.subscribedGroups;
          };
          llm = dropNull {
            base_url = config.llm.baseUrl;
            model = config.llm.model;
            max_output_tokens = config.llm.maxOutputTokens;
            temperature = config.llm.temperature;
            reasoning_effort = config.llm.reasoningEffort;
            preserve_thinking = config.llm.preserveThinking;
            compaction_threshold_tokens = config.llm.compactionThresholdTokens;
            compaction_retain_tokens = config.llm.compactionRetainTokens;
          };
          agent = dropNull {
            system_prompt = config.agent.systemPrompt;
            system_prompt_file = if config.agent.promptFile == null then null else toString config.agent.promptFile;
            workspace_dir =
              if enc.enable then "@RP_DATA_ROOT@/${workspaceName}" else config.agent.workspaceDir;
            state_dir =
              if enc.enable then "@RP_DATA_ROOT@/${stateName}" else config.agent.stateDir;
            idle_wake_secs = config.agent.idleWakeSecs;
            heartbeat = config.agent.heartbeat;
            notify_on_restart = config.agent.notifyOnRestart;
          };
          transcribe = dropNull {
            url = config.transcribe.url;
          };
        };
      };
  };
in
{
  options.services.rp-bots = {
    package = lib.mkOption {
      type = lib.types.package;
      example = lib.literalExpression "rp-bot.packages.\${pkgs.system}.default";
      description = "The rp-bot package shared by all instances (built by the same flake via crane).";
    };

    instances = lib.mkOption {
      type = lib.types.attrsOf (lib.types.submodule instanceOptions);
      default = { };
      description = "rp-bot instances: each attribute spawns a `rp-bot-<name>` systemd service with its own config, credentials and state.";
    };
  };

  config =
    let
      mkCryptScript = name: icfg:
        let
          enc = icfg.agent.encryptedStorage;
          cipherDir = if enc.cipherDir == null then dirOf icfg.agent.workspaceDir else enc.cipherDir;
          sourceDir = dirOf icfg.agent.workspaceDir;
          scriptName = "rp-bot-${name}-crypt";
          owner = if enc.owner == null
            then throw "services.rp-bots.instances.${name}.agent.encryptedStorage.owner must be set to uid:gid"
            else enc.owner;
        in
        pkgs.writeShellApplication {
          name = scriptName;
          runtimeInputs = with pkgs; [
            coreutils
            diffutils
            findutils
            fuse3
            gocryptfs
            gnused
            util-linux
          ];
          text = ''
            runtime_dir="$RUNTIME_DIRECTORY"
            # Canonicalize: a plaintext instance created by the old module keeps
            # its data in /var/lib/private/<name> behind a /var/lib/<name> symlink.
            # Resolving makes the backup contain the real files and the move work.
            cipher=$(realpath -m ${lib.escapeShellArg cipherDir})
            source=$(realpath -m ${lib.escapeShellArg sourceDir})
            backup_root=${lib.escapeShellArg enc.backupDir}
            backup_prefix=${lib.escapeShellArg "${enc.backupDir}/${name}-"}
            config_template=${lib.escapeShellArg icfg.configFile}
            owner=${lib.escapeShellArg owner}
            migration_marker=${lib.escapeShellArg "${enc.backupDir}/${name}.migration"}

            cleanup_mounts() {
              find "$runtime_dir" -mindepth 1 -maxdepth 1 -type d | while IFS= read -r dir; do
                if mountpoint -q "$dir"; then
                  fusermount3 -uz "$dir" || true
                fi
              done
            }

            do_mount() {
              cleanup_mounts
              pass="$CREDENTIALS_DIRECTORY/${enc.passphraseCredential}"
              if [ ! -r "$pass" ]; then
                echo "gocryptfs passphrase credential is missing: $pass" >&2
                exit 1
              fi
              # The storage unit runs as root; hand the runtime directory to
              # the bot user so it can traverse the opaque mountpoint.
              chown "$owner" "$runtime_dir"
              chmod 0700 "$runtime_dir"

              if [ -e "$migration_marker" ]; then
                echo "unfinished migration marker present: $migration_marker" >&2
                echo "restore the plaintext backup or remove the marker after verifying the encrypted data" >&2
                exit 1
              fi

              if [ ! -e "$cipher/gocryptfs.conf" ]; then
                if [ "$source" != "$cipher" ] && [ -d "$cipher" ] \
                  && [ -n "$(find "$cipher" -mindepth 1 -maxdepth 1 -print -quit)" ]; then
                  echo "refusing to initialize non-empty cipher dir without gocryptfs.conf: $cipher" >&2
                  exit 1
                fi

                backup=""
                if [ -d "$source" ] \
                  && [ -n "$(find "$source" -mindepth 1 -maxdepth 1 -print -quit)" ]; then
                  install -d -m 0700 "$backup_root"
                  backup="$backup_prefix$(date -u +%Y%m%dT%H%M%SZ)"
                  printf '%s\n' "$backup" > "$migration_marker"
                  if ! mv "$source" "$backup"; then
                    rm -f "$migration_marker"
                    exit 1
                  fi
                  echo "previous plaintext data moved to $backup; delete it after verifying the encrypted data" >&2
                fi

                install -d -m 0700 "$cipher"
                gocryptfs -q -init -passfile "$pass" "$cipher"

                if [ -n "$backup" ]; then
                  tmp_mount=$(mktemp -d "$runtime_dir/.XXXXXXXXXX")
                  gocryptfs -q -passfile "$pass" "$cipher" "$tmp_mount"
                  cp -a "$backup/." "$tmp_mount/."
                  sync
                  if ! diff -qr --no-dereference "$backup" "$tmp_mount" >/dev/null; then
                    echo "migration verification failed; plaintext backup is at $backup" >&2
                    fusermount3 -uz "$tmp_mount" || true
                    exit 1
                  fi
                  fusermount3 -uz "$tmp_mount"
                  rmdir "$tmp_mount"
                  rm -f "$migration_marker"
                fi
              fi

              mount_dir=$(mktemp -d "$runtime_dir/.XXXXXXXXXX")
              gocryptfs -q -passfile "$pass" -allow_other -force_owner "$owner" "$cipher" "$mount_dir"
              sed "s|@RP_DATA_ROOT@|$mount_dir|g" "$config_template" > "$runtime_dir/config.toml"
              chown "$owner" "$runtime_dir/config.toml"
              chmod 0600 "$runtime_dir/config.toml"
            }

            do_unmount() {
              cleanup_mounts
            }

            case "''${1:-}" in
              mount) do_mount ;;
              unmount) do_unmount ;;
              *)
                echo "usage: $0 mount|unmount" >&2
                exit 2
                ;;
            esac
          '';
        };

      mkService = name: icfg:
        let
          enc = icfg.agent.encryptedStorage;
          runtimeDir = opaqueRuntime name;
          storageUnit = "rp-bot-${name}-storage.service";
          stateDirectory = if enc.enable then null else stateDirectoryOf icfg.agent.workspaceDir;
          dataRoot = if enc.enable then runtimeDir else dirOf icfg.agent.workspaceDir;
          # The passphrase is only needed by the root storage helper; never
          # expose it to the bot's sandbox (its bash tool could read it).
          botCredentials = if enc.enable
            then removeAttrs icfg.credentials [ enc.passphraseCredential ]
            else icfg.credentials;
        in
        {
          description = "Telegram RP roleplay bot (${name})";
          after = [ "network-online.target" ] ++ lib.optional enc.enable storageUnit;
          wants = [ "network-online.target" ];
          requires = lib.optional enc.enable storageUnit;
          wantedBy = [ "multi-user.target" ];

          environment.RUST_LOG = lib.mkDefault "info";
          # The agent's bash tool spawns `bash -c`; helpers from the system
          # prompt (python3, jq, curl) must be present inside the sandbox too.
          path = with pkgs; [
            bash
            coreutils
            curl
            findutils
            gnugrep
            gnused
            jq
            python3
          ];

          serviceConfig = {
            ExecStart =
              if enc.enable
              then "${cfg.package}/bin/rp-bot ${runtimeDir}/config.toml"
              else "${cfg.package}/bin/rp-bot ${icfg.configFile}";
            WorkingDirectory = dataRoot;
            LoadCredential = lib.mapAttrsToList (cname: path: "${cname}:${path}") botCredentials;
            DynamicUser = true;
            Restart = "on-failure";
            RestartSec = 5;
            UMask = "0077";
            # Hardening: outbound HTTPS and the state dir is all the bot needs;
            # the agent's own bash tool then runs inside the same sandbox.
            NoNewPrivileges = true;
            PrivateTmp = true;
            # The minimal /dev from PrivateDevices= has no /dev/fuse; the
            # separate storage helper mounts gocryptfs outside this namespace,
            # so the bot itself never needs the device.
            PrivateDevices = !enc.enable;
            ProtectHome = true;
            # The gocryptfs mount lives in a random /run subdirectory. "strict"
            # remounts the whole hierarchy (including /run) read-only and then
            # re-enables selected paths; "full" leaves /run alone, so the
            # inherited FUSE mount stays writable. /usr, /boot, /efi and /etc
            # remain read-only, and the unprivileged bot cannot write /var/lib.
            ProtectSystem = if enc.enable then "full" else "strict";
            ProtectKernelTunables = true;
            ProtectKernelModules = true;
            ProtectControlGroups = true;
            LockPersonality = true;
            RestrictAddressFamilies = [
              "AF_UNIX"
              "AF_INET"
              "AF_INET6"
            ];
            SystemCallFilter = "@system-service";
            CapabilityBoundingSet = "";
          } // lib.optionalAttrs (stateDirectory != null) {
            StateDirectory = stateDirectory;
          };
        };

      # The FUSE mount cannot be created in the bot's ExecStartPre: systemd
      # kills everything forked there before ExecStart, and the bot's private
      # mount namespace is created per main process. A separate root unit
      # mounts gocryptfs in the host namespace first; the bot inherits the
      # mount when its namespace is set up (After= below).
      mkStorageService = name: icfg:
        let
          enc = icfg.agent.encryptedStorage;
          cryptScript = mkCryptScript name icfg;
          runtimeRelative = lib.removePrefix "/run/" (opaqueRuntime name);
        in
        {
          description = "Encrypted storage for Telegram RP roleplay bot (${name})";
          wantedBy = [ "multi-user.target" ];
          before = [ "rp-bot-${name}.service" ];
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
            ExecStart = "${cryptScript}/bin/rp-bot-${name}-crypt mount";
            ExecStop = "${cryptScript}/bin/rp-bot-${name}-crypt unmount";
            RuntimeDirectory = runtimeRelative;
            RuntimeDirectoryMode = "0700";
            # First start may copy a large plaintext workspace into the new
            # encrypted root, which takes minutes on slow hardware.
            TimeoutStartSec = "1800";
            TimeoutStopSec = "120";
            LoadCredential = [ "${enc.passphraseCredential}:${icfg.credentials.${enc.passphraseCredential}}" ];
            NoNewPrivileges = true;
            UMask = "0077";
            # Deliberately no PrivateTmp/ProtectSystem: those would create a
            # mount namespace and hide the FUSE mount from the bot.
          };
        };
    in
    {
      assertions = lib.concatLists (lib.mapAttrsToList (name: icfg:
        let
          enc = icfg.agent.encryptedStorage;
          sourceDir = dirOf icfg.agent.workspaceDir;
          cipherDir = if enc.cipherDir == null then sourceDir else enc.cipherDir;
          nestedCipher = cipherDir != sourceDir
            && (lib.hasPrefix "${sourceDir}/" cipherDir || lib.hasPrefix "${cipherDir}/" sourceDir);
        in
        [
          {
            assertion = !enc.enable || icfg.credentials ? ${enc.passphraseCredential};
            message = "services.rp-bots.instances.${name}: encryptedStorage requires credentials.${enc.passphraseCredential}";
          }
          {
            assertion = !enc.enable || enc.owner != null;
            message = "services.rp-bots.instances.${name}: encryptedStorage requires encryptedStorage.owner (uid:gid of the service user)";
          }
          {
            assertion = !enc.enable || dirOf icfg.agent.workspaceDir == dirOf icfg.agent.stateDir;
            message = "services.rp-bots.instances.${name}: encryptedStorage requires workspaceDir and stateDir to share one parent directory";
          }
          {
            assertion = !enc.enable || sourceDir != "/";
            message = "services.rp-bots.instances.${name}: encryptedStorage refuses to use / as the data root";
          }
          {
            assertion = !enc.enable || !nestedCipher;
            message = "services.rp-bots.instances.${name}: encryptedStorage.cipherDir must be the data root or a directory outside it, not nested in either direction";
          }
        ]) cfg.instances);

      systemd.services =
        lib.mapAttrs'
          (name: icfg: lib.nameValuePair "rp-bot-${name}" (mkService name icfg))
          cfg.instances
        // lib.mapAttrs'
          (name: icfg: lib.nameValuePair "rp-bot-${name}-storage" (mkStorageService name icfg))
          (lib.filterAttrs (_: icfg: icfg.agent.encryptedStorage.enable) cfg.instances);
    };
}
