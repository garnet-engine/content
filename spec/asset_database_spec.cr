require "spec"
require "file_utils"
require "random/secure"
require "../src/garnet-content"

private class WordImporter < Garnet::Content::Importer
  getter imports = 0

  def kind : String
    "words"
  end

  def extensions : Array(String)
    [".txt"]
  end

  def version : Int32
    2
  end

  def default_settings : JSON::Any
    JSON.parse(%({"case":"upper"}))
  end

  def import(source : Garnet::Content::Source, settings : JSON::Any, output : IO) : Nil
    @imports += 1
    text = source.open(&.gets_to_end)
    output << (settings["case"]?.try(&.as_s?) == "upper" ? text.upcase : text)
  end

  # Lines starting with "@" name other assets.
  def dependencies(source : Garnet::Content::Source, settings : JSON::Any) : Array(String)
    source.open(&.gets_to_end).lines.select(&.starts_with?('@')).map(&.lchop('@').strip)
  end

  def thumbnail(source : Garnet::Content::Source, settings : JSON::Any) : Bytes?
    source.open(&.gets_to_end)[0, 1].to_slice
  end
end

private record Pair, text : String do
  def self.load(source : Garnet::Content::Source) : self
    text = source.open(&.gets_to_end)
    raise ArgumentError.new("Expected two words") unless text.split.size == 2
    new(text)
  end
end

private def with_database(&)
  root = File.join(Dir.tempdir, "garnet-assets-#{Random::Secure.hex(6)}")
  Dir.mkdir_p(File.join(root, "words"))
  File.write(File.join(root, "words", "a.txt"), "alpha\n@b.txt\n")
  File.write(File.join(root, "words", "b.txt"), "beta\n")
  File.write(File.join(root, "notes.md"), "untracked")
  importer = WordImporter.new
  database = Garnet::Content::AssetDatabase.new(root)
  database.register(importer)
  yield root, database, importer
ensure
  FileUtils.rm_r(root) if root && Dir.exists?(root)
end

private def pump_until(store, &done : -> Bool)
  deadline = Time.instant + 5.seconds
  until done.call
    raise "Asset operation timed out" if Time.instant > deadline
    store.pump
    sleep 1.millisecond
  end
end

