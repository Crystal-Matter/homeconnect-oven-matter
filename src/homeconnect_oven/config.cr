module HomeconnectOven
  class OvenConfig
    include YAML::Serializable
    include YAML::Serializable::Strict

    # A Matter NodeLabel holds 32 bytes
    MAX_NAME_BYTES = 32

    # Lower case letters, digits, '_' and '-'
    ID_FORMAT = /\A[a-z0-9_-]{1,32}\z/

    # The key as the profile gives it, URL-safe base64
    KEY_FORMAT = /\A[A-Za-z0-9_-]+={0,2}\z/

    # A file in the profile directory, never a path
    FILE_FORMAT = /\A[A-Za-z0-9_][A-Za-z0-9_. -]*\z/

    DEFAULT_POLL_INTERVAL = 5

    # What identifies the oven to Matter. It is never shown, so the name and
    # the address can change without home apps seeing a new oven.
    getter id : String
    getter name : String
    getter host : String
    getter key : String
    getter device_description : String
    getter feature_mapping : String
    # Seconds between status reads
    getter poll_interval : Int32 = DEFAULT_POLL_INTERVAL

    def unique_id : String
      Digest::SHA256.hexdigest(@id)[0, 32]
    end

    def description : String
      "#{@id} #{@name.inspect}"
    end

    def validate(index : Int32) : Nil
      path = "oven[#{index}]"
      unless ID_FORMAT.matches?(@id)
        raise ArgumentError.new("#{path}.id must be 1 to 32 lower case letters, digits, '_' or '-'")
      end
      if @name.strip.empty? || @name.bytesize > MAX_NAME_BYTES
        raise ArgumentError.new("#{path}.name must be nonempty and at most #{MAX_NAME_BYTES} bytes")
      end
      if @host.empty? || @host.matches?(/[\s\/]/)
        raise ArgumentError.new("#{path}.host must be the oven's IP address or host name")
      end
      unless KEY_FORMAT.matches?(@key)
        raise ArgumentError.new("#{path}.key must be the oven's key from its Home Connect profile")
      end
      validate_file("#{path}.device_description", @device_description)
      validate_file("#{path}.feature_mapping", @feature_mapping)
      unless (1..300).includes?(@poll_interval)
        raise ArgumentError.new("#{path}.poll_interval must be between 1 and 300 seconds")
      end
    end

    private def validate_file(path : String, name : String) : Nil
      return if FILE_FORMAT.matches?(name)
      raise ArgumentError.new("#{path} must be the name of a file in the profiles directory, without its path")
    end
  end

  class Config
    include YAML::Serializable
    include YAML::Serializable::Strict

    @[YAML::Field(key: "oven")]
    getter ovens : Array(OvenConfig)

    def self.parse(yaml : String) : Config
      config = from_yaml(yaml)
      config.validate
      config
    rescue error : YAML::ParseException
      raise ArgumentError.new("Invalid configuration: #{error.message}")
    end

    def validate : Nil
      raise ArgumentError.new("oven must list at least one oven") if @ovens.empty?

      ids = Set(String).new
      hosts = Set(String).new
      @ovens.each_with_index do |entry, index|
        entry.validate(index)
        raise ArgumentError.new("oven[#{index}].id #{entry.id.inspect} is already configured") unless ids.add?(entry.id)
        raise ArgumentError.new("oven[#{index}].host #{entry.host.inspect} is already configured") unless hosts.add?(entry.host.downcase)
      end
    end
  end
end
