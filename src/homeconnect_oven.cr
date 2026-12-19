require "log"
require "yaml"
require "digest/sha256"
require "matter"
require "homeconnect_local"

module HomeconnectOven
  Log = ::Log.for("homeconnect_oven")

  VERSION = {{ `shards version "#{__DIR__}"`.chomp.stringify }}

  # Matter's SoftwareVersion: 1.4.2 is 1_004_002, so every release increases it
  SOFTWARE_VERSION = VERSION.split('.').first(3).map(&.to_u32).reduce(0_u32) { |total, part| total * 1000 + part }
end

require "./homeconnect_oven/config"
require "./homeconnect_oven/controller"
require "./homeconnect_oven/oven"
require "./homeconnect_oven/bridge"
