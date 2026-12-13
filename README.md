# Garnet Content

Reusable byte sources using Crystal IO. No graphics, audio, decoder or native dependency.

```crystal
require "garnet-content"
source = Garnet::Content::FileSource.new("asset.bin")
source.open do |io|
  # Independent reader at byte offset zero, closed on leaving this block.
end

reader = source.open
begin
  # Caller owns closing a reader returned without a block.
ensure
  reader.close
end
```

Implement `Source#open : IO` to supply custom storage. Each open must reproduce the same content revision or fail, with its own cursor and lifetime. A decoder may require seekable IO or support sequential readers; not every Crystal IO can seek. Playback time seeking belongs to the decoder/player, not the byte source.

`MemorySource.new(bytes)` copies once and opens independent read-only readers over the retained immutable storage. Readers expose no backing slice. `FileSource` stores an absolute path, SHA-256 revision, and stat stamp (`mtime` + `size`). Construction hashes using a bounded buffer; on `#open`, `Verify::Stat` (default) checks the opened descriptor's stat metadata and skips re-hashing when unchanged, falling back to SHA-256 verification only if metadata changed (pass `verify: FileSource::Verify::Hash` to always re-hash, or `Verify::None` to skip open checks). Cached native content does not reopen the source. Reload publishes a new FileSource/resource descriptor. Missing files or changed revisions fail explicitly on the next load, not by silently changing an old resource's contents.

Published files must not be modified in place while a reader is active. Publish replacements atomically (or use immutable versioned files or `.pak` archives); a path/hash is not an OS snapshot or protection against a writer changing bytes during a read. `FileSource` does not keep whole-file bytes in memory.

Source implementations may be read concurrently if their storage is immutable. Open IO instances are mutable cursor state owned by one consumer. The block overload always closes, including when decoding raises. Memory retention is a property of the chosen source, not a requirement of all resources.

## Packaged assets

A version 1 manifest maps game-defined IDs to package-relative paths. Entries
can declare dependencies and their expected SHA-256. The manifest validates
dependency references and cycles, and resolves each dependency once.

```json
{"version":1,"assets":[{"id":"level","path":"levels/one.json","dependencies":["tiles"]},{"id":"tiles","path":"art/tiles.png"}]}
```

Generate a release manifest before bundling the asset directory. The command
reads the source manifest and writes the manifest with SHA-256 digests to stdout.

```sh
crystal run content/tools/digest_manifest.cr -- assets assets.source.json > manifest.json
```

```crystal
manifest = File.open("manifest.json") { |io| Garnet::Content::Manifest.from_json(io) }
loader = Garnet::Content::Loader.new(manifest, "assets", capacity: 16)
request = loader.request(["level"]) do |sources|
  sources["level"].open { |io| JSON.parse(io) }
end
```

During a frame, check `request.state` and call `value` when it is ready. Use
`wait` for blocking startup or tooling. Publish ECS data and upload GPU
resources on their respective owners. Failures are available through `value`
and `wait`.

Decode blocks never run on the calling thread, not even inside `wait`. They run
on `Garnet::Jobs.shared` (or the `jobs:` pool passed to `Loader.new`) when it
has workers, which needs `-Dpreview_mt -Dexecution_context`, and otherwise on
the loader's own `garnet-assets` thread. `try_request` returns `nil` when
`capacity` requests are outstanding or the job queue is full.

`request.close` (formerly `cancel`, now a deprecated alias) cancels a pending
request and drops its result. A decode that has not started is skipped, and one
still resolving its sources stops before the decode block runs. Close the
loader on its creating thread at shutdown; `close` cancels outstanding requests
and waits for decodes that are already running.

Content failures raise `Garnet::Content::Error` (a `Garnet::Error`) or a
subclass: `ClosedError` for a closed loader, resident set or lease,
`ChangedSource`, `ReimportError` and `AssetError`. The byte-level `IO` readers
still raise `IO::Error`, and every closable type answers `closed?`.

### Resident assets

