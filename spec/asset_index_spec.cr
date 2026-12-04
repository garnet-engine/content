require "spec"
require "file_utils"
require "random/secure"
require "../src/garnet-content"

# Text whose lines starting with "@" name other assets; counts how often
# it was asked for dependencies.
private class CountingImporter < Garnet::Content::Importer
  getter scans = 0
  getter version : Int32

  def initialize(@version : Int32 = 1)
  end

  def kind : String
    "counted"
  end

  def extensions : Array(String)
    [".txt"]
  end

  def dependencies(source : Garnet::Content::Source, settings : JSON::Any) : Array(String)
    @scans += 1
    source.open(&.gets_to_end).lines.select(&.starts_with?('@')).map(&.lchop('@').strip)
  end
end

private def with_index_project(&)
  root = File.join(Dir.tempdir, "garnet-index-#{Random::Secure.hex(6)}")
  Dir.mkdir_p(File.join(root, "a"))
  File.write(File.join(root, "a", "one.txt"), "@a/two.txt\n")
  File.write(File.join(root, "a", "two.txt"), "two")
  yield root
ensure
  FileUtils.rm_r(root) if root && Dir.exists?(root)
end

private def open_database(root : String, importer : CountingImporter, **options) : Garnet::Content::AssetDatabase
  database = Garnet::Content::AssetDatabase.new(root, **options, cache: File.join(root, ".garnet", "artifacts"))
  database.register(importer)
  database
end

describe "Garnet::Content::AssetDatabase persistent index" do
  it "reuses what the last scan learned instead of rereading unchanged assets" do
    with_index_project do |root|
      first = CountingImporter.new
      database = open_database(root, first)
      database.scan.size.should eq(2)
      first.scans.should eq(2)
      index = database.index_path || fail "no index"
      index.should eq(File.join(root, ".garnet", "asset-index.json"))
      File.file?(index).should be_true

      second = CountingImporter.new
      reopened = open_database(root, second)
      reopened.scan.map(&.kind).should eq([Garnet::Content::AssetDatabase::ChangeKind::Added] * 2)
      second.scans.should eq(0)
      one = reopened.entry("a/one.txt")
      one.guid.should eq(database.entry("a/one.txt").guid)
      one.dependencies.should eq([reopened.entry("a/two.txt").guid])
      one.revision.should eq(database.entry("a/one.txt").revision)
    end
  end

  it "never brings back from the index a file an ignore predicate now claims" do
    with_index_project do |root|
      open_database(root, CountingImporter.new).scan.size.should eq(2)
      reopened = open_database(root, CountingImporter.new)
      reopened.ignore(&.ends_with?("two.txt"))
      reopened.scan
      reopened.entry?("a/two.txt").should be_nil
      reopened.entry?("a/one.txt").should_not be_nil
    end
  end

  it "rereads assets whose file or sidecar changed, keeping dependencies of content that hashes the same" do
    with_index_project do |root|
      open_database(root, CountingImporter.new).scan
      # Touched, same content: hashed again, dependencies kept.
      File.touch(File.join(root, "a", "one.txt"), Time.utc + 5.seconds)
      File.write(File.join(root, "a", "two.txt"), "changed")
      counting = CountingImporter.new
      database = open_database(root, counting)
      database.scan
      counting.scans.should eq(1)
      database.entry("a/one.txt").dependencies.size.should eq(1)

      # A sidecar edit (a label) is read again too.
      sidecar = File.join(root, "a", "two.txt.garnet.json")
      data = JSON.parse(File.read(sidecar)).as_h
      data["labels"] = JSON.parse(%(["keep"]))
      File.write(sidecar, data.to_json)
      File.touch(sidecar, Time.utc + 10.seconds)
      fresh = open_database(root, CountingImporter.new)
      fresh.scan
      fresh.entry("a/two.txt").labels.should eq(["keep"])
    end
  end

  it "drops a kind's entries when its importer version changes, and survives a bad index" do
    with_index_project do |root|
      database = open_database(root, CountingImporter.new)
      database.scan
      upgraded = CountingImporter.new(version: 2)
      open_database(root, upgraded).scan
      upgraded.scans.should eq(2)

      File.write(database.index_path || fail("no index"), "{not json")
      recovered = CountingImporter.new
      open_database(root, recovered).scan.size.should eq(2)
      recovered.scans.should eq(2)
      JSON.parse(File.read(database.index_path || fail("no index")))["format"].should eq(1)
    end
  end

  it "keeps no index when asked, and notices removed assets" do
    with_index_project do |root|
      off = open_database(root, CountingImporter.new, persist_index: false)
      off.index_path.should be_nil
      off.scan
      File.exists?(File.join(root, ".garnet", "asset-index.json")).should be_false
      # Without a cache folder of its own choosing, a database keeps no index.
      plain = Garnet::Content::AssetDatabase.new(root)
      plain.index_path.should be_nil
      plain.scan
      Dir.exists?(File.join(root, ".garnet")).should be_false

      custom = File.join(root, ".cache", "index.json")
      open_database(root, CountingImporter.new, index: custom).scan
      File.file?(custom).should be_true
      File.delete(File.join(root, "a", "two.txt"))
      File.delete(File.join(root, "a", "two.txt.garnet.json"))
      database = open_database(root, CountingImporter.new, index: custom)
      database.scan.map(&.path).should eq(["a/one.txt"])
      database.entry("a/one.txt").unresolved.should eq(["a/two.txt"])
    end
  end
end
