require "spec"
require "../src/garnet-content"

alias LoaderFixture = Garnet::Content

private def empty_loader(jobs : Garnet::Jobs, capacity = 16)
  LoaderFixture::Loader.new(LoaderFixture::Manifest.new([] of LoaderFixture::Asset), Dir.tempdir, capacity, jobs: jobs)
end

# Spins (without the event loop, which raw threads in single-threaded builds
# must not use) until the block returns true.
private def spin_until(what : String, & : -> Bool) : Nil
  deadline = Time.instant + 5.seconds
  until yield
    raise "Timed out waiting for #{what}" if Time.instant > deadline
    Thread.yield
  end
end

# Both modes run with one decoding thread so queue order is deterministic:
# `Jobs.new(0)` makes the loader start its own thread in any build, and
# `Jobs.new(1)` runs decodes on the pool's worker in multithreaded builds.
{ {"its own thread", 0}, {"a Jobs worker", 1} }.each do |mode, workers|
  describe "Garnet::Content::Loader decoding on #{mode}" do
    it "picks its decode thread from the pool's parallelism" do
      jobs = Garnet::Jobs.new(workers)
      loader = empty_loader(jobs)
      loader.pooled?.should eq(jobs.parallel?)
      loader.jobs.should be(jobs)
      loader.pooled?.should be_false if workers == 0
    ensure
      loader.try &.close
      jobs.try &.close
    end

    it "decodes off the caller thread and propagates errors" do
      jobs = Garnet::Jobs.new(workers)
      loader = empty_loader(jobs)
      caller = Thread.current
      ok = loader.request([] of String) { |_| Thread.current.same?(caller) ? "caller" : "worker" }
      ok.wait.should eq("worker")
      ok.state.ready?.should be_true
      ok.done?.should be_true
      ok.value.should eq("worker")

      decode_failure = loader.request([] of String) { |_| raise IO::Error.new("bad bytes"); 0 }
      expect_raises(IO::Error, "bad bytes") { decode_failure.wait }
      decode_failure.state.failed?.should be_true
      expect_raises(IO::Error, "bad bytes") { decode_failure.value }

      resolve_failure = loader.request(["missing"]) { |_| 1 }
      expect_raises(KeyError) { resolve_failure.wait }
      resolve_failure.state.failed?.should be_true
    ensure
      loader.try &.close
      jobs.try &.close
    end

    it "bounds outstanding requests and frees capacity on completion or cancel" do
      jobs = Garnet::Jobs.new(workers)
      loader = empty_loader(jobs, capacity: 2)
      gate = Thread::Mutex.new
      first, second = gate.synchronize do
        a = loader.request([] of String) { |_| gate.synchronize { 1 } }
        b = loader.request([] of String) { |_| 2 }
        loader.try_request([] of String) { |_| 3 }.should be_nil
        expect_raises(LoaderFixture::Error, "Asset loader is full") { loader.request([] of String) { |_| 3 } }
        a.state.pending?.should be_true
        expect_raises(LoaderFixture::Error, "pending") { a.value }
        # Cancelling frees a slot at once, even though the job is queued.
        b.close
        third = loader.try_request([] of String) { |_| 3 }
        third.should_not be_nil
        loader.try_request([] of String) { |_| 4 }.should be_nil
        {a, third.not_nil!}
      end
      first.wait.should eq(1)
      second.wait.should eq(3)
      loader.request([] of String) { |_| 5 }.wait.should eq(5)
    ensure
      loader.try &.close
      jobs.try &.close
    end

    it "stops a canceled request before it decodes" do
      jobs = Garnet::Jobs.new(workers)
      loader = empty_loader(jobs)
      gate = Thread::Mutex.new
      decoded = Atomic(Int32).new(0)
      blocker, canceled = gate.synchronize do
        a = loader.request([] of String) { |_| gate.synchronize { decoded.add(1); 1 } }
        b = loader.request([] of String) { |_| decoded.add(10); 2 }
        b.close
        b.close
        b.closed?.should be_true
        b.state.canceled?.should be_true
        expect_raises(LoaderFixture::Error, "Asset request was canceled") { b.wait }
        expect_raises(LoaderFixture::Error, "Asset request was canceled") { b.value }
        {a, b}
      end
      blocker.wait.should eq(1)
      after = loader.request([] of String) { |_| 3 }
      after.wait.should eq(3) # runs after the canceled job on the same thread
      decoded.get.should eq(1)
      canceled.state.canceled?.should be_true
      # Closing a finished request keeps its result.
      blocker.close
      blocker.state.ready?.should be_true
      blocker.value.should eq(1)
    ensure
      loader.try &.close
      jobs.try &.close
    end

    it "closes by cancelling queued requests and waiting for running ones" do
      jobs = Garnet::Jobs.new(workers)
      loader = empty_loader(jobs)
      started = Atomic(Bool).new(false)
      finished = Atomic(Bool).new(false)
      queued_ran = Atomic(Bool).new(false)
      running = loader.request([] of String) do |_|
        started.set(true)
        stop = Time.instant + 50.milliseconds
        until Time.instant > stop
          Thread.yield
        end
        finished.set(true)
        1
      end
      queued = loader.request([] of String) { |_| queued_ran.set(true); 2 }
      spin_until("the decode to start") { started.get }
      loader.close
      finished.get.should be_true
      queued_ran.get.should be_false
      running.state.canceled?.should be_true
      queued.state.canceled?.should be_true
      expect_raises(LoaderFixture::Error, "canceled") { running.wait }
      loader.closed?.should be_true
      loader.close
      expect_raises(LoaderFixture::ClosedError, "closed") { loader.request([] of String) { |_| 1 } }
      expect_raises(LoaderFixture::ClosedError, "closed") { loader.try_request([] of String) { |_| 1 } }
    ensure
      loader.try &.close
      jobs.try &.close
    end
  end
