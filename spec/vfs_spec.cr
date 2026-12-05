require "spec"
require "file_utils"
require "random/secure"
require "../src/garnet-content"

alias VFSContent = Garnet::Content

private def with_vfs_dir(&)
  dir = File.join(Dir.tempdir, "garnet-vfs-#{Random::Secure.hex(8)}")
  Dir.mkdir_p(dir)
  begin
    yield dir
  ensure
    FileUtils.rm_rf(dir)
  end
end

describe Garnet::Content::VFS do
  it "layers base .pak, DLC .pak, mod directory, and memory mounts by priority and mount order" do
    with_vfs_dir do |dir|
      base_dir = File.join(dir, "base")
      dlc_dir = File.join(dir, "dlc")
      mod_dir = File.join(dir, "mod")
      Dir.mkdir_p(File.join(base_dir, "textures"))
      Dir.mkdir_p(File.join(dlc_dir, "textures"))
      Dir.mkdir_p(File.join(dlc_dir, "levels"))
      Dir.mkdir_p(File.join(mod_dir, "textures"))

      File.write(File.join(base_dir, "textures", "hero.txt"), "base-hero")
      File.write(File.join(base_dir, "textures", "tree.txt"), "base-tree")
      File.write(File.join(dlc_dir, "textures", "hero.txt"), "dlc-hero")
      File.write(File.join(dlc_dir, "levels", "winter.txt"), "winter-level")
      File.write(File.join(mod_dir, "textures", "hero.txt"), "mod-hero")

      base_pak = File.join(dir, "base.pak")
      dlc_pak = File.join(dir, "dlc.pak")
      VFSContent::Pak.pack(base_dir, base_pak)
      VFSContent::Pak.pack(dlc_dir, dlc_pak)

      vfs = VFSContent::VFS.new
      begin
        vfs.mount_pak(base_pak, priority: 0, name: "base")
        vfs.mount_pak(dlc_pak, priority: 10, name: "dlc")
        vfs.mount_directory(mod_dir, priority: 20, name: "mod")

        vfs.mounts.map(&.name).should eq(["mod", "dlc", "base"])
        vfs.read_string("textures/hero.txt").should eq("mod-hero")
        vfs.read_string("textures/tree.txt").should eq("base-tree")
        vfs.read_string("levels/winter.txt").should eq("winter-level")
        vfs.exists?("missing.txt").should be_false
        vfs.list.should eq(["levels/winter.txt", "textures/hero.txt", "textures/tree.txt"])
        vfs.list("textures").should eq(["textures/hero.txt", "textures/tree.txt"])

        # Same-priority newer mount overrides earlier mount
        overlay = vfs.mount_memory({"textures/hero.txt" => "mem-hero".to_slice}, priority: 20, name: "overlay")
        vfs.read_string("textures/hero.txt").should eq("mem-hero")

        # Unmounting falls back cleanly to lower priority layers
        vfs.unmount(overlay).should be_true
        vfs.read_string("textures/hero.txt").should eq("mod-hero")
        vfs.unmount("mod").should be_true
        vfs.read_string("textures/hero.txt").should eq("dlc-hero")
        vfs.unmount("dlc").should be_true
        vfs.read_string("textures/hero.txt").should eq("base-hero")
        vfs.exists?("levels/winter.txt").should be_false
      ensure
        vfs.close
      end

      vfs.closed?.should be_true
      expect_raises(VFSContent::ClosedError) { vfs.exists?("textures/hero.txt") }
    end
  end

  it "supports virtual mount prefixes and resolves through Manifest and Loader" do
    vfs = VFSContent::VFS.new
    begin
      vfs.mount_memory({"theme.txt" => "dark".to_slice}, prefix: "ui", priority: 0, name: "ui")
      vfs.mount_memory({"boss.txt" => "dragon".to_slice}, prefix: "dlc/enemies", priority: 5, name: "dlc")

      vfs.read_string("ui/theme.txt").should eq("dark")
      vfs.read_string("dlc/enemies/boss.txt").should eq("dragon")
      vfs.list.should eq(["dlc/enemies/boss.txt", "ui/theme.txt"])
      vfs.list("dlc").should eq(["dlc/enemies/boss.txt"])
      vfs.list("dlc/enemies").should eq(["dlc/enemies/boss.txt"])

      manifest = VFSContent::Manifest.new([
        VFSContent::Asset.new("boss", "dlc/enemies/boss.txt", ["theme"]),
        VFSContent::Asset.new("theme", "ui/theme.txt"),
      ]).with_digests(vfs)

      loader = VFSContent::Loader.new(manifest, vfs)
      begin
        loaded = loader.request(["boss"]) do |sources|
          sources["theme"].open(&.gets_to_end) + ":" + sources["boss"].open(&.gets_to_end)
        end
        loaded.wait.should eq("dark:dragon")
      ensure
        loader.close
      end
    ensure
      vfs.close
    end
  end

  it "rejects path traversal and symlink escapes in DirectoryMount" do
    with_vfs_dir do |dir|
      root = File.join(dir, "root")
      outside = File.join(dir, "outside.txt")
      Dir.mkdir(root)
      File.write(outside, "secret")
      File.write(File.join(root, "ok.txt"), "public")
      {% unless flag?(:win32) %}
        File.symlink(outside, File.join(root, "link.txt"))
      {% end %}

      vfs = VFSContent::VFS.new
      begin
        vfs.mount_directory(root)
        vfs.read_string("ok.txt").should eq("public")
        expect_raises(ArgumentError) { vfs.source("../outside.txt") }
        {% unless flag?(:win32) %}
          vfs.exists?("link.txt").should be_false
          expect_raises(File::NotFoundError) { vfs.source("link.txt") }
        {% end %}
      ensure
        vfs.close
      end
    end
  end
end

describe Garnet::Content::FileSource do
  it "uses stat verification by default, allows untouched opens and content-preserving touches, and detects changes" do
    with_vfs_dir do |dir|
      path = File.join(dir, "asset.txt")
      File.write(path, "initial")

      source = VFSContent::FileSource.new(path)
      source.verify.should eq(VFSContent::FileSource::Verify::Stat)
      source.open(&.gets_to_end).should eq("initial")

      # Touching the file with the same bytes should still pass after SHA-256 fallback check
      File.utime(Time.utc + 5.seconds, Time.utc + 5.seconds, path)
      source.open(&.gets_to_end).should eq("initial")

      # Modifying contents raises ChangedSource
      File.write(path, "modified-bytes")
      expect_raises(VFSContent::ChangedSource) { source.open(&.gets_to_end) }

      # Explicit Hash mode always verifies SHA-256
      strict = VFSContent::FileSource.new(path, verify: VFSContent::FileSource::Verify::Hash)
      strict.open(&.gets_to_end).should eq("modified-bytes")
      File.write(path, "strict-changed")
      expect_raises(VFSContent::ChangedSource) { strict.open(&.gets_to_end) }

      # Explicit None mode skips verification
      unchecked = VFSContent::FileSource.new(path, verify: VFSContent::FileSource::Verify::None)
      File.write(path, "unchecked-new")
      unchecked.open(&.gets_to_end).should eq("unchecked-new")
    end
  end
end
