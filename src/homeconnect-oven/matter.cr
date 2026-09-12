class HomeconnectOven::Matter < ::Matter::Device
  Log = ::Log.for("homeconnect_oven.matter")

  STORAGE_FILE_DEFAULT = "data/homeconnect_oven_matter_storage.yml"

  ENDPOINT_MICROWAVE    = 1_u16
  ENDPOINT_PREHEAT      = 2_u16
  ENDPOINT_CAVITY_TEMP  = 3_u16
  ENDPOINT_DOOR_STATE   = 4_u16
  ENDPOINT_OPERATION    = 5_u16
  ENDPOINT_POWER        = 6_u16
  ENDPOINT_PAUSE_RESUME = 7_u16

  LEVEL_MIN =   1_u8
  LEVEL_MAX = 254_u8

  # Cavity temperature range the sensor reports, in hundredths of a degree.
  CAVITY_TEMPERATURE_MIN       =      0_i16
  CAVITY_TEMPERATURE_MAX       = 30_000_i16
  CAVITY_TEMPERATURE_TOLERANCE =     50_u16
  CENTI_DEGREES_PER_DEGREE     =        100

  # The percent slider maps onto 100..200 C, so 0% is 100 C.
  PREHEAT_CELSIUS_BASE = 100
  # A 0% slider leaves the timer armed for the shortest run the oven accepts.
  MICROWAVE_SECONDS_MIN = 1

  DEFAULT_MICROWAVE_SECONDS =  60
  DEFAULT_PREHEAT_CELSIUS   = 180
  DEFAULT_POLL_INTERVAL     = 5.seconds
  CONNECT_RETRY_DELAY       = 5.seconds

  identity vendor: "HomeConnect Local", product: "HomeConnect Oven",
    vendor_id: ::Matter::SetupPayload.test_vendor_id,
    product_id: 0x0F01_u16,
    discriminator: 0x0F01_u16,
    pin: 20_202_021_u32,
    device_type: ::Matter::DeviceType::CONTROL_BRIDGE

  # The two sliders are dimmable lights so a controller renders them as a
  # brightness control: the microwave one is a run time, the preheat one a
  # target temperature. A dimmable light requires Groups as well as Identify,
  # On/Off and Level Control.
  endpoint ENDPOINT_MICROWAVE, device_type: ::Matter::DeviceType::DIMMABLE_LIGHT do
    cluster ::Matter::Cluster::OnOff, feature_map: :lighting, as: :microwave_on_off
    cluster ::Matter::Cluster::LevelControl,
      current_level: percent_to_level(DEFAULT_MICROWAVE_SECONDS),
      min_level: LEVEL_MIN,
      max_level: LEVEL_MAX,
      feature_map: ::Matter::Cluster::LevelControl::Feature::OnOff | ::Matter::Cluster::LevelControl::Feature::Lighting,
      as: :microwave_level
    cluster ::Matter::Cluster::Identify, identify_type: :visible_light
    cluster ::Matter::Cluster::Groups
    cluster ::Matter::Cluster::FixedLabel, [::Matter::Cluster::LabelStruct.new("name", "Microwave Timer")]
  end

  endpoint ENDPOINT_PREHEAT, device_type: ::Matter::DeviceType::DIMMABLE_LIGHT do
    cluster ::Matter::Cluster::OnOff, feature_map: :lighting, as: :preheat_on_off
    cluster ::Matter::Cluster::LevelControl,
      current_level: percent_to_level(DEFAULT_PREHEAT_CELSIUS - PREHEAT_CELSIUS_BASE),
      min_level: LEVEL_MIN,
      max_level: LEVEL_MAX,
      feature_map: ::Matter::Cluster::LevelControl::Feature::OnOff | ::Matter::Cluster::LevelControl::Feature::Lighting,
      as: :preheat_level
    cluster ::Matter::Cluster::Identify, identify_type: :visible_light
    cluster ::Matter::Cluster::Groups
    cluster ::Matter::Cluster::FixedLabel, [::Matter::Cluster::LabelStruct.new("name", "Preheat Temperature")]
  end

  endpoint ENDPOINT_CAVITY_TEMP, device_type: ::Matter::DeviceType::TEMPERATURE_SENSOR do
    cluster ::Matter::Cluster::TemperatureMeasurement,
      measured_value: nil,
      min_measured_value: CAVITY_TEMPERATURE_MIN,
      max_measured_value: CAVITY_TEMPERATURE_MAX,
      tolerance: CAVITY_TEMPERATURE_TOLERANCE,
      as: :cavity_temperature
    cluster ::Matter::Cluster::Identify, identify_type: :visible_light
    cluster ::Matter::Cluster::FixedLabel, [::Matter::Cluster::LabelStruct.new("name", "Cavity Temperature")]
  end

  endpoint ENDPOINT_DOOR_STATE, device_type: ::Matter::DeviceType::CONTACT_SENSOR do
    cluster ::Matter::Cluster::BooleanState, state_value: false, as: :door_contact
    cluster ::Matter::Cluster::Identify, identify_type: :visible_light
    cluster ::Matter::Cluster::FixedLabel, [::Matter::Cluster::LabelStruct.new("name", "Door State")]
  end

  endpoint ENDPOINT_OPERATION, device_type: ::Matter::DeviceType::CONTACT_SENSOR do
    cluster ::Matter::Cluster::BooleanState, state_value: false, as: :operation_contact
    cluster ::Matter::Cluster::Identify, identify_type: :visible_light
    cluster ::Matter::Cluster::FixedLabel, [::Matter::Cluster::LabelStruct.new("name", "Operation State")]
  end

  endpoint ENDPOINT_POWER, device_type: ::Matter::DeviceType::ON_OFF_LIGHT_SWITCH do
    cluster ::Matter::Cluster::OnOff, as: :power_button
    cluster ::Matter::Cluster::Identify, identify_type: :visible_light
    cluster ::Matter::Cluster::FixedLabel, [::Matter::Cluster::LabelStruct.new("name", "Power")]
  end

  endpoint ENDPOINT_PAUSE_RESUME, device_type: ::Matter::DeviceType::ON_OFF_LIGHT_SWITCH do
    cluster ::Matter::Cluster::OnOff, as: :pause_resume_button
    cluster ::Matter::Cluster::Identify, identify_type: :visible_light
    cluster ::Matter::Cluster::FixedLabel, [::Matter::Cluster::LabelStruct.new("name", "Pause / Resume")]
  end

  on(:microwave_on_off, :state_changed) { |state| handle_microwave_on_off(state) }
  on(:microwave_level, :level_changed) { |_old_level, new_level| handle_microwave_level_change(new_level) }
  on(:preheat_on_off, :state_changed) { |state| handle_preheat_on_off(state) }
  on(:preheat_level, :level_changed) { |_old_level, new_level| handle_preheat_level_change(new_level) }
  on(:power_button, :state_changed) { |state| handle_power_button(state) }
  on(:pause_resume_button, :state_changed) { |state| handle_pause_resume_button(state) }

  @controller : HomeconnectOven::Controller::Control
  @poll_interval : Time::Span
  @running : Atomic(Bool) = Atomic(Bool).new(false)
  @controller_connected : Atomic(Bool) = Atomic(Bool).new(false)
  @suppress_callbacks : Atomic(Bool) = Atomic(Bool).new(false)
  @snapshot : HomeconnectOven::Controller::Snapshot? = nil
  @snapshot_lock : Mutex = Mutex.new
  @microwave_seconds_target : Int32 = DEFAULT_MICROWAVE_SECONDS
  @preheat_celsius_target : Int32 = DEFAULT_PREHEAT_CELSIUS

  def initialize(
    @controller : HomeconnectOven::Controller::Control,
    storage_file : String = STORAGE_FILE_DEFAULT,
    @poll_interval : Time::Span = DEFAULT_POLL_INTERVAL,
    ip_addresses : Array(Socket::IPAddress)? = nil,
    port : Int32 = 0,
  )
    directory = File.dirname(storage_file)
    FileUtils.mkdir_p(directory) unless directory.empty?

    super(::Matter::Storage::YamlFile.new(storage_file), ip_addresses: ip_addresses, port: port)
  end

  def sync_status_from_oven(refresh : Bool = true, raise_on_error : Bool = false) : Nil
    started_at = Time.instant
    Log.debug { "sync status start refresh=#{refresh}" }
    previous_snapshot = current_snapshot
    snapshot = @controller.status_snapshot(refresh: refresh)
    set_snapshot(snapshot)
    operation_just_closed = operation_became_inactive?(previous_snapshot, snapshot)

    with_suppressed_callbacks do
      if temp = snapshot.cavity_temperature_celsius
        cavity_temperature.update_temperature((temp * CENTI_DEGREES_PER_DEGREE).to_i16)
      else
        cavity_temperature.update_temperature(nil)
      end

      # BooleanState contact sensors represent open=true, closed=false.
      # Invert oven booleans so HomeKit UI matches expected labels.
      door_contact.update_state(!snapshot.door_open?)
      operation_contact.update_state(!snapshot.operation_active?)
      power_button.on = snapshot.power_on?
      pause_resume_button.on = snapshot.operation_running?
      reset_action_controls_for_inactive_operation if operation_just_closed
    end

    elapsed_ms = (Time.instant - started_at).total_milliseconds.round(1)
    Log.debug do
      "sync status complete in #{elapsed_ms}ms " \
      "door_open=#{snapshot.door_open?} op_state=#{snapshot.operation_state.inspect} " \
      "temp_c=#{snapshot.cavity_temperature_celsius.inspect}"
    end
  rescue ex
    if raise_on_error
      raise ex
    else
      Log.warn(exception: ex) { "status sync failed" }
    end
  end

  protected def before_start : Nil
    started_at = Time.instant
    interfaces = ip_addresses.map { |ip| "#{ip.address}(#{ip.family == Socket::Family::INET ? "v4" : "v6"})" }.join(", ")
    Log.info { "before_start: mdns interfaces=#{interfaces}" }
    Log.info { "before_start: deferring oven connection until device start" }
    elapsed_ms = (Time.instant - started_at).total_milliseconds.round(1)
    Log.info { "before_start complete in #{elapsed_ms}ms; Matter UDP port=#{port}" }
    Log.info { "using ephemeral Matter UDP port #{port}" }
  end

  protected def started_commissioning_mode : Nil
    Log.info { "device entered commissioning mode" }
    puts "Starting in Commissioning Mode"
    puts "The device is ready to be paired with a Matter controller."
    puts ""
    puts "mDNS Advertisement Active:"
    puts "  Service: _matterc._udp.local"
    puts "  Instance: #{responder.commissioning_instance_name || "<pending>"}"
    puts "  Hostname: #{hostname}"
    puts "  Port: #{port}"
    puts "  Discriminator: #{discriminator}"
    puts ""

    print_qr_code

    manual_code = setup_code
    puts "QR payload: #{qr_code_payload}"
    puts "Setup PIN: #{setup_pin}"
    puts "Manual pairing code: #{manual_code}"
    puts "chip-tool pairing command:"
    puts "  chip-tool pairing code 1 #{manual_code}"
    puts ""
  end

  protected def started_operational_mode : Nil
    Log.info { "device entered operational mode fabrics=#{fabric_table.size}" }
    puts "Starting in Operational Mode"
    puts "The device is commissioned and ready for use."
    puts ""

    fabric_table.all_fabrics.each do |fabric|
      puts "Operational Advertisement (Fabric #{fabric.fabric_index}):"
      puts "  Service: _matter._tcp.local"
      puts "  Fabric ID: 0x#{fabric.fabric_id.to_s(16).upcase}"
      puts "  Node ID: 0x#{fabric.node_id.to_s(16).upcase}"
      puts ""
    end
  end

  protected def on_started : Nil
    Log.info { "on_started: starting polling loop interval=#{@poll_interval.total_seconds}s" }
    @running.set(true)
    spawn { poll_loop }
  end

  protected def on_shutdown : Nil
    Log.info { "on_shutdown: stopping polling loop and closing controller" }
    @running.set(false)
    if @controller_connected.get
      @controller.close
      @controller_connected.set(false)
    end
    Log.info { "on_shutdown complete" }
  rescue ex
    Log.warn(exception: ex) { "controller close failed" }
  end

  private def poll_loop : Nil
    Log.info { "poll loop started" }
    waiting_for_commissioning = false

    while @running.get
      begin
        if fabric_table.empty?
          unless waiting_for_commissioning
            Log.info { "poll loop: waiting for commissioning before oven sync/connect" }
            waiting_for_commissioning = true
          end

          disconnect_controller
          sleep @poll_interval
          next
        end

        if waiting_for_commissioning
          Log.info { "poll loop: commissioning complete; enabling oven sync/connect" }
          waiting_for_commissioning = false
        end

        unless @controller_connected.get
          Log.info { "poll loop: connecting to oven" }
          @controller.connect
          @controller_connected.set(true)
          Log.info { "poll loop: oven connected" }
        end

        Log.debug { "poll tick: syncing status from oven" }
        sync_status_from_oven(refresh: true, raise_on_error: true)
        sleep @poll_interval
      rescue ex
        Log.warn(exception: ex) { "poll loop: oven sync/connect failed; retrying in #{CONNECT_RETRY_DELAY.total_seconds}s" }
        disconnect_controller
        sleep CONNECT_RETRY_DELAY
      end
    end
    Log.info { "poll loop exited" }
  end

  private def disconnect_controller : Nil
    return unless @controller_connected.get

    begin
      @controller.close
    rescue ex
      Log.debug(exception: ex) { "controller close failed while disconnecting" }
    end
    @controller_connected.set(false)
  end

  protected def default_ip_addresses : Array(Socket::IPAddress)
    ips = [] of Socket::IPAddress

    begin
      socket = UDPSocket.new(:inet6)
      socket.connect("2606:4700:4700::1111", 53)
      addr = socket.local_address
      socket.close
      ips << Socket::IPAddress.new(addr.address, 0)
    rescue
    end

    begin
      socket = UDPSocket.new(:inet)
      socket.connect("8.8.8.8", 80)
      addr = socket.local_address
      socket.close
      ips << Socket::IPAddress.new(addr.address, 0)
    rescue
    end

    ips << Socket::IPAddress.new("127.0.0.1", 0) if ips.empty?
    ips
  end

  private def handle_microwave_on_off(state : Bool) : Nil
    return if @suppress_callbacks.get
    return @controller.stop unless state

    if level_to_percent(microwave_level.current_level) <= 0
      # Treat 0% (level 1) as an inactive command slot so the user can re-arm later.
      with_suppressed_callbacks { microwave_on_off.on = false }
      return
    end
    seconds = @microwave_seconds_target
    @controller.microwave(seconds)
  rescue ex
    Log.warn(exception: ex) { "microwave action failed" }
  end

  private def handle_microwave_level_change(level : UInt8) : Nil
    return if @suppress_callbacks.get

    percent = level_to_percent(level)
    if percent <= 0
      @microwave_seconds_target = MICROWAVE_SECONDS_MIN
      return
    end

    seconds = percent.clamp(MICROWAVE_SECONDS_MIN, 100)
    @microwave_seconds_target = seconds
    return unless microwave_on_off.on?

    @controller.microwave(seconds)
  rescue ex
    Log.warn(exception: ex) { "microwave level action failed" }
  end

  private def handle_preheat_level_change(level : UInt8) : Nil
    return if @suppress_callbacks.get

    percent = level_to_percent(level)
    if percent <= 0
      @preheat_celsius_target = PREHEAT_CELSIUS_BASE
      with_suppressed_callbacks { preheat_on_off.on = false } if preheat_on_off.on?
      return
    end

    temperature = PREHEAT_CELSIUS_BASE + percent
    @preheat_celsius_target = temperature
    return unless preheat_on_off.on?

    @controller.preheat(temperature)
  rescue ex
    Log.warn(exception: ex) { "preheat action failed" }
  end

  private def handle_preheat_on_off(state : Bool) : Nil
    return if @suppress_callbacks.get
    return @controller.stop unless state

    if level_to_percent(preheat_level.current_level) <= 0
      with_suppressed_callbacks { preheat_on_off.on = false }
      return
    end

    @controller.preheat(@preheat_celsius_target)
  rescue ex
    Log.warn(exception: ex) { "preheat on/off action failed" }
  end

  private def handle_power_button(state : Bool) : Nil
    return if @suppress_callbacks.get

    @controller.power(state)
  rescue ex
    Log.warn(exception: ex) { "power action failed" }
  end

  private def handle_pause_resume_button(state : Bool) : Nil
    return if @suppress_callbacks.get

    snapshot = current_snapshot
    return unless snapshot

    if state
      @controller.resume if snapshot.operation_paused?
    elsif snapshot.operation_running?
      @controller.pause
    end
  rescue ex
    Log.warn(exception: ex) { "pause/resume action failed" }
  end

  private def with_suppressed_callbacks(& : -> Nil) : Nil
    @suppress_callbacks.set(true)
    yield
  ensure
    @suppress_callbacks.set(false)
  end

  private def set_snapshot(snapshot : HomeconnectOven::Controller::Snapshot) : Nil
    @snapshot_lock.synchronize do
      @snapshot = snapshot
    end
  end

  private def current_snapshot : HomeconnectOven::Controller::Snapshot?
    @snapshot_lock.synchronize do
      @snapshot
    end
  end

  private def operation_became_inactive?(
    previous_snapshot : HomeconnectOven::Controller::Snapshot?,
    current_snapshot : HomeconnectOven::Controller::Snapshot,
  ) : Bool
    return !current_snapshot.operation_active? unless previous_snapshot
    previous_snapshot.operation_active? && !current_snapshot.operation_active?
  end

  private def reset_action_controls_for_inactive_operation : Nil
    @microwave_seconds_target = MICROWAVE_SECONDS_MIN
    @preheat_celsius_target = PREHEAT_CELSIUS_BASE
    microwave_on_off.on = false
    preheat_on_off.on = false
    microwave_level.level = LEVEL_MIN
    preheat_level.level = LEVEL_MIN
  end

  private def setup_code : String
    ::Matter::SetupPayload.generate_manual_code(discriminator, setup_pin)
  end

  private def qr_code_payload : String
    ::Matter::SetupPayload::QRCode.generate_qr_code(
      discriminator: discriminator,
      pin: setup_pin,
      vendor_id: vendor_id,
      product_id: product_id,
      flow: ::Matter::SetupPayload::QRCode::CommissionFlow::Standard,
      capabilities: ::Matter::SetupPayload::QRCode::DiscoveryCapability::BLE
    )
  end

  private def print_qr_code : Nil
    payload = qr_code_payload
    qr = Goban::QR.encode_string(payload, Goban::ECC::Level::Low)
    puts "Scan this QR code with your Matter controller app:"
    puts ""
    qr.print_to_console
    puts ""
  rescue ex
    puts "Failed to generate QR code: #{ex.message}"
  end

  private def level_to_percent(level : UInt8) : Int32
    clamped_level = level.clamp(LEVEL_MIN, LEVEL_MAX).to_i
    level_span = LEVEL_MAX.to_i - LEVEL_MIN.to_i
    offset = clamped_level - LEVEL_MIN.to_i
    ((offset * 100) + (level_span // 2)) // level_span
  end

  private def percent_to_level(percent : Int32) : UInt8
    clamped_percent = percent.clamp(0, 100)
    level_span = LEVEL_MAX.to_i - LEVEL_MIN.to_i
    (LEVEL_MIN.to_i + (((clamped_percent * level_span) + 50) // 100)).to_u8
  end
end
