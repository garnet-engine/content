require "spec"
require "file_utils"
require "random/secure"
require "../src/garnet-content"

alias Content = Garnet::Content

describe Content::Manifest do
  it "resolves a shared dependency once and rejects cycles and unsafe paths" do
    layout = Content::Manifest.from_json(%({"version":1,"assets":[{"id":"level","path":"level.bin","dependencies":["mesh","texture"]},{"id":"mesh","path":"mesh.bin","dependencies":["texture"]},{"id":"texture","path":"textures/plain.bin"}]}))
    layout.closure(["level"]).map(&.id).should eq(["texture", "mesh", "level"])
    expect_raises(ArgumentError) { Content::Asset.new("bad", "../escape") }
    expect_raises(ArgumentError) { Content::Manifest.new([Content::Asset.new("a", "a", ["b"]), Content::Asset.new("b", "b", ["a"])]) }
  end

  it "loads and decodes a packaged dependency off the caller thread" do
    root = File.join(Dir.tempdir, "garnet-assets-#{Random::Secure.hex(8)}")
    Dir.mkdir(root)
    begin
      File.write(File.join(root, "root.txt"), "level")
      File.write(File.join(root, "mesh.txt"), "mesh")
      manifest = Content::Manifest.new([Content::Asset.new("root", "root.txt", ["mesh"]), Content::Asset.new("mesh", "mesh.txt")])
      packaged = Content::Manifest.from_json(manifest.with_digests(root).to_json)
      loader = Content::Loader.new(packaged, root, capacity: 1)
      caller = Thread.current
      begin
        result = loader.request(["root"]) do |sources|
          raise "Decoded on caller" if Thread.current.same?(caller)
          sources["mesh"].open(&.gets_to_end) + sources["root"].open(&.gets_to_end)
        end
        result.wait.should eq("meshlevel")
        failed = loader.request(["unknown"]) { |_| 7 }
        expect_raises(KeyError) { failed.wait }
        File.write(File.join(root, "mesh.txt"), "changed")
        bad_digest = loader.request(["root"]) { |_| 7 }
        expect_raises(Content::ChangedSource) { bad_digest.wait }
      ensure
        loader.close
      end
    ensure
      FileUtils.rm_r(root)
    end
  end

  it "bounds outstanding work and lets the owner cancel requests" do
    gate = Thread::Mutex.new
    loader = Content::Loader.new(Content::Manifest.new([] of Content::Asset), Dir.tempdir, capacity: 1)
    gate.synchronize do
      request = loader.request([] of String) { |_| gate.synchronize { 42 } }
      expect_raises(Content::Error, "Asset loader is full") { loader.request([] of String) { |_| 7 } }
      request.close
      request.close
      request.closed?.should be_true
      request.state.canceled?.should be_true
      expect_raises(Content::Error, "Asset request was canceled") { request.wait }
    end
  ensure
    loader.try &.close
  end

  it "keeps cancel as an alias and raises ClosedError after close" do
    loader = Content::Loader.new(Content::Manifest.new([] of Content::Asset), Dir.tempdir)
    gate = Thread::Mutex.new
    gate.synchronize do
      request = loader.request([] of String) { |_| gate.synchronize { 1 } }
      request.cancel
      request.closed?.should be_true
      request.state.canceled?.should be_true
    end
    loader.closed?.should be_false
    loader.close
    loader.close
    loader.closed?.should be_true
    expect_raises(Content::ClosedError, "closed") { loader.request([] of String) { |_| 1 } }
  end

  it "roots its errors in Garnet::Error" do
    Content::ClosedError.new.should be_a(Content::Error)
    Content::ChangedSource.new.should be_a(Content::Error)
    Content::AssetError.new.should be_a(Content::Error)
    Content::ReimportError.new("a", Exception.new("b")).should be_a(Content::Error)
    Content::Error.new.should be_a(Garnet::Error)
  end
end
