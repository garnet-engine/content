require "spec"
require "file_utils"
require "random/secure"
require "../src/garnet-content"

# JSON documents whose "refs" strings name other assets, by GUID, logical
# ID or path (root-relative or relative to the document); `.links` text
# files name them on lines starting with "@".
private class LinkImporter < Garnet::Content::Importer
  def kind : String
    "links"
  end

  def extensions : Array(String)
    [".json", ".links"]
  end

  def dependencies(source : Garnet::Content::Source, settings : JSON::Any) : Array(String)
    text = source.open(&.gets_to_end)
    return text.lines.select(&.starts_with?('@')).map(&.lchop('@').strip) unless text.starts_with?('{')
    JSON.parse(text)["refs"]?.try(&.as_a.map(&.as_s)) || [] of String
  end
end

# Text that fails to import while it contains "broken"; a "mode" setting.
private class NoteImporter < Garnet::Content::Importer
  def kind : String
    "note"
  end

  def extensions : Array(String)
    [".txt"]
  end

  def settings_fields : Array(Garnet::Content::SettingField)
    [Garnet::Content::SettingField.new("mode", :choice, JSON::Any.new("plain"), label: "Mode", options: ["plain", "loud"]),
     Garnet::Content::SettingField.new("size", :integer, JSON::Any.new(8_i64), minimum: 1.0, maximum: 64.0)]
  end

  def import(source : Garnet::Content::Source, settings : JSON::Any, output : IO) : Nil
    text = source.open(&.gets_to_end)
    raise ArgumentError.new("The note is broken") if text.includes?("broken")
    output << (settings["mode"] == "loud" ? text.upcase : text)
  end

  def thumbnail(source : Garnet::Content::Source, settings : JSON::Any) : Bytes?
    "thumb:#{source.open(&.gets_to_end)[0, 2]}".to_slice
  end
end

private def with_library(&)
  root = File.join(Dir.tempdir, "garnet-library-#{Random::Secure.hex(6)}")
  Dir.mkdir_p(File.join(root, "art", "ui"))
  Dir.mkdir_p(File.join(root, "levels"))
  File.write(File.join(root, "art", "ui", "icon.txt"), "icon")
  File.write(File.join(root, "art", "crate.txt"), "crate")
  File.write(File.join(root, "art", "spare.txt"), "spare")
  database = Garnet::Content::AssetDatabase.new(root)
  database.register(NoteImporter.new)
  database.register(LinkImporter.new)
  database.scan
  database.update("art/crate.txt", id: "props.crate")
  database.scan
  icon = database.entry("art/ui/icon.txt")
  # By root path, relative path and GUID, and the crate by logical ID.
  File.write(File.join(root, "levels", "one.json"),
    {refs: ["art/ui/icon.txt", "props.crate"], title: "art/ui/icon.txt"}.to_json)
  File.write(File.join(root, "art", "menu.json"), {refs: ["ui/icon.txt", icon.guid]}.to_json)
  database.scan
  database.update("levels/one.json", id: "level.one")
  database.scan
  yield root, database
ensure
  FileUtils.rm_r(root) if root && Dir.exists?(root)
end

