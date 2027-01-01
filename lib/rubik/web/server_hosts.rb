# frozen_string_literal: true

require "ipaddr"

module Rubik
  module Web
    # Permitted-hosts derivation for Server: loopback allowlist plus, for
    # explicit remote binds, wildcard-interface and configured hosts.
    module ServerHosts
      # Addresses that must never be added to the Host allowlist from
      # Socket.ip_address_list or from an explicitly configured @host:
      # unspecified, IPv4 link-local (169.254.0.0/16, including cloud
      # metadata endpoints), and IPv4 limited broadcast.
      IPV4_UNSAFE_NETWORKS = [
        IPAddr.new("0.0.0.0/32"),
        IPAddr.new("169.254.0.0/16"),
        IPAddr.new("255.255.255.255/32")
      ].freeze

      private

      def permitted_hosts
        hosts = App::PERMITTED_LOOPBACK_HOSTS.dup
        if @allow_remote
          hosts.concat(wildcard_bind? ? interface_hosts : [])
          hosts.concat(configured_hosts)
        end
        normalized = hosts.map { |host| host.to_s.strip }.reject(&:empty?).uniq.freeze
        # Defense-in-depth only: unreachable under current construction, as
        # hosts always starts as PERMITTED_LOOPBACK_HOSTS.dup and Server.new
        # has no permitted_hosts parameter. The real fail-closed guard is
        # in App.build (app.rb).
        if normalized.empty?
          raise ArgumentError,
                "Cannot start server because permitted_hosts is empty. " \
                "To fix, bind to a loopback host."
        end

        normalized
      end

      def wildcard_bind?
        ["0.0.0.0", "::", "[::]"].include?(@host.downcase)
      end

      def interface_hosts
        Socket.ip_address_list.filter_map do |addr|
          next if addr.ipv4_loopback? || addr.ipv6_loopback? || addr.ipv6_linklocal? ||
                  addr.ipv6_unspecified? || addr.ipv4_multicast? || addr.ipv6_multicast?
          next if addr.ipv4? && ipv4_unsafe?(addr.ip_address)

          ip = addr.ip_address.downcase
          ip.include?(":") ? "[#{ip}]" : ip
        end
      rescue SocketError
        []
      end

      # Returns true only for IPv4 literals in an unsafe network. Hostnames
      # and IPv6 literals are not IPAddr-parsable as unsafe IPv4 and pass
      # through to the allowlist.
      def ipv4_unsafe?(address)
        ip = IPAddr.new(address)
        ip.ipv4? && IPV4_UNSAFE_NETWORKS.any? { |network| network.include?(ip) }
      rescue IPAddr::InvalidAddressError
        false
      end

      def configured_hosts
        normalized = @host.downcase.delete_prefix("[").delete_suffix("]")
        return [] if ipv4_unsafe?(normalized)

        normalized.include?(":") ? [normalized, "[#{normalized}]"] : [normalized]
      end
    end
  end
end
