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
  # * `settings` are the per-asset import settings.
  #
  # `#scan` creates sidecars for new files whose extension belongs to a
  # registered importer, records each file's SHA-256 revision, runs the
  # importer's dependency extraction hook and reports what changed. Directories
  # starting with `.` are skipped; derived artifacts live in `.garnet/artifacts`
  # by default.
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

    # One tracked asset.
    class Entry
      # Returns the stable GUID, the package-relative path and the kind.
      getter guid : String, path : String, kind : String
      # Returns the optional readable logical ID.
      getter id : String?
      # Returns the SHA-256 revision of the source file.
      getter revision : String
      # Returns the per-asset import settings.
      getter settings : JSON::Any
      # Returns the GUIDs of resolved dependencies.
      getter dependencies : Array(String)
      # Returns references the dependency hook reported that match no asset.
      getter unresolved : Array(String)
      protected property stamp : Tuple(Time, Int64, Time)
      protected property raw_dependencies : Array(String)

      protected def initialize(@guid, @path, @kind, @id, @revision, @settings, @raw_dependencies, @stamp)
        @dependencies = [] of String
        @unresolved = [] of String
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
    @importers = {} of String => Importer
    @ignores = [] of String -> Bool
    @entries = {} of String => Entry
    @references = {} of String => Set(String)

    # Opens the asset directory *root*. Artifacts default to `<root>/.garnet/artifacts`.
    # *platforms* sets `#platforms`.
    def initialize(root : String, *, cache : String? = nil, platforms : Enumerable(String) = [] of String)
      @platforms = platforms.to_a
      @root = File.realpath(root)
      raise AssetError.new("Asset root must be a directory") unless Dir.exists?(@root)
      @cache = ArtifactCache.new(cache || File.join(@root, ".garnet", "artifacts"))
      @import_log = ImportLog.new(@cache.directory)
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
    # Writes its sidecar and returns the new entry. Raises if it is already tracked.
    def track(path : String, kind : String, *, id : String? = nil, settings : JSON::Any? = nil) : Entry
      relative = normalize(path)
      raise AssetError.new("#{relative} is already tracked") if File.exists?(absolute(relative) + SIDECAR)
      raise AssetError.new("Duplicate asset ID #{id}") if id && entry?(id)
      write_sidecar(relative, UUID.random.to_s, kind, id, settings || @importers[kind]?.try(&.default_settings) || empty_settings)
      scan
      entry?(relative) || raise AssetError.new("Could not track #{relative}")
    end

    # Rescans the directory and returns what changed since the last scan.
    #
    # Unchanged files (same size and modification times as the file and its
    # sidecar) are not reread. Dependencies are resolved after all files are known.
    def scan : Array(Change)
      found = {} of String => Entry
      changes = [] of Change
      each_file do |relative|
        sidecar = absolute(relative) + SIDECAR
        unless File.exists?(sidecar)
          importer = importer_for(relative)
          next unless importer
          write_sidecar(relative, UUID.random.to_s, importer.kind, nil, importer.default_settings)
        end
        entry = load_entry(relative, sidecar, found)
        found[entry.guid] = entry
      end
      @entries.each do |guid, previous|
        if current = found[guid]?
          if current.path != previous.path
            changes << Change.new(:moved, guid, current.reference, current.path, previous.path)
          elsif current.revision != previous.revision || current.settings != previous.settings ||
                current.raw_dependencies != previous.raw_dependencies || current.kind != previous.kind ||
                current.id != previous.id
            changes << Change.new(:modified, guid, current.reference, current.path)
          end
        else
          changes << Change.new(:removed, guid, previous.reference, previous.path)
        end
      end
      found.each do |guid, entry|
        changes << Change.new(:added, guid, entry.reference, entry.path) unless @entries.has_key?(guid)
      end
      @entries = found
      resolve_dependencies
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
      @entries[reference]? ||
        @entries.each_value.find { |entry| entry.id == reference } ||
        @entries.each_value.find { |entry| entry.path == reference } ||
        path_entry?(reference)
    end

    # On Windows, finds an entry by a path written with `\\` separators.
    private def path_entry?(reference : String) : Entry?
      posix = posix_separators(reference)
      return if posix == reference
      path = Path.posix(posix).normalize.to_s
      @entries.each_value.find { |entry| entry.path == path }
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
    # with the overrides for `#platforms` applied.
    def effective_settings(reference : String) : JSON::Any
      Importer.resolve_settings(entry(reference).settings, @platforms)
    end

    # Replaces the sidecar data of *reference*. Takes effect on the next `#scan`,
    # which reports the asset as modified.
    def update(reference : String, *, settings : JSON::Any? = nil, id : String? = nil) : Nil
      current = entry(reference)
      if id && (other = entry?(id)) && !other.same?(current)
        raise AssetError.new("Duplicate asset ID #{id}")
      end
      if settings && (importer = @importers[current.kind]?)
        begin
          settings = importer.validate_settings(settings)
        rescue error : ArgumentError
          raise AssetError.new("#{current.path}: #{error.message}")
        end
      end
      write_sidecar(current.path, current.guid, current.kind, id || current.id, settings || current.settings)
      # The rewrite may land within the file system's timestamp resolution
      # of the last scan; forget the stamp so the next scan rereads it.
      current.stamp = {Time::UNIX_EPOCH, -1_i64, Time::UNIX_EPOCH}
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
      settings = Importer.resolve_settings(current.settings, @platforms)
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
      @cache.key(current.revision, Importer.resolve_settings(current.settings, @platforms), importer)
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
      settings = Importer.resolve_settings(current.settings, @platforms)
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

    private def load_entry(relative : String, sidecar : String, found : Hash(String, Entry)) : Entry
      data = begin
        JSON.parse(File.read(sidecar))
      rescue ex : JSON::ParseException
        raise AssetError.new("Invalid sidecar #{relative}#{SIDECAR}: #{ex.message}")
      end
      guid = data["guid"]?.try(&.as_s?) || raise AssetError.new("Sidecar #{relative}#{SIDECAR} requires a guid")
      kind = data["kind"]?.try(&.as_s?) || raise AssetError.new("Sidecar #{relative}#{SIDECAR} requires a kind")
      id = data["id"]?.try(&.as_s?)
      settings = data["settings"]? || empty_settings
      if found.has_key?(guid)
        guid = UUID.random.to_s
        write_sidecar(relative, guid, kind, nil, settings)
        id = nil
      end
      file = File.info(absolute(relative))
      stamp = {file.modification_time, file.size, File.info(sidecar).modification_time}
      previous = @entries[guid]?
      if previous && previous.stamp == stamp && previous.path == relative
        return previous
      end
      source = FileSource.new(absolute(relative))
      raw = @importers[kind]?.try(&.dependencies(source, settings)) || [] of String
      Entry.new(guid, relative, kind, id, source.revision, settings, raw, stamp)
    end

    private def resolve_dependencies : Nil
      @entries.each_value do |entry|
        resolved = [] of String
        missing = [] of String
        entry.raw_dependencies.each do |reference|
          target = entry?(reference) || entry?(normalize_from(entry.path, reference))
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

    private def write_sidecar(relative : String, guid : String, kind : String, id : String?, settings : JSON::Any) : Nil
      data = {"guid" => JSON::Any.new(guid), "kind" => JSON::Any.new(kind)}
      data["id"] = JSON::Any.new(id) if id
      data["settings"] = settings
      path = absolute(relative) + SIDECAR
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
      extension = File.extname(path).downcase
      return if extension.empty?
      @importers.each_value.find(&.extensions.includes?(extension))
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

require "./asset_library"
