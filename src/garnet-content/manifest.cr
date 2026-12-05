require "json"

module Garnet::Content
  # One packaged asset: a logical ID, a package-relative path and its dependencies.
  class Asset
    # Returns the logical ID, the package-relative path and the expected SHA-256 digest.
    getter id : String, path : String, sha256 : String?
    # Returns the asset kind (for example `"scene"` or `"texture"`), when recorded.
    getter kind : String?
    # Returns the stable GUID assigned by an `AssetDatabase`, when recorded.
    getter guid : String?
    @dependencies : Array(String)

    # Raises `ArgumentError` for an empty ID, an escaping path or a malformed digest.
    def initialize(@id, @path, dependencies : Enumerable(String) = [] of String, @sha256 = nil, *,
                   @kind : String? = nil, @guid : String? = nil)
      @dependencies = dependencies.to_a.dup
      raise ArgumentError.new("Asset ID must be nonempty") if id.empty? || id.includes?('\0')
      if path.includes?('\\') || path.includes?(':') || path.includes?('\0') ||
         path.split('/').any? { |part| part.empty? || part == "." || part == ".." }
        raise ArgumentError.new("Asset path must be relative to the package: #{path}")
      end
      if digest = sha256
        unless digest.bytesize == 64 && digest.each_byte.all? { |byte| (48..57).includes?(byte) || (97..102).includes?(byte) }
          raise ArgumentError.new("Expected a lowercase SHA-256 digest")
        end
      end
    end

    # Returns the IDs this asset depends on.
    def dependencies : Array(String)
      @dependencies.dup
    end
  end

  # A version 1 package manifest. Entries may record a `kind` and a `guid`.
  class Manifest
    @assets = {} of String => Asset

    def initialize(assets : Enumerable(Asset))
      assets.each do |asset|
        raise ArgumentError.new("Duplicate asset ID #{asset.id}") if @assets.has_key?(asset.id)
        @assets[asset.id] = asset
      end
      closure(@assets.keys)
    end

    def self.from_json(source : IO | String) : self
      document = JSON.parse(source)
      raise ArgumentError.new("Unsupported asset manifest version") unless document["version"].as_i == 1
      new(document["assets"].as_a.map do |entry|
        dependencies = entry["dependencies"]?.try(&.as_a.map(&.as_s)) || [] of String
        Asset.new(entry["id"].as_s, entry["path"].as_s, dependencies, entry["sha256"]?.try(&.as_s),
          kind: entry["kind"]?.try(&.as_s), guid: entry["guid"]?.try(&.as_s))
      end)
    end

    def to_json(json : JSON::Builder) : Nil
      json.object do
        json.field "version", 1
        json.field "assets" do
          json.array do
            @assets.each_value do |asset|
              json.object do
                json.field "id", asset.id
                json.field "path", asset.path
                json.field "dependencies", asset.dependencies
                if digest = asset.sha256
                  json.field "sha256", digest
                end
                asset.kind.try { |kind| json.field "kind", kind }
                asset.guid.try { |guid| json.field "guid", guid }
              end
            end
          end
        end
      end
    end

    def with_digests(root : Path | String) : self
      directory = Path.new(File.realpath(root))
      self.class.new(@assets.values.map do |asset|
        source = checked_source(directory, asset)
        Asset.new(asset.id, asset.path, asset.dependencies, source.revision, kind: asset.kind, guid: asset.guid)
      end)
    end

    # Returns a copy of this manifest with SHA-256 digests populated from *vfs*.
    def with_digests(vfs : VFS) : self
      self.class.new(@assets.values.map do |asset|
        source = vfs.source(asset.path)
        digest = source_revision(source)
        if (expected = asset.sha256) && expected != digest
          raise ChangedSource.new("Asset digest mismatch: #{asset.id}")
        end
        Asset.new(asset.id, asset.path, asset.dependencies, digest, kind: asset.kind, guid: asset.guid)
      end)
    end

    # Returns a copy of this manifest with SHA-256 digests populated from *pak*.
    def with_digests(pak : Pak) : self
      self.class.new(@assets.values.map do |asset|
        source = pak.source(asset.path)
        if (expected = asset.sha256) && expected != source.revision
          raise ChangedSource.new("Asset digest mismatch: #{asset.id}")
        end
        Asset.new(asset.id, asset.path, asset.dependencies, source.revision, kind: asset.kind, guid: asset.guid)
      end)
    end

    # Lists the assets in declaration order.
    def assets : Array(Asset)
      @assets.values
    end

    # Returns the asset with logical ID *id*, or `nil`.
    def []?(id : String) : Asset?
      @assets[id]?
    end

    # Lists the IDs of assets whose kind is *kind*.
    def ids(kind : String) : Array(String)
      @assets.values.select(&.kind.==(kind)).map(&.id)
    end

    # Resolve a package synchronously. Use Loader to keep the work off the frame loop.
    def resolve(root : Path | String, ids : Enumerable(String), *,
                on_error : Proc(Asset, Exception, Exception)? = nil) : Hash(String, Source)
      directory = Path.new(File.realpath(root))
      closure(ids).to_h do |entry|
        {entry.id, checked_source(directory, entry).as(Source)}
      rescue error
        raise on_error ? on_error.call(entry, error) : error
      end
    end

    # Resolves *ids* (and their dependencies) through a layered `VFS`.
    def resolve(vfs : VFS, ids : Enumerable(String), *,
                on_error : Proc(Asset, Exception, Exception)? = nil) : Hash(String, Source)
      closure(ids).to_h do |entry|
        {entry.id, checked_vfs_source(vfs, entry)}
      rescue error
        raise on_error ? on_error.call(entry, error) : error
      end
    end

    # Resolves *ids* (and their dependencies) directly from a `Pak` archive.
    def resolve(pak : Pak, ids : Enumerable(String), *,
                on_error : Proc(Asset, Exception, Exception)? = nil) : Hash(String, Source)
      closure(ids).to_h do |entry|
        {entry.id, checked_pak_source(pak, entry).as(Source)}
      rescue error
        raise on_error ? on_error.call(entry, error) : error
      end
    end

    # Return each dependency before its dependents, preserving request order.
    def closure(ids : Enumerable(String)) : Array(Asset)
      visited = {} of String => Bool
      ordered = [] of Asset
      ids.each do |id|
        pending = [{id, false}]
        until pending.empty?
          key, finished = pending.pop
          if finished
            visited[key] = true
            ordered << @assets[key]
          elsif visited[key]? == false
            raise ArgumentError.new("Asset dependency cycle at #{key}")
          elsif !visited[key]?
            asset = @assets[key]
            visited[key] = false
            pending << {key, true}
            asset.dependencies.reverse_each { |dep| pending << {dep, false} }
          end
        end
      end
      ordered
    end

    private def checked_source(root : Path, entry : Asset) : FileSource
      path = Path.new(File.realpath(root.join(entry.path)))
      raise IO::Error.new("Asset escapes package root: #{entry.id}") unless path.parents.includes?(root)
      source = FileSource.new(path.to_s)
      if (digest = entry.sha256) && digest != source.revision
        raise ChangedSource.new("Asset digest mismatch: #{entry.id}")
      end
      source
    end

    private def checked_vfs_source(vfs : VFS, entry : Asset) : Source
      source = vfs.source(entry.path)
      if digest = entry.sha256
        actual = source_revision(source)
        raise ChangedSource.new("Asset digest mismatch: #{entry.id}") unless actual == digest
      end
      source
    end

    private def checked_pak_source(pak : Pak, entry : Asset) : PakSource
      source = pak.source(entry.path)
      if (digest = entry.sha256) && digest != source.revision
        raise ChangedSource.new("Asset digest mismatch: #{entry.id}")
      end
      source
    end

    private def source_revision(source : Source) : String
      case source
      when FileSource then source.revision
      when PakSource  then source.revision
      else                 source.open { |io| Content.sha256(io) }
      end
    end
  end
end