describe Garnet::Content::AssetDatabase do
  it "tracks and finds paths built with the platform's separator" do
    with_database do |root, database, _importer|
      Dir.mkdir_p(File.join(root, "docs"))
      File.write(File.join(root, "docs", "readme.md"), "hello")
      native = File.join("docs", "readme.md") # docs\readme.md on Windows
      database.track(native, "notes").path.should eq("docs/readme.md")
      database.entry?(native).try(&.path).should eq("docs/readme.md")
      database.move(native, File.join("docs", "intro.md")).path.should eq("docs/intro.md")
    end
  end

  it "leaves out files an ignore predicate claims" do
    with_database do |root, database|
      Dir.mkdir_p(File.join(root, "words", "a.txt.takes"))
      File.write(File.join(root, "words", "a.txt.takes", "one.txt"), "side\n")
      database.scan.map(&.path).sort!.should eq(["words/a.txt", "words/a.txt.takes/one.txt", "words/b.txt"])

      database.ignore(&.includes?(".takes/"))
      database.ignored?("words/a.txt.takes/one.txt").should be_true
      database.ignored?("words/a.txt").should be_false
      changes = database.scan
      changes.map { |change| {change.kind, change.path} }.should eq([{Garnet::Content::AssetDatabase::ChangeKind::Removed, "words/a.txt.takes/one.txt"}])
      File.write(File.join(root, "words", "a.txt.takes", "two.txt"), "side\n")
      database.scan.should be_empty
      File.exists?(File.join(root, "words", "a.txt.takes", "two.txt" + Garnet::Content::AssetDatabase::SIDECAR)).should be_false
      database.entries.map(&.path).should eq(["words/a.txt", "words/b.txt"])
    end
  end

  it "tracks files with stable GUIDs, kinds and import settings in sidecars" do
    with_database do |root, database, _importer|
      changes = database.scan
      changes.map(&.kind).should eq([Garnet::Content::AssetDatabase::ChangeKind::Added] * 2)
      database.entries.map(&.path).should eq(%w(words/a.txt words/b.txt))
      a = database.entry("words/a.txt")
      a.kind.should eq("words")
      # Sidecars start without settings; imports get the importer's defaults.
      a.settings.should eq(JSON.parse("{}"))
      database.effective_settings(a.guid)["case"].should eq(JSON::Any.new("upper"))
      File.exists?(File.join(root, "words", "a.txt.garnet.json")).should be_true
      File.exists?(File.join(root, "notes.md.garnet.json")).should be_false
      database.kind?(a.guid).should eq("words")
      database.scan.should be_empty

      database.update(a.guid, id: "greeting")
      database.scan.map(&.kind).should eq([Garnet::Content::AssetDatabase::ChangeKind::Modified])
      database.kind?("greeting").should eq("words")
      database.ids("words").should eq(["greeting", database.entry("words/b.txt").guid])

      moved = database.move("greeting", "text/hello.txt")
      moved.guid.should eq(a.guid)
      moved.path.should eq("text/hello.txt")
      File.exists?(File.join(root, "words", "a.txt")).should be_false

      notes = database.track("notes.md", "notes", id: "notes")
      database.kind?("notes").should eq("notes")
      database.source("notes").open(&.gets_to_end).should eq("untracked")
      expect_raises(Garnet::Content::AssetError, "already tracked") { database.track("notes.md", "notes") }
      expect_raises(Garnet::Content::AssetError, "relative") { database.track("../escape", "notes") }
      notes.reference.should eq("notes")

      File.delete(File.join(root, "notes.md"))
      database.scan.map { |change| {change.kind, change.reference} }.should eq([{Garnet::Content::AssetDatabase::ChangeKind::Removed, "notes"}])
    end
  end

  it "extracts dependencies, answers reverse queries and builds manifests" do
    with_database do |root, database, _importer|
      database.scan
      a, b = database.entry("words/a.txt"), database.entry("words/b.txt")
      a.dependencies.should eq([b.guid])
      database.dependents(b.guid).should eq([a.reference])
      database.record_references("scenes/main.json", [b.guid, "missing"])
      database.dependents(b.guid).should eq([a.reference, "scenes/main.json"])
      database.record_references("scenes/main.json", [] of String)
      database.dependents(b.guid).should eq([a.reference])

      manifest = database.manifest
      asset = manifest[a.reference]?.not_nil!
      asset.kind.should eq("words")
      asset.guid.should eq(a.guid)
      asset.dependencies.should eq([b.reference])
      asset.sha256.should eq(a.revision)
      reloaded = Garnet::Content::Manifest.from_json(manifest.to_json)
      reloaded[a.reference]?.not_nil!.guid.should eq(a.guid)
      reloaded.ids("words").size.should eq(2)
      reloaded.resolve(root, [a.reference]).keys.should eq([b.reference, a.reference])
    end
  end

  it "caches derived artifacts by source revision, settings and importer version" do
    with_database do |root, database, importer|
      database.scan
      database.import("words/b.txt").open(&.gets_to_end).should eq("BETA\n")
      database.import("words/b.txt").open(&.gets_to_end).should eq("BETA\n")
      importer.imports.should eq(1)
      database.thumbnail("words/b.txt").should eq("b".to_slice)
      database.thumbnail("words/b.txt").should eq("b".to_slice)

      database.update("words/b.txt", settings: JSON.parse(%({"case":"lower"})))
      database.scan.size.should eq(1)
      database.import("words/b.txt").open(&.gets_to_end).should eq("beta\n")
      importer.imports.should eq(2)

      artifacts = database.manifest(artifacts: true)
      path = artifacts[database.entry("words/b.txt").reference]?.not_nil!.path
      File.read(File.join(database.cache.directory, path)).should eq("beta\n")
      Garnet::Content::ArtifactCache.canonical(JSON.parse(%({"b":1,"a":[{"d":2,"c":3}]}))).should eq(%({"a":[{"c":3,"d":2}],"b":1}))

      File.write(File.join(root, "words", "b.txt"), "gamma\n")
      expect_raises(Garnet::Content::ChangedSource) { database.import("words/b.txt") }
    end
  end

  it "wraps loaders as importers that validate on import" do
    with_database do |root, database, _importer|
      pairs = Garnet::Content::Importer.loader("pair", [".pair"], Pair)
      database.register(pairs)
      File.write(File.join(root, "good.pair"), "left right")
      File.write(File.join(root, "bad.pair"), "lonely")
      database.scan
      pairs.load(database.import("good.pair")).text.should eq("left right")
      expect_raises(ArgumentError, "two words") { database.import("bad.pair") }
      custom = Garnet::Content::LoaderImporter(Int32).new("count", [".count"]) { |source, _| source.open(&.gets_to_end).size }
      custom.load(Garnet::Content::MemorySource.new("abc".to_slice)).should eq(3)
    end
  end

  it "adopts process-wide default importers only on request" do
    pairs = Garnet::Content::Importer.loader("spec-pair", [".pair"], Pair)
    words = Garnet::Content::Importer.loader("words", [".words"], Pair)
    Garnet::Content::Importer.register(pairs).should be(pairs)
    Garnet::Content::Importer.register(words)
    begin
      Garnet::Content::Importer.default?("spec-pair").should be(pairs)
      Garnet::Content::Importer.defaults.should contain(pairs)
      replacement = Garnet::Content::Importer.loader("spec-pair", [".pair"], Pair)
      Garnet::Content::Importer.register(replacement)
      Garnet::Content::Importer.default?("spec-pair").should be(replacement)
      expect_raises(ArgumentError) { Garnet::Content::Importer.register(Garnet::Content::Importer.loader("", [".x"], Pair)) }

      with_database do |root, database, importer|
        File.write(File.join(root, "good.pair"), "left right")
        database.importer?("spec-pair").should be_nil
        database.scan
        database.entry?("good.pair").should be_nil

        added = database.register_defaults
        added.should contain(replacement)
        added.should_not contain(words)
        database.importer?("words").should be(importer)
        database.importer?("spec-pair").should be(replacement)
        database.register_defaults.should be_empty
        database.scan
        database.kind?("good.pair").should eq("spec-pair")
      end
    ensure
      Garnet::Content::Importer.unregister("spec-pair")
      Garnet::Content::Importer.unregister("words")
    end
    Garnet::Content::Importer.default?("spec-pair").should be_nil
  end

  it "matches compound extensions by longest suffix during scan" do
    with_database do |root, database, _importer|
      generic = Garnet::Content::Importer.loader("json", [".json"], Pair)
      mixer = Garnet::Content::Importer.loader("mixer", [".mixer.json"], Pair)
      database.register(generic)
      database.register(mixer)
      File.write(File.join(root, "plain.json"), "a 1\n")
      File.write(File.join(root, "main.mixer.json"), "b 2\n")
      File.write(File.join(root, ".json"), "c 3\n")
      database.importer_for?("plain.json").should be(generic)
      database.importer_for?("main.mixer.json").should be(mixer)
      database.importer_for?("audio/MAIN.MIXER.JSON").should be(mixer)
      database.importer_for?(".json").should be_nil
      database.scan
      database.kind?("plain.json").should eq("json")
      database.kind?("main.mixer.json").should eq("mixer")
      database.kind?(".json").should be_nil
    end
  end
