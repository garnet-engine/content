require "spec"
require "file_utils"
require "random/secure"
require "../src/garnet-content"

alias ReloadContent = Garnet::Content

private def with_reimport_fixture(resident_limit = 16_i64, &)
  root = File.join(Dir.tempdir, "garnet-reimport-#{Random::Secure.hex(8)}")
  Dir.mkdir(root)
  File.write(File.join(root, "a"), "a")
  File.write(File.join(root, "b"), "b")
  File.write(File.join(root, "image"), "old")
  manifest = ReloadContent::Manifest.new([
    ReloadContent::Asset.new("a", "a", ["image"]),
    ReloadContent::Asset.new("b", "b", ["image"]),
    ReloadContent::Asset.new("image", "image"),
  ])
  sealed = manifest.with_digests(root)
  loader = ReloadContent::Loader.new(sealed, root, capacity: 1)
  retired = [] of String
  store = ReloadContent::ResidentSet(String).new(loader, upload_budget: 4_i64, resident_limit: resident_limit,
    retire: ->(asset : String) { retired << asset; nil }) do |id, sources|
    pixels = sources["image"].open(&.gets_to_end)
    label = sources[id].open(&.gets_to_end)
    ReloadContent::Staged(String).new(4_i64, -> {
      raise IO::Error.new("invalid replacement") if pixels == "broken" && id == "b"
      label + pixels
    })
  end
  a, b = store.acquire("a"), store.acquire("b")
  pump_until(store) { a.state.ready? && b.state.ready? }
  yield root, manifest, store, a, b, retired
ensure
  store.try &.close
  loader.try &.close
  FileUtils.rm_r(root) if root
end

private def pump_until(store, &complete : -> Bool)
  deadline = Time.instant + 5.seconds
  until complete.call
    raise "Asset operation timed out" if Time.instant > deadline
    store.pump.should be <= 4_i64
    sleep 1.millisecond
  end
end

describe "transactional asset reimport" do
  it "refreshes live dependents and publishes them together across upload frames" do
    with_reimport_fixture do |root, manifest, store, a, b, retired|
      File.write(File.join(root, "image"), "new")
      candidate = store.reimport("image", manifest: manifest.with_digests(root))
      pending = store.acquire("image")
      pump_until(store) { store.resident_bytes == 12_i64 }
      candidate.state.pending?.should be_true
      pending.state.pending?.should be_true
      {a.value, b.value}.should eq({"aold", "bold"})
      retired.should be_empty
      store.pump.should eq(4_i64)
      candidate.state.ready?.should be_true
      a.value.should eq("anew")
      b.value.should eq("bnew")
      retired.should eq(["aold", "bold"])
      store.resident_bytes.should eq(8_i64)
      # Both queued and future acquisitions see the new manifest.
      a.close
      fresh = store.acquire("a")
      pump_until(store) { pending.state.ready? && fresh.state.ready? }
      pending.value.should eq("newnew")
      fresh.value.should eq("anew")
    end
  end

  it "reports the failing dependency when a replacement does not match the manifest" do
    with_reimport_fixture do |root, manifest, store, a, b, retired|
      File.write(File.join(root, "image"), "expected")
      revision = manifest.with_digests(root)
      File.write(File.join(root, "image"), "unexpected")
      candidate = store.reimport("a", manifest: revision)
      pump_until(store) { !candidate.state.pending? }
      candidate.state.failed?.should be_true
      candidate.error.not_nil!.asset_id.should eq("image")
      candidate.error.not_nil!.cause.should be_a(ReloadContent::ChangedSource)
      {a.value, b.value}.should eq({"aold", "bold"})
      retired.should be_empty
    end
  end

  it "requires enough resident capacity to retain both complete revisions" do
    with_reimport_fixture(12_i64) do |root, manifest, store, a, b, retired|
      File.write(File.join(root, "image"), "new")
      candidate = store.reimport("image", manifest: manifest.with_digests(root))
      pump_until(store) { !candidate.state.pending? }
      candidate.state.failed?.should be_true
      candidate.error.not_nil!.message.to_s.should contain("resident byte budget")
      {a.value, b.value}.should eq({"aold", "bold"})
      retired.should be_empty
      store.resident_bytes.should eq(8_i64)
    end
  end

  it "rolls back partially uploaded work and can retry after a failure" do
    with_reimport_fixture do |root, manifest, store, a, b, retired|
      File.write(File.join(root, "image"), "broken")
      candidate = store.reimport("image", manifest: manifest.with_digests(root))
      pump_until(store) { !candidate.state.pending? }
      candidate.state.failed?.should be_true
      candidate.error.not_nil!.asset_id.should eq("b")
      candidate.error.not_nil!.message.to_s.should contain("invalid replacement")
      a.value.should eq("aold")
      b.value.should eq("bold")
      retired.should eq(["abroken"])
      store.resident_bytes.should eq(8_i64)
      File.write(File.join(root, "image"), "ok")
      retry_import = store.reimport("image", manifest: manifest.with_digests(root))
      pump_until(store) { retry_import.state.ready? }
      {a.value, b.value}.should eq({"aok", "bok"})
    end
  end

  it "cancels a superseded request and retires only its staged resources" do
    with_reimport_fixture do |root, manifest, store, a, b, retired|
      File.write(File.join(root, "image"), "discard")
      previous = store.reimport("image", manifest: manifest.with_digests(root))
      pump_until(store) { store.resident_bytes == 12_i64 }
      File.write(File.join(root, "image"), "latest")
      latest = store.reimport("image", manifest: manifest.with_digests(root))
      previous.state.canceled?.should be_true
      retired.should eq(["adiscard"])
      pump_until(store) { latest.state.ready? }
      {a.value, b.value}.should eq({"alatest", "blatest"})
    end
  end
end
