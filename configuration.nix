{
  foundrixModules,
  modulesPath,
  lib,
  pkgs,
  config,
  ...
}:
let
  userName = "user";
in
{
  imports = [
    "${modulesPath}/profiles/minimal.nix"
    "${modulesPath}/profiles/perlless.nix"
    foundrixModules.profiles.server-baseline
    foundrixModules.config.home-manager
    foundrixModules.config.shell.zsh.lite
    foundrixModules.config.virtualisation.docker
    foundrixModules.config.filesystem.var
    foundrixModules.config.runtime.repart.var
    foundrixModules.services.secrets
    foundrixModules.services.nftables-dns
    foundrixModules.config.networking.controlled-egress-firewall
    foundrixModules.services.zitadel
    foundrixModules.services.stalwart
    # foundrixModules.services.webmail
    foundrixModules.services.backup.smb
    foundrixModules.services.backup.postgres
    ./home.nix
    ./caddy.nix
    ./options.nix
    ./branding
    ./legal
  ];

  users.users.${userName} = {
    isNormalUser = true;
    extraGroups = [ "wheel" ];
    uid = 1000;
    shell = pkgs.zsh;
    hashedPassword = "$y$j9T$gV9uVMQ5oZ8mg4Opln0cz1$r2wok8rIwQm/7sdOEJT8QtKfCw.Jf3bHKHkZG6nF7c3";
    openssh.authorizedKeys.keys = [
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIK3LlSENwLSVob/uIKNoyjtSrffFs4lzNC9AMqxmEHSz simao@aludepp"
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIEJfKqIYdQ+C/fWQic63h3XHSDuPcX10m22yewquDDix"
    ];
  };
  users.groups.${userName}.gid = config.users.users.${userName}.uid;

  home-manager.users.${userName}.home.stateVersion = "25.05";

  environment.systemPackages = with pkgs; [
    conntrack-tools
  ];

  security.sudo.enable = true;

  services.openssh = {
    enable = true;
    settings = {
      PasswordAuthentication = false;
      PermitRootLogin = "no";
    };
  };

  system.nixos-init.enable = true;
  boot.initrd.systemd.enable = true;

  system.etc.overlay.enable = true;
  services.userborn.enable = true;

  nix.settings.trusted-users = [
    "root"
    "@wheel"
  ];

  system.forbiddenDependenciesRegexes = lib.mkForce [ ];

  boot.uki.name = "xos-core-infra";
  system.nixos.distroId = "xos-core-infra";
  system.image.id = "xos-core-infra-hetzner";
  system.image.version = "1";

  system.stateVersion = "25.05";

  networking.nameservers = [
    "1.1.1.1"
    "2606:4700:4700::1111"
  ];

  services.resolved = {
    enable = true;
    settings.Resolve = {
      DNSSEC = "false";
      FallbackDNS = [
        "1.1.1.1"
        "1.0.0.1"
        "2606:4700:4700::1111"
        "2606:4700:4700::1001"
        "9.9.9.9"
        "2620:fe::fe"
      ];
    };
  };

  # ZeroSSL EAB credentials for Caddy
  custom.zerosslEabFile = "/var/credentials/zerossl-eab.env";

  # Zitadel identity provider
  foundrix.services.zitadel = {
    enable = true;
    webDomain = config.custom.ssoDomain;
    adminOrg = config.custom.orgDomain;
    orgDomains.${config.custom.orgDomain} = { };
    instanceName = "halogenOS";
    policies = {
      loginPolicy.allowExternalIdp = false;
      disallowPublicOrgRegistration = true;
    };
    # The policy itself, and the identity in it, live in ./legal.
    instance = {
      passwordComplexity = {
        minLength = 14;
        hasNumber = true;
        hasLowercase = true;
        hasUppercase = true;
        hasSymbol = false;
      };
      branding = {
        themeMode = "auto";
        primaryColor = "#00B4E7";
        primaryColorDark = "#00B4E7";
        backgroundColor = "#dafdff";
        backgroundColorDark = "#001220";
        fontColor = "#1a1a1a";
        fontColorDark = "#ffffff";
        disableWatermark = true;
      };
      languages = {
        default = "en";
        allowed = [ "en" ];
      };
      oidcSettings = {
        refreshTokenLifetimeDays = 7;
      };
      secretGenerators = {
        otpSms = { expirationMinutes = 15; length = 6; };
        otpEmail = { expirationMinutes = 15; length = 6; };
      };
    };
  };

  # Forgejo (dev-infra) OIDC apps — prod Zitadel is authoritative for both
  # dev-infra-int and dev-infra-prod Forgejo instances. An operator carries the
  # credentials to each dev-infra host once, where operator-secrets blocks the
  # boot until they are entered and proven against this issuer.
  #
  # The "SSO" path segment below is dev-infra's forgejo.nix authSourceName:
  # Forgejo derives both the sign-in button's label and its callback route from
  # the auth source's name, so that name is part of these URIs and the two
  # repos have to move together. Zitadel matches redirect_uri exactly, so a
  # rename on either side alone breaks login with invalid_request; converge
  # core-infra BEFORE switching a dev-infra host.
  foundrix.services.zitadel.projects.Forgejo = lib.mkIf config.custom.isProd {
    apps.forgejo-int = {
      type = "confidential";
      redirectUris = [ "https://git-int.halogenos.org/user/oauth2/SSO/callback" ];
    };
    apps.forgejo-prod = {
      type = "confidential";
      # Both URIs belong to the SAME prod Forgejo + credential: the box is
      # first validated under git-staging, then repointed to git (a one-line
      # gitDomain change in dev-infra). Registering both lets that repoint
      # happen with no Zitadel change and no re-entered credential.
      redirectUris = [
        "https://git.halogenos.org/user/oauth2/SSO/callback"
        "https://git-staging.halogenos.org/user/oauth2/SSO/callback"
      ];
    };
    roles.admin.displayName = "Forgejo Administrator";
  };

  # Flatten per-project role grants into a single `roles` claim so downstream
  # OIDC consumers (currently just Forgejo) can read them without parsing
  # Zitadel's URN-shaped default claim.
  #
  # This action runs inside EVERY token request, so anything it throws becomes
  # a 500 from /oauth/v2/token and breaks every login on the instance. Worse,
  # the client never sees that 500: the OAuth library retries with the same
  # code, which by then is spent, so the visible error is a thoroughly
  # misleading "Errors.AuthRequest.NotFound". Hence the shape below — no
  # property access that can throw, and a catch-all that fails open.
  foundrix.services.zitadel.actions.flatRoles = lib.mkIf config.custom.isProd {
    script = ''
      function flatRoles(ctx, api) {
        try {
          ctx.v1.getUser();

          // Truthiness, not `=== undefined`. These fields are Go-backed
          // values, and a strict comparison let a non-object slip past the
          // guard and throw on `.count` ("Cannot read property 'count' of
          // undefined"), taking every token request with it. Zitadel's own
          // example uses loose equality for exactly this reason. Iterating
          // the list and testing its length also drops the dependency on
          // `count` altogether.
          var user = ctx.v1.user;
          var grants = user ? user.grants : null;
          var list = grants ? grants.grants : null;
          if (!list || !list.length) {
            return;
          }

          var roles = [];
          list.forEach(function (grant) {
            if (!grant || !grant.roles) {
              return;
            }
            grant.roles.forEach(function (role) {
              roles.push(role);
            });
          });

          if (roles.length) {
            api.v1.claims.setClaim('roles', roles);
          }
        } catch (e) {
          // Fail open. A user missing the roles claim is a non-admin in
          // Forgejo, which an admin can fix in seconds; a failed token
          // request locks everyone out of everything.
          try {
            require('zitadel/log').log('flatRoles: ' + e);
          } catch (ignored) {}
        }
      }
    '';
    triggers = [
      { flowType = "complementToken"; triggerType = "preUserinfoCreation"; }
      { flowType = "complementToken"; triggerType = "preAccessTokenCreation"; }
    ];
  };

  # Stalwart mail server
  foundrix.services.stalwart = {
    enable = true;
    domains = config.custom.mailDomains;
    acme.eabCredentialsFile = config.custom.zerosslEabFile;
    # Admins pick an account on the self-service page and mint app passwords
    # for it via Zitadel impersonation — which is also what provisions the
    # mailbox: a Stalwart principal exists only once it first authenticates.
    selfService.adminProvisioning = true;
  };

  # nixpkgs option, not foundrix — the module asserts on it.
  services.stalwart.stateVersion = "26.05";

  # The 50 MiB default fails whole accounts during imapsync on large
  # attachments. Stalwart counts binary units even where its UI says MB.
  services.stalwart.settings.imap.request.max-size = 2147483648;

  # # TMail webmail
  # foundrix.services.webmail = {
  #   enable = true;
  #   domain = config.custom.webmailDomain;
  # };

  # Nightly /var backup: btrfs snapshots replicated to an SMB share holding a
  # loop-mounted btrfs image. Which server and share is an operator fact,
  # collected by operator-secrets at first boot — not configured here. A
  # logical dump of the Zitadel database rides inside each snapshot, because a
  # copied Postgres data directory alone is not a restorable database.
  foundrix.services.backup.smb.enable = true;
  foundrix.services.backup.postgres.databases = [ "zitadel" ];

  # Dynamic DNS resolution for nftables
  foundrix.services.nftables-dns = {
    enable = true;
    allowedConnections = [
      {
        host = "acme.zerossl.com";
        ports = [ 443 ];
      }
      {
        host = "ari.trust-provider.com";
        ports = [ 443 ];
      }
      {
        host = "zerossl.ocsp.sectigo.com";
        ports = [ 80 ];
      }
      {
        host = "*";
        ports = [ 25 ];
      }
      {
        host = "*";
        ports = [ 443 ];
      }
      {
        host = "cloudflare-dns.com";
        ports = [ 53 ];
        protocol = "udp";
      }
      {
        host = "dns.quad9.net";
        ports = [ 53 ];
        protocol = "udp";
      }
    ]
    ++ map (host: {
      inherit host;
      ports = [ 123 ];
      protocol = "udp";
    }) config.networking.timeServers;
    updateInterval = "1h";
  };

  networking.firewall.allowedTCPPorts = [ 22 ]
    ++ lib.optionals ((config.device.name or "") == "qemu") [ 8080 ];

  foundrix.config.networking.controlled-egress-firewall = {
    enable = true;
    allowLinkLocalMetadata = true;
  };

  # Docker needs to restart when nftables rules change to re-add its networking rules
  systemd.services.docker = {
    after = [
      "nftables.service"
      "nftables-dns-update.service"
    ];
    wants = [ "nftables-dns-update.service" ];
    partOf = [ "nftables.service" ];
  };

  foundrix.general.qemu.portForwards = [
    { host = 2222; guest = 22; }
    { host = 18080; guest = 8080; }
    { host = 8443; guest = 443; }
    { host = 2525; guest = 25; }
    { host = 4465; guest = 465; }
    { host = 9993; guest = 993; }
  ];

  foundrix.general.qemu = {
    dataDevice = "/dev/disk/by-id/ata-QEMU_HARDDISK_QM00003";
    disks = [ { name = "data"; size = "40G"; } ];
  };
}
