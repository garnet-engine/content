module Garnet::Content
  # A reference that moving an asset breaks: *owner* (an asset GUID) names
  # the asset by path as *from*, which the move would change to *to*. JSON
  # sources are *rewritable*; other files (binary models, code) are only
  # reported.
  record ReferenceFix, owner : String, owner_path : String, from : String, to : String, rewritable : Bool do
    include JSON::Serializable
  end

  # What moving an asset changes (see `AssetDatabase#plan_move`).
  class MovePlan
    include JSON::Serializable

    # The asset's GUID and its asset paths before and after.
    getter guid : String, from : String, to : String
    # Assets that depend on it, by GUID. References by GUID or logical ID
    # survive the move as they are.
    getter dependents : Array(String)
    # References by path that the move rewrites, or reports.
    getter fixes : Array(ReferenceFix)

    def initialize(@guid : String, @from : String, @to : String, @dependents : Array(String), @fixes : Array(ReferenceFix))
    end

    # The references the move rewrites.
    def rewrites : Array(ReferenceFix)
      @fixes.select(&.rewritable)
    end

    # References by path in files the move can't rewrite; they break.
    def unfixable : Array(ReferenceFix)
      @fixes.reject(&.rewritable)
    end
  end

  # One asset a folder move relocates: its GUID and paths before and after.
  record FolderMoveItem, guid : String, from : String, to : String do
    include JSON::Serializable
  end

  # What moving a folder changes (see `AssetDatabase#plan_move_folder`):
  # every asset in it moves with its sidecar, keeping its GUID, and
  # references by path are rewritten as for a single asset (`MovePlan`).
  class FolderMovePlan
    include JSON::Serializable

    # The folder's asset paths before and after.
    getter from : String, to : String
    # The tracked assets in the folder (and below it), and where they go.
    getter assets : Array(FolderMoveItem)
    # Assets outside the folder that depend on one inside it, by GUID.
    getter dependents : Array(String)
    # References by path that the move rewrites, or reports.
    getter fixes : Array(ReferenceFix)
    # How many untracked files (without sidecars) move along.
    getter files : Int32

    def initialize(@from : String, @to : String, @assets : Array(FolderMoveItem), @dependents : Array(String),
                   @fixes : Array(ReferenceFix), @files : Int32)
    end

    def rewrites : Array(ReferenceFix)
      @fixes.select(&.rewritable)
    end

    def unfixable : Array(ReferenceFix)
      @fixes.reject(&.rewritable)
    end
  end

  # An asset moved to the trash (see `AssetDatabase#trash`): restorable,
  # GUID and all, with `AssetDatabase#restore`.
  record TrashedAsset, guid : String, path : String, kind : String, id : String?, time : Time do
    include JSON::Serializable
  end

  class AssetDatabase
    # The file in each trashed asset's folder that records where it came from.
    TRASH_RECORD = "trashed.json"

    # The entries matching *query* (see `AssetQuery`), ordered by path.
    def find(query : String | AssetQuery) : Array(Entry)
      (query.is_a?(String) ? AssetQuery.parse(query) : query).select(self)
    end

    # Every folder that holds a tracked asset, with its ancestors, sorted;
    # the asset root itself is `""` and not listed.
    def folders : Array(String)
      result = Set(String).new
      @entries.each_value do |entry|
        folder = File.dirname(entry.path)
        until folder == "." || folder.empty? || folder == "/"
          result << folder
          folder = File.dirname(folder)
        end
      end
      result.to_a.sort!
    end

    # The GUIDs of every asset something depends on: another asset or an
    # owner recorded with `#record_references`.
    def used_guids : Set(String)
      used = Set(String).new
      @entries.each_value { |entry| used.concat(entry.dependencies) }
      @references.each_value { |targets| used.concat(targets) }
      used
    end

    # The assets *reference* depends on, following dependencies *depth*
    # levels deep (1: direct ones), nearest first.
    def uses(reference : String, depth : Int32 = 1) : Array(Entry)
      walk(entry(reference), depth) { |current| current.dependencies.compact_map { |guid| @entries[guid]? } }
    end

    # The assets that depend on *reference*, *depth* levels up (1: direct
    # ones), nearest first. Owners recorded with `#record_references` are
    # in `#dependents`, not here.
    def used_by(reference : String, depth : Int32 = 1) : Array(Entry)
      walk(entry(reference), depth) { |current| @entries.each_value.select(&.dependencies.includes?(current.guid)).to_a }
    end

    # The assets nothing in *roots* (references of the build's entry
    # points, such as its startup scenes) reaches through dependencies,
    # ordered by path. The roots themselves are used.
    def unused(roots : Enumerable(String)) : Array(Entry)
      reached = Set(String).new
      pending = roots.compact_map { |reference| entry?(reference) }
      while current = pending.pop?
        next unless reached.add?(current.guid)
        current.dependencies.each { |guid| @entries[guid]?.try { |next_entry| pending << next_entry } }
      end
      entries.reject { |entry| reached.includes?(entry.guid) }
    end

    # What moving *reference* to asset path *path* changes: the assets
    # that depend on it, and the references by path that `#move` rewrites
    # (in dependents, and the asset's own relative references when it
    # changes folder). Raises `AssetError` when *path* is taken or leaves
    # the asset root.
    def plan_move(reference : String, path : String) : MovePlan
      current = entry(reference)
      target = normalize(path)
      if target != current.path && (File.exists?(absolute(target)) || File.exists?(absolute(target) + SIDECAR))
        raise AssetError.new("#{target} already exists")
      end
      dependents = @entries.each_value.select(&.dependencies.includes?(current.guid)).to_a
      fixes = target == current.path ? [] of ReferenceFix : move_fixes({current.guid => target})
      MovePlan.new(current.guid, current.path, target, dependents.map(&.guid), fixes)
    end

    # What moving folder *from* (an asset path) to *to* changes: the
    # assets in it and where each goes, the assets outside it that depend
    # on them, and the references by path `#move_folder` rewrites. Raises
    # `AssetError` when *from* is no folder, *to* exists, lies inside
    # *from* or leaves the asset root.
    def plan_move_folder(from : String, to : String) : FolderMovePlan
      source = normalize(from)
      target = normalize(to)
      raise AssetError.new("#{source} is not a folder") unless Dir.exists?(absolute(source))
      raise AssetError.new("#{target} already exists") if File.exists?(absolute(target))
      if target == source || target.starts_with?("#{source}/")
        raise AssetError.new("Cannot move #{source} into itself")
      end
      prefix = "#{source}/"
      inside = @entries.each_value.select(&.path.starts_with?(prefix)).to_a.sort_by!(&.path)
      moves = inside.to_h { |entry| {entry.guid, "#{target}/#{entry.path[prefix.size..]}"} }
      dependents = @entries.each_value.select do |entry|
        !moves.has_key?(entry.guid) && entry.dependencies.any? { |guid| moves.has_key?(guid) }
      end.map(&.guid).to_a
      items = inside.map { |entry| FolderMoveItem.new(entry.guid, entry.path, moves[entry.guid]) }
      FolderMovePlan.new(source, target, items, dependents, move_fixes(moves), count_files(absolute(source)) - inside.size * 2)
    end

    # Moves folder *from* to asset path *to* with everything in it, keeping
    # every asset's GUID, and returns the moved entries. With
    # *fix_references*, references by path to and from the moved assets
    # are rewritten (see `#plan_move_folder`).
    def move_folder(from : String, to : String, *, fix_references : Bool = true) : Array(Entry)
      plan = plan_move_folder(from, to)
      Dir.mkdir_p(File.dirname(absolute(plan.to)))
      File.rename(absolute(plan.from), absolute(plan.to))
      plan.rewrites.each { |fix| rewrite(fix) } if fix_references
      scan
      plan.assets.compact_map { |item| @entries[item.guid]? }
    end

    # Renames folder *from* within its parent to *name* (see `#move_folder`).
    def rename_folder(from : String, name : String, *, fix_references : Bool = true) : Array(Entry)
      check_name(name)
      parent = File.dirname(normalize(from))
      move_folder(from, parent == "." ? name : "#{parent}/#{name}", fix_references: fix_references)
    end

    # Copies the files and folders at *sources* (absolute paths outside
    # the asset root, such as files dropped from the OS) into asset folder
    # *folder* (`""` for the root), renaming any that would replace a file
    # (`crate.png` becomes `crate 2.png`), scans, and returns the asset
    # paths of the copies. Files no importer claims are copied but not tracked.
    def copy_in(sources : Enumerable(String), folder : String = "") : Array(String)
      base = folder.empty? ? "" : normalize(folder)
      Dir.mkdir_p(base.empty? ? @root : absolute(base))
      copied = sources.map do |source|
        raise AssetError.new("#{source} does not exist") unless File.exists?(source)
        if within_root?(File.expand_path(source))
          raise AssetError.new("#{source} is already inside the asset root")
        end
        name = free_name(base, File.basename(source))
        target = base.empty? ? name : "#{base}/#{name}"
        copy_tree(source, absolute(target))
        target
      end
      scan
      copied
    end

    # *name* in *folder*, or the first of `name 2.ext`, `name 3.ext`, …
    # that no file there has.
    private def free_name(folder : String, name : String) : String
      taken = ->(candidate : String) do
        path = folder.empty? ? candidate : "#{folder}/#{candidate}"
        File.exists?(absolute(path)) || File.exists?(absolute(path) + SIDECAR)
      end
      return name unless taken.call(name)
      extension = File.extname(name)
      stem = name.rchop(extension)
      (2..).each do |number|
        candidate = "#{stem} #{number}#{extension}"
        return candidate unless taken.call(candidate)
      end
      name
    end

    private def copy_tree(source : String, target : String) : Nil
      if File.directory?(source)
        Dir.mkdir_p(target)
        Dir.each_child(source) do |child|
          next if child.starts_with?('.') || child.ends_with?(SIDECAR)
          copy_tree(File.join(source, child), File.join(target, child))
        end
      else
        File.copy(source, target)
      end
    end

    # How many regular files *directory* holds, at any depth.
    private def count_files(directory : String) : Int32
      count = 0
      Dir.each_child(directory) do |name|
        path = File.join(directory, name)
        count += File.directory?(path) ? count_files(path) : 1
      end
      count
    end

    # Moves an asset and its sidecar to package-relative *path*, keeping its
    # GUID, and returns its entry. With *fix_references*, references to it
    # by path in JSON sources (and its own relative ones) are rewritten so
    # they keep resolving (see `#plan_move`); references by GUID or logical
    # ID need nothing.
    def move(reference : String, path : String, *, fix_references : Bool = true) : Entry
      plan = plan_move(reference, path)
      return entry(plan.guid) if plan.to == plan.from
      Dir.mkdir_p(File.dirname(absolute(plan.to)))
      File.rename(absolute(plan.from), absolute(plan.to))
      File.rename(absolute(plan.from) + SIDECAR, absolute(plan.to) + SIDECAR)
      plan.rewrites.each { |fix| rewrite(fix) } if fix_references
      scan
      entry(plan.guid)
    end

    # Renames an asset within its folder to file name *name* (see `#move`).
    def rename(reference : String, name : String, *, fix_references : Bool = true) : Entry
      check_name(name)
      current = entry(reference)
      folder = File.dirname(current.path)
      move(current.guid, folder == "." ? name : "#{folder}/#{name}", fix_references: fix_references)
    end

    # The trash folder `#trash` uses unless told otherwise. The scan skips
    # it, like every folder starting with `.`.
    def trash_directory : String
      File.join(@root, ".garnet", "trash")
    end

    # Moves an asset and its sidecar into *directory* (a folder per GUID),
    # stops tracking it, and returns what `#restore` needs to bring it
    # back. Assets that depend on it (`#used_by`) will no longer resolve it.
    def trash(reference : String, directory : String = trash_directory) : TrashedAsset
      current = entry(reference)
      folder = File.join(directory, current.guid)
      raise AssetError.new("#{current.guid} is already in the trash") if Dir.exists?(folder)
      Dir.mkdir_p(folder)
      name = File.basename(current.path)
      File.rename(absolute(current.path), File.join(folder, name))
      File.rename(absolute(current.path) + SIDECAR, File.join(folder, name + SIDECAR))
      trashed = TrashedAsset.new(current.guid, current.path, current.kind, current.id, Time.utc)
      File.write(File.join(folder, TRASH_RECORD), trashed.to_json)
      scan
      trashed
    end

    # The assets in *directory*, newest first.
    def trashed(directory : String = trash_directory) : Array(TrashedAsset)
      return [] of TrashedAsset unless Dir.exists?(directory)
      Dir.children(directory).compact_map do |guid|
        record = File.join(directory, guid, TRASH_RECORD)
        TrashedAsset.from_json(File.read(record)) if File.file?(record)
      end.sort_by!(&.time).reverse!
    end

    # Puts trashed asset *guid* back where it was, with its GUID, kind,
    # logical ID and settings, and returns its entry. Raises `AssetError`
    # when it isn't in *directory* or its path or logical ID is taken.
    def restore(guid : String, directory : String = trash_directory) : Entry
      folder = File.join(directory, guid)
      record = File.join(folder, TRASH_RECORD)
      raise AssetError.new("#{guid} is not in the trash") unless File.file?(record)
      trashed = TrashedAsset.from_json(File.read(record))
      raise AssetError.new("#{trashed.path} already exists") if File.exists?(absolute(trashed.path))
      trashed.id.try { |id| raise AssetError.new("Duplicate asset ID #{id}") if entry?(id) }
      name = File.basename(trashed.path)
      Dir.mkdir_p(File.dirname(absolute(trashed.path)))
      File.rename(File.join(folder, name), absolute(trashed.path))
      File.rename(File.join(folder, name + SIDECAR), absolute(trashed.path) + SIDECAR)
      File.delete(record)
      Dir.delete(folder) if Dir.empty?(folder)
      scan
      entry(guid)
    end

    private def check_name(name : String) : Nil
      if name.empty? || name.includes?('/') || name.includes?('\\') || name.starts_with?('.')
        raise AssetError.new("Invalid asset file name #{name.inspect}")
      end
    end

    # The references by path that moving assets (GUID to new asset path in
    # *moves*) breaks: references to a moved asset by its root path or a
    # path relative to the referring asset, and a moved asset's own
    # relative references. Each fix names its owner by the path it has
    # after the move. References by GUID or logical ID resolve wherever
    # the asset is, and so do root paths to assets that stay.
    private def move_fixes(moves : Hash(String, String)) : Array(ReferenceFix)
      entries.flat_map do |owner|
        owner_path = moves[owner.guid]? || owner.path
        found = owner.raw_dependencies.compact_map do |raw|
          replacement = moved_reference(owner, owner_path, raw, moves) || next
          {raw, replacement}
        end
        next [] of ReferenceFix if found.empty?
        rewritable = json?(owner.path)
        found.map { |raw, replacement| ReferenceFix.new(owner.guid, owner_path, raw, replacement, rewritable) }
      end
    end

    # What reference *raw* of *owner* (at *owner_path* after the move)
    # must become, or nil when it keeps resolving.
    private def moved_reference(owner : Entry, owner_path : String, raw : String, moves : Hash(String, String)) : String?
      return if @entries.has_key?(raw) || @by_id.has_key?(raw)
      rooted = @by_path[raw]?
      target = rooted || @by_path[normalize_from(owner.path, raw)]? || return
      return if target.guid == owner.guid
      return unless moves.has_key?(owner.guid) || moves.has_key?(target.guid)
      target_path = moves[target.guid]? || target.path
      replacement = rooted ? target_path : relative_path(owner_path, target_path, target.guid)
      replacement unless replacement == raw
    end

    private def walk(start : Entry, depth : Int32, & : Entry -> Array(Entry)) : Array(Entry)
      seen = Set{start.guid}
      result = [] of Entry
      level = [start]
      depth.times do
        following = [] of Entry
        level.each do |current|
          (yield current).each do |found|
            next unless seen.add?(found.guid)
            result << found
            following << found
          end
        end
        break if following.empty?
        level = following
      end
      result
    end

    # *target* (an asset path) as a path relative to *owner*'s folder, or
    # *target* itself when the relative path would name another asset
    # (references resolve against the root first).
    private def relative_path(owner : String, target : String, guid : String) : String
      relative = Path.posix(target).relative_to(Path.posix(File.dirname(owner))).to_s
      other = entry?(relative)
      other && other.guid != guid ? target : relative
    end

    private def json?(path : String) : Bool
      JSON.parse(File.read(absolute(path)))
      true
    rescue JSON::ParseException | IO::Error | ArgumentError
      false
    end

    # Replaces every JSON string equal to `fix.from` in the owner's source
    # with `fix.to`, writing it in one rename.
    private def rewrite(fix : ReferenceFix) : Nil
      path = absolute(fix.owner_path)
      tree = replace_strings(JSON.parse(File.read(path)), fix.from, fix.to)
      temp = File.tempfile(".rewrite-", dir: File.dirname(path))
      begin
        temp << tree.to_pretty_json << "\n"
        temp.close
        File.rename(temp.path, path)
      ensure
        temp.close unless temp.closed?
        File.delete?(temp.path)
      end
    end

    private def replace_strings(node : JSON::Any, from : String, to : String) : JSON::Any
      if text = node.as_s?
        text == from ? JSON::Any.new(to) : node
      elsif list = node.as_a?
        JSON::Any.new(list.map { |item| replace_strings(item, from, to) })
      elsif object = node.as_h?
        JSON::Any.new(object.transform_values { |value| replace_strings(value, from, to) })
      else
        node
      end
    end
  end
end
