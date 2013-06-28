require 'resolv'

module Celluloid
  module IO
    module DNSResolverWindows
      def default_hostfile
        ENV['SystemDrive'] + '/Windows/System32/Drivers/etc/hosts'
      end

      def nameservers(config = nil)
        ipconfig_all = `ipconfig /all`

        # TODO: Only matches the first DNS server for the moment.
        ipconfig_all.scan(/DNS Servers[\s\.:]+(\d{1,3}\.\d{1,3}\.\d{1,3}\.\d{1,3})/).flatten
      end    
    end

    module DNSResolverUnix
      def default_dns_config
        '/etc/resolv.conf'
      end

      def default_hostfile
        '/etc/hosts'
      end

      def nameservers(config = nil)
        File.read(config || default_dns_config).scan(/^\s*nameserver\s+([0-9.:]+)/).flatten
      end
    end

    module DNSResolverJRuby
      # Have to rely on undocumented Java packages (http://hg.openjdk.java.net/jdk7/jdk7/jdk/file/3de7b0daf355/src/share/classes/sun/net/dns/ResolverConfiguration.java)
      # to get this working, but it's better than nothing.
      require 'java'
      include_package 'sun.net.dns'

      def nameservers(config = nil)
        ResolverConfiguration.open.nameservers
      end
    end

    # Asynchronous DNS resolver using Celluloid::IO::UDPSocket
    class DNSResolver
      # Deliberately broken on non-Unix since awaiting https://github.com/celluloid/celluloid-io/issues/73, which supersedes the hosts lookup altogether.
      HOSTS = '/etc/hosts'

      if ENV["OS"] =~ /Windows/i
        extend DNSResolverWindows
      else
        # Anything else (including Mac OS X) is assumed to be Unix compatible, semantics-wise.
        extend DNSResolverUnix
      end

      # Must run in addition to the above, since this module replaces functionality to the above (while preserving some).
      if defined? JRUBY_VERSION
        extend DNSResolverJRuby
      end

      DNS_PORT    = 53

      @mutex = Mutex.new
      @identifier = 1

      def self.generate_id
        @mutex.synchronize { @identifier = (@identifier + 1) & 0xFFFF }
      end

      # FIXME: Y U NO Resolv::Hosts?
      def self.hosts(hostfile = nil)
        hosts = {}
        File.open(hostfile || default_hostfile) do |f|
          f.each_line do |host_entry|
            entries = host_entry.gsub(/#.*$/, '').gsub(/\s+/, ' ').split(' ')
            addr = entries.shift
            entries.each { |e| hosts[e] ||= addr }
          end
        end
        hosts
      end

      def initialize
        @nameservers, @hosts = self.class.nameservers, self.class.hosts

        # TODO: fall back on other nameservers if the first one is unavailable
        @server = @nameservers.first

        # The non-blocking secret sauce is here, as this is actually a
        # Celluloid::IO::UDPSocket
        @socket = UDPSocket.new
      end

      def resolve(hostname)
        if host = @hosts[hostname]
          unless ip_address = resolve_host(host)
            raise Resolv::ResolvError, "invalid entry in hosts file: #{host}"
          end
          return ip_address
        end

        query = Resolv::DNS::Message.new
        query.id = self.class.generate_id
        query.rd = 1
        query.add_question hostname, Resolv::DNS::Resource::IN::A

        @socket.send query.encode, 0, @server, DNS_PORT
        data, _ = @socket.recvfrom(512)
        response = Resolv::DNS::Message.decode(data)

        addrs = []
        # The answer might include IN::CNAME entries so filters them out
        # to include IN::A & IN::AAAA entries only.
        response.each_answer { |name, ttl, value| addrs << value.address if value.respond_to?(:address) }

        return if addrs.empty?
        return addrs.first if addrs.size == 1
        addrs
      end

      private

      def resolve_host(host)
        resolve_ip(Resolv::IPv4, host) || resolve_ip(Resolv::IPv6, host)
      end

      def resolve_ip(klass, host)
        begin
          klass.create(host)
        rescue ArgumentError
        end
      end
    end
  end
end
