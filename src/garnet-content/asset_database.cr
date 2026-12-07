require "json"
require "uuid"
require "./import_log"
require "./asset_query"
require "./thumbnail_task"

module Garnet::Content
  # Reports an invalid asset reference, sidecar or database operation.
  class AssetError < Error
  end

  # Tracks the editable source assets of a project directory.
  #
  # Each tracked file has a sidecar named `<file>.garnet.json` beside it:
  #
  # ```json
  # {"guid": "8d0c…", "kind": "scene", "id": "example.gate_scene", "settings": {}}
  # ```
  #
  # * `guid` is the stable identity. It survives renames and moves as long as
  #   the sidecar moves with its file (see `#move`).
  # * `kind` selects the registered `Importer`.
  # * `id` is an optional readable logical ID. Code and documents can refer to
  #   an asset by its `id` or its GUID (`Entry#reference` prefers the `id`).
  # * `settings` are the per-asset import settings: only those that differ
  #   from the importer's defaults (see `Importer#validate_settings`).
  # * `labels` is an optional list of labels (`"biome:coast"`, `"keep"`)
  #   that searches match with `label:` (see `AssetQuery`).
  #
  # `#scan` creates sidecars for new files whose extension belongs to a
  # registered importer, records each file's SHA-256 revision, runs the
  # importer's dependency extraction hook and reports what changed. Directories
  # starting with `.` are skipped; derived artifacts live in `.garnet/artifacts`
  # by default.
  #
  # When the database is given an artifact cache folder (as a project's
  # is), what a scan learns is kept in a persistent index beside it
  # (`#index_path`), so a new database over a large project rereads only
  # what changed: an asset
  # whose file and sidecar keep their modification times and sizes is
  # taken from the index without reading either, and one whose file was
  # touched but hashes the same keeps its recorded dependencies.
  #
  # ```
  # database = Garnet::Content::AssetDatabase.new("assets")
  # database.register(MyTextureImporter.new)
  # database.scan
  # database.kind?("ui/button")      # => "texture"
  # database.import("ui/button")     # => cached derived artifact
  # database.dependents("ui/button") # => assets that reference it
  # loader = Garnet::Content::Loader.new(database.manifest, database.root)
  # ```
  class AssetDatabase
    # The suffix appended to a tracked file's name to form its sidecar.
    SIDECAR = ".garnet.json"

    # Describes one asset change found by `#scan`.
    enum ChangeKind
      Added
      Modified
      Moved
      Removed
    end

    # One change reported by `#scan`.
    record Change, kind : ChangeKind, guid : String, reference : String, path : String, previous_path : String? = nil

    # When a source file and its sidecar last changed, and their sizes:
    # modification seconds, nanoseconds and size of each. A scan rereads
    # an asset only when its stamp changed.
    alias Stamp = Tuple(Int64, Int32, Int64, Int64, Int32, Int64)

    # A stamp no file has, which forces the next scan to reread an asset.
    STALE_STAMP = {0_i64, 0, -1_i64, 0_i64, 0, -1_i64}

    # One tracked asset.
    class Entry
      # Returns the stable GUID, the package-relative path and the kind.
      getter guid : String, path : String, kind : String
      # Returns the optional readable logical ID.
      getter id : String?
      # Returns the SHA-256 revision of the source file.
      getter revision : String
      # Returns the per-asset import settings: those that differ from the
      # importer's defaults, with per-platform overrides.
      getter settings : JSON::Any
      # The asset's labels, as its sidecar lists them.
      getter labels : Array(String)
      # Returns the GUIDs of resolved dependencies.
      getter dependencies : Array(String)
      # Returns references the dependency hook reported that match no asset.
      getter unresolved : Array(String)
      protected property stamp : Stamp
      protected property raw_dependencies : Array(String)
      protected setter labels : Array(String)

      protected def initialize(@guid, @path, @kind, @id, @revision, @settings, @raw_dependencies, @stamp,
                               @labels = [] of String)
        @dependencies = [] of String
        @unresolved = [] of String
      end

      # The source file's size in bytes, as of the last scan.
      def size : Int64
        @stamp[2]
      end

      # When the source file last changed, as of the last scan.
      def modified : Time
        Time.unix(@stamp[0]) + @stamp[1].nanoseconds
      end

      # Returns the logical ID when present, otherwise the GUID.
      def reference : String
        @id || @guid
      end

      protected def resolve(dependencies : Array(String), unresolved : Array(String)) : Nil
        @dependencies = dependencies
        @unresolved = unresolved
      end
    end

    # Returns the absolute project asset directory.
    getter root : String
    # Returns the derived-artifact cache.
    getter cache : ArtifactCache
    # Import outcomes, kept beside the cache (see `#import_status`).
    getter import_log : ImportLog
    # The platforms imports target, in override order: each one's
    # `"platforms"` settings overrides apply to imports (see
    # `Importer.resolve_settings`). Empty by default, so imports use the
    # base settings. A build sets them from its target, such as
    # `["desktop", "metal"]` or `["ios", "metal"]`.
    property platforms : Array(String) = [] of String
    # Where the persistent index lives, or nil when the database keeps
    # none (see `AssetIndex`).
    getter index_path : String?
    # Monotonic revision bumped whenever the database's entry table changes.
    getter revision : UInt64 = 0_u64
    @importers = {} of String => Importer
    @ignores = [] of String -> Bool
    @entries = {} of String => Entry
    @references = {} of String => Set(String)
    # Entries by path and by logical ID, rebuilt with `@entries`.
    @by_path = {} of String => Entry
    @by_id = {} of String => Entry
    # Entries read from the persistent index, by path, until the first scan.
    @indexed : Hash(String, Entry)?
    @index_dirty = false

    # Opens the asset directory *root*. Artifacts default to `<root>/.garnet/artifacts`.
    # *platforms* sets `#platforms`. With a *cache* folder, the persistent
    # index defaults to `asset-index.json` beside it (so a project's
    # `.garnet/artifacts` gets `.garnet/asset-index.json`); pass *index* to
    # put it elsewhere, or `persist_index: false` to keep none. Without
    # either, the database keeps no index, so opening a folder of assets
    # in a test or a build step writes nothing into it until it imports.
    def initialize(root : String, *, cache : String? = nil, platforms : Enumerable(String) = [] of String,
                   index : String? = nil, persist_index : Bool = true)
      @platforms = platforms.to_a
      @root = File.realpath(root)
      raise AssetError.new("Asset root must be a directory") unless Dir.exists?(@root)
      @cache = ArtifactCache.new(cache || File.join(@root, ".garnet", "artifacts"))
      @import_log = ImportLog.new(@cache.directory)
      @index_path = if !persist_index
                      nil
                    elsif index
                      index
                    elsif cache
                      File.join(File.dirname(@cache.directory), "asset-index.json")
                    end
    end

    # Registers the importer for its kind. Duplicate kinds raise `ArgumentError`.
    def register(importer : Importer) : Nil
      if importer.kind.empty? || @importers.has_key?(importer.kind)
        raise ArgumentError.new("Invalid or duplicate importer kind #{importer.kind}")
      end
      @importers[importer.kind] = importer
    end

    # Leaves out every file *predicate* claims, given its package-relative
    # path with `/` separators: such a file gets no sidecar, and `#scan`
    # neither tracks it nor imports it. Use it for files another asset owns,
    # such as the side files an editable document keeps beside its main
    # file. A tracked file that becomes ignored is reported as removed.
    def ignore(&predicate : String -> Bool) : Nil
      @ignores << predicate
    end

    # Whether an `#ignore` predicate claims package-relative *path*.
    def ignored?(path : String) : Bool
      @ignores.any?(&.call(path))
    end

    # Registers each process-wide default importer (see `Importer.register`)
    # whose kind has no importer yet, and returns the ones it registered.
    #
    # `AssetDatabase.new` starts without importers; call this to adopt the
    # defaults of the format shards the application requires. Register custom
    # importers first: they keep their kinds, and `#scan` assigns a shared
    # extension to the importer registered earliest.
    #
    # ```
    # require "garnet-svg"
    # database = Garnet::Content::AssetDatabase.new("assets")
    # database.register(MyTextureImporter.new)
    # database.register_defaults # adds "svg" and any other linked defaults
    # ```
    def register_defaults : Array(Importer)
      added = Importer.defaults.reject { |importer| @importers.has_key?(importer.kind) }
      added.each { |importer| register(importer) }
      added
    end

    # Returns the importer registered for *kind*, or `nil`.
    def importer?(kind : String) : Importer?
      @importers[kind]?
    end

    # Starts tracking the file at package-relative *path* with *kind*.
    #
    # Writes its sidecar and returns the new entry. Raises if it is already
    # tracked. *settings* are checked by the kind's importer, which keeps
    # only those that differ from its defaults.
    def track(path : String, kind : String, *, id : String? = nil, settings : JSON::Any? = nil,
              labels : Enumerable(String) = [] of String) : Entry
      relative = normalize(path)
      raise AssetError.new("#{relative} is already tracked") if File.exists?(absolute(relative) + SIDECAR)
      raise AssetError.new("Duplicate asset ID #{id}") if id && entry?(id)
      checked = settings.try { |values| check_settings(relative, kind, values) } || empty_settings
      write_sidecar(relative, UUID.random.to_s, kind, id, checked, labels: clean_labels(labels))
      scan
      entry?(relative) || raise AssetError.new("Could not track #{relative}")
    end

    # Rescans the directory and returns what changed since the last scan.
    #
    # Unchanged files (same size and modification times as the file and its
    # sidecar) are not reread. Dependencies are resolved after all files are known.
    def scan : Array(Change)
      read_index
      found = {} of String => Entry
      each_file do |relative|
        sidecar = absolute(relative) + SIDECAR
        sidecar_info = File.info?(sidecar)
        unless sidecar_info
          importer = importer_for(relative)
          next unless importer
          write_sidecar(relative, UUID.random.to_s, importer.kind, nil, empty_settings)
          sidecar_info = File.info(sidecar)
        end
        entry = load_entry(relative, sidecar, sidecar_info, found)
        found[entry.guid] = entry
      end
      changes = changes_since(found)
      @index_dirty ||= !changes.empty? || (@indexed.try(&.size) || found.size) != found.size
      @indexed = nil
      @entries = found
      rebuild_lookup
      resolve_dependencies
      write_index
      changes
    end

    # What changed between the entries the last scan found and *found*.
    private def changes_since(found : Hash(String, Entry)) : Array(Change)
      changes = [] of Change
      @entries.each do |guid, previous|
        if current = found[guid]?
          if current.path != previous.path
            changes << Change.new(:moved, guid, current.reference, current.path, previous.path)
          elsif current.revision != previous.revision || current.settings != previous.settings ||
                current.raw_dependencies != previous.raw_dependencies || current.kind != previous.kind ||
                current.id != previous.id || current.labels != previous.labels
            changes << Change.new(:modified, guid, current.reference, current.path)
          end
        else
          changes << Change.new(:removed, guid, previous.reference, previous.path)
        end
      end
      found.each do |guid, entry|
        changes << Change.new(:added, guid, entry.reference, entry.path) unless @entries.has_key?(guid)
      end
      changes
    end

    # Lists tracked entries, optionally only those of *kind*, ordered by path.
    def entries(kind : String? = nil) : Array(Entry)
      list = @entries.values
      list = list.select(&.kind.==(kind)) if kind
      list.sort_by(&.path)
    end

    # Returns the entry for a GUID, logical ID or package-relative path, or `nil`.
    def entry?(reference : String) : Entry?
      @entries[reference]? || @by_id[reference]? || @by_path[reference]? || path_entry?(reference)
    end

    # On Windows, finds an entry by a path written with `\\` separators.
    private def path_entry?(reference : String) : Entry?
      posix = posix_separators(reference)
      return if posix == reference
      @by_path[Path.posix(posix).normalize.to_s]?
    end

    # Number of tracked entries without allocating or sorting.
    def size : Int32
      @entries.size
    end

    private def rebuild_lookup : Nil
      @by_path = @entries.each_value.to_h { |entry| {entry.path, entry} }
      @by_id = {} of String => Entry
      @entries.each_value { |entry| entry.id.try { |id| @by_id[id] = entry } }
      @revision &+= 1_u64
    end

    # Returns the entry for *reference*, raising `AssetError` if it is unknown.
    def entry(reference : String) : Entry
      entry?(reference) || raise AssetError.new("Unknown asset #{reference}")
    end

    # Returns the kind of *reference*, or `nil` if it is unknown.
    def kind?(reference : String) : String?
      entry?(reference).try(&.kind)
    end

    # Lists the references (logical IDs, else GUIDs) of assets of *kind*.
    def ids(kind : String) : Array(String)
      entries(kind).map(&.reference)
    end

    # Opens the current source file of *reference*.
    def source(reference : String) : FileSource
      FileSource.new(absolute(entry(reference).path))
    end

    # Returns the import settings of *reference*, as its sidecar stores them
    # (including any per-platform overrides).
    def settings(reference : String) : JSON::Any
      entry(reference).settings
    end

    # Returns the settings *reference* imports with: its sidecar settings
    # with the overrides for `#platforms` applied, and the importer's
    # defaults for the rest.
    def effective_settings(reference : String) : JSON::Any
      resolved(entry(reference))
    end

    # The settings *entry* imports with (see `#effective_settings`).
    private def resolved(entry : Entry) : JSON::Any
      settings = Importer.resolve_settings(entry.settings, @platforms)
      @importers[entry.kind]?.try(&.complete_settings(settings)) || settings
    end

    # Replaces the sidecar data of *reference*: its import *settings*
    # (checked by its importer, which keeps only those that differ from its
    # defaults), logical *id* or *labels*. Labels take effect at once;
    # settings and the ID on the next `#scan`, which reports the asset as
    # modified.
    def update(reference : String, *, settings : JSON::Any? = nil, id : String? = nil,
               labels : Enumerable(String)? = nil) : Nil
      current = entry(reference)
      if id && (other = entry?(id)) && !other.same?(current)
        raise AssetError.new("Duplicate asset ID #{id}")
      end
      settings = check_settings(current.path, current.kind, settings) if settings
      new_labels = labels.try { |list| clean_labels(list) } || current.labels
      write_sidecar(current.path, current.guid, current.kind, id || current.id, settings || current.settings, labels: new_labels)
      current.labels = new_labels
      # The rewrite may land within the file system's timestamp resolution
      # of the last scan; forget the stamp so the next scan rereads it.
      current.stamp = STALE_STAMP
      @index_dirty = true
    end

    # *settings* for asset *path* of *kind*, checked by its importer.
    private def check_settings(path : String, kind : String, settings : JSON::Any) : JSON::Any
      importer = @importers[kind]? || return settings
      importer.validate_settings(settings)
    rescue error : ArgumentError
      raise AssetError.new("#{path}: #{error.message}")
    end

    # *labels* trimmed, without blanks or repeats, in order.
    private def clean_labels(labels : Enumerable(String)) : Array(String)
      labels.map(&.strip).reject!(&.empty?).uniq!
    end

    # The settings keys of *reference*'s sidecar that only repeat its
    # importer's defaults (sidecars written before defaults were left out
    # have them); `#compact_sidecars` removes them.
    def pinned_defaults(reference : String) : Array(String)
      current = entry(reference)
      @importers[current.kind]?.try(&.default_keys(current.settings)) || [] of String
    end

    # Rewrites every sidecar whose settings repeat importer defaults
    # (`#pinned_defaults`) without them, and returns those assets' paths.
    # Imports are unchanged: the defaults apply either way. Takes effect on
    # the next `#scan`.
    def compact_sidecars : Array(String)
      entries.compact_map do |current|
        next if pinned_defaults(current.guid).empty?
        update(current.guid, settings: current.settings)
        current.path
      end
    end

    # Returns the derived artifact of *reference*, importing it on a cache miss.
    #
    # Assets without a registered importer return their source. Each import
    # is recorded in `#import_log` (see `#import_status`).
    def import(reference : String) : Source
      import(reference, force: false)
    end

    # Imports *reference* again even when its artifact is cached, replacing
    # that artifact, and returns it. Use it after an importer's behavior
    # changed without a version bump, or to check an import by hand. If the
    # import fails, the cached artifact stays and the failure is recorded.
    def reimport(reference : String) : Source
      import(reference, force: true)
    end

    private def import(reference : String, *, force : Bool) : Source
      current = entry(reference)
      source = FileSource.new(absolute(current.path))
      raise ChangedSource.new("Content changed since the last scan: #{current.path}") unless source.revision == current.revision
      task = import_task(current.guid) || return source
      force ? task.run : task.fetch
    end

    # The work of importing *reference*, to run on any thread (see
    # `ImportTask`), or nil when its kind has no importer.
    def import_task(reference : String) : ImportTask?
      current = entry(reference)
      importer = @importers[current.kind]? || return
      settings = resolved(current)
      ImportTask.new(current.guid, @cache.key(current.revision, settings, importer), absolute(current.path),
        current.revision, settings, importer, @cache, @import_log)
    end

    # The outcome of *reference*'s latest import, if it was ever imported.
    # Compare its `ImportStatus#key` with `#artifact_key` to tell whether
    # it describes the current source and settings.
    def import_status(reference : String) : ImportStatus?
      @import_log[entry(reference).guid]?
    end

    # The artifact cache key *reference* imports to with its current
    # source, settings and `#platforms`, or nil when it has no importer.
    def artifact_key(reference : String) : String?
      current = entry(reference)
      importer = @importers[current.kind]? || return
      @cache.key(current.revision, resolved(current), importer)
    end

    # The artifact of *reference*'s newest successful import, if it is
    # still cached, even when a later import failed.
    def last_good_artifact(reference : String) : FileSource?
      key = import_status(reference).try(&.last_good) || return
      @cache.includes?(key) ? FileSource.new(@cache.path(key)) : nil
    end

    # Returns the derived artifact of *reference* as a file in the cache.
    #
    # Assets without an importer are copied into the cache unchanged. With
    # *fallback*, an import that fails returns `#last_good_artifact` instead
    # of raising, when there is one; `#import_status` still reports the
    # failure.
    def artifact(reference : String, *, fallback : Bool = false) : FileSource
      imported = begin
        import(reference)
      rescue error : ChangedSource
        raise error
      rescue error
        raise error unless fallback && (last = last_good_artifact(reference))
        return last
      end
      return imported if imported.is_a?(FileSource) && imported.path.starts_with?(@cache.directory)
      current = entry(reference)
      @cache.fetch(Content.sha256("copy\0#{current.revision}")) { |io| imported.open { |input| IO.copy(input, io) } }
    end

    # Returns the cached thumbnail bytes of *reference*, or `nil` when its importer has none.
    def thumbnail(reference : String) : Bytes?
      thumbnail_task(reference).try(&.run)
    end

    # The work of making *reference*'s thumbnail, to run on any thread (see
    # `ThumbnailTask`), or nil when its kind has no importer.
    def thumbnail_task(reference : String) : ThumbnailTask?
      current = entry(reference)
      return unless importer = @importers[current.kind]?
      settings = resolved(current)
      key = Content.sha256("thumbnail\0#{@cache.key(current.revision, settings, importer)}")
      ThumbnailTask.new(current.guid, key, absolute(current.path), settings, importer, @cache)
    end

    # Returns the GUIDs *reference* depends on.
    def dependencies(reference : String) : Array(String)
      entry(reference).dependencies
    end

    # Lists what references *reference*: the references of dependent assets,
    # followed by owners recorded with `#record_references`.
    def dependents(reference : String) : Array(String)
      guid = entry(reference).guid
      result = entries.select(&.dependencies.includes?(guid)).map(&.reference)
      @references.each do |owner, targets|
        result << owner if targets.includes?(guid) && !result.includes?(owner)
      end
      result
    end

    # Records the assets referenced by an *owner* outside the database, such as
    # an open scene document, for `#dependents`. Unknown references are ignored.
    # Pass an empty list to forget the owner.
    def record_references(owner : String, references : Enumerable(String)) : Nil
      guids = references.compact_map { |reference| entry?(reference).try(&.guid) }.to_set
      if guids.empty?
        @references.delete(owner)
      else
        @references[owner] = guids
      end
    end

    # Returns a manifest of the tracked sources keyed by `Entry#reference`.
    #
    # With *artifacts*, paths point into `cache.directory` and every asset is
    # imported first; load that manifest relative to the cache directory.
    def manifest(*, artifacts = false) : Manifest
      by_guid = @entries
      Manifest.new(entries.map do |entry|
        dependencies = entry.dependencies.compact_map { |guid| by_guid[guid]?.try(&.reference) }
        if artifacts
          artifact = artifact(entry.guid)
          relative = Path.new(artifact.path).relative_to(@cache.directory).to_posix.to_s
          Asset.new(entry.reference, relative, dependencies, artifact.revision, kind: entry.kind, guid: entry.guid)
        else
          Asset.new(entry.reference, entry.path, dependencies, entry.revision, kind: entry.kind, guid: entry.guid)
        end
      end)
    end

    # Writes the artifact of every tracked asset to *destination*, each at
    # its package-relative path, and returns their manifest (paths relative
    # to *destination*, with SHA-256 digests).
    #
    # This is what a build ships: imported artifacts (compressed textures,
    # for example) under the names code and documents already use, without
    # sidecars, untracked files or the artifact cache. Imports use
    # `#platforms`; set them for the build's target first. Assets without an
    # importer are copied unchanged. Raises `AssetError` if *destination*
    # lies inside `#root`, where the next scan would track the staged files.
    #
    # ```
    # database = Garnet::Content::AssetDatabase.new("assets", platforms: ["desktop", "metal"])
    # database.register_defaults
    # database.scan
    # manifest = database.stage("build/Resources/assets")
    # ```
    def stage(destination : String) : Manifest
      target = real_destination(destination)
      if within_root?(target)
        raise AssetError.new("Cannot stage assets inside the asset root #{@root}")
      end
      by_guid = @entries
      Manifest.new(entries.map do |entry|
        path = File.join(target, entry.path)
        Dir.mkdir_p(File.dirname(path))
        artifact = import(entry.guid)
        File.open(path, "wb") { |output| artifact.open { |input| IO.copy(input, output) } }
        dependencies = entry.dependencies.compact_map { |guid| by_guid[guid]?.try(&.reference) }
        Asset.new(entry.reference, entry.path, dependencies, FileSource.new(path).revision, kind: entry.kind, guid: entry.guid)
      end)
    end

    # Whether *path* (absolute) is `#root` or lies under it. Paths compare by
    # component, so Windows paths match whatever their separators and, as on
    # their file systems, their letter case.
    private def within_root?(path : String) : Bool
      root = Path[@root].normalize.parts
      target = Path[path].normalize.parts
      return false if target.size < root.size
      root.each_with_index.all? do |part, index|
        {% if flag?(:win32) %}
          part.compare(target[index], case_insensitive: true).zero?
        {% else %}
          part == target[index]
        {% end %}
      end
    end

    # *path* expanded, with its deepest existing ancestor's symlinks resolved,
    # so it compares with the real `#root`.
    private def real_destination(path : String) : String
      existing = File.expand_path(path)
      missing = [] of String
      until File.exists?(existing) || File.dirname(existing) == existing
        missing.unshift(File.basename(existing))
        existing = File.dirname(existing)
      end
      File.join([File.realpath(existing)] + missing)
    end

    # The entry for *relative*: the one the last scan or the index knows
    # when the file and sidecar keep their stamp, else read from disk.
    private def load_entry(relative : String, sidecar : String, sidecar_info : File::Info, found : Hash(String, Entry)) : Entry
      file = File.info(absolute(relative))
      stamp = AssetDatabase.stamp(file, sidecar_info)
      previous = @by_path[relative]? || @indexed.try(&.[relative]?)
      if previous && previous.stamp == stamp && !found.has_key?(previous.guid)
        return previous
      end
      @index_dirty = true
      guid, kind, id, settings, labels = read_sidecar(relative, sidecar)
      if found.has_key?(guid)
        guid = UUID.random.to_s
        write_sidecar(relative, guid, kind, nil, settings, labels: labels)
        id = nil
        stamp = AssetDatabase.stamp(file, File.info(sidecar))
      end
      previous = nil unless previous && previous.guid == guid
      source = FileSource.new(absolute(relative))
      # A touched file whose content hashes the same, under the same kind
      # and settings, keeps its recorded dependencies.
      raw = if previous && previous.revision == source.revision && previous.kind == kind && previous.settings == settings
              previous.raw_dependencies
            else
              raw_dependencies(source, kind, settings)
            end
      Entry.new(guid, relative, kind, id, source.revision, settings, raw, stamp, labels)
    end

    private def read_sidecar(relative : String, sidecar : String) : {String, String, String?, JSON::Any, Array(String)}
      data = begin
        JSON.parse(File.read(sidecar))
      rescue ex : JSON::ParseException
        raise AssetError.new("Invalid sidecar #{relative}#{SIDECAR}: #{ex.message}")
      end
      guid = data["guid"]?.try(&.as_s?) || raise AssetError.new("Sidecar #{relative}#{SIDECAR} requires a guid")
      kind = data["kind"]?.try(&.as_s?) || raise AssetError.new("Sidecar #{relative}#{SIDECAR} requires a kind")
      labels = data["labels"]?.try(&.as_a?).try(&.compact_map(&.as_s?)) || [] of String
      {guid, kind, data["id"]?.try(&.as_s?), data["settings"]? || empty_settings, labels}
    end

    # The references *kind*'s importer reports in *source*.
    private def raw_dependencies(source : FileSource, kind : String, settings : JSON::Any) : Array(String)
      importer = @importers[kind]? || return [] of String
      importer.dependencies(source, importer.complete_settings(settings))
    end

    # The `Stamp` of a source file and its sidecar.
    protected def self.stamp(file : File::Info, sidecar : File::Info) : Stamp
      modified, side = file.modification_time, sidecar.modification_time
      {modified.to_unix, modified.nanosecond, file.size, side.to_unix, side.nanosecond, sidecar.size}
    end

    private def resolve_dependencies : Nil
      @entries.each_value do |entry|
        resolved = [] of String
        missing = [] of String
        entry.raw_dependencies.each do |reference|
          target = entry?(reference) || @by_path[normalize_from(entry.path, reference)]?
          if target && target.guid != entry.guid
            resolved << target.guid unless resolved.includes?(target.guid)
          else
            missing << reference
          end
        end
        entry.resolve(resolved, missing)
      end
    end

    private def normalize_from(path : String, reference : String) : String
      Path.posix(File.dirname(path)).join(reference).normalize.to_s
    rescue
      reference
    end

    # Writes *relative*'s sidecar, keeping any fields other tools added
    # (such as a `status`).
    private def write_sidecar(relative : String, guid : String, kind : String, id : String?, settings : JSON::Any,
                              *, labels : Array(String) = [] of String) : Nil
      path = absolute(relative) + SIDECAR
      extra = begin
        File.file?(path) ? JSON.parse(File.read(path)).as_h? : nil
      rescue JSON::ParseException
        nil
      end
      data = {"guid" => JSON::Any.new(guid), "kind" => JSON::Any.new(kind)}
      data["id"] = JSON::Any.new(id) if id
      data["settings"] = settings
      data["labels"] = JSON::Any.new(labels.map { |label| JSON::Any.new(label) }) unless labels.empty?
      extra.try &.each { |key, value| data[key] = value unless key.in?("guid", "kind", "id", "settings", "labels") }
      temp = File.tempfile(".sidecar-", dir: File.dirname(path))
      begin
        temp.puts(JSON::Any.new(data).to_pretty_json)
        temp.close
        File.rename(temp.path, path)
      ensure
        temp.close unless temp.closed?
        File.delete?(temp.path)
      end
    end

    private def each_file(& : String ->) : Nil
      pending = [""]
      until pending.empty?
        directory = pending.pop
        Dir.children(directory.empty? ? @root : absolute(directory)).sort.each do |name|
          next if name.starts_with?('.')
          relative = directory.empty? ? name : "#{directory}/#{name}"
          path = absolute(relative)
          if Dir.exists?(path)
            pending << relative
          elsif !name.ends_with?(SIDECAR) && !ignored?(relative)
            yield relative
          end
        end
      end
    end

    # The importer that claims *path* by its extension, or nil.
    def importer_for?(path : String) : Importer?
      importer_for(path)
    end

    private def importer_for(path : String) : Importer?
      base = File.basename(path).downcase
      full = absolute(path)
      best : Importer? = nil
      best_length = 0
      @importers.each_value do |importer|
        importer.extensions.each do |ext|
          next if ext.empty?
          normalized = ext.downcase
          if base.size > normalized.size && base.ends_with?(normalized) && normalized.size > best_length && importer.claims?(path, full)
            best = importer
            best_length = normalized.size
          end
        end
      end
      best || @importers.each_value.find(&.claims?(path, full))
    end

    # Package-relative paths always use `/`. On Windows, `\\` is a separator
    # too, so paths built with `File.join` or `Path` work; elsewhere it is an
    # ordinary file name character.
    private def normalize(path : String) : String
      relative = Path.posix(posix_separators(path)).normalize.to_s
      if relative.starts_with?('/') || relative == "." || relative.starts_with?("../") || relative == ".."
        raise AssetError.new("Asset path must be relative to the database root: #{path}")
      end
      relative
    end

    private def posix_separators(path : String) : String
      {% if flag?(:win32) %}
        path.tr("\\", "/")
      {% else %}
        path
      {% end %}
    end

    private def absolute(relative : String) : String
      File.join(@root, relative)
    end

    private def empty_settings : JSON::Any
      JSON::Any.new({} of String => JSON::Any)
    end
  end
end

require "./asset_index"
require "./asset_library"