describe "Garnet::Content::AssetDatabase library services" do
  it "finds assets with structured queries" do
    with_library do |_root, database|
      database.find("kind:note").map(&.path).should eq(["art/crate.txt", "art/spare.txt", "art/ui/icon.txt"])
      database.find("in:art/ui").map(&.path).should eq(["art/ui/icon.txt"])
      database.find("CRATE").map(&.path).should eq(["art/crate.txt"])
      database.find("ext:json -in:levels").map(&.path).should eq(["art/menu.json"])
      database.find("is:named").map(&.reference).should eq(["props.crate", "level.one"])
      database.find("kind:note -is:used").map(&.path).should eq(["art/spare.txt"])
      database.find("uses:art/ui/icon.txt").map(&.path).should eq(["art/menu.json", "levels/one.json"])
      database.find("usedby:level.one").map(&.path).should eq(["art/crate.txt", "art/ui/icon.txt"])
      database.find("id:crate").map(&.reference).should eq(["props.crate"])
      database.find("").size.should eq(5)
      expect_raises(ArgumentError, /Unknown search field/) { database.find("colour:red") }
      expect_raises(ArgumentError, /Unknown asset state/) { database.find("is:shiny") }
    end
  end

  it "lists folders and follows references both ways" do
    with_library do |_root, database|
      database.folders.should eq(["art", "art/ui", "levels"])
      database.uses("level.one").map(&.path).should eq(["art/ui/icon.txt", "art/crate.txt"])
      database.used_by("art/ui/icon.txt").map(&.path).sort!.should eq(["art/menu.json", "levels/one.json"])
      database.used_by("props.crate", 2).map(&.path).should eq(["levels/one.json"])
      database.unused(["level.one"]).map(&.path).should eq(["art/menu.json", "art/spare.txt"])
      database.used_guids.should contain(database.entry("props.crate").guid)
    end
  end

  it "plans and moves an asset, rewriting references by path" do
    with_library do |root, database|
      icon = database.entry("art/ui/icon.txt")
      plan = database.plan_move("art/ui/icon.txt", "art/icons/icon.txt")
      plan.from.should eq("art/ui/icon.txt")
      plan.dependents.size.should eq(2)
      plan.rewrites.map { |fix| {fix.owner_path, fix.from, fix.to} }.sort!.should eq([
        {"art/menu.json", "ui/icon.txt", "icons/icon.txt"},
        {"levels/one.json", "art/ui/icon.txt", "art/icons/icon.txt"},
      ])
      plan.unfixable.should be_empty

      moved = database.move("art/ui/icon.txt", "art/icons/icon.txt")
      moved.guid.should eq(icon.guid)
      moved.path.should eq("art/icons/icon.txt")
      level = JSON.parse(File.read(File.join(root, "levels", "one.json")))
      level["refs"].should eq(JSON.parse(%(["art/icons/icon.txt", "props.crate"])))
      # Every equal string is rewritten, not only the dependency list.
      level["title"].should eq("art/icons/icon.txt")
      JSON.parse(File.read(File.join(root, "art", "menu.json")))["refs"][0].should eq("icons/icon.txt")
      database.entry("level.one").unresolved.should be_empty
      database.entry("art/menu.json").dependencies.should eq([icon.guid])
    end
  end

  it "rewrites an asset's own relative references when it changes folder" do
    with_library do |root, database|
      database.move("art/menu.json", "levels/menus/menu.json")
      JSON.parse(File.read(File.join(root, "levels", "menus", "menu.json")))["refs"][0].should eq("../../art/ui/icon.txt")
      database.entry("levels/menus/menu.json").unresolved.should be_empty
    end
  end

  it "reports references by path it can't rewrite, and leaves them when asked" do
    with_library do |root, database|
      File.write(File.join(root, "art", "ui", "plain.links"), "@icon.txt\n")
      database.scan
      plan = database.plan_move("art/ui/icon.txt", "art/icon2.txt")
      plan.unfixable.map { |fix| {fix.owner_path, fix.to} }.should eq([{"art/ui/plain.links", "../icon2.txt"}])
      database.move("art/ui/icon.txt", "art/icon2.txt", fix_references: false)
      File.read(File.join(root, "levels", "one.json")).should contain("art/ui/icon.txt")
    end
  end

  it "renames within the folder and refuses taken or invalid names" do
    with_library do |_root, database|
      database.rename("props.crate", "box.txt").path.should eq("art/box.txt")
      database.entry("props.crate").path.should eq("art/box.txt")
      expect_raises(Garnet::Content::AssetError, /already exists/) { database.rename("props.crate", "spare.txt") }
      expect_raises(Garnet::Content::AssetError, /Invalid asset file name/) { database.rename("props.crate", "../x.txt") }
    end
  end

  it "trashes and restores an asset with its GUID, logical ID and settings" do
    with_library do |root, database|
      crate = database.entry("props.crate")
      database.update("props.crate", settings: JSON.parse(%({"mode":"loud"})))
      database.scan
      trashed = database.trash("props.crate")
      trashed.path.should eq("art/crate.txt")
      database.entry?("props.crate").should be_nil
      File.exists?(File.join(root, "art", "crate.txt")).should be_false
      database.entry("level.one").unresolved.should eq(["props.crate"])
      database.trashed.map(&.guid).should eq([crate.guid])
      database.find("crate").should be_empty

      restored = database.restore(crate.guid)
      restored.guid.should eq(crate.guid)
      restored.id.should eq("props.crate")
      restored.settings["mode"].should eq("loud")
      database.trashed.should be_empty
      database.entry("level.one").unresolved.should be_empty
      expect_raises(Garnet::Content::AssetError, /not in the trash/) { database.restore(crate.guid) }
    end
  end

  it "records import outcomes and keeps the last good artifact when a reimport fails" do
    with_library do |root, database|
      first = database.artifact("props.crate")
      File.read(first.path).should eq("crate")
      status = database.import_status("props.crate") || fail "no status"
      status.failed?.should be_false
      status.key.should eq(database.artifact_key("props.crate"))

      File.write(File.join(root, "art", "crate.txt"), "broken crate")
      database.scan
      expect_raises(ArgumentError, /broken/) { database.artifact("props.crate") }
      failed = database.import_status("props.crate") || fail "no status"
      failed.failed?.should be_true
      failed.message.should eq("The note is broken")
      failed.last_good.should eq(status.key)
      database.find("is:failed").map(&.reference).should eq(["props.crate"])
      database.find("is:stale").map(&.reference).should contain("props.crate")
      fallback = database.artifact("props.crate", fallback: true)
      File.read(fallback.path).should eq("crate")

      # The log outlives the database that wrote it.
      reopened = Garnet::Content::AssetDatabase.new(root)
      reopened.register(NoteImporter.new)
      reopened.register(LinkImporter.new)
      reopened.scan
      reopened.import_status("props.crate").try(&.failed?).should be_true

      File.write(File.join(root, "art", "crate.txt"), "crate again")
      database.scan
      File.read(database.artifact("props.crate").path).should eq("crate again")
      database.import_status("props.crate").try(&.failed?).should be_false
    end
  end

  it "reimports in place, keeping the cached artifact when the import fails" do
    with_library do |root, database|
      artifact = database.artifact("art/spare.txt")
      File.write(artifact.path, "tampered")
      File.read(database.reimport("art/spare.txt").path).should eq("spare")

      # A failing importer leaves the cached artifact alone.
      failing = Garnet::Content::AssetDatabase.new(root)
      failing.register(BrokenImporter.new)
      failing.register(LinkImporter.new)
      failing.scan
      expect_raises(IO::Error, /refused/) { failing.reimport("art/spare.txt") }
      File.read(artifact.path).should eq("spare")
      failing.import_status("art/spare.txt").try(&.failed?).should be_true
    end
  end

  it "reimports on another thread through an import task" do
    with_library do |root, database|
      task = database.import_task("art/spare.txt") || fail "no task"
      task.key.should eq(database.artifact_key("art/spare.txt"))
      channel = Channel(String).new(1)
      Garnet::OwnerThread.new("spec-import") { channel.send(File.read(task.run.path)) }.join
      channel.receive.should eq("spare")
      database.import_status("art/spare.txt").try(&.failed?).should be_false
      database.import_task("level.one").should_not be_nil
      File.write(File.join(root, "art", "spare.txt"), "changed")
      expect_raises(Garnet::Content::ChangedSource) { task.run }
    end
  end

  it "makes thumbnails through tasks that cache their bytes" do
    with_library do |_root, database|
      task = database.thumbnail_task("art/spare.txt") || fail "no task"
      task.cached?.should be_false
      channel = Channel(Bytes?).new(1)
      Garnet::OwnerThread.new("spec-thumbnail") { channel.send(task.run) }.join
      String.new(channel.receive || fail "no thumbnail").should eq("thumb:sp")
      task.cached?.should be_true
      database.thumbnail("art/spare.txt").try { |bytes| String.new(bytes) }.should eq("thumb:sp")
      database.thumbnail_task("level.one").try(&.run).should be_nil
    end
  end

  it "plans and moves a folder, rewriting references into, out of and within it" do
    with_library do |root, database|
      icon = database.entry("art/ui/icon.txt")
      File.write(File.join(root, "art", "ui", "readme.md"), "untracked")
      # Within the folder: a relative path between two moved assets stays.
      File.write(File.join(root, "art", "ui", "panel.json"), {refs: ["icon.txt", "../crate.txt"]}.to_json)
      database.scan
      plan = database.plan_move_folder("art/ui", "interface/hud")
      plan.assets.map { |item| {item.from, item.to} }.should eq([
        {"art/ui/icon.txt", "interface/hud/icon.txt"},
        {"art/ui/panel.json", "interface/hud/panel.json"},
      ])
      plan.files.should eq(1)
      plan.dependents.map { |guid| database.entry(guid).path }.sort!.should eq(["art/menu.json", "levels/one.json"])
      plan.rewrites.map { |fix| {fix.owner_path, fix.from, fix.to} }.sort!.should eq([
        {"art/menu.json", "ui/icon.txt", "../interface/hud/icon.txt"},
        {"interface/hud/panel.json", "../crate.txt", "../../art/crate.txt"},
        {"levels/one.json", "art/ui/icon.txt", "interface/hud/icon.txt"},
      ])

      moved = database.move_folder("art/ui", "interface/hud")
      moved.map(&.path).should eq(["interface/hud/icon.txt", "interface/hud/panel.json"])
      database.entry(icon.guid).path.should eq("interface/hud/icon.txt")
      File.read(File.join(root, "interface", "hud", "readme.md")).should eq("untracked")
      Dir.exists?(File.join(root, "art", "ui")).should be_false
      database.entries.flat_map(&.unresolved).should be_empty
      JSON.parse(File.read(File.join(root, "interface", "hud", "panel.json")))["refs"].should eq(JSON.parse(%(["icon.txt", "../../art/crate.txt"])))
    end
  end

  it "renames folders and refuses moves into themselves or onto taken paths" do
    with_library do |_root, database|
      database.rename_folder("art/ui", "gui").map(&.path).should eq(["art/gui/icon.txt"])
      expect_raises(Garnet::Content::AssetError, /into itself/) { database.plan_move_folder("art", "art/inner") }
      expect_raises(Garnet::Content::AssetError, /already exists/) { database.plan_move_folder("art/gui", "levels") }
      expect_raises(Garnet::Content::AssetError, /not a folder/) { database.plan_move_folder("art/crate.txt", "x") }
      expect_raises(Garnet::Content::AssetError, /Invalid asset file name/) { database.rename_folder("art/gui", "a/b") }
    end
  end

  it "keeps labels in sidecars and finds them with label:" do
    with_library do |root, database|
      sidecar = File.join(root, "art", "crate.txt.garnet.json")
      data = JSON.parse(File.read(sidecar)).as_h
      data["status"] = JSON::Any.new("review")
      File.write(sidecar, data.to_json)
      database.scan
      database.update("props.crate", labels: ["biome:coast", " keep ", "keep", ""])
      database.entry("props.crate").labels.should eq(["biome:coast", "keep"])
      database.find("label:Biome:Coast").map(&.reference).should eq(["props.crate"])
      database.find("-label:keep kind:note").map(&.path).should eq(["art/spare.txt", "art/ui/icon.txt"])
      written = JSON.parse(File.read(sidecar))
      written["labels"].should eq(JSON.parse(%(["biome:coast", "keep"])))
      # Fields other tools keep in the sidecar survive.
      written["status"].should eq("review")
      # Labels apply at once: the next scan has nothing new to report.
      database.scan.should be_empty
      database.entry("props.crate").labels.should eq(["biome:coast", "keep"])
      database.update("props.crate", labels: [] of String)
      JSON.parse(File.read(sidecar))["labels"]?.should be_nil
    end
  end

  it "finds sidecars that repeat importer defaults and compacts them" do
    with_library do |root, database|
      sidecar = File.join(root, "art", "spare.txt.garnet.json")
      data = JSON.parse(File.read(sidecar)).as_h
      data["settings"] = JSON.parse(%({"mode":"plain","size":12}))
      File.write(sidecar, data.to_json)
      database.scan
      key = database.artifact_key("art/spare.txt")
      database.pinned_defaults("art/spare.txt").should eq(["mode"])
      database.compact_sidecars.should eq(["art/spare.txt"])
      database.scan
      database.settings("art/spare.txt").should eq(JSON.parse(%({"size":12})))
      database.artifact_key("art/spare.txt").should eq(key)
      database.compact_sidecars.should be_empty
      # Settings equal to the defaults are never written.
      database.update("art/spare.txt", settings: JSON.parse(%({"mode":"plain","size":8})))
      database.scan
      database.settings("art/spare.txt").should eq(JSON.parse("{}"))
    end
  end

  it "copies files and folders in, renaming any that would replace a file" do
    with_library do |_root, database|
      outside = File.join(Dir.tempdir, "garnet-drop-#{Random::Secure.hex(6)}")
      begin
        Dir.mkdir_p(File.join(outside, "pack"))
        File.write(File.join(outside, "crate.txt"), "new crate")
        File.write(File.join(outside, "pack", "a.txt"), "a")
        File.write(File.join(outside, "pack", "notes.md"), "untracked")
        copied = database.copy_in([File.join(outside, "crate.txt"), File.join(outside, "pack")], "art")
        copied.should eq(["art/crate 2.txt", "art/pack"])
        database.entry("art/crate 2.txt").kind.should eq("note")
        database.entry("art/pack/a.txt").kind.should eq("note")
        database.entry?("art/pack/notes.md").should be_nil
        database.entry("props.crate").path.should eq("art/crate.txt")
        expect_raises(Garnet::Content::AssetError, /inside the asset root/) do
          database.copy_in([File.join(database.root, "art", "spare.txt")], "levels")
        end
      ensure
        FileUtils.rm_r(outside) if Dir.exists?(outside)
      end
    end
  end

  it "reports each asset's size and modification time" do
    with_library do |root, database|
      entry = database.entry("art/spare.txt")
      entry.size.should eq(5)
      entry.modified.should eq(File.info(File.join(root, "art", "spare.txt")).modification_time)
    end
  end

  it "describes import settings as JSON Schema" do
    schema = NoteImporter.new.settings_schema
    schema["properties"]["mode"]["enum"].should eq(JSON.parse(%(["plain", "loud"])))
    schema["properties"]["mode"]["title"].should eq("Mode")
    schema["properties"]["size"]["type"].should eq("integer")
    schema["properties"]["size"]["maximum"].should eq(64.0)
    schema["properties"]["platforms"]["additionalProperties"]["properties"]["size"]["minimum"].should eq(1.0)
    schema["additionalProperties"].as_bool.should be_false
    LinkImporter.new.settings_schema["additionalProperties"].as_bool.should be_true
  end
end

# Same kind and output as `NoteImporter`, but every import fails.
private class BrokenImporter < NoteImporter
  def import(source : Garnet::Content::Source, settings : JSON::Any, output : IO) : Nil
    raise IO::Error.new("Import refused")
  end
end
