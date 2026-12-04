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
      fixes = dependents.flat_map { |owner| dependent_fixes(owner, current, target) } + own_fixes(current, target)
      MovePlan.new(current.guid, current.path, target, dependents.map(&.guid), fixes)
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
      if name.empty? || name.includes?('/') || name.includes?('\\') || name.starts_with?('.')
        raise AssetError.new("Invalid asset file name #{name.inspect}")
      end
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

    # The references by path in *owner* that moving *current* to *target* breaks.
    private def dependent_fixes(owner : Entry, current : Entry, target : String) : Array(ReferenceFix)
      owner.raw_dependencies.compact_map do |raw|
        next if raw == current.guid || raw == current.id
        rooted = raw == current.path
        next unless rooted || normalize_from(owner.path, raw) == current.path
        replacement = rooted ? target : relative_path(owner.path, target, current.guid)
        ReferenceFix.new(owner.guid, owner.path, raw, replacement, json?(owner.path)) unless raw == replacement
      end
    end

    # *current*'s own relative references that moving it to *target* breaks.
    private def own_fixes(current : Entry, target : String) : Array(ReferenceFix)
      rewritable = json?(current.path)
      current.raw_dependencies.compact_map do |raw|
        # GUIDs, logical IDs and root-relative paths resolve wherever the asset is.
        next if entry?(raw)
        dependency = entry?(normalize_from(current.path, raw)) || next
        replacement = relative_path(target, dependency.path, dependency.guid)
        ReferenceFix.new(current.guid, target, raw, replacement, rewritable) unless raw == replacement
      end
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
