{ config, pkgs, lib, ... }:

with lib;

let
  routerConfig = import ../router-config.nix;
  networks = routerConfig.networks;
  globalDnsEnabled = (routerConfig.dns.enable or true);
  upstreamServers = routerConfig.dns.upstreamServers or [ "1.1.1.1" "9.9.9.9" ];

  # Helper: merge an attrset-returning function over all networks
  mergeNetworkAttrs = f:
    foldl' (acc: name: acc // f name networks.${name}) {} (builtins.attrNames networks);

  # ──────────────────────────────────────────────────────────────────
  # Shared helpers
  # ──────────────────────────────────────────────────────────────────

  leaseToSeconds = lease:
    let
      numeric = builtins.match "^[0-9]+$" lease;
      unitMatch = builtins.match "^([0-9]+)([smhd])$" lease;
      multiplier = unit:
        if unit == "s" then 1
        else if unit == "m" then 60
        else if unit == "h" then 3600
        else if unit == "d" then 86400
        else 1;
    in if lease == null then 86400
       else if numeric != null then lib.toInt lease
       else if unitMatch != null then
         let
           num = lib.toInt (builtins.elemAt unitMatch 0);
           unit = builtins.elemAt unitMatch 1;
         in num * multiplier unit
       else 86400;

  extractDomain = aRecords:
    if aRecords == {} || aRecords == null then "local"
    else
      let
        firstRecord = builtins.head (builtins.attrNames aRecords);
        parts = lib.splitString "." firstRecord;
        numParts = builtins.length parts;
      in
        if numParts >= 2 then
          "${builtins.elemAt parts (numParts - 2)}.${builtins.elemAt parts (numParts - 1)}"
        else firstRecord;

  dhcpOption15OrNull = dhcpCfg: aRecords:
    let
      v =
        if builtins.hasAttr "option15Domain" dhcpCfg
        then dhcpCfg.option15Domain
        else extractDomain aRecords;
    in
      if v == "" then null else v;

  extractPrimaryDomain = aRecords:
    let
      domains = lib.attrNames aRecords;
    in
      if domains == [] then "local"
      else
        let
          firstRecord = builtins.head domains;
          parts = lib.splitString "." firstRecord;
          numParts = builtins.length parts;
        in
          if numParts >= 2 then
            "${builtins.elemAt parts (numParts - 2)}.${builtins.elemAt parts (numParts - 1)}"
          else firstRecord;

  dhcpReservationsToHostRecords = reservations: domain:
    map (res: {
      hostname = "${res.hostname}.${domain}";
      ip = res.ipAddress;
      comment = "DHCP reservation for ${res.hostname}";
    }) reservations;

  parseUpstreamServer = server:
    let
      parts = lib.splitString "@" server;
    in
      builtins.head parts;

  # ──────────────────────────────────────────────────────────────────
  # Per-network derived values
  # ──────────────────────────────────────────────────────────────────

  mkNetworkDerived = name: cfg:
    let
      dns = cfg.dns or {};
      dhcp = cfg.dhcp or {};
      bridge = cfg.bridge;

      dnsEnabled = globalDnsEnabled && (dns.enable or true);
      dhcpEnabled = dhcp.enable or true;
      forwardUnlisted = dns.forward_unlisted or false;
      primaryDomain = extractPrimaryDomain (dns.a_records or {});
      option15 = dhcpOption15OrNull dhcp (dns.a_records or {});

      blocklistsEnabled = (dns.blocklists.enable or false);
      blocklistsRaw = dns.blocklists or {};
      blocklists = if blocklistsEnabled then
        filterAttrs (n: c: (n != "enable") && (c.enable or false)) blocklistsRaw
      else {};
      blocklistUrls = mapAttrsToList (_: c: c.url) blocklists;

      wildcards = filter (x: x != null) (
        mapAttrsToList (cname: record:
          if hasPrefix "*." cname then
            let
              domain = removePrefix "*." cname;
              targetRecord = (dns.a_records or {}).${record.target} or (dns.a_records or {}).${domain} or null;
            in
              if targetRecord != null then {
                inherit domain;
                ip = targetRecord.ip;
                comment = record.comment or "";
              } else null
          else null
        ) (dns.cname_records or {})
      );
      wildcardDomains = map (w: w.domain) wildcards;

      aHostRecords = mapAttrsToList (n: r: {
        hostname = n;
        ip = r.ip;
        comment = r.comment or "";
      }) (filterAttrs (n: _: !hasPrefix "*." n) (dns.a_records or {}));

      filteredHostRecords = filter (r: !(elem r.hostname wildcardDomains)) aHostRecords;
      dhcpHostRecords = dhcpReservationsToHostRecords (dhcp.reservations or []) primaryDomain;
      allHostRecords = filteredHostRecords ++ dhcpHostRecords;

    in {
      inherit dns dhcp bridge dnsEnabled dhcpEnabled forwardUnlisted primaryDomain
              option15 blocklistsEnabled blocklistUrls
              wildcards wildcardDomains allHostRecords;
    };

  networksDerived = mapAttrs mkNetworkDerived networks;

  # ──────────────────────────────────────────────────────────────────
  # Service generators
  # ──────────────────────────────────────────────────────────────────

  mkDnsmasqService = name: cfg:
    let
      d = networksDerived.${name};
      upper = lib.toUpper name;
    in {
      "dnsmasq-${name}" = {
        description = "dnsmasq DNS Server for ${upper}";
        after = [ "network.target" ];
        wantedBy = if d.dnsEnabled then [ "multi-user.target" ] else [];

        preStart = ''
          mkdir -p /var/lib/dnsmasq/${name}

          # Download and process blocklists
          echo "Downloading blocklists for ${upper}..."
          > /tmp/blocklist-${name}-combined.txt

          ${concatMapStringsSep "\n" (url: ''
            echo "  - Downloading: ${url}"
            ${pkgs.curl}/bin/curl -s -f -L "${url}" >> /tmp/blocklist-${name}-combined.txt || echo "Warning: Failed to download ${url}"
          '') d.blocklistUrls}

          if [ -s /tmp/blocklist-${name}-combined.txt ]; then
            echo "Processing blocklists..."
            ${pkgs.gawk}/bin/awk '/^(0\.0\.0\.0|127\.0\.0\.1)[[:space:]]/ {
              if ($2 !~ /^(localhost|local|broadcasthost|ip6-)/) {
                print "address=/" $2 "/"
              }
            }' /tmp/blocklist-${name}-combined.txt | sort -u > /var/lib/dnsmasq/${name}/blocklist.conf

            BLOCKED_COUNT=$(wc -l < /var/lib/dnsmasq/${name}/blocklist.conf)
            echo "${upper}: Blocking $BLOCKED_COUNT domains"

            rm /tmp/blocklist-${name}-combined.txt
          else
            echo "Warning: No blocklists downloaded, creating empty blocklist"
            touch /var/lib/dnsmasq/${name}/blocklist.conf
          fi

          # Generate dynamic DNS entries from DHCP leases
          echo "Generating dynamic DNS entries from DHCP leases..."
          > /var/lib/dnsmasq/${name}/dynamic-dns.conf

          ${if (cfg.dhcp.dynamicDomain or "") != "" then ''
            if [ -f /var/lib/dnsmasq/${name}/dhcp.leases ]; then
              ${pkgs.gawk}/bin/awk -v domain="${cfg.dhcp.dynamicDomain}" -v subnet="${cfg.subnet}" '
                BEGIN {
                  split(subnet, parts, "/");
                  network_prefix = parts[1];
                  split(network_prefix, octets, ".");
                  base = octets[1] "." octets[2] "." octets[3];
                }

                {
                  if (NF >= 4) {
                    expiry = $1;
                    mac = $2;
                    ip = $3;
                    hostname = $4;

                    if (index(ip, base) == 1) {
                      if (hostname == "*" || hostname == "") {
                        split(ip, ip_parts, ".");
                        last_octet = ip_parts[4];
                        hostname = "dhcp-" last_octet;
                      }

                      print "host-record=" hostname "." domain "," ip "  # Dynamic DHCP";
                    }
                  }
                }
              ' /var/lib/dnsmasq/${name}/dhcp.leases >> /var/lib/dnsmasq/${name}/dynamic-dns.conf

              DYNAMIC_COUNT=$(wc -l < /var/lib/dnsmasq/${name}/dynamic-dns.conf)
              echo "${upper}: $DYNAMIC_COUNT dynamic DNS entries"
            else
              echo "No DHCP leases found for ${upper}"
            fi
          '' else ''
            echo "Dynamic DNS disabled for ${upper}"
          ''}

          # Generate dnsmasq config
          cat > /var/lib/dnsmasq/${name}/dnsmasq.conf << 'EOF'
          # Listen on specific IP address
          listen-address=${cfg.ipAddress}
          bind-interfaces

          # Port
          port=53

          # Upstream DNS servers
          ${concatMapStringsSep "\n" (s: "server=${parseUpstreamServer s}") upstreamServers}

          # Local domain (only set domain= in fully hosted mode)
          ${if d.primaryDomain != "local" && !d.forwardUnlisted then ''
            domain=${d.primaryDomain}
          '' else ""}
          ${if d.primaryDomain != "local" && d.wildcards == [] && !d.forwardUnlisted then "local=/${d.primaryDomain}/" else ""}

          # Wildcard domains (from CNAME records)
          ${concatStringsSep "\n" (map (wildcard:
            "address=/${wildcard.domain}/${wildcard.ip}${if (wildcard.comment or "") != "" && wildcard.comment != null then "  # ${wildcard.comment}" else ""}"
          ) d.wildcards)}

          # Specific host records (override wildcards)
          ${concatStringsSep "\n" (map (record:
            "host-record=${record.hostname},${record.ip}${if (record.comment or "") != "" && record.comment != null then "  # ${record.comment}" else ""}"
          ) d.allHostRecords)}

          # Whitelist - domains that should never be blocked
          ${concatMapStringsSep "\n" (domain: "server=/${domain}/  # Whitelisted") ((d.dns).whitelist or [])}

          # Include blocklists and dynamic DNS
          conf-file=/var/lib/dnsmasq/${name}/blocklist.conf
          conf-file=/var/lib/dnsmasq/${name}/dynamic-dns.conf

          # WebUI-managed configurations
          conf-file=/var/lib/dnsmasq/${name}/webui-dns.conf
          ${if d.dhcpEnabled then "conf-file=/var/lib/dnsmasq/${name}/webui-dhcp.conf" else ""}

          # DHCP Configuration
          ${if d.dhcpEnabled then ''
            dhcp-range=${d.bridge},${cfg.dhcp.start},${cfg.dhcp.end},${cfg.dhcp.leaseTime}
            dhcp-option=${d.bridge},3,${cfg.ipAddress}
            dhcp-option=${d.bridge},6${concatMapStringsSep "," (s: ",${s}") (cfg.dhcp.dnsServers or [ cfg.ipAddress ])}
            ${lib.optionalString (d.option15 != null) "dhcp-option=${d.bridge},15,${d.option15}"}
            dhcp-authoritative
            dhcp-leasefile=/var/lib/dnsmasq/${name}/dhcp.leases
          '' else ""}

          # Performance optimizations
          cache-size=10000
          no-negcache
          no-resolv
          no-poll
          query-port=0
          EOF

          # Bootstrap WebUI DNS config from router-config.nix if not yet written
          if [ ! -f /var/lib/dnsmasq/${name}/webui-dns.conf ]; then
            cat > /var/lib/dnsmasq/${name}/webui-dns.conf << WEBUI_DNS_EOF
          # WebUI-managed DNS configuration
          # Generated automatically from router-config.nix - do not edit manually

          ${if d.primaryDomain != "local" && d.wildcards == [] && !d.forwardUnlisted then "local=/${d.primaryDomain}/" else ""}
          ${concatStringsSep "\n" (map (wildcard:
            "address=/${wildcard.domain}/${wildcard.ip}${if (wildcard.comment or "") != "" && wildcard.comment != null then "  # ${wildcard.comment}" else ""}"
          ) d.wildcards)}
          ${concatStringsSep "\n" (map (record:
            "host-record=${record.hostname},${record.ip}${if (record.comment or "") != "" && record.comment != null then "  # ${record.comment}" else ""}"
          ) d.allHostRecords)}
          WEBUI_DNS_EOF
          fi

          # Bootstrap WebUI DHCP config from router-config.nix if not yet written
          if [ ! -f /var/lib/dnsmasq/${name}/webui-dhcp.conf ] && [ "${if d.dhcpEnabled then "1" else "0"}" = "1" ]; then
            cat > /var/lib/dnsmasq/${name}/webui-dhcp.conf << WEBUI_DHCP_EOF
          # WebUI-managed DHCP configuration
          # Generated automatically from router-config.nix - do not edit manually

          ${concatStringsSep "\n" (map (res:
            "dhcp-host=${res.hwAddress},${res.hostname},${res.ipAddress}  # Static reservation"
          ) (cfg.dhcp.reservations or []))}
          WEBUI_DHCP_EOF
          fi

          chown dnsmasq:dnsmasq /var/lib/dnsmasq/${name}/webui-dns.conf /var/lib/dnsmasq/${name}/webui-dhcp.conf 2>/dev/null || true
        '';

        serviceConfig = {
          Type = "simple";
          ExecStart = "${pkgs.dnsmasq}/bin/dnsmasq --no-daemon --conf-file=/var/lib/dnsmasq/${name}/dnsmasq.conf";
          Restart = "on-failure";
          RestartSec = "5s";
          StateDirectory = "dnsmasq/${name}";
          User = "dnsmasq";
          Group = "dnsmasq";
          AmbientCapabilities = [ "CAP_NET_BIND_SERVICE" "CAP_NET_ADMIN" "CAP_NET_RAW" ];
          NoNewPrivileges = true;
          PrivateTmp = true;
          ProtectSystem = "strict";
          ProtectHome = true;
        };
      };
    };

  mkBlocklistService = name: cfg:
    let
      d = networksDerived.${name};
      upper = lib.toUpper name;
    in optionalAttrs d.dnsEnabled {
      "dnsmasq-blocklist-update-${name}" = {
        description = "Update dnsmasq Blocklists for ${upper}";
        serviceConfig = {
          Type = "oneshot";
          StateDirectory = "dnsmasq/${name}";
          User = "dnsmasq";
          Group = "dnsmasq";
          ExecStart = "${pkgs.writeShellScript "update-blocklists-${name}" ''
            #!/usr/bin/env bash
            set -e

            echo "=== Updating ${upper} Blocklists ==="
            > /tmp/blocklist-${name}-combined.txt

            ${concatMapStringsSep "\n" (url: ''
              echo "  - Downloading: ${url}"
              ${pkgs.curl}/bin/curl -s -f -L "${url}" >> /tmp/blocklist-${name}-combined.txt || echo "Warning: Failed to download ${url}"
            '') d.blocklistUrls}

            if [ -s /tmp/blocklist-${name}-combined.txt ]; then
              echo "Processing blocklists..."
              ${pkgs.gawk}/bin/awk '/^(0\.0\.0\.0|127\.0\.0\.1)[[:space:]]/ {
                if ($2 !~ /^(localhost|local|broadcasthost|ip6-)/) {
                  print "address=/" $2 "/"
                }
              }' /tmp/blocklist-${name}-combined.txt | sort -u > /var/lib/dnsmasq/${name}/blocklist.conf.new

              BLOCKED_COUNT=$(wc -l < /var/lib/dnsmasq/${name}/blocklist.conf.new)
              echo "${upper}: Now blocking $BLOCKED_COUNT domains"

              mv /var/lib/dnsmasq/${name}/blocklist.conf.new /var/lib/dnsmasq/${name}/blocklist.conf
              rm /tmp/blocklist-${name}-combined.txt
              systemctl reload-or-restart dnsmasq-${name} || true
            else
              echo "No blocklists downloaded for ${upper}"
            fi

            echo "=== ${upper} blocklist update completed ==="
          ''}";
        };
      };
    };

  mkDynamicDnsService = name: cfg:
    let
      d = networksDerived.${name};
      upper = lib.toUpper name;
    in optionalAttrs d.dnsEnabled {
      "dnsmasq-dynamic-dns-${name}" = {
        description = "Update dnsmasq Dynamic DNS for ${upper}";
        serviceConfig.Type = "oneshot";
        script = ''
          echo "Updating dynamic DNS for ${upper}..."

          > /var/lib/dnsmasq/${name}/dynamic-dns.conf

          ${if (cfg.dhcp.dynamicDomain or "") != "" then ''
            if [ -f /var/lib/dnsmasq/${name}/dhcp.leases ]; then
              ${pkgs.gawk}/bin/awk -v domain="${cfg.dhcp.dynamicDomain}" -v subnet="${cfg.subnet}" '
                BEGIN {
                  split(subnet, parts, "/");
                  network_prefix = parts[1];
                  split(network_prefix, octets, ".");
                  base = octets[1] "." octets[2] "." octets[3];
                }

                {
                  if (NF >= 4) {
                    expiry = $1;
                    mac = $2;
                    ip = $3;
                    hostname = $4;

                    if (index(ip, base) == 1) {
                      if (hostname == "*" || hostname == "") {
                        split(ip, ip_parts, ".");
                        last_octet = ip_parts[4];
                        hostname = "dhcp-" last_octet;
                      }

                      print "host-record=" hostname "." domain "," ip "  # Dynamic DHCP";
                    }
                  }
                }
              ' /var/lib/dnsmasq/${name}/dhcp.leases > /var/lib/dnsmasq/${name}/dynamic-dns.conf

              chown dnsmasq:dnsmasq /var/lib/dnsmasq/${name}/dynamic-dns.conf
              systemctl reload-or-restart dnsmasq-${name} || true

              DYNAMIC_COUNT=$(wc -l < /var/lib/dnsmasq/${name}/dynamic-dns.conf)
              echo "${upper}: $DYNAMIC_COUNT dynamic DNS entries"
            fi
          '' else ""}
        '';
      };
    };

  # ──────────────────────────────────────────────────────────────────
  # Timer generators
  # ──────────────────────────────────────────────────────────────────

  mkBlocklistTimer = name: cfg:
    let d = networksDerived.${name};
    in optionalAttrs (d.dnsEnabled && d.blocklistsEnabled) {
      "dnsmasq-blocklist-update-${name}" = {
        description = "Update dnsmasq Blocklists for ${lib.toUpper name}";
        wantedBy = [ "timers.target" ];
        timerConfig = {
          OnBootSec = "5min";
          OnUnitActiveSec = "24h";
          Persistent = true;
        };
      };
    };

  mkDynamicDnsTimer = name: cfg:
    let d = networksDerived.${name};
    in optionalAttrs (d.dnsEnabled && ((cfg.dhcp.dynamicDomain or "") != "")) {
      "dnsmasq-dynamic-dns-${name}" = {
        description = "Periodically update Dynamic DNS for ${lib.toUpper name}";
        wantedBy = [ "timers.target" ];
        timerConfig = {
          OnBootSec = "1m";
          OnUnitActiveSec = "5m";
        };
      };
    };

  # ──────────────────────────────────────────────────────────────────
  # Path watcher generators
  # ──────────────────────────────────────────────────────────────────

  mkDynamicDnsPath = name: cfg:
    let d = networksDerived.${name};
    in optionalAttrs (d.dnsEnabled && ((cfg.dhcp.dynamicDomain or "") != "")) {
      "dnsmasq-dynamic-dns-${name}" = {
        description = "Watch DHCP leases for ${lib.toUpper name} Dynamic DNS updates";
        wantedBy = [ "multi-user.target" ];
        pathConfig = {
          PathModified = "/var/lib/dnsmasq/${name}/dhcp.leases";
        };
      };
    };

  # ──────────────────────────────────────────────────────────────────
  # Firewall generator
  # ──────────────────────────────────────────────────────────────────

  mkFirewallInterfaces = name: cfg:
    let d = networksDerived.${name};
    in {
      ${d.bridge} = {
        allowedUDPPorts = [ 53 ] ++ (if d.dhcpEnabled then [ 67 ] else []);
        allowedTCPPorts = [ 53 ];
      };
    };

in

{
  config = mkIf globalDnsEnabled {

    systemd.services = mkMerge [
      (mergeNetworkAttrs mkDnsmasqService)
      (mergeNetworkAttrs mkBlocklistService)
      (mergeNetworkAttrs mkDynamicDnsService)
    ];

    systemd.timers = mergeNetworkAttrs mkBlocklistTimer // mergeNetworkAttrs mkDynamicDnsTimer;

    systemd.paths = mergeNetworkAttrs mkDynamicDnsPath;

    users.users.dnsmasq = {
      isSystemUser = true;
      group = "dnsmasq";
      description = "dnsmasq DNS server user";
    };

    users.groups.dnsmasq = {};

    environment.systemPackages = with pkgs; [ dnsmasq ];

    networking.firewall.interfaces = mergeNetworkAttrs mkFirewallInterfaces;
  };
}
