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
  it "keeps only settings that differ from the defaults and fills the defaults for imports" do
    importer = text_importer([] of Int32)
    importer.default_settings.should eq(JSON.parse(%({"scale":1,"mode":"plain","trim":false})))
    importer.validate_settings(JSON.parse(%({"mode":"shout"}))).should eq(JSON.parse(%({"mode":"shout"})))
    # A value equal to its default, even written as 1.0, is dropped.
    importer.validate_settings(JSON.parse(%({"mode":"plain","scale":1.0,"trim":true}))).should eq(JSON.parse(%({"trim":true})))
    importer.default_keys(JSON.parse(%({"mode":"plain","scale":2,"trim":false}))).should eq(["mode", "trim"])
    importer.complete_settings(JSON.parse(%({"mode":"shout"}))).should eq(JSON.parse(%({"scale":1,"mode":"shout","trim":false})))
    # Overrides stay, even when they equal a default.
    importer.validate_settings(JSON.parse(%({"platforms":{"ios":{"mode":"plain"},"gl":{}}}))).should eq(JSON.parse(%({"platforms":{"ios":{"mode":"plain"},"gl":{}}})))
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
      # New sidecars hold no settings: the defaults apply.
      database.settings(entry.reference).should eq(JSON.parse("{}"))
      database.effective_settings(entry.reference).should eq(JSON.parse(%({"scale":1,"mode":"plain","trim":false})))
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

  it "checks per-platform overrides and resolves them for the database's platforms" do
    importer = text_importer([] of Int32)
    settings = importer.validate_settings(JSON.parse(%({"mode":"shout","platforms":{"ios":{"scale":2},"metal":{"scale":3}}})))
    settings["platforms"].should eq(JSON.parse(%({"ios":{"scale":2},"metal":{"scale":3}})))
    expect_raises(ArgumentError, /Unknown import setting size for words on ios/) do
      importer.validate_settings(JSON.parse(%({"platforms":{"ios":{"size":2}}})))
    end
    expect_raises(ArgumentError, /at most 4/) { importer.validate_settings(JSON.parse(%({"platforms":{"ios":{"scale":9}}}))) }
    expect_raises(ArgumentError, /must be a JSON object/) { importer.validate_settings(JSON.parse(%({"platforms":{"ios":1}}))) }

    Content::Importer.resolve_settings(settings, [] of String).should eq(JSON.parse(%({"mode":"shout"})))
    Content::Importer.resolve_settings(settings, ["desktop", "metal"])["scale"].should eq(JSON::Any.new(3_i64))
    Content::Importer.resolve_settings(settings, ["metal", "ios"])["scale"].should eq(JSON::Any.new(2_i64))

    with_database do |root|
      imports = [] of Int32
      database = Content::AssetDatabase.new(root, platforms: ["ios"])
      importer = text_importer(imports)
      database.register(importer)
      database.scan
      reference = database.entries.first.reference
      database.update(reference, settings: JSON.parse(%({"mode":"shout","platforms":{"ios":{"scale":2}}})))
      database.scan
      database.effective_settings(reference)["scale"].should eq(JSON::Any.new(2_i64))
      database.settings(reference)["platforms"]["ios"]["scale"].should eq(JSON::Any.new(2_i64))
      importer.load(database.import(reference), database.effective_settings(reference)).should eq("HIHI")
      ios_key = database.cache.key(database.entries.first.revision, database.effective_settings(reference), importer)
      database.platforms = ["desktop"]
      importer.load(database.import(reference), database.effective_settings(reference)).should eq("HI")
      database.cache.key(database.entries.first.revision, database.effective_settings(reference), importer).should_not eq(ios_key)
    end
  end

  it "mixes an importer's cache salt into artifact keys" do
    salted = SaltedImporter.new
    plain = Content::ArtifactCache.new(Dir.tempdir)
    first = plain.key("abc", JSON.parse("{}"), salted)
    salted.salt = "encoder-2"
    plain.key("abc", JSON.parse("{}"), salted).should_not eq(first)
    salted.salt = ""
    plain.key("abc", JSON.parse("{}"), salted).should eq(first)
  end

  it "stages every asset's artifact at its path, outside the asset root" do
    with_database do |root|
      File.write(File.join(root, "notes.md"), "untracked")
      Dir.mkdir_p(File.join(root, "deep"))
      File.write(File.join(root, "deep", "more.words"), "yo")
      database = Content::AssetDatabase.new(root)
      database.register(UpperImporter.new)
      database.scan
      destination = File.join(Dir.tempdir, "garnet-stage-#{Random::Secure.hex(6)}")
      begin
        manifest = database.stage(destination)
        File.read(File.join(destination, "hello.words")).should eq("HI")
        File.read(File.join(destination, "deep", "more.words")).should eq("YO")
        File.exists?(File.join(destination, "notes.md")).should be_false
        File.exists?(File.join(destination, "hello.words.garnet.json")).should be_false
        manifest.assets.map(&.path).sort!.should eq(["deep/more.words", "hello.words"])
        manifest.assets.each do |asset|
          asset.sha256.should eq(Content::FileSource.new(File.join(destination, asset.path)).revision)
          asset.kind.should eq("words")
        end
        expect_raises(Content::AssetError, /inside the asset root/) { database.stage(File.join(root, "build")) }
        expect_raises(Content::AssetError, /inside the asset root/) { database.stage(root) }
        # A sibling whose name merely starts with the root's is outside it.
        database.stage("#{root}-sibling").assets.size.should eq(2)
      ensure
        FileUtils.rm_rf(destination)
        FileUtils.rm_rf("#{root}-sibling")
      end
    end
  end
end

# An importer whose cache salt tests can change.
private class SaltedImporter < Content::Importer
  property salt = ""

  def kind : String
    "salted"
  end

  def cache_salt(settings : JSON::Any) : String
    salt
  end
end

# Upper-cases `.words` sources into their artifacts.
private class UpperImporter < Content::Importer
  def kind : String
    "words"
  end

  def extensions : Array(String)
    [".words"]
  end

  def import(source : Content::Source, settings : JSON::Any, output : IO) : Nil
    output << source.open(&.gets_to_end).upcase
  end
end
