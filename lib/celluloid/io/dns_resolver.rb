require 'resolv'

module Celluloid
  module IO
    # Asynchronous DNS resolver using Celluloid::IO::UDPSocket
    class DNSResolver
      if ENV["OS"] =~ /Windows/i
        HOSTS       = ENV['SystemDrive'] + '/Windows/System32/Drivers/etc/hosts'

        if defined? JRUBY_VERSION
          # Using undocumented Java packages (http://hg.openjdk.java.net/jdk7/jdk7/jdk/file/3de7b0daf355/src/share/classes/sun/net/dns/ResolverConfiguration.java)
          # is certainly not optimal, but there is unfortunately no "official" way to do this. This basically means that the code will
          # probably break on some JDK/JRE versions, but this is at least better than not working at all.
          require 'java'
          include_package 'sun.net.dns'
        end
      else
        HOSTS       = '/etc/hosts'
        RESOLV_CONF = '/etc/resolv.conf'
      end

      DNS_PORT    = 53

      @mutex = Mutex.new
      @identifier = 1

      def self.generate_id
        @mutex.synchronize { @identifier = (@identifier + 1) & 0xFFFF }
      end

      def self.nameservers(config = nil)
        config = RESOLV_CONF if config.nil? && defined? RESOLV_CONF

        if config.nil?
          if defined?(JRUBY_VERSION)
            ResolverConfiguration.open.nameservers
          else
            raise "Resolving DNS names is unfortunately not supported with Celluloid::IO on MRI for Windows at the moment. Please use IP addresses instead or switch to JRuby."
          end
        else
          File.read(config).scan(/^\s*nameserver\s+([0-9.:]+)/).flatten
        end
      end

      # FIXME: Y U NO Resolv::Hosts?
      def self.hosts(hostfile = HOSTS)
        hosts = {}
        File.open(hostfile) do |f|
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