Use `ResidentSet(T)` when several scenes share an asset ID. Its worker returns
a `Staged(T)` with an upload byte estimate and a block to run on the owner
thread. `acquire(id)` returns an `AssetLease(T)`. Call `pump` once per frame
before publishing dependent game state. A pump enforces `upload_budget` and `upload_count`.
`resident_limit` bounds the estimated cost of leased assets. Allow room for
both scenes when preparing a replacement.

Pending acquisitions wait for an available worker slot when the loader is full.

Read the result from a ready lease and close the lease when its consumer is
done. Acquisitions of the same ID share the request and result. Releasing the
last lease cancels a pending request or calls the optional retirement block.
Release scene leases before closing the resident set and its loader.

### Reimporting assets

Publish replacement files with atomic renames or immutable versioned paths,
then call `resources.reimport("tiles")` on the resident set's owner thread. For
a manifest with digests or changed paths or dependencies, pass the complete
replacement manifest as `resources.reimport("tiles", manifest: revised)`.
The resident set reloads affected leased assets, including assets whose
dependencies changed.

Call `pump` before updating the scene and extracting the next frame. The
worker resolves and decodes the replacement. Uploads use the same frame budget
as initial acquisitions, and the resident byte limit must accommodate both
revisions during staging. Existing leases return the previous values during
staging, then see all replacement values in the same pump. Read `lease.value`
when building the next frame or refreshing a retained component. A previously
read value still represents its original revision.

The returned `Reimport` reports `Pending`, `Ready`, `Failed`, or `Canceled`.
On `Failed`, `error` identifies the asset ID and cause. The published manifest
and values from ready leases stay live. A newer accepted reimport supersedes
pending work. Releasing the last lease for an affected asset during staging
also cancels the transaction. Affected assets with initial decode requests
still outstanding must settle before reimport. Use the retirement block for
superseded resident values and any staged uploads discarded during rollback.
Defer native destruction until any in-flight GPU work using the value finishes.

## Asset database

`AssetDatabase` tracks an editable project asset directory. Each tracked file
has a sidecar named `<file>.garnet.json` beside it:

```json
{"guid": "5d7c1b9e-2f0a-4c41-9d1e-6b3f8a2c4e10", "kind": "scene", "id": "example.gate_scene", "settings": {}}
```

The GUID is the asset's stable identity, separate from its editable path.
It survives renames as long as the sidecar moves with the file; `move`
renames both. `kind` selects an importer, the optional `id` is a readable
logical ID, and `settings` are the per-asset import settings: only the ones
that differ from the importer's defaults. An optional `labels` list tags the
asset (`["biome:coast", "keep"]`), and fields other tools add (such as a
`status`) survive every rewrite. Code and documents can refer to an asset by
GUID, logical ID or path.

```crystal
database = Garnet::Content::AssetDatabase.new("assets")
database.register(TextureImporter.new)
changes = database.scan          # creates sidecars for new files of registered extensions
database.kind?("ui/button")      # => "texture"
database.import("ui/button")     # derived artifact, cached
database.dependents("ui/button") # assets and recorded owners that reference it
loader = Garnet::Content::Loader.new(database.manifest, database.root)
```

`scan` hashes new or changed files (same size and modification times are
skipped), runs each importer's dependency hook and resolves the returned
references (GUIDs, logical IDs, or paths relative to the asset) to GUIDs.
It reports `Added`, `Modified`, `Moved` and `Removed` changes. `track(path,
kind, id:)` starts tracking a file without a registered extension, and
`update(reference, settings:, id:, labels:)` rewrites a sidecar (labels
apply at once). Directories starting with `.` are skipped, and so is every
file an `ignore { |path| ... }` predicate claims (given its package-relative
path). The editor uses that for the side files documents keep beside their
main file, so an importer never claims them. `Entry#size` and
`Entry#modified` give the source file's size and modification time.

#### Persistent index

