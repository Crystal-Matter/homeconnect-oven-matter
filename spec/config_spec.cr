require "./spec_helper"
require "json"

private def parse(yaml : String) : HomeconnectOven::Config
  HomeconnectOven::Config.parse(yaml)
end

private def oven(**changes) : String
  entry = {id: "kitchen", name: "Oven", host: "192.0.2.10", key: "c3BlYy1rZXktbm90LXJlYWw",
           device_description: "oven_DeviceDescription.xml", feature_mapping: "oven_FeatureMapping.xml"}
  {oven: [entry.merge(changes)]}.to_json
end

describe HomeconnectOven::Config do
  it "parses the example configuration" do
    config = parse(File.read("#{__DIR__}/../config.example.yaml"))
    config.ovens.map(&.id).should eq(["kitchen"])
    config.ovens.first.host.should eq("192.0.2.10")
  end

  it "keeps the example within the schema's required fields" do
    schema = JSON.parse(File.read("#{__DIR__}/../config.schema.json"))
    required = schema["properties"]["oven"]["items"]["required"].as_a.map(&.as_s)
    example = YAML.parse(File.read("#{__DIR__}/../config.example.yaml"))["oven"][0].as_h.keys.map(&.as_s)
    (required - example).should be_empty
  end

  it "defaults the poll interval and derives a stable unique ID from the oven's ID" do
    entry = parse(oven).ovens.first
    entry.poll_interval.should eq(5)
    entry.unique_id.size.should eq(32)
    parse(oven(name: "Renamed", host: "192.0.2.99")).ovens.first.unique_id.should eq(entry.unique_id)
    parse(oven(id: "other")).ovens.first.unique_id.should_not eq(entry.unique_id)
  end

  it "rejects unknown keys" do
    expect_raises(ArgumentError, /Invalid configuration/) { parse(oven(cipher: "PSK")) }
  end

  it "rejects an empty list" do
    expect_raises(ArgumentError, "oven must list at least one oven") { parse({oven: [] of String}.to_json) }
  end

  it "validates each field, naming the entry" do
    expect_raises(ArgumentError, /oven\[0\]\.id must be/) { parse(oven(id: "Kitchen Oven")) }
    expect_raises(ArgumentError, /oven\[0\]\.name must be/) { parse(oven(name: " ")) }
    expect_raises(ArgumentError, /oven\[0\]\.name must be/) { parse(oven(name: "x" * 33)) }
    expect_raises(ArgumentError, /oven\[0\]\.host must be/) { parse(oven(host: "https://192.0.2.10/")) }
    expect_raises(ArgumentError, /oven\[0\]\.key must be/) { parse(oven(key: "not a key")) }
    expect_raises(ArgumentError, /oven\[0\]\.poll_interval must be/) { parse(oven(poll_interval: 0)) }
  end

  it "takes file names, never paths" do
    expect_raises(ArgumentError, /oven\[0\]\.device_description must be the name of a file/) do
      parse(oven(device_description: "../secrets.xml"))
    end
    expect_raises(ArgumentError, /oven\[0\]\.feature_mapping must be the name of a file/) do
      parse(oven(feature_mapping: "/etc/passwd"))
    end
  end

  it "rejects an oven configured twice" do
    first = {id: "kitchen", name: "Oven", host: "192.0.2.10", key: "abc",
             device_description: "a.xml", feature_mapping: "b.xml"}
    expect_raises(ArgumentError, /oven\[1\]\.id "kitchen" is already configured/) do
      parse({oven: [first, first.merge({host: "192.0.2.11"})]}.to_json)
    end
    expect_raises(ArgumentError, /oven\[1\]\.host "192.0.2.10" is already configured/) do
      parse({oven: [first, first.merge({id: "garage"})]}.to_json)
    end
  end
end
