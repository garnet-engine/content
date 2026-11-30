require "spec"
require "file_utils"
require "random/secure"
require "../src/garnet-content"

alias ResidentFixture = Garnet::Content

describe Garnet::Content::ResidentSet do
  it "shares stages, bounds per-frame uploads, and releases after the last lease" do
    root = File.join(Dir.tempdir, "garnet-residency-#{Random::Secure.hex(8)}")
    Dir.mkdir(root)
    File.write(File.join(root, "bytes"), "data")
    manifest = ResidentFixture::Manifest.new([ResidentFixture::Asset.new("a", "bytes"), ResidentFixture::Asset.new("b", "bytes")])
    loader = ResidentFixture::Loader.new(manifest, root, capacity: 1)
    uploads = [] of String
    retired = [] of String
    owner = Thread.current
    gate = Thread::Mutex.new
    resources = ResidentFixture::ResidentSet(String).new(loader, upload_budget: 6_i64,
      retire: ->(asset : String) { retired << asset; nil }) do |id, sources|
      text = gate.synchronize { sources[id].open(&.gets_to_end) }
      ResidentFixture::Staged(String).new(text.bytesize.to_i64, -> {
        Thread.current.same?(owner).should be_true
        uploads << id
        text + id
      })
    end
    first, shared, second = gate.synchronize do
      {resources.acquire("a"), resources.acquire("a"), resources.acquire("b")}
    end
    deadline = Time.instant + 5.seconds
    until first.state.ready?
      resources.pump.should be <= 6
      raise "Timed out waiting for resource a" if Time.instant > deadline
      sleep 1.millisecond
    end
    second.state.pending?.should be_true
    first.value.should eq("dataa")
    shared.value.should eq("dataa")
    first.close
    retired.should be_empty
    shared.close
    shared.close
    shared.closed?.should be_true
    expect_raises(ResidentFixture::ClosedError, "lease is closed") { shared.value }
    retired.should eq(["dataa"])
    until second.state.ready?
      resources.pump.should be <= 6
      raise "Timed out waiting for resource b" if Time.instant > deadline
      sleep 1.millisecond
    end
    uploads.should eq(["a", "b"])
    resources.resident_bytes.should eq(4_i64)
    second.close
    resources.resident_bytes.should eq(0_i64)
    resources.close
    resources.closed?.should be_true
    expect_raises(ResidentFixture::ClosedError, "Resident set is closed") { resources.acquire("a") }
  ensure
    resources.try &.close
    loader.try &.close
    FileUtils.rm_r(root) if root
  end
end