When a database is opened with an artifact cache folder (`cache:`, as a
project's editor and CLI do), what a scan learns is kept in
`asset-index.json` beside it (`.garnet/asset-index.json` for a project;
`index: path` moves it and `persist_index: false` turns it off). A
database opened on a bare folder keeps no index, so tests and build steps
write nothing into the folder until they import. The first scan of
a new database reads it: an asset whose file and sidecar keep their
modification times and sizes comes from the index without reading either,
and a file that was touched but hashes the same keeps its recorded
dependencies. A kind's entries are read again when its importer's version
changes, and a missing or damaged index is rebuilt. Lookups by GUID, logical
ID and path are hash lookups.

`tools/bench_asset_index.cr` generates a project and times opening it. With
10,000 assets on an M-series Mac (release build):

| Step | Time |
| --- | --- |
| First scan, writing every sidecar | 3.2 s |
| Opening without an index | 1.5 s |
| Opening with the index | 0.17 s |
| Opening with the index after 100 files changed | 0.13 s |
| Rescanning in the same process, nothing changed | 0.09 s (0.76 s before lookups were hashed) |

### Importers and the artifact cache

Subclass `Importer` and override `kind`, `extensions`, `version`,
`default_settings`, `import` (defaults to copying the source),
`dependencies` and `thumbnail`. `Importer.loader(kind, extensions, Type)`
wraps any type with a `Type.load(source : Content::Source)` class method,
validating each import with the loader; `LoaderImporter(T).new(kind) { |source, settings| ... }`
wraps a block. `importer.load(database.import(id))` decodes the artifact.

#### Import settings

An importer describes the settings it reads with `settings_fields`, an
array of `SettingField` (a `:boolean`, `:number`, `:integer`, `:string` or
`:choice` with its default, label, range or options); tools such as the
editor's inspector edit them from that description. New sidecars start
without settings, and sidecars only ever hold the settings that differ from
the defaults: `database.update(id, settings:)` checks them with
`importer.validate_settings`, which rejects unknown keys or bad values with
`AssetError` and drops values equal to their default, so a later change to
an importer's default reaches every asset that never chose otherwise. Imports
and thumbnails get `importer.complete_settings`, the defaults filled in, so
artifact keys are the same whether a default is written or not. The next
`scan` reports the asset modified, and its next `import` misses the cache
and imports it again. `database.pinned_defaults(id)` lists the default
values an older sidecar still repeats, and `database.compact_sidecars`
rewrites every such sidecar without them.
`database.reimport(id)` imports again even when the artifact is cached,
replacing the artifact only once the new import succeeds.
`LoaderImporter.new(kind, extensions, settings_fields: [...])` passes the
settings to its block; loader importers keep the source bytes as the
artifact and apply settings when the asset loads. `importer.settings_schema`
(and `SettingField#json_schema`) describe the settings, platform overrides
included, as JSON Schema for tools and agents.

Settings may hold per-platform overrides under the reserved `platforms`
key, checked against the same fields:

```json
{"compression": "bc7", "mipmaps": true, "platforms": {"ios": {"compression": "astc_6x6"}}}
```

`AssetDatabase.new(root, platforms: ["ios", "metal"])` (or
`database.platforms = [...]`) names the platforms imports target; each
listed platform's overrides apply in order, a later one winning.
`database.effective_settings(id)` returns the result (what `import` and
`thumbnail` use) and `Importer.resolve_settings(settings, platforms)`
computes it for any settings. Each platform set gets its own cached
artifacts. An importer whose output depends on more than its source and
settings, such as an external encoder that may be missing, returns that
from `cache_salt(settings)`; it is mixed into the artifact key, so
installing the encoder rebuilds artifacts made without it.

#### Staging a build

`database.stage(destination)` imports every tracked asset for the
database's `platforms` and writes each artifact to `destination` at the
asset's package-relative path, returning a `Manifest` of them with
digests. Sidecars, untracked files and the artifact cache stay behind, so
a build ships imported artifacts (such as compressed textures) under the
names code and scenes already use. The destination must lie outside the
asset root.

```crystal
database = Garnet::Content::AssetDatabase.new("assets", platforms: ["desktop", "metal"])
database.register_defaults
database.scan
database.stage("build/Tideweave.app/Contents/Resources/assets")
```

#### Default importers

Format shards register a process-wide default importer when required, using
`Importer.register(importer)`. `Importer.defaults` lists them,
`Importer.default?(kind)` looks one up, and a later registration for a kind
replaces the earlier one (`Importer.unregister(kind)` removes it). An
`AssetDatabase` never uses them implicitly: `AssetDatabase.new` starts empty
and `database.register_defaults` adopts each default whose kind is not yet
registered. Register custom importers first; `scan` gives a shared extension
to the earliest registered importer.

| Shard | Kind | Extensions | Loader |
| --- | --- | --- | --- |
| `garnet-graphics-stb` | `texture` | `.png .jpg .jpeg .bmp .tga .gif .psd .pnm .ppm .pgm .ktx2 .hdr .exr` | `Graphics::Texture.load(source, mipmaps:)`; `compression`, `color_space` and `mipmaps` settings (BCn/ASTC KTX2 artifacts via `basisu`, float KTX2 for HDR); thumbnails |
| `garnet-audio` | `sound` | `.wav .aiff .aif .caf .flac .mp3 .ogg .opus .aac .m4a` | `Audio::Sound.load(source)` |
| `garnet-text-harfbuzz` | `font` | `.ttf .otf .ttc .otc` | `Text::HarfBuzzFont.load(source)` |
| `garnet-svg` | `svg` | `.svg` | `SVG::Document.load(source)` |
| `garnet-lottie` | `lottie` | none (use `track`) | `Lottie::Document.load(source)` |
| `garnet-model-gltf` | `model` | `.glb` | `GLTF.load(source)` with external images beside the file; CPU-rendered thumbnails |

```crystal
require "garnet-svg"
require "garnet-graphics-stb"

database = Garnet::Content::AssetDatabase.new("assets")
database.register(MyLevelImporter.new)
database.register_defaults
database.scan
icon = database.importer?("svg").as(Garnet::Content::LoaderImporter(Garnet::SVG::Document))
  .load(database.import("ui/icon"))
```

Loaders that need more than a source (Spine atlases and page textures,
Effekseer textures, tile map palettes) have `load` overloads but no default
importer; wrap them with `LoaderImporter(T).new(kind) { |source, settings| ... }`.

`ArtifactCache` stores derived artifacts under `<root>/.garnet/artifacts`,
keyed by the SHA-256 of the importer kind and version, the source's
`FileSource` revision and the canonical settings JSON. Changing any of them
reimports; an existing key is reused. `thumbnail(reference)` caches the
importer's thumbnail bytes the same way. `manifest(artifacts: true)` imports
every asset and returns a manifest relative to the cache directory.

Manifest entries now record an optional `kind` and `guid`, which
`Manifest#ids(kind)` and `Manifest#[]?` expose. Version 1 manifests without
them still load.

### Reverse index

`dependencies(reference)` and `dependents(reference)` answer both
directions. `record_references(owner, ids)` adds references from outside
the database, such as an open scene document's
`SceneData::Registry#asset_references`.

`uses(reference, depth)` and `used_by(reference, depth)` follow the graph
as entries, nearest first; `unused(roots)` lists what the given entry
points (such as a build's startup scenes) never reach, and `used_guids`
what anything depends on.

### Library: search, moves, trash and import status

The services an asset browser needs live here, so every tool (the editor's
modes, its MCP server, the CLI) shares them:

* **Search.** `find("kind:texture in:ui -is:used crate")` parses an
  `AssetQuery`: bare words match the path or logical ID; `kind:`, `ext:`,
  `in:` (a folder and below), `id:`, `label:`, `uses:`, `usedby:` and `is:` (`used`,
  `named`, `failed`, `stale`, `missing`) filter, and `-` negates a term.
  `folders` lists every folder that holds an asset.
* **Moves that keep references.** References by GUID or logical ID
  survive any move. `plan_move(reference, path)` lists the dependents and
  every reference *by path* the move breaks, as `ReferenceFix`es: in
  dependents, and the asset's own relative references when it changes
  folder. `move(reference, path)` moves the file and sidecar (keeping the
  GUID) and rewrites those references in JSON sources; references in other
  files are in `MovePlan#unfixable`. `rename(reference, name)` moves within
  the folder.
* **Folder moves.** `plan_move_folder(from, to)` lists every asset in the
  folder with its new path, the assets outside it that depend on them and
  the references by path to rewrite (into, out of and within the folder) as
  a `FolderMovePlan`; `move_folder(from, to)` moves the folder in one rename
  (untracked files included) and rewrites them. `rename_folder(from, name)`
  renames it in place.
* **Copying files in.** `copy_in(paths, folder)` copies files and folders
  from outside the asset root (files dropped from the OS) into an asset
  folder, renaming any that would replace a file (`crate 2.png`), scans and
  returns the new asset paths.
* **Trash.** `trash(reference)` moves an asset and its sidecar to
  `.garnet/trash/<guid>/` (skipped by `scan`) and returns a `TrashedAsset`;
  `restore(guid)` puts it back with its GUID, logical ID and settings, and
  `trashed` lists what the trash holds.
* **Import status.** Every import is recorded in an `ImportLog`
  (`import-log.json` in the cache directory, so it outlives the database).
  A reader can safely check the last good artifact while a background
  import writes the log, even if both fibers share a scheduler.
  `import_status(reference)` says whether the latest import failed and
  why, and which artifact last imported cleanly; `artifact_key` is the key
  the current source and settings import to. `artifact(reference,
  fallback: true)` returns that last good artifact while a newer import
  fails, and `last_good_artifact(reference)` returns it directly.
* **Imports off the main thread.** `import_task(reference)` captures one
  asset's import as an `ImportTask`: `run` reimports it on any thread
  (replacing the artifact only on success, recording the outcome in the
  log) and `fetch` imports on a cache miss.
* **Thumbnails off the main thread.** `thumbnail_task(reference)` captures
  what making a thumbnail needs as a `ThumbnailTask`, whose `run` any thread
  may call; bytes are cached by `ThumbnailTask#key`, which changes with the
  source, its settings and the importer.

### Archives (`.pak`) and Virtual File System (`VFS`)

`Pak` packs an asset directory into a single versioned binary archive (`"GPAK"` v1) with 16-byte aligned payloads, a sorted index table with per-entry SHA-256 digests, optional pure-Crystal LZ4 block compression (automatically skipped for already-compressed formats such as `.png`, `.ktx2`, `.ogg`, `.mp3`), and zero external native dependencies. On macOS and Linux, `Pak.open(..., mmap: true)` maps the archive read-only; uncompressed entries open as seekable slice readers without copying the full entry into memory.

`VFS` layers multiple mounts (`PakMount`, `DirectoryMount`, `MemoryMount`) ordered by descending priority (ties prefer newer mounts), with optional virtual prefixes for base content, DLC packs, and mod overrides. Both `Manifest#resolve` and `Loader.new` accept a `VFS` or `Pak` directly alongside loose directories.

```crystal
Garnet::Content::Pak.pack("assets", "assets.pak", manifest: manifest)

vfs = Garnet::Content::VFS.new
vfs.mount_pak("assets.pak", priority: 0, name: "base")
vfs.mount_pak("dlc.pak", priority: 10, name: "dlc")
vfs.mount_directory("mods/custom", priority: 20, name: "mod")

loader = Garnet::Content::Loader.new(manifest, vfs)
```

### Watching for changes

`Watcher.new(database, interval, native: true)` uses an OS-native file watcher (`FSEvents` on macOS, `inotify` on Linux, `FindFirstChangeNotificationW` on Windows) so idle `#poll` calls do not traverse the asset tree. When the OS reports changes (or when falling back to interval polling via `native: false` or on platforms without a native backend), it rescans at most once per interval, builds one replacement manifest, and calls `ResidentSet#reimport` on each subscribed set so changed assets and their leased dependents publish together. Call `#close` on shutdown to release the OS watcher handle. `on_change` reports the changes to tools.

```crystal
watcher = Garnet::Content::Watcher.new(database)
watcher.subscribe(textures) # loaded with database.manifest and database.root
begin
  loop do
    watcher.poll
    textures.pump
  end
ensure
  watcher.close
end
```
