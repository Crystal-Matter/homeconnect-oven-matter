module HomeconnectOven
  # One oven: a bridged Matter device whose controls are the endpoints under it.
  #
  # Matter requests only record what's wanted, under the protocol lock. The
  # oven's worker fiber then talks to the oven, because a request to it can
  # take seconds and would hold up every other Matter request.
  class Oven
    private alias Info = Matter::Cluster::BridgedDeviceBasicInformation
    private alias OnOff = Matter::Cluster::OnOff
    private alias LevelControl = Matter::Cluster::LevelControl
    private alias Control = Controller::Control
    private alias Snapshot = Controller::Snapshot

    LEVEL_MIN =   1_u8
    LEVEL_MAX = 254_u8

    # The cavity temperature range the sensor reports, in hundredths of a degree
    CAVITY_TEMPERATURE_MIN       =      0_i16
    CAVITY_TEMPERATURE_MAX       = 30_000_i16
    CAVITY_TEMPERATURE_TOLERANCE =     50_u16
    CENTI_DEGREES_PER_DEGREE     =        100

    # The preheat slider maps onto 100..200 C, so 0% is 100 C
    PREHEAT_CELSIUS_BASE = 100
    # A 0% microwave slider leaves the timer at the shortest run the oven accepts
    MICROWAVE_SECONDS_MIN = 1

    DEFAULT_MICROWAVE_SECONDS =  60
    DEFAULT_PREHEAT_CELSIUS   = 180

    # How long to wait before connecting again after the oven stops answering
    RETRY = 5.seconds
    # Failed passes in a row before home apps show the oven as not responding
    FAILURES_UNTIL_UNREACHABLE = 3
    # Requests waiting for the worker. More than this means it's stuck.
    MAX_QUEUED = 16
    # How long shutdown waits for a request to the oven to finish
    STOP_TIMEOUT = 2.seconds

    enum Action
      Microwave
      Preheat
      Stop
      Power
      Pause
      Resume
    end

    # Something to ask of the oven: seconds for the microwave, degrees for
    # preheating and 1 or 0 for the power
    record Command, action : Action, value : Int32 = 0 do
      def to_s(io : IO) : Nil
        io << action.to_s.downcase
        io << ' ' << value if action.microwave? || action.preheat? || action.power?
      end
    end

    # The clusters of an oven's endpoints
    record Controls,
      info : Info,
      microwave : OnOff,
      microwave_level : LevelControl,
      preheat : OnOff,
      preheat_level : LevelControl,
      cavity : Matter::Cluster::TemperatureMeasurement,
      door : Matter::Cluster::BooleanState,
      operation : Matter::Cluster::BooleanState,
      power : OnOff,
      pause : OnOff

    def self.level_to_percent(level : UInt8) : Int32
      span = LEVEL_MAX.to_i - LEVEL_MIN.to_i
      offset = level.clamp(LEVEL_MIN, LEVEL_MAX).to_i - LEVEL_MIN.to_i
      (offset * 100 + span // 2) // span
    end

    def self.percent_to_level(percent : Int32) : UInt8
      span = LEVEL_MAX.to_i - LEVEL_MIN.to_i
      (LEVEL_MIN.to_i + (percent.clamp(0, 100) * span + 50) // 100).to_u8
    end

    getter config : OvenConfig

    @control : Control?
    @connected = false
    @failures = 0
    @failure : String?

    # Everything below is read and changed under the protocol lock
    @queue = [] of Command
    @snapshot : Snapshot?
    # Whether a program was running at the last status shown, nil before the first
    @active : Bool?
    @online = false
    @publishing = false
    @microwave_seconds = DEFAULT_MICROWAVE_SECONDS
    @preheat_celsius = DEFAULT_PREHEAT_CELSIUS

    @wake = Channel(Nil).new(1)
    @stopping = Channel(Nil).new
    @worker_done : Channel(Nil)?

    def initialize(@config : OvenConfig, @controls : Controls, @device : Bridge,
                   @connector : OvenConfig -> Control, @retry : Time::Span = RETRY)
      @controls.info.node_label = @config.name
      @controls.info.reachable = false

      @controls.microwave.on_state_changed { |state| microwave_switched(state) unless @publishing }
      @controls.microwave_level.on_level_changed { |_, level| microwave_level_changed(level) unless @publishing }
      @controls.preheat.on_state_changed { |state| preheat_switched(state) unless @publishing }
      @controls.preheat_level.on_level_changed { |_, level| preheat_level_changed(level) unless @publishing }
      @controls.power.on_state_changed { |state| request(Command.new(:power, state ? 1 : 0)) unless @publishing }
      @controls.pause.on_state_changed { |state| pause_switched(state) unless @publishing }
    end

    def description : String
      @config.description
    end

    # Starts the worker that talks to the oven
    def start : Nil
      done = Channel(Nil).new
      @worker_done = done
      spawn(name: "oven #{@config.id}") do
        work
      ensure
        done.close
      end
    end

    def stop : Nil
      return if @stopping.closed?

      @stopping.close
      if done = @worker_done
        select
        when done.receive?
        when timeout(STOP_TIMEOUT)
        end
      end
      disconnect
    end

    # One pass of the worker: connects if the oven isn't connected, sends what
    # was asked for, then reads the oven's status. Returns whether the oven
    # answered. Run without the protocol lock.
    def process : Bool
      commands = @device.with_protocol_lock do
        taken = @queue.dup
        @queue.clear
        taken
      end

      control = connect
      commands.each { |command| execute(control, command) }
      snapshot = control.status_snapshot
      @device.with_protocol_lock { answered(snapshot) }
      true
    rescue error
      failed(error)
      false
    end

    private def work : Nil
      until @stopping.closed?
        answered = process
        select
        when @stopping.receive?
          break
        when @wake.receive
        when timeout(answered ? @config.poll_interval.seconds : @retry)
        end
      end
    end

    # The controller is built here and not when the bridge starts, so an oven
    # whose profile files are missing is retried once they're there.
    private def connect : Control
      control = @control ||= @connector.call(@config)
      unless @connected
        control.connect
        @connected = true
      end
      control
    end

    private def disconnect : Nil
      @connected = false
      @control.try(&.close)
    rescue error
      Log.debug(exception: error) { "Oven #{description} didn't close cleanly" }
    end

    private def execute(control : Control, command : Command) : Nil
      Log.info { "Oven #{description} #{command}" }
      case command.action
      in .microwave? then control.microwave(command.value)
      in .preheat?   then control.preheat(command.value)
      in .stop?      then control.stop
      in .power?     then control.power(command.value > 0)
      in .pause?     then control.pause
      in .resume?    then control.resume
      end
    rescue error
      # the status read after this shows whether the oven is still there
      Log.warn { "Oven #{description} #{command} failed. #{error.message || error.class.name}" }
      @device.with_protocol_lock do
        show(@controls.microwave, false) if command.action.microwave?
        show(@controls.preheat, false) if command.action.preheat?
      end
    end

    # Call under the protocol lock
    private def answered(snapshot : Snapshot) : Nil
      @snapshot = snapshot
      @online = true
      @controls.info.reachable = true unless @controls.info.reachable?
      if @failure
        Log.info { "Oven #{description} is responding again" }
      elsif @failures.zero? && @active.nil?
        Log.info { "Oven #{description} connected at #{@config.host}" }
      end
      @failures = 0
      @failure = nil

      # something was asked for while the status was read, so it's already
      # out of date. The pass that sends the request reads it again.
      publish(snapshot) if @queue.empty?
    end

    private def failed(error : Exception) : Nil
      disconnect
      @failures += 1
      @device.with_protocol_lock do
        @online = false
        @queue.clear
        @controls.info.reachable = false if @failures >= FAILURES_UNTIL_UNREACHABLE && @controls.info.reachable?
        restore
      end

      message = error.message || error.class.name
      if message != @failure
        Log.warn { "Oven #{description} isn't responding. #{message}. Trying again every #{@retry.total_seconds.to_i} seconds" }
        @failure = message
      end
    end

    # Shows the oven's status. Call under the protocol lock.
    private def publish(snapshot : Snapshot) : Nil
      finished = @active != false && !snapshot.operation_active?
      @active = snapshot.operation_active?

      publishing do
        temperature = snapshot.cavity_temperature_celsius
        @controls.cavity.update_temperature(temperature.try { |degrees| (degrees * CENTI_DEGREES_PER_DEGREE).to_i16 })

        # A contact sensor's state is true when closed, which home apps show
        # as the quiet state: the door shut, nothing running
        @controls.door.update_state(!snapshot.door_open?)
        @controls.operation.update_state(!snapshot.operation_active?)
        @controls.power.on = snapshot.power_on?
        @controls.pause.on = snapshot.operation_running?
        reset_programs if finished
      end
    end

    # Both sliders go back to 0% once a program ends, ready to be set again
    private def reset_programs : Nil
      @microwave_seconds = MICROWAVE_SECONDS_MIN
      @preheat_celsius = PREHEAT_CELSIUS_BASE
      @controls.microwave.on = false
      @controls.preheat.on = false
      @controls.microwave_level.level = LEVEL_MIN
      @controls.preheat_level.level = LEVEL_MIN
    end

    # Drops what was wanted and shows what's known of the oven
    private def restore : Nil
      snapshot = @snapshot
      publishing do
        unless snapshot.try(&.operation_active?)
          @controls.microwave.on = false
          @controls.preheat.on = false
        end
        @controls.power.on = snapshot.try(&.power_on?) || false
        @controls.pause.on = snapshot.try(&.operation_running?) || false
      end
    end

    private def show(switch : OnOff, on : Bool) : Nil
      publishing { switch.on = on }
    end

    # Attribute changes made here aren't requests for the oven
    private def publishing(&) : Nil
      was = @publishing
      @publishing = true
      yield
    ensure
      @publishing = was || false
    end

    private def microwave_switched(on : Bool) : Nil
      return request(Command.new(:stop)) unless on

      # 0% is no run time, so the switch goes back off
      return show(@controls.microwave, false) if Oven.level_to_percent(@controls.microwave_level.current_level || LEVEL_MIN) <= 0

      show(@controls.preheat, false)
      request(Command.new(:microwave, @microwave_seconds))
    end

    private def microwave_level_changed(level : UInt8) : Nil
      percent = Oven.level_to_percent(level)
      @microwave_seconds = percent.clamp(MICROWAVE_SECONDS_MIN, 100)
      request(Command.new(:microwave, @microwave_seconds)) if percent > 0 && @controls.microwave.on?
    end

    private def preheat_switched(on : Bool) : Nil
      return request(Command.new(:stop)) unless on
      return show(@controls.preheat, false) if Oven.level_to_percent(@controls.preheat_level.current_level || LEVEL_MIN) <= 0

      show(@controls.microwave, false)
      request(Command.new(:preheat, @preheat_celsius))
    end

    private def preheat_level_changed(level : UInt8) : Nil
      percent = Oven.level_to_percent(level)
      @preheat_celsius = PREHEAT_CELSIUS_BASE + percent
      return unless @controls.preheat.on?

      if percent > 0
        request(Command.new(:preheat, @preheat_celsius))
      else
        show(@controls.preheat, false)
      end
    end

    # The switch is on while a program runs: off pauses it and on resumes it
    private def pause_switched(on : Bool) : Nil
      snapshot = @snapshot
      if on && snapshot.try(&.operation_paused?)
        request(Command.new(:resume))
      elsif !on && snapshot.try(&.operation_running?)
        request(Command.new(:pause))
      else
        # nothing to pause or resume
        show(@controls.pause, snapshot.try(&.operation_running?) || false)
      end
    end

    # Queues a request for the worker. False when it's dropped, because the
    # oven isn't responding. Called under the protocol lock.
    private def request(command : Command) : Bool
      unless @online
        Log.warn { "Oven #{description} isn't responding, #{command} wasn't sent" }
        restore
        return false
      end

      # a newer run time or temperature replaces one that hasn't been sent
      if (last = @queue.last?) && last.action == command.action && (command.action.microwave? || command.action.preheat?)
        @queue.pop
      end
      if @queue.size >= MAX_QUEUED
        Log.warn { "Oven #{description} has too many requests waiting, #{command} wasn't sent" }
        restore
        return false
      end

      @queue << command
      select
      when @wake.send(nil)
      else
      end
      true
    end
  end
end
