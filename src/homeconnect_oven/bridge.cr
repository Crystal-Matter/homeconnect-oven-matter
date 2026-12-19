module HomeconnectOven
  # Home Connect ovens on the local network. Each oven is one bridged Matter
  # device, and its controls are endpoints under it, so a home app shows them
  # together as one oven.
  class Bridge < Matter::Device
    AGGREGATOR_ENDPOINT = 1_u16
    FIRST_OVEN_ENDPOINT = AGGREGATOR_ENDPOINT + 1
    STORAGE_COLLECTION  = "homeconnect_oven"
    VENDOR_NAME         = "Home Connect"

    # Bump when a release changes a template's device types, clusters, features
    # or fixed attributes, so controllers read the bridge again
    STRUCTURE_REVISION = 1

    # The template of each of an oven's controls with the name it's labelled
    # with, in the order they're added
    CONTROLS = {
      microwave: "Microwave Timer",
      preheat:   "Preheat Temp",
      cavity:    "Cavity Temp",
      door:      "Door State",
      operation: "Operation State",
      power:     "Power",
      pause:     "Pause / Resume",
    }

    # Matter::Device has a Log of its own, which this class would otherwise use
    private Log = HomeconnectOven::Log

    private alias Info = Matter::Cluster::BridgedDeviceBasicInformation
    private alias OnOff = Matter::Cluster::OnOff
    private alias LevelControl = Matter::Cluster::LevelControl
    private alias Identify = Matter::Cluster::Identify
    private alias FixedLabel = Matter::Cluster::FixedLabel
    private alias Label = Matter::Cluster::LabelStruct
    private alias Tag = Matter::Cluster::Descriptor::SemanticTag
    private record Identity, discriminator : UInt16, pin : UInt32, unique_id : String

    # The standard number namespace, which tells apart two controls of an oven
    # that are the same kind of device
    private NUMBER_NAMESPACE = 7_u8
    private SLIDER_FEATURES  = LevelControl::Feature::OnOff | LevelControl::Feature::Lighting

    endpoint AGGREGATOR_ENDPOINT, device_type: Matter::DeviceType::AGGREGATOR

    endpoint_template :oven,
      device_type: [Matter::DeviceType::BRIDGED_NODE],
      parameters: {name: String, unique_id: String} do
      cluster Info, vendor_name: VENDOR_NAME, product_name: "Home Connect Oven", node_label: name,
        unique_id: unique_id, reachable: false
    end

    # The two sliders are dimmable lights so a home app shows a brightness
    # control: the microwave's is a run time and the preheat's a temperature.
    # A dimmable light requires Groups.
    endpoint_template :microwave,
      device_type: [Matter::DeviceType::DIMMABLE_LIGHT],
      tag_list: [Tag.new(nil, NUMBER_NAMESPACE, 1_u8)] do
      cluster OnOff, feature_map: :lighting
      cluster LevelControl,
        current_level: Oven.percent_to_level(Oven::DEFAULT_MICROWAVE_SECONDS),
        min_level: Oven::LEVEL_MIN,
        max_level: Oven::LEVEL_MAX,
        feature_map: SLIDER_FEATURES
      cluster Identify, identify_type: :visible_light
      cluster Matter::Cluster::Groups
      cluster FixedLabel, [Label.new("name", CONTROLS[:microwave])]
    end

    endpoint_template :preheat,
      device_type: [Matter::DeviceType::DIMMABLE_LIGHT],
      tag_list: [Tag.new(nil, NUMBER_NAMESPACE, 2_u8)] do
      cluster OnOff, feature_map: :lighting
      cluster LevelControl,
        current_level: Oven.percent_to_level(Oven::DEFAULT_PREHEAT_CELSIUS - Oven::PREHEAT_CELSIUS_BASE),
        min_level: Oven::LEVEL_MIN,
        max_level: Oven::LEVEL_MAX,
        feature_map: SLIDER_FEATURES
      cluster Identify, identify_type: :visible_light
      cluster Matter::Cluster::Groups
      cluster FixedLabel, [Label.new("name", CONTROLS[:preheat])]
    end

    endpoint_template :cavity, device_type: [Matter::DeviceType::TEMPERATURE_SENSOR] do
      cluster Matter::Cluster::TemperatureMeasurement,
        measured_value: nil,
        min_measured_value: Oven::CAVITY_TEMPERATURE_MIN,
        max_measured_value: Oven::CAVITY_TEMPERATURE_MAX,
        tolerance: Oven::CAVITY_TEMPERATURE_TOLERANCE
      cluster Identify, identify_type: :visible_light
      cluster FixedLabel, [Label.new("name", CONTROLS[:cavity])]
    end

    endpoint_template :door,
      device_type: [Matter::DeviceType::CONTACT_SENSOR],
      tag_list: [Tag.new(nil, NUMBER_NAMESPACE, 1_u8)] do
      cluster Matter::Cluster::BooleanState, state_value: false
      cluster Identify, identify_type: :visible_light
      cluster FixedLabel, [Label.new("name", CONTROLS[:door])]
    end

    endpoint_template :operation,
      device_type: [Matter::DeviceType::CONTACT_SENSOR],
      tag_list: [Tag.new(nil, NUMBER_NAMESPACE, 2_u8)] do
      cluster Matter::Cluster::BooleanState, state_value: false
      cluster Identify, identify_type: :visible_light
      cluster FixedLabel, [Label.new("name", CONTROLS[:operation])]
    end

    endpoint_template :power,
      device_type: [Matter::DeviceType::ON_OFF_LIGHT_SWITCH],
      tag_list: [Tag.new(nil, NUMBER_NAMESPACE, 1_u8)] do
      cluster OnOff
      cluster Identify, identify_type: :visible_light
      cluster FixedLabel, [Label.new("name", CONTROLS[:power])]
    end

    endpoint_template :pause,
      device_type: [Matter::DeviceType::ON_OFF_LIGHT_SWITCH],
      tag_list: [Tag.new(nil, NUMBER_NAMESPACE, 2_u8)] do
      cluster OnOff
      cluster Identify, identify_type: :visible_light
      cluster FixedLabel, [Label.new("name", CONTROLS[:pause])]
    end

    getter ovens = [] of Oven

    @identity : Identity
    @bridge_storage : Matter::Storage::Backend
    @shutdown_started = Atomic(Bool).new(false)

    # *connector* builds the controller for an oven, when its worker first
    # connects to it
    def initialize(config : Config, storage : Matter::Storage::Backend, connector : OvenConfig -> Controller::Control,
                   *, port : Int32 = DEFAULT_PORT, ip_addresses : Array(Socket::IPAddress)? = nil,
                   retry : Time::Span = Oven::RETRY)
      storage.open
      @bridge_storage = storage
      @identity = load_identity(storage)
      super(storage, ip_addresses: ip_addresses, port: port)
      configure_ovens(config, connector, retry)
    end

    def device_name : String
      "Home Connect Oven Bridge"
    end

    def primary_device_type_id : UInt32
      Matter::DeviceType::ROOT_NODE
    end

    def vendor_id : UInt16
      Matter::SetupPayload::TEST_VENDOR_ID_MINIMUM
    end

    def product_id : UInt16
      0xE006_u16
    end

    def software_version : UInt32
      SOFTWARE_VERSION
    end

    def software_version_string : String
      VERSION
    end

    def discriminator : UInt16
      @identity.discriminator
    end

    def setup_pin : UInt32
      @identity.pin
    end

    def unique_id : String
      @identity.unique_id
    end

    def running? : Bool
      @started
    end

    def shutdown! : Nil
      return if @shutdown_started.swap(true)

      begin
        @ovens.each(&.stop)
      ensure
        super
      end
    end

    protected def started_commissioning_mode : Nil
      payload = Matter::SetupPayload::QRCode.generate_qr_code(discriminator, setup_pin, vendor_id, product_id,
        capabilities: Matter::SetupPayload::QRCode::DiscoveryCapability::OnNetwork)
      puts "Matter QR payload: #{payload}"
      puts "Matter manual pairing code: #{Matter::SetupPayload.generate_manual_code(discriminator, setup_pin)}"
      STDOUT.flush
    end

    # Bumps ConfigurationVersion when the endpoints or their structure differ from
    # the last run. They're rebuilt from the configuration before the bridge
    # starts, when the library doesn't count changes itself. Returns true when it
    # bumped, a new bridge has nothing for controllers to read again.
    def record_structure : Bool
      fingerprint = "#{STRUCTURE_REVISION}:#{bridged_endpoints.join(',')}"
      stored = @bridge_storage.read(STORAGE_COLLECTION, "structure").try { |record| record["fingerprint"]?.as?(String) }
      return false if stored == fingerprint

      basic_info.increase_configuration_version if stored
      @bridge_storage.write(STORAGE_COLLECTION, "structure", Matter::Storage::Document{"fingerprint" => fingerprint})
      !stored.nil?
    end

    protected def on_started : Nil
      if record_structure
        Log.info { "Bridge structure changed, ConfigurationVersion is now #{basic_info.configuration_version}" }
      end
      @ovens.each(&.start)
    end

    # Every oven's endpoint with the endpoints of its controls, in endpoint order
    private def bridged_endpoints : Array(String)
      endpoint_ids.sort.compact_map do |id|
        node.endpoint!(id).get_cluster(Info).try do |info|
          "#{id}=#{info.unique_id}:#{controls_of(id).values.map(&.number).sort!.join('+')}"
        end
      end
    end

    # The endpoints under an oven's endpoint, by the name they're labelled with
    private def controls_of(parent : UInt16) : Hash(String, Matter::Endpoint)
      controls = {} of String => Matter::Endpoint
      endpoint_ids.each do |id|
        endpoint = node.endpoint!(id)
        next unless endpoint.parent_endpoint_id == parent

        name = endpoint.get_cluster(FixedLabel).try(&.label_list.first?).try(&.value)
        controls[name || "endpoint #{id}"] = endpoint
      end
      controls
    end

    # The library restores endpoints from storage. Rebind them by the oven's
    # ID, so an oven keeps its endpoints when it is renamed or moved, or when
    # other ovens come and go.
    private def configure_ovens(config : Config, connector : OvenConfig -> Controller::Control, retry : Time::Span) : Nil
      wanted = config.ovens.map(&.unique_id).to_set
      labels = CONTROLS.values.to_a.sort!

      restored = {} of String => Matter::Endpoint
      # the ovens are found first, removing one removes the endpoints under it too
      endpoint_ids.map { |id| node.endpoint!(id) }.each do |endpoint|
        next unless info = endpoint.get_cluster(Info)

        id = endpoint.number
        # an oven that has left the configuration, or whose controls an older
        # version stored differently
        if wanted.includes?(info.unique_id) && controls_of(id).keys.sort! == labels
          restored[info.unique_id] = endpoint
        else
          controls_of(id).each_value { |control| remove_endpoint(control.number, notify_subscribers: false) }
          remove_endpoint(id, notify_subscribers: false)
        end
      end

      config.ovens.each do |entry|
        parent = restored[entry.unique_id]? || add_oven(entry)
        @ovens << Oven.new(entry, controls(parent), self, connector, retry)
        Log.info { "Configured oven #{entry.description} at #{entry.host}, on Matter endpoint #{parent.number}" }
      end
    end

    private def add_oven(entry : OvenConfig) : Matter::Endpoint
      parent = add_endpoint(:oven, new_endpoint_id, parent_endpoint: AGGREGATOR_ENDPOINT,
        name: entry.name, unique_id: entry.unique_id)
      CONTROLS.each_key do |template|
        add_endpoint(template, Matter::Storage::Document.new, endpoint_id: new_endpoint_id, parent_endpoint: parent.number)
      end
      parent
    end

    private def controls(parent : Matter::Endpoint) : Oven::Controls
      parts = controls_of(parent.number)
      microwave = parts[CONTROLS[:microwave]]
      preheat = parts[CONTROLS[:preheat]]
      Oven::Controls.new(
        info: parent.get_cluster!(Info),
        microwave: microwave.get_cluster!(OnOff),
        microwave_level: microwave.get_cluster!(LevelControl),
        preheat: preheat.get_cluster!(OnOff),
        preheat_level: preheat.get_cluster!(LevelControl),
        cavity: parts[CONTROLS[:cavity]].get_cluster!(Matter::Cluster::TemperatureMeasurement),
        door: parts[CONTROLS[:door]].get_cluster!(Matter::Cluster::BooleanState),
        operation: parts[CONTROLS[:operation]].get_cluster!(Matter::Cluster::BooleanState),
        power: parts[CONTROLS[:power]].get_cluster!(OnOff),
        pause: parts[CONTROLS[:pause]].get_cluster!(OnOff),
      )
    end

    # An endpoint number no device has had before. The library reuses a removed
    # endpoint's number, and a controller would take a new device on it for
    # the removed one, so the highest number handed out is stored.
    private def new_endpoint_id : UInt16
      stored = @bridge_storage.read(STORAGE_COLLECTION, "endpoints").try { |record| record["next"]?.as?(Int64) }
      id = {stored.try(&.to_u16) || FIRST_OVEN_ENDPOINT, endpoint_ids.max + 1}.max
      @bridge_storage.write(STORAGE_COLLECTION, "endpoints", Matter::Storage::Document{"next" => id.to_i64 + 1})
      id
    end

    private def load_identity(storage : Matter::Storage::Backend) : Identity
      if record = storage.read(STORAGE_COLLECTION, "identity")
        return Identity.new(record["discriminator"].as(Int64).to_u16, record["pin"].as(Int64).to_u32,
          record["unique_id"].as(String))
      end

      identity = Identity.new(Matter::SetupPayload.generate_random_discriminator,
        Matter::SetupPayload.generate_random_pin, Matter::SetupPayload.generate_unique_id)
      storage.write(STORAGE_COLLECTION, "identity", Matter::Storage::Document{
        "discriminator" => identity.discriminator.to_i64, "pin" => identity.pin.to_i64,
        "unique_id" => identity.unique_id,
      })
      identity
    end
  end
end
