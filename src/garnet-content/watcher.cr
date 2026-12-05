module Garnet::Content
  # Watches an `AssetDatabase` for file changes and reimports affected resident assets.
  #
  # By default (`native: true`), uses an OS-native file watcher (`FSEvents` on
  # macOS, `inotify` on Linux, `FindFirstChangeNotificationW` on Windows) so
  # idle frames do not traverse the asset tree. On platforms without a native
  # backend (or when `native: false`), falls back to interval-gated polling.
  #
  # Call `#poll` from the owner thread of the subscribed resident sets, for
  # example once per frame. It rescans at most once per *interval*. When
  # anything changed, it builds one replacement manifest and calls
  # `ResidentSet#reimport` once per subscribed set, so all changed assets and
  # their leased dependents publish together in a single transaction.
  #
  # ```
  # watcher = Garnet::Content::Watcher.new(database)
  # watcher.subscribe(textures) # a ResidentSet loaded from database.manifest
  # watcher.on_change { |changes| editor.refresh(changes) }
  # # each frame:
  # watcher.poll
  # textures.pump
  # # on shutdown:
  # watcher.close
  # ```
  class Watcher
    # Returns the tickets returned by the last reimport, one per subscribed set.
    getter tickets = [] of Reimport
    # Number of full `AssetDatabase#scan` passes performed by this watcher.
    getter scan_count = 0_i64
    @targets = [] of Proc(String, Manifest, Reimport)
    @listeners = [] of Proc(Array(AssetDatabase::Change), Nil)
    @last : Time::Instant?
    @native : NativeWatch?
    @closed = false

    # Watches *database*, rescanning at most once per *interval*.
    def initialize(@database : AssetDatabase, @interval : Time::Span = 250.milliseconds, *, native : Bool = true)
      @native = native ? NativeWatch.open(@database.root) : nil
    end

    # Reports whether an OS-native file watcher is active.
    def native? : Bool
      @native.try(&.active?) || false
    end

    # Returns the active watch backend name (`"fsevents"`, `"inotify"`, `"win32"`, or `"poll"`).
    def backend : String
      if watch = @native
        return watch.backend if watch.active?
      end
      "poll"
    end

    # Releases the underlying OS file watcher handle, if any. Repeated calls are no-ops.
    def close : Nil
      return if @closed
      @closed = true
      @native.try &.close
      @native = nil
    end

    # Reports whether `#close` has been called.
    def closed? : Bool
      @closed
    end

    # Reimports changed assets into *resources* after each detected change.
    #
    # The set's loader must use the database's source manifest and root.
    def subscribe(resources : ResidentSet(T)) : Nil forall T
      @targets << ->(id : String, manifest : Manifest) { resources.reimport(id, manifest: manifest) }
    end

    # Calls *block* with the changes found by each poll that found any.
    def on_change(&block : Array(AssetDatabase::Change) ->) : Nil
      @listeners << block
    end

    # Rescans if the interval has elapsed (and the OS watcher observed changes
    # when native watching is active) and returns the detected changes.
    #
    # Pass `force: true` to scan regardless of the interval or OS watch state.
    def poll(*, force = false) : Array(AssetDatabase::Change)
      raise ClosedError.new("Asset watcher is closed") if @closed
      now = Time.instant
      return [] of AssetDatabase::Change if !force && throttled?(now)
      return [] of AssetDatabase::Change if !force && idle_native?(now)
      if force && (watch = @native) && watch.active?
        watch.changed?
      end

      @last = now
      @scan_count += 1
      changes = @database.scan
      @native.try &.refresh
      return changes if changes.empty?
      apply_changes(changes)
      changes
    end

    private def throttled?(now : Time::Instant) : Bool
      last = @last
      !last.nil? && now - last < @interval
    end

    private def idle_native?(now : Time::Instant) : Bool
      watch = @native
      return false unless watch && watch.active?
      if @last
        return false if watch.changed?
        @last = now
        true
      else
        watch.changed?
        false
      end
    end

    private def apply_changes(changes : Array(AssetDatabase::Change)) : Nil
      manifest = @database.manifest
      if changed = changes.find { |change| !change.kind.removed? && manifest[change.reference]? }
        @tickets = @targets.map(&.call(changed.reference, manifest))
      end
      @listeners.each &.call(changes)
    end
  end
end
