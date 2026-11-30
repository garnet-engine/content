module Garnet::Content
  # Polls an `AssetDatabase` for file changes and reimports affected resident assets.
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
  # ```
  class Watcher
    # Returns the tickets returned by the last reimport, one per subscribed set.
    getter tickets = [] of Reimport
    @targets = [] of Proc(String, Manifest, Reimport)
    @listeners = [] of Proc(Array(AssetDatabase::Change), Nil)
    @last : Time::Instant?

    # Watches *database*, rescanning at most once per *interval*.
    def initialize(@database : AssetDatabase, @interval : Time::Span = 250.milliseconds)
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

    # Rescans if the interval has elapsed and returns the detected changes.
    #
    # Pass `force: true` to scan regardless of the interval.
    def poll(*, force = false) : Array(AssetDatabase::Change)
      now = Time.instant
      if !force && (last = @last) && now - last < @interval
        return [] of AssetDatabase::Change
      end
      @last = now
      changes = @database.scan
      return changes if changes.empty?
      manifest = @database.manifest
      if changed = changes.find { |change| !change.kind.removed? && manifest[change.reference]? }
        @tickets = @targets.map(&.call(changed.reference, manifest))
      end
      @listeners.each &.call(changes)
      changes
    end
  end
end
