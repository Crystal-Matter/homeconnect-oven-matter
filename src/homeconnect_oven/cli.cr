module HomeconnectOven
  module CLI
    DEFAULT_CONFIG      = "config.yaml"
    DEFAULT_PROFILE_DIR = "profiles"
    DEFAULT_STORAGE     = "data/homeconnect-oven-matter.yml"

    private NETWORK_RETRY_INTERVAL = 1.second

    HELP = <<-TEXT
      Usage: homeconnect-oven-matter [--version]

      HOMECONNECT_CONFIG_FILE   Oven configuration (default: #{DEFAULT_CONFIG})
      HOMECONNECT_PROFILE_DIR   Directory holding each oven's Home Connect profile files (default: #{DEFAULT_PROFILE_DIR})
      MATTER_STORAGE_FILE       Persistent Matter state (default: #{DEFAULT_STORAGE})
      MATTER_PORT               Matter UDP port (default: #{Matter::Device::DEFAULT_PORT})
      LOG_LEVEL                 Minimum log level, trace also logs every Home Connect frame (default: info)
      TEXT

    def self.run(args : Array(String) = ARGV) : Int32
      if args == ["--help"] || args == ["-h"]
        puts HELP
        return 0
      end
      if args == ["--version"]
        puts VERSION
        return 0
      end
      raise ArgumentError.new("Use --help for configuration") unless args.empty?

      serve
    rescue error : ArgumentError | IO::Error | Matter::Error
      STDERR.puts "homeconnect-oven-matter: #{error.message}"
      1
    end

    private def self.serve : Int32
      level = ::Log::Severity.parse(ENV["LOG_LEVEL"]? || "info")
      ::Log.setup("*", level)
      config = Config.parse(File.read(ENV["HOMECONNECT_CONFIG_FILE"]? || DEFAULT_CONFIG))
      profile_dir = ENV["HOMECONNECT_PROFILE_DIR"]? || DEFAULT_PROFILE_DIR
      storage_path = ENV["MATTER_STORAGE_FILE"]? || DEFAULT_STORAGE
      port = matter_port(ENV["MATTER_PORT"]?)
      Log.info { "homeconnect-oven-matter #{VERSION}" }

      stopping = Channel(Nil).new
      Process.on_terminate { stopping.close }
      return 0 unless ip_addresses = wait_for_network(stopping)

      Dir.mkdir_p(File.dirname(storage_path), mode: 0o700)
      storage = Matter::Storage::YamlFile.new(storage_path)
      connector = ->(oven : OvenConfig) do
        Controller.new(oven, profile_dir, debug_frames: level.trace?).as(Controller::Control)
      end
      bridge = Bridge.new(config, storage, connector, port: port, ip_addresses: ip_addresses)

      bridge.start
      return 1 unless bridge.running?

      spawn do
        stopping.receive?
        bridge.shutdown!
      end
      bridge.await_shutdown
      0
    ensure
      storage.try { |backend| backend.close if backend.open? }
    end

    private def self.wait_for_network(stopping : Channel(Nil)) : Array(Socket::IPAddress)?
      addresses = Matter::Network.local_ip_addresses_by_interface.values.flatten
      if addresses.empty?
        Log.warn { "Waiting for a usable LAN address before starting Matter" }
        while addresses.empty?
          select
          when stopping.receive?
            return
          when timeout(NETWORK_RETRY_INTERVAL)
            addresses = Matter::Network.local_ip_addresses_by_interface.values.flatten
          end
        end
      end
      Matter::Network.select_local_ip_addresses(addresses)
    end

    private def self.matter_port(value : String?) : Int32
      return Matter::Device::DEFAULT_PORT unless value

      port = value.to_i?
      raise ArgumentError.new("MATTER_PORT must be an integer between 0 and 65535") unless port && (0..65_535).includes?(port)
      port
    end
  end
end
