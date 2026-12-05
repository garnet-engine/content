require "./pak"

module Garnet::Content
  # Mount-layered Virtual File System (VFS) for resolving runtime assets across
  # loose directories, `.pak` archives, DLC overrides, mods, and in-memory overlays.
  #
  # Mounts are ordered by descending `priority`, with ties broken by most
  # recently mounted first. Mounting a base `.pak` at priority `0` and a mod
  # directory or DLC `.pak` at a higher priority (or later at the same priority)
  # lets override layers shadow individual files without duplicating untouched assets.
  #
  # ```
  # vfs = Garnet::Content::VFS.new
  # vfs.mount_pak("base.pak", priority: 0, name: "base")
  # vfs.mount_pak("dlc.pak", priority: 10, name: "dlc")
  # vfs.mount_directory("mods/hd_pack", priority: 20, name: "mod")
  # bytes = vfs.read_bytes("textures/hero.png")
  # vfs.close
  # ```
  class VFS
    # One read-only storage layer mounted inside a `VFS`.
    abstract class Mount
      # Reports whether *path* exists in this mount.
      abstract def exists?(path : String) : Bool

      # Returns a `Source` for *path*, or `nil` if absent.
      abstract def source?(path : String) : Source?

      # Lists relative paths under *prefix* (or all paths when *prefix* is empty).
      abstract def list(prefix : String = "") : Array(String)

      # Releases any underlying resources owned by this mount.
      def close : Nil
      end
    end

    # A `VFS::Mount` backed by a real directory on disk.
    class DirectoryMount < Mount
      getter root : Path
      getter verify : FileSource::Verify

      def initialize(root : Path | String, *, @verify : FileSource::Verify = FileSource::Verify::Stat,
                     @exclude_dotfiles : Bool = true, @exclude_sidecars : Bool = true)
        resolved = File.realpath(root.to_s)
        raise ArgumentError.new("Mount root must be a directory: #{root}") unless Dir.exists?(resolved)
        @root = Path.new(resolved)
      end

      def exists?(path : String) : Bool
        resolved = resolve_file?(path)
        !resolved.nil?
      end

      def source?(path : String) : Source?
        resolved = resolve_file?(path) || return nil
        FileSource.new(resolved.to_s, verify: @verify)
      end

      def list(prefix : String = "") : Array(String)
        results = [] of String
        start_dir = prefix.empty? ? @root.to_s : @root.join(prefix).to_s
        return results unless Dir.exists?(start_dir)
        real_start = Path.new(File.realpath(start_dir))
        return results unless real_start == @root || real_start.parents.includes?(@root)
        walk(@root.to_s, prefix, results)
        results.sort!
        results
      end

      private def resolve_file?(path : String) : Path?
        candidate = @root.join(path).to_s
        return nil unless File.file?(candidate)
        resolved = Path.new(File.realpath(candidate))
        return nil unless resolved.parents.includes?(@root)
        resolved
      rescue File::Error
        nil
      end

      private def walk(root : String, relative : String, results : Array(String)) : Nil
        dir = relative.empty? ? root : File.join(root, relative)
        Dir.children(dir).sort.each do |name|
          next if @exclude_dotfiles && name.starts_with?('.')
          child_rel = relative.empty? ? name : "#{relative}/#{name}"
          child_full = File.join(root, child_rel)
          info = File.info?(child_full, follow_symlinks: true)
          next unless info
          if info.directory?
            real_dir = Path.new(File.realpath(child_full))
            next unless real_dir.parents.includes?(@root)
            walk(root, child_rel, results)
          elsif info.file?
            next if @exclude_sidecars && name.ends_with?(AssetDatabase::SIDECAR)
            results << child_rel
          end
        end
      end
    end

    # A `VFS::Mount` backed by a `Pak` archive.
    class PakMount < Mount
      getter pak : Pak

      def initialize(@pak : Pak, *, @owns : Bool = false, @verify : Bool = false)
      end

      def exists?(path : String) : Bool
        !@pak.closed? && @pak.includes?(path)
      end

      def source?(path : String) : Source?
        return nil if @pak.closed?
        @pak.source?(path, verify: @verify)
      end

      def list(prefix : String = "") : Array(String)
        return [] of String if @pak.closed?
        @pak.list(prefix)
      end

      def close : Nil
        @pak.close if @owns
      end
    end

    # An in-memory `VFS::Mount`, useful for runtime overlays, embedded assets, and tests.
    class MemoryMount < Mount
      @lock = Thread::Mutex.new
      @entries = {} of String => MemorySource

      def initialize(files : Hash(String, Bytes) = {} of String => Bytes)
        files.each do |path, bytes|
          set(path, bytes)
        end
      end

      # Stores *bytes* at virtual *path*.
      def set(path : String, bytes : Bytes) : self
        normalized = VFS.normalize_path(path)
        @lock.synchronize { @entries[normalized] = MemorySource.new(bytes) }
        self
      end

      # Stores UTF-8 *text* at virtual *path*.
      def set(path : String, text : String) : self
        set(path, text.to_slice)
      end

      # Removes *path* from this mount. Returns whether it existed.
      def delete(path : String) : Bool
        normalized = VFS.normalize_path(path)
        @lock.synchronize { !@entries.delete(normalized).nil? }
      end

      def exists?(path : String) : Bool
        @lock.synchronize { @entries.has_key?(path) }
      end

      def source?(path : String) : Source?
        @lock.synchronize { @entries[path]? }
      end

      def list(prefix : String = "") : Array(String)
        @lock.synchronize do
          if prefix.empty?
            @entries.keys.sort!
          else
            slash = "#{prefix}/"
            @entries.keys.select { |key| key == prefix || key.starts_with?(slash) }.sort!
          end
        end
      end
    end

    # Public description of one active mount layer in resolution order.
    record MountInfo, name : String?, prefix : String, priority : Int32, mount : Mount

    private record Layer, name : String?, prefix : String, priority : Int32, order : Int64, mount : Mount, owns : Bool

    # Validates and normalizes a virtual file path.
    def self.normalize_path(path : String) : String
      trimmed = path
      while trimmed.starts_with?("./")
        trimmed = trimmed[2..]
      end
      Pak.normalize_path(trimmed)
    end

    # Normalizes an optional mount prefix (`""` or a normalized relative path without trailing slash).
    def self.normalize_prefix(prefix : String) : String
      trimmed = prefix.rstrip('/')
      while trimmed.starts_with?("./")
        trimmed = trimmed[2..]
      end
      return "" if trimmed.empty?
      Pak.normalize_path(trimmed)
    end

    @lock = Thread::Mutex.new
    @layers = [] of Layer
    @next_order = 0_i64
    @closed = false

    # Mounts *mount* at optional *prefix* with *priority* (higher wins; ties prefer newer mounts).
    def mount(mount : Mount, *, prefix : String = "", priority : Int32 = 0, name : String? = nil, owns : Bool = false) : self
      normalized_prefix = VFS.normalize_prefix(prefix)
      @lock.synchronize do
        raise ClosedError.new("VFS is closed") if @closed
        order = @next_order
        @next_order += 1
        @layers << Layer.new(name, normalized_prefix, priority, order, mount, owns)
        sort_layers!
      end
      self
    end

    # Mounts a directory on disk.
    def mount_directory(path : Path | String, *, prefix : String = "", priority : Int32 = 0, name : String? = nil,
                        verify : FileSource::Verify = FileSource::Verify::Stat,
                        exclude_dotfiles : Bool = true, exclude_sidecars : Bool = true) : self
      mount(
        DirectoryMount.new(path, verify: verify, exclude_dotfiles: exclude_dotfiles, exclude_sidecars: exclude_sidecars),
        prefix: prefix, priority: priority, name: name, owns: true
      )
    end

    # Mounts an already-open `Pak` archive.
    def mount_pak(pak : Pak, *, prefix : String = "", priority : Int32 = 0, name : String? = nil,
                  owns : Bool = false, verify : Bool = false) : self
      mount(PakMount.new(pak, owns: owns, verify: verify), prefix: prefix, priority: priority, name: name, owns: owns)
    end

    # Opens and mounts a `.pak` archive from *path*. Closing the VFS closes the archive.
    def mount_pak(path : Path | String, *, prefix : String = "", priority : Int32 = 0, name : String? = nil,
                  mmap : Bool = true, verify : Bool = false) : self
      pak = Pak.open(path, mmap: mmap, verify_on_open: verify)
      begin
        mount(PakMount.new(pak, owns: true, verify: verify), prefix: prefix, priority: priority, name: name, owns: true)
      rescue error
        pak.close
        raise error
      end
    end

    # Creates, mounts, and returns a `MemoryMount`.
    def mount_memory(files : Hash(String, Bytes) = {} of String => Bytes, *, prefix : String = "",
                     priority : Int32 = 0, name : String? = nil) : MemoryMount
      mem = MemoryMount.new(files)
      mount(mem, prefix: prefix, priority: priority, name: name, owns: true)
      mem
    end

    # Unmounts all layers matching *name*, closing owned mounts. Returns whether any were removed.
    def unmount(name : String) : Bool
      removed = @lock.synchronize do
        matched = @layers.select { |layer| layer.name == name }
        @layers.reject! { |layer| layer.name == name }
        matched
      end
      removed.each { |layer| layer.mount.close if layer.owns }
      !removed.empty?
    end

    # Unmounts *mount*, closing it if owned. Returns whether it was mounted.
    def unmount(mount : Mount) : Bool
      removed = @lock.synchronize do
        matched = @layers.select(&.mount.same?(mount))
        @layers.reject!(&.mount.same?(mount))
        matched
      end
      removed.each { |layer| layer.mount.close if layer.owns }
      !removed.empty?
    end

    # Returns the mounted layers in resolution order (highest priority first).
    def mounts : Array(MountInfo)
      snapshot_layers.map { |layer| MountInfo.new(layer.name, layer.prefix, layer.priority, layer.mount) }
    end

    # Reports whether any mounted layer provides *path*.
    def exists?(path : String) : Bool
      normalized = VFS.normalize_path(path)
      snapshot_layers.any? do |layer|
        if sub = strip_prefix(normalized, layer.prefix)
          layer.mount.exists?(sub)
        else
          false
        end
      end
    end

    # Resolves *path* from the highest-priority layer containing it, or `nil`.
    def source?(path : String) : Source?
      normalized = VFS.normalize_path(path)
      snapshot_layers.each do |layer|
        if sub = strip_prefix(normalized, layer.prefix)
          if found = layer.mount.source?(sub)
            return found
          end
        end
      end
      nil
    end

    # Resolves *path* from the highest-priority layer, raising `File::NotFoundError` if absent.
    def source(path : String) : Source
      source?(path) || raise File::NotFoundError.new("Asset not found in VFS: #{path}", file: path)
    end

    # Opens *path* and yields a seekable read-only `IO`, closing it on exit.
    def open(path : String, &)
      source(path).open { |io| yield io }
    end

    # Reads all bytes at *path*.
    def read_bytes(path : String) : Bytes
      open(path, &.getb_to_end)
    end

    # Reads UTF-8 text at *path*.
    def read_string(path : String) : String
      open(path, &.gets_to_end)
    end

    # Lists all unique virtual paths under *prefix* (or all paths when empty), sorted.
    def list(prefix : String = "") : Array(String)
      normalized_prefix = VFS.normalize_prefix(prefix)
      paths = Set(String).new
      snapshot_layers.each do |layer|
        list_layer(layer, normalized_prefix, paths)
      end
      paths.to_a.sort!
    end

    # Closes all owned mounts and marks the VFS closed. Repeated calls are no-ops.
    def close : Nil
      layers = @lock.synchronize do
        return if @closed
        @closed = true
        old = @layers
        @layers = [] of Layer
        old
      end
      layers.each { |layer| layer.mount.close if layer.owns }
    end

    # Reports whether `#close` has been called.
    def closed? : Bool
      @lock.synchronize { @closed }
    end

    private def snapshot_layers : Array(Layer)
      @lock.synchronize do
        raise ClosedError.new("VFS is closed") if @closed
        @layers.dup
      end
    end

    private def sort_layers! : Nil
      @layers.sort! do |left, right|
        cmp = right.priority <=> left.priority
        cmp == 0 ? (right.order <=> left.order) : cmp
      end
    end

    private def strip_prefix(path : String, prefix : String) : String?
      return path if prefix.empty?
      slash = "#{prefix}/"
      return path[slash.bytesize..] if path.starts_with?(slash)
      nil
    end

    private def list_layer(layer : Layer, query_prefix : String, dest : Set(String)) : Nil
      mount_prefix = layer.prefix
      if mount_prefix.empty?
        layer.mount.list(query_prefix).each { |entry_path| dest << entry_path }
      elsif query_prefix.empty? || query_prefix == mount_prefix || mount_prefix.starts_with?("#{query_prefix}/")
        layer.mount.list("").each { |entry_path| dest << "#{mount_prefix}/#{entry_path}" }
      elsif query_prefix.starts_with?("#{mount_prefix}/")
        sub_prefix = query_prefix[(mount_prefix.bytesize + 1)..]
        layer.mount.list(sub_prefix).each { |entry_path| dest << "#{mount_prefix}/#{entry_path}" }
      end
    end
  end
end