end

describe Garnet::Content::Watcher do
  it "polls for changes and reimports leased assets in one transaction" do
    with_database do |root, database, _importer|
      database.scan
      loader = Garnet::Content::Loader.new(database.manifest, root)
      store = Garnet::Content::ResidentSet(String).new(loader, upload_budget: 64_i64) do |id, sources|
        text = sources.values.map(&.open(&.gets_to_end)).join
        Garnet::Content::Staged(String).new(4_i64, -> { text })
      end
      a = store.acquire(database.entry("words/a.txt").reference)
      pump_until(store) { a.state.ready? }
      a.value.should eq("beta\nalpha\n@b.txt\n")

      watcher = Garnet::Content::Watcher.new(database, 1.hour)
      seen = [] of String
      watcher.on_change { |changes| seen.concat(changes.map(&.path)) }
      watcher.subscribe(store)
      watcher.poll(force: true).should be_empty
      File.write(File.join(root, "words", "b.txt"), "delta\n")
      watcher.poll.should be_empty
      watcher.poll(force: true).map(&.path).should eq(["words/b.txt"])
      seen.should eq(["words/b.txt"])
      ticket = watcher.tickets.first
      pump_until(store) { !ticket.state.pending? }
      ticket.state.ready?.should be_true
      a.value.should eq("delta\nalpha\n@b.txt\n")
    ensure
      a.try &.close
      store.try &.close
      loader.try &.close
    end
  end
end
