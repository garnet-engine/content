module Garnet::Content
  # A worker prepares the data and the owner later runs the upload.
  record Staged(T), bytes : Int64, upload : Proc(T)

  # Wraps the failure that stopped a reimport of *asset_id*; `#cause` holds it.
  class ReimportError < Error
    getter asset_id : String

    def initialize(@asset_id, error : Exception)
      super("Reimport #{asset_id}: #{error.message}", cause: error)
    end
  end

  # Observe on the resident set's owner thread after pumping.
  class Reimport
    getter state = RequestState::Pending
    getter error : ReimportError?

    protected def complete(@state : RequestState, @error : ReimportError? = nil) : Nil
    end
  end

  # Holds one reference to a shared asset in its resident set.
  #
  # Check `#state` on the owner thread before reading `#value`. Call `#close`
  # on that thread when finished to release this reference.
  class AssetLease(T)
    getter id : String
    @closed = false

    protected def initialize(@resources : ResidentSet(T), @id)
    end

    def state : RequestState
      @closed ? RequestState::Canceled : @resources.state(id)
    end

    # Returns the published asset. Raises `ClosedError` after `#close`.
    def value : T
      raise ClosedError.new("Asset lease is closed") if @closed
      @resources.value(id)
    end

    # Releases this reference. Repeated calls have no effect.
    def close : Nil
      return if @closed
      @resources.check_mutation
      @closed = true
      @resources.release(id)
    end

    # Reports whether `#close` has run.
    def closed? : Bool
      @closed
    end
  end

  # Owner-thread asset sharing and publication over the existing decode worker.
  class ResidentSet(T)
    private class Entry(T)
      property request : Request(Staged(T))?
      property state = RequestState::Pending
      property users = 1
      property bytes = 0_i64
      property result : T?
      property error : Exception?

      def initialize(@request)
      end
    end

    private class Import(T)
      getter id : String, manifest : Manifest, roots : Array(String)
      getter dependencies : Hash(String, Array(String))
      getter ticket = Reimport.new
      getter prepared = [] of Tuple(T, Int64)
      property request : Request(Array(Staged(T)))?
      property stages : Array(Staged(T))?
      property remaining_bytes = 0_i64

      def initialize(@id, @manifest, @roots, @dependencies)
      end
    end

    private class UploadBudget(C)
      getter bytes = 0_i64
      @count = 0

      def initialize(@limit : Int64, @max_count : C)
      end

      def take(bytes : Int64) : Bool
        return false if @count >= @max_count || bytes > @limit - @bytes
        @bytes += bytes
        @count += 1
        true
      end
    end

    @entries = {} of String => Entry(T)
    @manifest : Manifest
    @import : Import(T)?
    @owner = Thread.current
    @closed = false
    @pumping = false
    @retiring = false
    getter resident_bytes = 0_i64

    def initialize(@loader : Loader, *, @upload_budget : Int64,
                   @resident_limit : Int64 = Int64::MAX, @upload_count = 8,
                   @retire : Proc(T, Nil)? = nil,
                   &@decode : String, Hash(String, Source) -> Staged(T))
      unless upload_budget > 0 && resident_limit > 0 && upload_count > 0
        raise ArgumentError.new("Asset budgets must be positive")
      end
      @manifest = @loader.manifest
    end

    # Acquires a lease for *id*, sharing an existing request when possible.
    #
    # Drive `#pump` on the owner thread to publish completed work.
    def acquire(id : String) : AssetLease(T)
      check_mutation
      raise ClosedError.new("Resident set is closed") if @closed
      if entry = @entries[id]?
        entry.users += 1
      else
        @entries[id] = Entry(T).new(@import ? nil : submit(id))
      end
      AssetLease(T).new(self, id)
    end

    # Stage the changed asset and its resident dependents, then publish on pump.
    def reimport(id : String, *, manifest : Manifest = @manifest) : Reimport
      check_mutation
      raise ClosedError.new("Resident set is closed") if @closed

      begin
        batch = plan_reimport(id, manifest)
      rescue error
        ticket = Reimport.new
        ticket.complete(:failed, reimport_error(id, error))
        return ticket
      end
      cancel_reimport
      @import = batch
      batch.ticket
    end

    # Call once per frame on the renderer owner. Bytes are estimated by the decoder.
    def pump : Int64
      check_mutation
      raise ClosedError.new("Resident set is closed") if @closed

      budget = UploadBudget.new(@upload_budget, @upload_count)
      @pumping = true
      begin
        pump_reimport(budget)
        @entries.each do |id, entry|
          next unless entry.state.pending?
          begin
            next if !entry.request && @import
            request = entry.request ||= submit(id)
            next unless request && !request.state.pending?
            stage = request.value
            check_size(stage.bytes)
            reserved = @import.try(&.remaining_bytes) || 0_i64
            next if stage.bytes > @resident_limit - resident_bytes - reserved
            next unless budget.take(stage.bytes)

            entry.result = stage.upload.call
            entry.bytes = stage.bytes
            @resident_bytes += stage.bytes
            entry.state = :ready
          rescue error
            entry.error = error
            entry.state = :failed
          end
          entry.request = nil
        end
      ensure
        @pumping = false
      end
      budget.bytes
    end

    # Cancels pending work and releases every resident asset. Repeated calls
    # have no effect. Later `#acquire`, `#reimport` and `#pump` calls raise
    # `ClosedError`.
    def close : Nil
      check_mutation
      return if @closed
      @closed = true
      error = nil
      begin
        cancel_reimport
      rescue failure
        error = failure
      end
      @entries.each_value do |entry|
        dispose(entry)
      rescue failure
        error ||= failure
      end
      @entries.clear
      raise error if error
    end

    # Reports whether `#close` has run.
    def closed? : Bool
      @closed
    end

    protected def check_mutation : Nil
      check_owner
      if @pumping || @retiring
        raise Error.new("Asset uploads and retirement cannot mutate the resident set")
      end
    end

    protected def state(id : String) : RequestState
      check_owner
      @entries[id]?.try(&.state) || RequestState::Canceled
    end

    protected def value(id : String) : T
      check_owner
      entry = @entries[id]? || raise Error.new("Resident asset was released")
      if error = entry.error
        raise error
      end
      raise Error.new("Resident asset is pending") unless entry.state.ready?
      entry.result.as(T)
    end

    protected def release(id : String) : Nil
      return unless entry = @entries[id]?
      entry.users -= 1
      return unless entry.users == 0
      @entries.delete(id)
      begin
        cancel_reimport if @import.try(&.dependencies.has_key?(id))
      ensure
        dispose(entry)
      end
    end

    private def dispose(entry : Entry(T)) : Nil
      entry.request.try &.close
      if entry.state.ready?
        @resident_bytes -= entry.bytes
        retire(entry.result.as(T))
      end
    end

    private def submit(id : String) : Request(Staged(T))?
      @loader.try_request([id], manifest: @manifest) { |sources| @decode.call(id, sources) }
    end

    private def plan_reimport(id : String, manifest : Manifest) : Import(T)
      previous = @manifest.assets.to_h { |asset| {asset.id, asset} }
      same_manifest = manifest.same?(@manifest)
      candidate = same_manifest ? previous : manifest.assets.to_h { |asset| {asset.id, asset} }
      raise KeyError.new("Unknown asset #{id}") unless candidate.has_key?(id)

      changes = Set{id}
      unless same_manifest
        (previous.keys | candidate.keys).each do |key|
          before, after = previous[key]?, candidate[key]?
          if !before || !after || before.path != after.path ||
             before.sha256 != after.sha256 || before.dependencies != after.dependencies
            changes.add(key)
          end
        end
      end
      roots = changes.select { |key| candidate.has_key?(key) }.to_a
      dependencies = {} of String => Array(String)
      @entries.each do |key, entry|
        old_closure = previous.has_key?(key) ? @manifest.closure([key]) : [] of Asset
        new_closure = if same_manifest
                        old_closure
                      elsif candidate.has_key?(key)
                        manifest.closure([key])
                      else
                        [] of Asset
                      end
        next unless old_closure.any? { |asset| changes.includes?(asset.id) } ||
                    new_closure.any? { |asset| changes.includes?(asset.id) }
        if new_closure.empty?
          raise ReimportError.new(key, IO::Error.new("Candidate removes a leased asset"))
        end
        if entry.state.pending? && entry.request
          raise ReimportError.new(key, IO::Error.new("Initial asset request is still pending"))
        end
        dependencies[key] = new_closure.map(&.id)
      end
      Import(T).new(id, manifest, roots | dependencies.keys, dependencies)
    end

    private def pump_reimport(budget : UploadBudget) : Nil
      return unless batch = @import
      asset_id = batch.id
      begin
        unless stages = batch.stages
          request = batch.request ||= submit_reimport(batch)
          return unless request && !request.state.pending?
          stages = request.value
          available = @resident_limit - resident_bytes
          batch.dependencies.each_key.zip(stages.each).each do |key, stage|
            asset_id = key
            check_size(stage.bytes)
            if stage.bytes > available
              raise IO::Error.new("Replacement resources exceed available resident byte budget")
            end
            available -= stage.bytes
          end
          batch.remaining_bytes = @resident_limit - resident_bytes - available
          batch.stages = stages
          batch.request = nil
        end

        keys = batch.dependencies.keys
        while batch.prepared.size < stages.size
          index = batch.prepared.size
          stage = stages[index]
          asset_id = keys[index]
          return unless budget.take(stage.bytes)
          batch.prepared << {stage.upload.call, stage.bytes}
          @resident_bytes += stage.bytes
          batch.remaining_bytes -= stage.bytes
        end
      rescue error
        @import = nil
        batch.ticket.complete(:failed, reimport_error(asset_id, error))
        discard(batch)
        return
      end
      publish(batch)
    end

    private def submit_reimport(batch : Import(T)) : Request(Array(Staged(T)))?
      on_error = ->(asset : Asset, error : Exception) { reimport_error(asset.id, error).as(Exception) }
      @loader.try_request(batch.roots, manifest: batch.manifest, on_resolve_error: on_error) do |sources|
        batch.dependencies.map do |key, closure|
          @decode.call(key, closure.to_h { |dependency| {dependency, sources[dependency]} })
        rescue error
          raise reimport_error(key, error)
        end
      end
    end

    private def publish(batch : Import(T)) : Nil
      previous = [] of T
      batch.dependencies.each_key.zip(batch.prepared.each).each do |key, (result, bytes)|
        entry = @entries[key]
        if entry.state.ready?
          previous << entry.result.as(T)
          @resident_bytes -= entry.bytes
        end
        entry.result = result
        entry.bytes = bytes
        entry.state = :ready
        entry.error = nil
      end
      @manifest = batch.manifest
      @import = nil
      batch.ticket.complete(:ready)
      retire_all(previous)
    end

    private def cancel_reimport : Nil
      return unless batch = @import
      @import = nil
      batch.ticket.complete(:canceled)
      discard(batch)
    end

    private def discard(batch : Import(T)) : Nil
      batch.request.try &.close
      batch.prepared.each { |_, bytes| @resident_bytes -= bytes }
      retire_all(batch.prepared.map(&.[0]))
    end

    private def check_size(bytes : Int64) : Nil
      unless 0 <= bytes <= {@upload_budget, @resident_limit}.min
        raise ArgumentError.new("Asset exceeds its upload or resident byte budget")
      end
    end

    private def reimport_error(id : String, error : Exception) : ReimportError
      error.as?(ReimportError) || ReimportError.new(id, error)
    end

    private def retire_all(resources : Array(T)) : Nil
      failure = nil
      resources.each do |resource|
        retire(resource)
      rescue error
        failure ||= error
      end
      raise failure if failure
    end

    private def retire(resource : T) : Nil
      @retiring = true
      @retire.try &.call(resource)
    ensure
      @retiring = false
    end

    private def check_owner : Nil
      raise Error.new("Resident set belongs to its creating thread") unless Thread.current.same?(@owner)
    end
  end
end
