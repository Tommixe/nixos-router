{ config, pkgs, lib, ... }:

{
  # DHCP is handled by dnsmasq in modules/dns.nix
  # This file is kept for reference but Kea is no longer used
  # Firewall rules for DHCP (port 67) are handled in modules/dns.nix
}
