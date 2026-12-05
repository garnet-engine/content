require "garnet-jobs"
require "./manifest"

module Garnet::Content
  enum RequestState
    Pending
    Ready
    Failed
    Canceled
  end

  # :nodoc:
  #
  # The type-erased part of a `Request` that `Loader` tracks.
  abstract class AnyRequest
    private PENDING  = 0
    private READY    = 1
    private FAILED   = 2
    private CANCELED = 3

    # Raised inside a canceled decode job so it stops between steps.
    private class Canceled < Error
    end

    @phase = Atomic(Int32).new(PENDING)
    @closed = Atomic(Bool).new(false)

    # :nodoc:
    #
    # Cancels the request if it is still pending. Returns whether it did.
    def cancel_pending : Bool
      _, swapped = @phase.compare_and_set(PENDING, CANCELED, :acquire_release, :acquire)
      swapped
    end

    # Maps the phase to a state; *finished* tells whether the job returned.
    protected def phase_state(finished : Bool) : RequestState
      case @phase.get(:acquire)
      when CANCELED then RequestState::Canceled
      when PENDING  then RequestState::Pending
      when READY    then finished ? RequestState::Ready : RequestState::Pending
      else               finished ? RequestState::Failed : RequestState::Pending
      end
    end

    protected def canceled? : Bool
      @phase.get(:acquire) == CANCELED
    end

    # Runs the decode steps, stopping between them once the request is
    # canceled, and records the outcome unless the request was canceled.
    protected def execute(manifest : Manifest, root : Path | VFS | Pak, keys : Array(String),
                          on_error : Proc(Asset, Exception, Exception)?, & : Hash(String, Source) -> T) : T forall T
      raise Canceled.new if canceled?
      sources = case root
                in Path then manifest.resolve(root, keys, on_error: on_error)
                in VFS  then manifest.resolve(root, keys, on_error: on_error)
                in Pak  then manifest.resolve(root, keys, on_error: on_error)
                end
      raise Canceled.new if canceled?
      value = yield sources
      @phase.compare_and_set(PENDING, READY, :acquire_release, :relaxed)
      value
    rescue error
      @phase.compare_and_set(PENDING, FAILED, :acquire_release, :relaxed) unless error.is_a?(Canceled)
      raise error
    end
  end

  # One asset decode started by `Loader#request`.
  #
  # Poll `#state` (or `#done?`) and read `#value` once it is no longer
  # pending, or block in `#wait`.
  class Request(T) < AnyRequest
    # The decode job. Set right after construction.
    @future : Garnet::Jobs::Future(T)?
    # The loader's own decode thread when the loader isn't using `Jobs`.
    @thread : Loader::DecodeThread?
    # Set by `DecodeThread` once the job has returned (fallback mode only).
    @settled = Atomic(Bool).new(false)

    # :nodoc:
    def initialize(@thread : Loader::DecodeThread? = nil)
    end

    # :nodoc:
    protected def future=(@future : Garnet::Jobs::Future(T)) : Nil
    end

    protected def future : Garnet::Jobs::Future(T)
      @future.not_nil!
    end

    # :nodoc:
    def settled! : Nil
      @settled.set(true, :release)
    end

    # Returns the request's state. A request is `Pending` until its decode
    # job has returned, then `Ready` or `Failed`; `#close` on a pending
    # request makes it `Canceled` at once.
    def state : RequestState
      phase_state(finished?)
    end

    # Reports whether the request is no longer pending.
    def done? : Bool
      !state.pending?
    end

    # Cancels the request if it is still pending, so `#value` and `#wait`
    # raise `Content::Error` instead of returning a result. A decode job that
    # is already running stops at its next step (between resolving the
    # sources and decoding them) and its result is discarded. A completed
    # request keeps its result. Repeated calls have no effect.
    def close : Nil
      @closed.set(true, :release)
      cancel_pending
    end

    # Reports whether `#close` has run.
    def closed? : Bool
      @closed.get(:acquire)
    end

    # Older name for `#close`.
    @[Deprecated("Use `#close`")]
    def cancel : Nil
      close
    end

    # Returns the decoded value without blocking. Raises `Content::Error`
    # while pending or after cancellation, and re-raises a decode failure.
    def value : T
      result(state)
    end

    # Waits for the decode to finish and returns its value. Raises
    # `Content::Error` if the request is canceled, and re-raises a decode
    # failure.
    def wait : T
      raise Error.new("Asset request was canceled") if canceled?
      if thread = @thread
        thread.wait_until { canceled? || @settled.get(:acquire) }
      else
        # `join`, not `wait`: the decode must never run on the caller.
        begin
          future.join
        rescue
        end
      end
      result(state)
    end

    # :nodoc:
    #
    # Reports whether the decode job has returned, whatever its outcome.
    def finished? : Bool
      @thread ? @settled.get(:acquire) : future.done?
    end

    # :nodoc:
    #
    # Waits for the decode job to return, discarding its outcome. A canceled
    # job that no worker has started runs here and stops at once.
    def settle : Nil
      if thread = @thread
        thread.wait_until { @settled.get(:acquire) }
      else
        future.wait rescue nil
      end
    end

    private def result(state : RequestState) : T
      case state
      in .pending?  then raise Error.new("Asset request is pending")
      in .canceled? then raise Error.new("Asset request was canceled")
      in .failed?, .ready?
        # The job has returned, so this doesn't block or run anything.
        future.wait
      end
    end
  end

  # Resolves and decodes asset packages off the calling thread. The caller
  # publishes results and uploads GPU resources (see `ResidentSet`).
  #
  # At most *capacity* requests are outstanding at once: `#try_request`
  # returns `nil` and `#request` raises when the loader is full, so decoding
  # never falls back to running on the caller.
  #
  # Where decoding runs:
  #
  # - When *jobs* can run work in parallel (`Garnet::Jobs#parallel?`, which
  #   needs the `-Dpreview_mt -Dexecution_context` flags), decode jobs go to
  #   its workers with `Garnet::Jobs#try_submit`. A full job queue makes
  #   `#try_request` return `nil`; it never decodes inline.
  # - Otherwise (single-threaded builds, or a pool with no workers) the
  #   loader starts its own `garnet-assets` thread, as earlier versions did.
  #   Without workers `Jobs` would run each decode inline at request time,
  #   which would stall the frame loop for the whole decode. This fallback
  #   stays until multithreaded builds are the default; see
  #   `docs/threading.md`.
  #
  # The choice is made once, in `#initialize`; `#pooled?` reports it.
  #
  # ```
  # loader = Garnet::Content::Loader.new(manifest, "assets")
  # if request = loader.try_request(["level"]) { |sources| decode(sources) }
  #   # Later, on the frame loop:
  #   publish(request.value) if request.done?
  # end
  # loader.close
  # ```
  class Loader
    # :nodoc:
    #
    # The loader's own decode thread, used when its `Jobs` pool has no
    # workers. It only touches `Thread::Mutex` and `Thread::ConditionVariable`,
    # which are safe across threads in builds without `-Dpreview_mt`.
    class DecodeThread
      @lock = Thread::Mutex.new
      @work = Thread::ConditionVariable.new
      @finished = Thread::ConditionVariable.new
      @queue = Deque(Proc(Nil)).new
      @closed = false
      @thread : Thread? = nil

      def start : Nil
        @thread = Thread.new("garnet-assets") { run }
      end

      def push(job : Proc(Nil)) : Nil
        @lock.synchronize do
          @queue << job
          @work.signal
        end
      end

      # Blocks until the block returns true. The block is re-checked each
      # time a job finishes.
      def wait_until(& : -> Bool) : Nil
        @lock.synchronize do
          until yield
            @finished.wait(@lock)
          end
        end
      end

      # Drops queued jobs, wakes waiters and joins the thread after its
      # current job.
      def close : Nil
        @lock.synchronize do
          @closed = true
          @queue.clear
          @work.broadcast
          @finished.broadcast
        end
        @thread.try &.join
      end

      private def run : Nil
        loop do
          job = @lock.synchronize do
            while @queue.empty? && !@closed
              @work.wait(@lock)
            end
            @queue.shift?
          end
          break unless job
          job.call
          @lock.synchronize { @finished.broadcast }
        end
      ensure
        # Decoders may create thread-owned native resources (Spine assets,
        # for example) here; the thread is ending, so retire its queue.
        Garnet::ReleaseQueue.retire
      end
    end

    # Type-erased hooks for one request the loader still tracks.
    private record Tracked, pending : Proc(Bool), finished : Proc(Bool),
      cancel : Proc(Nil), settle : Proc(Nil)

    @lock = Thread::Mutex.new
    @requests = [] of Tracked
    @closed = false
    @root : Path | VFS | Pak
    @thread : DecodeThread?
    @owner = Thread.current
    getter manifest : Manifest
    # Returns the most requests that may be outstanding at once.
    getter capacity : Int32
    # Returns the pool decode jobs run on when `#pooled?`.
    getter jobs : Garnet::Jobs

    # Creates a loader for the assets in *manifest*, stored under *root*
    # (a filesystem directory, a layered `VFS`, or a `.pak` archive).
    #
    # *jobs* runs decodes when it has workers; otherwise the loader starts its
    # own thread (see the class documentation).
    def initialize(@manifest : Manifest, root : Path | String | VFS | Pak, @capacity : Int32 = 16, *,
                   @jobs : Garnet::Jobs = Garnet::Jobs.shared)
      raise ArgumentError.new("Asset request capacity must be positive") unless capacity > 0
      @root = case root
              when VFS, Pak
                root
              else
                resolved = Path.new(File.realpath(root))
                raise ArgumentError.new("Asset root must be a directory") unless Dir.exists?(resolved)
                resolved
              end
      unless @jobs.parallel?
        thread = DecodeThread.new
        thread.start
        @thread = thread
      end
    end

    # Reports whether decode jobs run on `#jobs`' workers rather than the
    # loader's own thread.
    def pooled? : Bool
      @thread.nil?
    end

    # Starts decoding *ids*, raising `Content::Error` when the loader is full.
    def request(ids : Enumerable(String), &decode : Hash(String, Source) -> T) : Request(T) forall T
      try_request(ids, &decode) || raise Error.new("Asset loader is full")
    end

    # Starts resolving *ids* (and their dependencies) from *manifest* and
    # passing the sources to *decode* off the calling thread. Returns `nil`
    # when `#capacity` requests are outstanding or the job pool's queue is
    # full; try again later.
    def try_request(ids : Enumerable(String), *, manifest : Manifest = @manifest,
                    on_resolve_error : Proc(Asset, Exception, Exception)? = nil,
                    &decode : Hash(String, Source) -> T) : Request(T)? forall T
      keys = ids.to_a.dup
      root = @root
      @lock.synchronize do
        raise ClosedError.new("Asset loader is closed") if @closed
        # Keep canceled jobs that are still running so `#close` waits for them.
        @requests.reject!(&.finished.call)
        return nil if @requests.count(&.pending.call) >= @capacity
        thread = @thread
        request = Request(T).new(thread)
        work = -> { request.execute(manifest, root, keys, on_resolve_error) { |sources| decode.call(sources) } }
        if thread
          future = Garnet::Jobs::Future(T).new(work)
          request.future = future
          thread.push(-> { future.work; request.settled! })
        else
          submitted = @jobs.try_submit(&work)
          return nil unless submitted
          request.future = submitted
        end
        @requests << Tracked.new(-> { request.state.pending? }, -> { request.finished? },
          -> { request.cancel_pending; nil }, -> { request.settle })
        request
      end
    end

    # Cancels outstanding requests, then waits for decode jobs that already
    # started. Their canceled results are discarded. Repeated calls have no
    # effect; later requests raise `ClosedError`. Call it on the thread that
    # created the loader.
    def close : Nil
      raise Error.new("Close the loader on its creating thread") unless Thread.current.same?(@owner)
      requests = @lock.synchronize do
        return if @closed
        @closed = true
        pending = @requests
        @requests = [] of Tracked
        pending
      end
      requests.each(&.cancel.call)
      if thread = @thread
        thread.close
      else
        # Canceled jobs that haven't started run here and stop at once.
        requests.each(&.settle.call)
      end
    end

    # Reports whether `#close` has run.
    def closed? : Bool
      @lock.synchronize { @closed }
    end
  end
end
