require "spec"
require "file_utils"
require "random/secure"
require "../src/garnet-content"

private alias Content = Garnet::Content

private FIELDS = [
  Content::SettingField.new("scale", :integer, JSON::Any.new(1_i64), label: "Scale", minimum: 1.0, maximum: 4.0),
  Content::SettingField.new("mode", :choice, JSON::Any.new("plain"), options: ["plain", "shout"]),
  Content::SettingField.new("trim", :boolean, JSON::Any.new(false)),
]

# Repeats the source *scale* times, shouting it when asked.
private def text_importer(counter : Array(Int32))
  Content::LoaderImporter(String).new("words", [".words"], settings_fields: FIELDS) do |source, settings|
    counter << 1
    text = source.open(&.gets_to_end)
    text = text.strip if settings["trim"].as_bool
    text = text.upcase if settings["mode"].as_s == "shout"
    text * settings["scale"].as_i
  end
end

private def with_database(&)
  root = File.join(Dir.tempdir, "garnet-settings-#{Random::Secure.hex(6)}")
  Dir.mkdir_p(root)
  File.write(File.join(root, "hello.words"), "hi")
  yield root
ensure
  FileUtils.rm_rf(root) if root
end

describe Content::SettingField do
  it "checks values against the field's kind, range and options" do
    FIELDS[0].check(JSON::Any.new(3_i64)).should eq(JSON::Any.new(3_i64))
    expect_raises(ArgumentError, /at most 4/) { FIELDS[0].check(JSON::Any.new(9_i64)) }
    expect_raises(ArgumentError, /whole number/) { FIELDS[0].check(JSON::Any.new(1.5)) }
    expect_raises(ArgumentError, /one of plain, shout/) { FIELDS[1].check(JSON::Any.new("whisper")) }
    expect_raises(ArgumentError, /true or false/) { FIELDS[2].check(JSON::Any.new("yes")) }
    expect_raises(ArgumentError, /needs options/) { Content::SettingField.new("x", :choice, JSON::Any.new("a")) }
    expect_raises(ArgumentError, /Unknown setting kind/) { Content::SettingField.new("x", :color, JSON::Any.new("a")) }
  end
end

describe "import settings" do
  it "writes field defaults to new sidecars and fills missing settings" do
    importer = text_importer([] of Int32)
    importer.default_settings.should eq(JSON.parse(%({"scale":1,"mode":"plain","trim":false})))
    importer.validate_settings(JSON.parse(%({"mode":"shout"}))).should eq(JSON.parse(%({"scale":1,"mode":"shout","trim":false})))
    expect_raises(ArgumentError, /Unknown import setting size/) { importer.validate_settings(JSON.parse(%({"size":2}))) }
    plain = Content::LoaderImporter(String).new("raw", [".raw"]) { |source, _settings| source.open(&.gets_to_end) }
    plain.default_settings.should eq(JSON.parse("{}"))
    plain.validate_settings(JSON.parse(%({"any":1}))).should eq(JSON.parse(%({"any":1})))
  end

  it "reimports an asset when its settings change, and on request" do
    with_database do |root|
      imports = [] of Int32
      database = Content::AssetDatabase.new(root)
      importer = text_importer(imports)
      database.register(importer)
      # Loader importers copy the source; settings apply when the asset loads.
      loaded = ->(reference : String) { importer.load(database.import(reference), database.settings(reference)) }
      database.scan
      entry = database.entries.first
      database.settings(entry.reference).should eq(JSON.parse(%({"scale":1,"mode":"plain","trim":false})))
      database.import(entry.reference).open(&.gets_to_end).should eq("hi")
      database.import(entry.reference)
      imports.size.should eq(1)
      loaded.call(entry.reference).should eq("hi")
      imports.size.should eq(2)

      database.update(entry.reference, settings: JSON.parse(%({"scale":2,"mode":"shout"})))
      changes = database.scan
      changes.map(&.kind.modified?).should eq([true])
      # New settings miss the cache, so the asset is imported again.
      database.import(entry.reference)
      imports.size.should eq(3)
      loaded.call(entry.reference).should eq("HIHI")

      database.reimport(entry.reference)
      imports.size.should eq(5)

      expect_raises(Content::AssetError, /at most 4/) do
        database.update(entry.reference, settings: JSON.parse(%({"scale":8})))
      end
    end
  end
end