end

describe Garnet::Content::Loader do
  it "returns nil instead of decoding inline when the job queue is full" do
    jobs = Garnet::Jobs.new(1, capacity: 1)
    next unless jobs.parallel? # Single-threaded builds use the loader's own thread.
    loader = empty_loader(jobs, capacity: 8)
    caller = Thread.current
    on_caller = Atomic(Int32).new(0)
    gate = Thread::Mutex.new
    started = Atomic(Bool).new(false)
    running, queued = gate.synchronize do
      a = loader.request([] of String) do |_|
        started.set(true)
        on_caller.add(1) if Thread.current.same?(caller)
        gate.synchronize { 1 }
      end
      spin_until("the worker to take the first decode") { started.get }
      b = loader.request([] of String) { |_| on_caller.add(1) if Thread.current.same?(caller); 2 }
      # The worker is busy and the pool queue holds `b`: no room, no inline run.
      loader.try_request([] of String) { |_| on_caller.add(1); 3 }.should be_nil
      expect_raises(LoaderFixture::Error, "Asset loader is full") { loader.request([] of String) { |_| on_caller.add(1); 3 } }
      {a, b}
    end
    running.wait.should eq(1)
    queued.wait.should eq(2) # waits for the worker rather than running here
    on_caller.get.should eq(0)
  ensure
    loader.try &.close
    jobs.try &.close
  end
end

describe "Garnet::Content::Loader's own decode thread" do
  it "retires its release queue when the loader closes" do
    jobs = Garnet::Jobs.new(0)
    loader = empty_loader(jobs)
    released = Atomic(Int32).new(0)
    decoder = loader.request([] of String) do |_|
      # A resource the decode thread owns, still unreleased when it exits.
      Garnet::ReleaseQueue.current.enqueue { released.add(1); nil }
      Thread.current
    end
    thread = decoder.wait
    thread.should_not be(Thread.current)
    loader.close
    released.get.should eq(1)
    Garnet::ReleaseQueue.for(thread).retired?.should be_true
  ensure
    jobs.try &.close
  end
end
