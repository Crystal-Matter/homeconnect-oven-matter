require "./spec_helper"

private alias Info = Matter::Cluster::BridgedDeviceBasicInformation
private alias OnOff = Matter::Cluster::OnOff
private alias LevelControl = Matter::Cluster::LevelControl
private alias BooleanState = Matter::Cluster::BooleanState
private alias Temperature = Matter::Cluster::TemperatureMeasurement
private alias Bridge = HomeconnectOven::Bridge
private alias Oven = HomeconnectOven::Oven
private alias Snapshot = HomeconnectOven::Controller::Snapshot

private def status(operation : String = "Ready", door : String = "Closed", temperature : Int32? = 25,
                   power : Bool = false) : Snapshot
  Snapshot.new(operation_state: operation, door_state: door, cavity_temperature_celsius: temperature,
    door_open: door == "Open", power_on: power)
end

# An oven that records what it's asked to do
private class FakeOven
  include HomeconnectOven::Controller::Control

  getter calls = [] of String
  getter connects = 0
  property snapshot : Snapshot = status
  property? offline = false
  # the commands the oven rejects
  property rejects = [] of String
  # runs while the status is read, as a Matter request arriving then would
  property during_status : Proc(Nil)?

  def connect : Nil
    raise IO::Error.new("Connection refused") if offline?
    @connects += 1
  end

  def close : Nil
  end

  def status_snapshot(refresh : Bool = true) : Snapshot
    raise IO::Error.new("Connection lost") if offline?
    @during_status.try(&.call)
    @snapshot
  end

  def microwave(seconds : Int32) : Nil
    record("microwave #{seconds}")
  end

  def preheat(celsius : Int32) : Nil
    record("preheat #{celsius}")
  end

  def pause : Nil
    record("pause")
  end

  def resume : Nil
    record("resume")
  end

  def stop : Nil
    record("stop")
  end

  def power(target_on : Bool) : Nil
    record("power #{target_on ? "on" : "off"}")
  end

  private def record(call : String) : Nil
    raise IO::Error.new("Connection lost") if offline?
    raise "The oven refused" if @rejects.includes?(call.split.first)
    @calls << call
  end
end

private def entry(id : String, name : String, host : String)
  {id: id, name: name, host: host, key: "c3BlYy1rZXktbm90LXJlYWw",
   device_description: "#{id}_DeviceDescription.xml", feature_mapping: "#{id}_FeatureMapping.xml"}
end

private KITCHEN = entry("kitchen", "Oven", "192.0.2.10")
private GARAGE  = entry("garage", "Garage Oven", "192.0.2.11")

private def config_for(*ovens) : HomeconnectOven::Config
  HomeconnectOven::Config.parse({oven: ovens.to_a}.to_json)
end

# Every oven gets a fake of its own, kept by the oven's ID
private def bridge_for(config : HomeconnectOven::Config, fakes : Hash(String, FakeOven) = {} of String => FakeOven,
                       storage : Matter::Storage::Backend = Matter::Storage::Memory.new) : Bridge
  connector = ->(oven : HomeconnectOven::OvenConfig) do
    (fakes[oven.id] ||= FakeOven.new).as(HomeconnectOven::Controller::Control)
  end
  Bridge.new(config, storage, connector, port: 0, ip_addresses: [Socket::IPAddress.new("127.0.0.1", 0)])
end

# A bridge with one oven that has answered its first status read
private def kitchen(fake : FakeOven = FakeOven.new) : {Bridge, FakeOven}
  bridge = bridge_for(config_for(KITCHEN), {"kitchen" => fake})
  bridge.ovens.first.process.should be_true
  {bridge, fake}
end

private def oven_endpoint(bridge : Bridge, name : String = "Oven") : Matter::Endpoint
  bridge.endpoint_ids.each do |id|
    endpoint = bridge.node.endpoint!(id)
    return endpoint if endpoint.get_cluster(Info).try(&.node_label) == name
  end
  raise "no oven named #{name}"
end

private def control(bridge : Bridge, label : String, oven : String = "Oven") : Matter::Endpoint
  parent = oven_endpoint(bridge, oven).number
  bridge.endpoint_ids.each do |id|
    endpoint = bridge.node.endpoint!(id)
    next unless endpoint.parent_endpoint_id == parent
    return endpoint if endpoint.get_cluster!(Matter::Cluster::FixedLabel).label_list.first.value == label
  end
  raise "no control labelled #{label}"
end

private def switch(bridge : Bridge, label : String) : OnOff
  control(bridge, label).get_cluster!(OnOff)
end

private def slider(bridge : Bridge, label : String) : LevelControl
  control(bridge, label).get_cluster!(LevelControl)
end

# Changes an attribute as a Matter request would, under the protocol lock
private def turn(bridge : Bridge, label : String, on : Bool) : Nil
  bridge.with_protocol_lock { switch(bridge, label).on = on }
end

private def slide(bridge : Bridge, label : String, level : UInt8) : Nil
  bridge.with_protocol_lock { slider(bridge, label).level = level }
end

private MICROWAVE = "Microwave Timer"
private PREHEAT   = "Preheat Temp"

describe HomeconnectOven::Bridge do
  it "bridges each oven as one device with its controls under it" do
    bridge = bridge_for(config_for(KITCHEN, GARAGE))
    aggregator = bridge.node.endpoint!(1_u16)
    aggregator.device_types.map(&.device_type_id.id).should eq([Matter::DeviceType::AGGREGATOR])
    aggregator.descriptor.parts_list.sort.should eq((2_u16..17_u16).to_a)

    oven = bridge.node.endpoint!(2_u16)
    oven.parent_endpoint_id.should eq(1_u16)
    oven.device_types.map(&.device_type_id.id).should eq([Matter::DeviceType::BRIDGED_NODE])
    oven.get_cluster!(Info).node_label.should eq("Oven")
    oven.get_cluster!(Info).reachable?.should be_false
    # the oven's controls, which a home app shows together as one device
    oven.descriptor.parts_list.sort.should eq((3_u16..9_u16).to_a)

    types = (3_u16..9_u16).map do |id|
      endpoint = bridge.node.endpoint!(id)
      endpoint.parent_endpoint_id.should eq(2_u16)
      endpoint.get_cluster(Info).should be_nil
      {endpoint.get_cluster!(Matter::Cluster::FixedLabel).label_list.first.value,
       endpoint.device_types.map(&.device_type_id.id)}
    end
    types.should eq([
      {"Microwave Timer", [Matter::DeviceType::DIMMABLE_LIGHT]},
      {"Preheat Temp", [Matter::DeviceType::DIMMABLE_LIGHT]},
      {"Cavity Temp", [Matter::DeviceType::TEMPERATURE_SENSOR]},
      {"Door State", [Matter::DeviceType::CONTACT_SENSOR]},
      {"Operation State", [Matter::DeviceType::CONTACT_SENSOR]},
      {"Power", [Matter::DeviceType::ON_OFF_LIGHT_SWITCH]},
      {"Pause / Resume", [Matter::DeviceType::ON_OFF_LIGHT_SWITCH]},
    ])

    garage = bridge.node.endpoint!(10_u16)
    garage.get_cluster!(Info).node_label.should eq("Garage Oven")
    garage.descriptor.parts_list.sort.should eq((11_u16..17_u16).to_a)
  ensure
    bridge.try &.shutdown!
  end

  it "tells apart an oven's controls of the same device type" do
    bridge = bridge_for(config_for(KITCHEN))
    tags = ->(label : String) { control(bridge, label).descriptor.tag_list.map { |tag| {tag.namespace_id, tag.tag} } }
    tags.call(MICROWAVE).should eq([{7_u8, 1_u8}])
    tags.call(PREHEAT).should eq([{7_u8, 2_u8}])
    tags.call("Door State").should_not eq(tags.call("Operation State"))
    tags.call("Power").should_not eq(tags.call("Pause / Resume"))
    tags.call("Cavity Temp").should be_empty
  ensure
    bridge.try &.shutdown!
  end

  it "keeps its pairing code across restarts" do
    storage = Matter::Storage::Memory.new
    first = bridge_for(config_for(KITCHEN), storage: storage)
    code = {first.discriminator, first.setup_pin, first.unique_id}
    first.shutdown!

    second = bridge_for(config_for(KITCHEN), storage: storage)
    {second.discriminator, second.setup_pin, second.unique_id}.should eq(code)
    second.product_id.should eq(0xE006_u16)
  ensure
    second.try &.shutdown!
  end

  it "starts and stops the microwave from its slider and switch" do
    bridge, fake = kitchen
    oven = bridge.ovens.first

    slide(bridge, MICROWAVE, 254_u8)
    turn(bridge, MICROWAVE, true)
    # nothing reaches the oven while the Matter request is handled
    fake.calls.should be_empty
    oven.process
    fake.calls.should eq(["microwave 100"])

    turn(bridge, MICROWAVE, false)
    oven.process
    fake.calls.should eq(["microwave 100", "stop"])
  ensure
    bridge.try &.shutdown!
  end

  it "maps the preheat slider onto 100 to 200 degrees" do
    bridge, fake = kitchen
    oven = bridge.ovens.first

    slide(bridge, PREHEAT, Oven.percent_to_level(80))
    oven.process
    # the slider only sets the temperature until the switch is on
    fake.calls.should be_empty

    turn(bridge, PREHEAT, true)
    oven.process
    slide(bridge, PREHEAT, 130_u8)
    oven.process
    slide(bridge, PREHEAT, 254_u8)
    oven.process

    fake.calls.should eq(["preheat 180", "preheat 151", "preheat 200"])
  ensure
    bridge.try &.shutdown!
  end

  it "sends only the newest run time when the slider moves before the oven is asked" do
    bridge, fake = kitchen
    slide(bridge, MICROWAVE, 100_u8)
    turn(bridge, MICROWAVE, true)
    slide(bridge, MICROWAVE, 200_u8)
    slide(bridge, MICROWAVE, 254_u8)
    bridge.ovens.first.process

    fake.calls.should eq(["microwave 100"])
  ensure
    bridge.try &.shutdown!
  end

  it "turns the other program's switch off when one starts" do
    bridge, fake = kitchen
    oven = bridge.ovens.first
    fake.snapshot = status("Run", power: true)

    slide(bridge, PREHEAT, Oven.percent_to_level(80))
    turn(bridge, PREHEAT, true)
    oven.process
    slide(bridge, MICROWAVE, 254_u8)
    turn(bridge, MICROWAVE, true)
    oven.process

    switch(bridge, PREHEAT).on?.should be_false
    switch(bridge, MICROWAVE).on?.should be_true
    # the preheat switch going off isn't a request to stop the microwave
    fake.calls.should eq(["preheat 180", "microwave 100"])
  ensure
    bridge.try &.shutdown!
  end

  it "does nothing at 0%" do
    bridge, fake = kitchen
    slide(bridge, PREHEAT, 1_u8)
    turn(bridge, PREHEAT, true)
    slide(bridge, MICROWAVE, 1_u8)
    turn(bridge, MICROWAVE, true)
    bridge.ovens.first.process

    fake.calls.should be_empty
    switch(bridge, MICROWAVE).on?.should be_false
    switch(bridge, PREHEAT).on?.should be_false
  ensure
    bridge.try &.shutdown!
  end

  it "shows the oven's status without sending it back as requests" do
    fake = FakeOven.new
    fake.snapshot = status("Run", door: "Open", temperature: 182, power: true)
    bridge, _ = kitchen(fake)

    oven_endpoint(bridge).get_cluster!(Info).reachable?.should be_true
    control(bridge, "Cavity Temp").get_cluster!(Temperature).measured_value.should eq(18_200_i16)
    # a contact sensor is true when closed: the door is open and a program runs
    control(bridge, "Door State").get_cluster!(BooleanState).state_value?.should be_false
    control(bridge, "Operation State").get_cluster!(BooleanState).state_value?.should be_false
    switch(bridge, "Power").on?.should be_true
    switch(bridge, "Pause / Resume").on?.should be_true

    bridge.ovens.first.process
    fake.calls.should be_empty
  ensure
    bridge.try &.shutdown!
  end

  it "powers the oven on and off" do
    bridge, fake = kitchen
    oven = bridge.ovens.first

    turn(bridge, "Power", true)
    fake.snapshot = status(power: true)
    oven.process
    turn(bridge, "Power", false)
    fake.snapshot = status
    oven.process

    fake.calls.should eq(["power on", "power off"])
  ensure
    bridge.try &.shutdown!
  end

  it "pauses a running program and resumes a paused one" do
    fake = FakeOven.new
    fake.snapshot = status("Run", power: true)
    bridge, _ = kitchen(fake)
    oven = bridge.ovens.first

    turn(bridge, "Pause / Resume", false)
    fake.snapshot = status("Pause", power: true)
    oven.process
    fake.calls.should eq(["pause"])
    switch(bridge, "Pause / Resume").on?.should be_false

    turn(bridge, "Pause / Resume", true)
    fake.snapshot = status("Run", power: true)
    oven.process
    fake.calls.should eq(["pause", "resume"])
  ensure
    bridge.try &.shutdown!
  end

  it "puts the pause switch back when there's nothing to pause or resume" do
    bridge, fake = kitchen
    turn(bridge, "Pause / Resume", true)
    switch(bridge, "Pause / Resume").on?.should be_false
    bridge.ovens.first.process
    fake.calls.should be_empty
  ensure
    bridge.try &.shutdown!
  end

  it "resets the sliders and switches when a program ends" do
    bridge, fake = kitchen
    oven = bridge.ovens.first

    slide(bridge, MICROWAVE, 200_u8)
    turn(bridge, MICROWAVE, true)
    fake.snapshot = status("Run", power: true)
    oven.process
    switch(bridge, MICROWAVE).on?.should be_true

    fake.snapshot = status("Finished", temperature: 80)
    oven.process
    control(bridge, "Operation State").get_cluster!(BooleanState).state_value?.should be_true
    switch(bridge, MICROWAVE).on?.should be_false
    slider(bridge, MICROWAVE).current_level.should eq(1_u8)
    slider(bridge, PREHEAT).current_level.should eq(1_u8)
    # the reset isn't a request to stop
    fake.calls.should eq(["microwave 79"])
  ensure
    bridge.try &.shutdown!
  end

  it "turns a program's switch back off when the oven refuses to start it" do
    fake = FakeOven.new
    fake.rejects << "microwave"
    bridge, _ = kitchen(fake)

    slide(bridge, MICROWAVE, 254_u8)
    turn(bridge, MICROWAVE, true)
    bridge.ovens.first.process.should be_true

    switch(bridge, MICROWAVE).on?.should be_false
    oven_endpoint(bridge).get_cluster!(Info).reachable?.should be_true
  ensure
    bridge.try &.shutdown!
  end

  it "doesn't show an old status over a change that's waiting to be sent" do
    bridge, fake = kitchen
    oven = bridge.ovens.first
    # the request arrives while the status, which still has the power off, is read
    fake.during_status = -> { turn(bridge, "Power", true) }
    oven.process
    switch(bridge, "Power").on?.should be_true
    fake.calls.should be_empty

    fake.during_status = nil
    fake.snapshot = status(power: true)
    oven.process
    fake.calls.should eq(["power on"])
    switch(bridge, "Power").on?.should be_true
  ensure
    bridge.try &.shutdown!
  end

  it "answers Matter requests while the oven is slow to answer" do
    bridge, fake = kitchen
    oven = bridge.ovens.first
    reading = Channel(Nil).new
    release = Channel(Nil).new
    fake.during_status = -> do
      reading.send(nil)
      release.receive
    end

    done = Channel(Bool).new
    spawn { done.send(oven.process) }
    reading.receive
    # the worker is waiting on the oven, and mustn't hold the protocol lock
    turn(bridge, "Power", true)
    fake.during_status = nil
    release.send(nil)
    done.receive.should be_true

    oven.process
    fake.calls.should eq(["power on"])
  ensure
    bridge.try &.shutdown!
  end

  it "shows an oven as not responding after three failures, and drops requests until it's back" do
    bridge, fake = kitchen
    oven = bridge.ovens.first
    info = oven_endpoint(bridge).get_cluster!(Info)
    fake.offline = true

    oven.process.should be_false
    oven.process.should be_false
    info.reachable?.should be_true
    oven.process.should be_false
    info.reachable?.should be_false

    slide(bridge, MICROWAVE, 254_u8)
    turn(bridge, MICROWAVE, true)
    turn(bridge, "Power", true)
    switch(bridge, MICROWAVE).on?.should be_false
    switch(bridge, "Power").on?.should be_false

    fake.offline = false
    oven.process.should be_true
    info.reachable?.should be_true
    fake.connects.should eq(2)
    # what was asked for while it was away is never sent late
    fake.calls.should be_empty
  ensure
    bridge.try &.shutdown!
  end

  it "drops requests that were waiting when the oven stopped answering" do
    bridge, fake = kitchen
    oven = bridge.ovens.first
    slide(bridge, MICROWAVE, 254_u8)
    turn(bridge, MICROWAVE, true)
    fake.offline = true
    oven.process.should be_false
    switch(bridge, MICROWAVE).on?.should be_false

    fake.offline = false
    oven.process.should be_true
    fake.calls.should be_empty
  ensure
    bridge.try &.shutdown!
  end

  it "keeps trying an oven whose profile files are missing" do
    connector = ->(oven : HomeconnectOven::OvenConfig) do
      HomeconnectOven::Controller.new(oven, "#{__DIR__}/no-profiles").as(HomeconnectOven::Controller::Control)
    end
    bridge = Bridge.new(config_for(KITCHEN), Matter::Storage::Memory.new, connector, port: 0,
      ip_addresses: [Socket::IPAddress.new("127.0.0.1", 0)])

    bridge.ovens.first.process.should be_false
    oven_endpoint(bridge).get_cluster!(Info).reachable?.should be_false
  ensure
    bridge.try &.shutdown!
  end

  it "keeps each oven's endpoints when the configuration is reordered or renamed" do
    storage = Matter::Storage::Memory.new
    first = bridge_for(config_for(KITCHEN, GARAGE), storage: storage)
    first.record_structure.should be_false
    kitchen_ids = [oven_endpoint(first).number] + oven_endpoint(first).descriptor.parts_list.sort
    power = control(first, "Power", "Garage Oven").number
    first.shutdown!

    second = bridge_for(config_for(GARAGE, KITCHEN.merge({name: "Main Oven", host: "192.0.2.20"})), storage: storage)
    renamed = oven_endpoint(second, "Main Oven")
    ([renamed.number] + renamed.descriptor.parts_list.sort).should eq(kitchen_ids)
    control(second, "Power", "Garage Oven").number.should eq(power)
    second.endpoint_ids.sort.should eq((1_u16..17_u16).to_a)
    # the same endpoints, so controllers have nothing to read again
    second.record_structure.should be_false
  ensure
    second.try &.shutdown!
  end

  it "removes an oven that left the configuration and never reuses its endpoints" do
    storage = Matter::Storage::Memory.new
    first = bridge_for(config_for(KITCHEN, GARAGE), storage: storage)
    first.record_structure
    first.shutdown!

    second = bridge_for(config_for(GARAGE), storage: storage)
    second.endpoint_ids.sort.should eq([1_u16] + (10_u16..17_u16).to_a)
    second.record_structure.should be_true
    second.shutdown!

    third = bridge_for(config_for(GARAGE, KITCHEN), storage: storage)
    oven_endpoint(third).number.should eq(18_u16)
    oven_endpoint(third).descriptor.parts_list.sort.should eq((19_u16..25_u16).to_a)
    third.record_structure.should be_true
  ensure
    third.try &.shutdown!
  end
end

describe HomeconnectOven::Oven do
  it "maps slider levels to percentages and back" do
    Oven.level_to_percent(1_u8).should eq(0)
    Oven.level_to_percent(254_u8).should eq(100)
    Oven.level_to_percent(128_u8).should eq(50)
    Oven.percent_to_level(0).should eq(1_u8)
    Oven.percent_to_level(100).should eq(254_u8)
    (0..100).each { |percent| Oven.level_to_percent(Oven.percent_to_level(percent)).should eq(percent) }
  end
end

describe HomeconnectOven::Controller do
  it "names the profile file that's missing" do
    config = config_for(KITCHEN).ovens.first
    expect_raises(HomeconnectOven::Controller::ProfileError, /kitchen_DeviceDescription\.xml is missing/) do
      HomeconnectOven::Controller.new(config, "#{__DIR__}/no-profiles")
    end
  end

  describe HomeconnectOven::Controller::Snapshot do
    it "reads the operation state" do
      status("Run").operation_running?.should be_true
      status("Pause").operation_paused?.should be_true
      status("Pause").operation_active?.should be_true
      status("Finished").operation_active?.should be_false
      status("Ready").operation_active?.should be_false
    end
  end
end
